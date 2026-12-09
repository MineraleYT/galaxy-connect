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
    private func release(_ tag: String, pre: Bool = false, draft: Bool = false, dmg: Bool = true,
                         digest: String = "sha256:" + String(repeating: "ab", count: 32),
                         url: String? = nil) -> [String: Any] {
        var assets: [[String: Any]] = [["name": "GalaxyConnect.zip", "size": 10, "digest": digest,
                                        "browser_download_url": "https://github.com/MineraleYT/galaxy-connect/releases/download/\(tag)/GalaxyConnect.zip"]]
        if dmg {
            assets.append(["name": "GalaxyConnect.dmg", "size": 1234, "digest": digest,
                           "browser_download_url": url ?? "https://github.com/MineraleYT/galaxy-connect/releases/download/\(tag)/GalaxyConnect.dmg"])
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
    }

    @Test func rejectsWhatIsNotAReleaseList() {
        #expect(throws: (any Error).self) { try UpdateFeed.newest(in: Data(#"{"message":"rate limited"}"#.utf8), newerThan: AppVersion("1.0")!) }
    }
}
