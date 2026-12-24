import Crypto
import Foundation
import Testing
@testable import GalaxyCore

@Suite struct AppVersionTests {
    private func v(_ s: String) -> AppVersion { AppVersion(s)! }

    @Test func ordersLikeSemver() {
        let ordered = ["0.1.0-alpha", "0.1.0-beta", "0.1.0-beta.2", "0.1.0-beta.10", "0.1.0-rc1", "0.1.0-rc2",
                       "0.1.0-rc10", "0.1.0", "0.1.1", "0.2.0-beta", "0.2.0", "1.0.0"]
        for (a, b) in zip(ordered, ordered.dropFirst()) {
            #expect(v(a) < v(b), "\(a) < \(b)")
        }
        #expect(v("v1.2.0") == v("1.2"))
        #expect(v("1.0.0+5") == v("1.0.0"))
        #expect(v("v0.2.0-beta").description == "0.2.0-beta")
    }

    @Test func rejectsWhatIsNotAVersion() {
        for bad in ["", "dev", "1..0", "1.0.0-", "1.0.0-beta..1", "1.a.0", "nightly", String(repeating: "1", count: 70)] {
            #expect(AppVersion(bad) == nil, "\(bad)")
        }
    }
}

@Suite struct UpdateFeedTests {
    private func release(_ tag: String, pre: Bool = false, draft: Bool = false, dmg: Bool = true, signed: Bool = true,
                         digest: String = "sha256:" + String(repeating: "ab", count: 32),
                         url: String? = nil, signatureURL: String? = nil) -> [String: Any] {
        var assets: [[String: Any]] = [["name": "GalaxyConnect.zip", "size": 10, "digest": digest,
                                        "browser_download_url": "https://github.com/MineraleYT/galaxy-connect/releases/download/\(tag)/GalaxyConnect.zip"]]
        if dmg {
            assets.append(["name": "GalaxyConnect.dmg", "size": 1234, "digest": digest,
                           "browser_download_url": url ?? "https://github.com/MineraleYT/galaxy-connect/releases/download/\(tag)/GalaxyConnect.dmg"])
        }
        if signed {
            assets.append(["name": "GalaxyConnect.dmg.sig", "size": 88,
                           "browser_download_url": signatureURL ?? "https://github.com/MineraleYT/galaxy-connect/releases/download/\(tag)/GalaxyConnect.dmg.sig"])
        }
        return ["tag_name": tag, "prerelease": pre, "draft": draft, "assets": assets,
                "html_url": "https://github.com/MineraleYT/galaxy-connect/releases/tag/\(tag)"]
    }

    private func newest(_ releases: [[String: Any]], current: String) throws -> UpdateOffer? {
        try UpdateFeed.newest(in: JSONSerialization.data(withJSONObject: releases), newerThan: AppVersion(current)!)
    }

    @Test func picksTheNewestRelease() throws {
        let offer = try newest([release("v0.2.0-beta", pre: true), release("v0.3.0-beta", pre: true),
                                release("v0.1.0-beta", pre: true)], current: "0.1.0-beta")
        #expect(offer?.version.description == "0.3.0-beta")
        #expect(offer?.page.absoluteString == "https://github.com/MineraleYT/galaxy-connect/releases/tag/v0.3.0-beta")
        #expect(offer?.download?.url.lastPathComponent == "GalaxyConnect.dmg")
        #expect(offer?.download?.sha256 == String(repeating: "ab", count: 32))
        #expect(offer?.download?.size == 1234)
        #expect(offer?.download?.signature.lastPathComponent == "GalaxyConnect.dmg.sig")
    }

    @Test func nothingNewer() throws {
        #expect(try newest([release("v0.1.0-beta", pre: true)], current: "0.1.0-beta") == nil)
        #expect(try newest([], current: "0.1.0") == nil)
    }

    @Test func skipsDraftsAndOffersBetasOnlyToBetas() throws {
        #expect(try newest([release("v0.9.0", draft: true)], current: "0.1.0") == nil)
        #expect(try newest([release("v0.2.0-beta", pre: true)], current: "0.1.0") == nil)
        #expect(try newest([release("v0.2.0-beta", pre: true), release("v0.1.1")], current: "0.1.0")?.version.description == "0.1.1")
        #expect(try newest([release("v0.1.0")], current: "0.1.0-beta")?.version.description == "0.1.0")
    }

    @Test func betasFollowTheSwitch() throws {
        let feed = try JSONSerialization.data(withJSONObject: [release("v0.1.1-beta.7", pre: true), release("v0.1.0")])
        // A final release that asks for betas gets the build of main; a beta that turns them off waits for the final one.
        #expect(try UpdateFeed.newest(in: feed, newerThan: AppVersion("0.1.0")!, betas: true)?.version.description == "0.1.1-beta.7")
        #expect(try UpdateFeed.newest(in: feed, newerThan: AppVersion("0.1.0")!, betas: false) == nil)
        #expect(try UpdateFeed.newest(in: feed, newerThan: AppVersion("0.1.1-beta.3")!, betas: false) == nil)
        #expect(try UpdateFeed.newest(in: feed, newerThan: AppVersion("0.1.1-beta.3")!, betas: true)?.version.description == "0.1.1-beta.7")
        // The automatic betas sort after a hand-made "-beta" and before the final release.
        #expect(AppVersion("0.1.1-beta")! < AppVersion("0.1.1-beta.2")!)
        #expect(AppVersion("0.1.1-beta.9")! < AppVersion("0.1.1-beta.10")!)
        #expect(AppVersion("0.1.1-beta.10")! < AppVersion("0.1.1")!)
    }

    @Test func reportsOnlyWithoutATrustedDiskImage() throws {
        #expect(try newest([release("v0.2.0", dmg: false)], current: "0.1.0")?.download == nil)
        #expect(try newest([release("v0.2.0", digest: "md5:abc")], current: "0.1.0")?.download == nil)
        #expect(try newest([release("v0.2.0", url: "https://evil.example/GalaxyConnect.dmg")], current: "0.1.0")?.download == nil)
        #expect(try newest([release("v0.2.0", url: "https://github.com/someone/else/releases/download/v0.2.0/GalaxyConnect.dmg")],
                           current: "0.1.0")?.download == nil)
        #expect(try newest([release("v0.2.0", url: "http://github.com/MineraleYT/galaxy-connect/releases/download/v0.2.0/GalaxyConnect.dmg")],
                           current: "0.1.0")?.download == nil)
        // Unsigned (published before updates were signed) or a signature from elsewhere: only reported.
        #expect(try newest([release("v0.2.0", signed: false)], current: "0.1.0")?.download == nil)
        #expect(try newest([release("v0.2.0", signatureURL: "https://evil.example/GalaxyConnect.dmg.sig")], current: "0.1.0")?.download == nil)
    }

    @Test func rejectsWhatIsNotAReleaseList() {
        #expect(throws: (any Error).self) { try UpdateFeed.newest(in: Data(#"{"message":"rate limited"}"#.utf8), newerThan: AppVersion("1.0")!) }
    }
}

@Suite struct UpdateSignatureTests {
    private let hash = "1187327c6d0f0b0b19b33ab211a549023aa9a41f359c6d0a827d7bd99f8d5994"

    /// Made with a throwaway key by the same openssl commands as release.yml's "Sign the disk
    /// image" step: what CI writes is what the app accepts.
    @Test func acceptsWhatTheReleaseWorkflowSigns() throws {
        let key = try #require(Data(base64Encoded: "SFYfPXbEjnRVcVU2ncQYvqV93eOc3B7PNGaFeghAWdw="))
        let file = Data("Ef7tjDOkSDXGEt7cj7BxuKPXmuUHpTDQmk37fs54CZpy1X9YMuzolofRnFpQamFz9OcBrgXOXFWQ/ekxrHEDDQ==\n".utf8)
        #expect(UpdateSignature.isValid(file, version: "0.3.0-beta.7", sha256: hash, publicKey: key))
        #expect(UpdateSignature.isValid(file, version: "0.3.0-beta.7", sha256: hash.uppercased(), publicKey: key))
        // Another version, another image, or the app's own key: refused.
        #expect(!UpdateSignature.isValid(file, version: "0.3.0-beta.8", sha256: hash, publicKey: key))
        #expect(!UpdateSignature.isValid(file, version: "0.3.0-beta.7", sha256: String(repeating: "ab", count: 32), publicKey: key))
        #expect(!UpdateSignature.isValid(file, version: "0.3.0-beta.7", sha256: hash))
    }

    @Test func refusesWhatIsNotASignature() {
        let key = Curve25519.Signing.PrivateKey()
        let good = try! key.signature(for: UpdateSignature.message(version: "1.0.0", sha256: hash))
        let publicKey = key.publicKey.rawRepresentation
        #expect(UpdateSignature.isValid(Data(good.base64EncodedString().utf8), version: "1.0.0", sha256: hash, publicKey: publicKey))
        for bad in [Data(), Data("not base64".utf8), Data(good.prefix(63).base64EncodedString().utf8),
                    Data(repeating: 0x41, count: UpdateSignature.maxFileSize + 1)] {
            #expect(!UpdateSignature.isValid(bad, version: "1.0.0", sha256: hash, publicKey: publicKey))
        }
    }

    /// release.yml checks the secret against a copy of the app's public key.
    @Test func releaseWorkflowHasTheAppsPublicKey() throws {
        let workflow = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent(".github/workflows/release.yml")
        let text = try String(contentsOf: workflow, encoding: .utf8)
        #expect(text.contains("PUBLIC_KEY: \(UpdateSignature.publicKey.base64EncodedString())\n"))
        #expect(UpdateSignature.publicKey.count == 32)
    }
}
