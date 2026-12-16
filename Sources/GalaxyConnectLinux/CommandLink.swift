import Foundation
import GalaxyCore

/// An account-authenticated command channel over Wi-Fi, either opened by us (accepting the
/// phone's handover offer) or by the phone (to our listener). The Linux counterpart of the
/// Mac's CommandLink. Main queue only.
final class CommandLink {
    enum Role {
        case initiator(channel: String?, expectedPeer: BluetoothAddress?)
        /// Our listener is one device's: another account device must not feed commands into its session.
        case responder(expectedPeer: BluetoothAddress)
    }

    var onReady: (() -> Void)?
    var onCommand: ((CommandPacket, Command) -> Void)?
    var onClose: ((String) -> Void)?
    private(set) var ready = false
    var isInbound: Bool { if case .responder = role { true } else { false } }

    private let link: SocketLink
    private let profile: AccountProfile
    private let role: Role
    private var reader = FrameReader(maximumFrame: FrameReader.handshakeLimit)
    private var initiator: Handshake.Initiator?
    private var responder: Handshake.Responder?
    private var answered = false
    private var session: CommandSession?
    private var keepAlive: DispatchSourceTimer?
    private var closed = false

    init(link: SocketLink, profile: AccountProfile, role: Role) {
        self.link = link
        self.profile = profile
        self.role = role
    }

    func start() {
        link.start(
            onData: { data in DispatchQueue.main.async { self.received(data) } },
            onClose: { reason in DispatchQueue.main.async { self.closed(reason) } }
        )
        // Anyone on the LAN can connect: a socket that doesn't authenticate soon gives its place back.
        DispatchQueue.main.asyncAfter(deadline: .now() + InboundAdmission.handshakeTimeout) { [weak self] in
            if let self, !self.ready { self.close() }
        }
        do {
            switch role {
            case .initiator(let channel, let expected):
                let initiator = try Handshake.Initiator(profile: profile, expectedPeer: expected)
                self.initiator = initiator
                write(try initiator.hello(channel: channel).framed)
            case .responder:
                responder = try Handshake.Responder(profile: profile)
            }
        } catch {
            close()
        }
    }

    func send(_ handler: CommandPacket.Handler, _ command: Command, context: Data) {
        guard var session, let data = try? session.frame(handler: handler, command: command, extendedContext: context) else { return }
        self.session = session
        write(data)
    }

    func close() { link.close() }

    private func write(_ data: Data) {
        if !link.send(data) { close() }
    }

    private func received(_ data: Data) {
        guard !closed else { return }
        reader.append(data)
        do {
            while let frame = try reader.next() { try handle(frame) }
        } catch {
            log("Collegamento Wi-Fi: \(error)")
            close()
        }
    }

    private func handle(_ frame: Data) throws {
        let packet = try CommandPacket(decoding: frame)
        if let session {
            onCommand?(packet, try session.open(packet))
        } else if let initiator {
            let (confirmation, result) = try initiator.finish(packet)
            write(confirmation.framed)
            self.initiator = nil
            becomeReady(result)
        } else if let responder {
            if !answered {
                write(try responder.answer(packet).framed)
                answered = true
            } else {
                becomeReady(try responder.confirm(packet))
            }
        }
    }

    private func becomeReady(_ result: Handshake.Result) {
        if case .responder(let expected) = role, result.peer.address != expected { return close() }
        session = CommandSession(result: result, revision: profile.revision)
        reader.maximumFrame = ProtoWire.maximumMessage
        ready = true
        // The phone drops an idle link after ~25 s.
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + 10, repeating: 10)
        timer.setEventHandler { [weak self] in self?.send(.communication, Command(id: 3, kind: .request, payload: Data([1])), context: Data()) }
        timer.resume()
        keepAlive = timer
        onReady?()
    }

    private func closed(_ reason: String) {
        guard !closed else { return }
        closed = true
        keepAlive?.cancel()
        keepAlive = nil
        ready = false
        session = nil
        onClose?(reason)
    }
}
