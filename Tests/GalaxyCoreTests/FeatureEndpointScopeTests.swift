import Foundation
import Testing
@testable import GalaxyCore

/// Security audit S05: the `{IP, PT}` a peer returns for a feature (Multi Control,
/// Storage Share, Camera Share) is where the Mac opens a TCP socket and, for
/// Storage Share, mounts `smb://<IP>/<share>`. Feature sockets never go through the
/// USB tunnel, so a real phone only ever answers with a LAN address; anything else
/// must be refused.
@Suite struct FeatureEndpointScopeTests {
    static func reply(_ ip: String, port: Int = 8000) -> Command {
        Command(id: 1, kind: .response, payload: Data([10, 12, 1]) + Data(#"{"IP":"\#(ip)","PT":\#(port)}"#.utf8))
    }

    @Test func lanEndpointIsAccepted() {
        #expect(FeatureProtocol.reply(Self.reply("192.168.1.10"), appID: 10) == .endpoint(ip: "192.168.1.10", port: 8000))
        for ip in ["10.0.0.7", "172.16.0.1", "172.31.255.1", "100.64.0.1", "100.127.0.1"] {
            #expect(FeatureProtocol.reply(Self.reply(ip), appID: 10) == .endpoint(ip: ip, port: 8000))
        }
    }

    @Test(arguments: [
        "127.0.0.1",        // loopback: the Mac's own services
        "0.0.0.0",          // "this host", connects to loopback on macOS
        "169.254.169.254",  // link-local
        "224.0.0.1",        // multicast
        "255.255.255.255",  // broadcast
        "8.8.8.8",          // public, off the LAN
        "172.15.0.1", "172.32.0.1", "100.63.0.1", "100.128.0.1", // just outside the private ranges
    ])
    func nonLanEndpointIsRefused(ip: String) {
        #expect(FeatureProtocol.reply(Self.reply(ip), appID: 10) == .refused("indirizzo non valido"))
    }

    /// The Storage Share credential check `ip == phoneIP` cannot help: both come from
    /// the same peer, so the mount follows whatever address the reply carried.
    @Test func storageShareMountFollowsTheReplyAddress() throws {
        guard case .endpoint(let ip, _)? = FeatureProtocol.reply(Self.reply("127.0.0.1", port: 445), appID: 10) else { return }
        var session = StorageShareSession(clientName: "x", phoneIP: ip)
        let grant = #"smbGetCredentialsResp#{"permissionStatus":"permissionAllowed","resource":"share","ip":"127.0.0.1","credentials":{"user":"u","password":"p"}}"#
        let outputs = try session.receive(Data(grant.utf8))
        Issue.record("Storage Share would mount smb://\(ip)/share: \(outputs)")
    }
}
