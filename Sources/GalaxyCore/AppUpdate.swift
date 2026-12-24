import Crypto
import Foundation

/// A version such as "0.2.0", "v1.0.0-beta" or "1.0.0-rc.2", ordered like semver: a release is
/// newer than any of its pre-releases, pre-release parts compare naturally ("rc2" < "rc10"),
/// build metadata ("+...") is ignored.
public struct AppVersion: Comparable, CustomStringConvertible, Sendable {
    public let numbers: [Int]
    public let preRelease: [String]
    /// As written, without a leading "v".
    public let description: String

    /// Nil for anything that does not read as a version (at most 64 characters).
    public init?(_ raw: String) {
        var text = raw.trimmingCharacters(in: .whitespaces)
        guard text.count <= 64 else { return nil }
        if text.first == "v" || text.first == "V" { text.removeFirst() }
        description = text
        if let plus = text.firstIndex(of: "+") { text = String(text[..<plus]) }
        var pre: [String] = []
        if let dash = text.firstIndex(of: "-") {
            pre = text[text.index(after: dash)...].split(separator: ".", omittingEmptySubsequences: false).map(String.init)
            text = String(text[..<dash])
            guard pre.allSatisfy({ !$0.isEmpty && $0.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") } })
            else { return nil }
        }
        let parts = text.split(separator: ".", omittingEmptySubsequences: false)
        guard !parts.isEmpty, parts.count <= 4 else { return nil }
        var numbers: [Int] = []
        for part in parts {
            guard !part.isEmpty, part.count <= 9, part.allSatisfy({ $0.isASCII && $0.isNumber }), let n = Int(part) else { return nil }
            numbers.append(n)
        }
        self.numbers = numbers
        self.preRelease = pre
    }

    public var isPreRelease: Bool { !preRelease.isEmpty }

    public static func == (a: AppVersion, b: AppVersion) -> Bool { compare(a, b) == 0 }
    public static func < (a: AppVersion, b: AppVersion) -> Bool { compare(a, b) < 0 }

    static func compare(_ a: AppVersion, _ b: AppVersion) -> Int {
        for i in 0..<max(a.numbers.count, b.numbers.count) {
            let x = i < a.numbers.count ? a.numbers[i] : 0
            let y = i < b.numbers.count ? b.numbers[i] : 0
            if x != y { return x < y ? -1 : 1 }
        }
        // Same numbers: a release beats its pre-releases.
        if a.preRelease.isEmpty || b.preRelease.isEmpty {
            return a.preRelease.isEmpty == b.preRelease.isEmpty ? 0 : (a.preRelease.isEmpty ? 1 : -1)
        }
        for (x, y) in zip(a.preRelease, b.preRelease) {
            let c = naturalCompare(x, y)
            if c != 0 { return c }
        }
        // "rc.1" < "rc.1.1".
        return a.preRelease.count == b.preRelease.count ? 0 : (a.preRelease.count < b.preRelease.count ? -1 : 1)
    }

    /// Runs of digits by value, everything else case-insensitively as text.
    static func naturalCompare(_ a: String, _ b: String) -> Int {
        let x = Array(a.lowercased()), y = Array(b.lowercased())
        var i = 0, j = 0
        while i < x.count, j < y.count {
            if x[i].isNumber, y[j].isNumber {
                var ei = i, ej = j
                while ei < x.count, x[ei].isNumber { ei += 1 }
                while ej < y.count, y[ej].isNumber { ej += 1 }
                let dx = String(x[i..<ei]).drop { $0 == "0" }, dy = String(y[j..<ej]).drop { $0 == "0" }
                if dx.count != dy.count { return dx.count < dy.count ? -1 : 1 }
                if dx != dy { return dx < dy ? -1 : 1 }
                i = ei; j = ej
            } else {
                if x[i] != y[j] { return x[i] < y[j] ? -1 : 1 }
                i += 1; j += 1
            }
        }
        let rx = x.count - i, ry = y.count - j
        return rx == ry ? 0 : (rx < ry ? -1 : 1)
    }
}

/// A newer release found on GitHub.
public struct UpdateOffer: Equatable, Sendable {
    public let version: AppVersion
    /// The release's page on GitHub.
    public let page: URL
    /// The disk image to install, when the release has one with its checksum; else the update
    /// is only reported, with a link to its page.
    public let download: Download?

    public struct Download: Equatable, Sendable {
        public let url: URL
        /// Lower-case hex.
        public let sha256: String
        public let size: Int
        /// The image's Ed25519 signature (`UpdateSignature`).
        public let signature: URL

        public init(url: URL, sha256: String, size: Int, signature: URL) {
            self.url = url
            self.sha256 = sha256
            self.size = size
            self.signature = signature
        }
    }

    public init(version: AppVersion, page: URL, download: Download?) {
        self.version = version
        self.page = page
        self.download = download
    }
}

/// Who made an update. Release builds are signed ad hoc, so their code signature says nothing
/// about who built them, and the SHA-256 GitHub reports comes with the download link: both only
/// catch a damaged download. So .github/workflows/release.yml signs each disk image with an
/// Ed25519 key only its publish job has (the repository secret UPDATE_SIGNING_KEY), and the
/// app installs an image only with a valid signature from the public key below.
public enum UpdateSignature {
    /// The release asset next to the disk image: the signature, in base64.
    public static let assetName = "GalaxyConnect.dmg.sig"
    /// The raw Ed25519 public key whose private half is UPDATE_SIGNING_KEY.
    public static let publicKey = Data(base64Encoded: "ZcslJopefju3A79/vcJDqkvOUR6VatM/sNmjjeqxlco=")!
    /// A signature file is 88 base64 characters; anything much larger is not one.
    public static let maxFileSize = 1024

    /// What is signed: the image's SHA-256 together with the version it is published as, so the
    /// signature of an older image cannot vouch for it under a newer version. Must match the
    /// "Sign the disk image" step of release.yml byte for byte.
    public static func message(version: String, sha256: String) -> Data {
        Data("galaxy-connect-update\n\(version)\n\(sha256.lowercased())\n".utf8)
    }

    /// `file`: the signature asset's contents.
    public static func isValid(_ file: Data, version: String, sha256: String, publicKey: Data = publicKey) -> Bool {
        let text = String(decoding: file, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        guard file.count <= maxFileSize, let signature = Data(base64Encoded: text), signature.count == 64,
              let key = try? Curve25519.Signing.PublicKey(rawRepresentation: publicKey) else { return false }
        return key.isValidSignature(signature, for: message(version: version, sha256: sha256))
    }
}

/// Reads the project's GitHub releases (the REST API's list, which also has pre-releases:
/// releases/latest skips them) and picks the update for a running version.
public enum UpdateFeed {
    public static let owner = "MineraleYT"
    public static let repository = "galaxy-connect"
    public static let releasesAPI = URL(string: "https://api.github.com/repos/\(owner)/\(repository)/releases?per_page=30")!
    public static let releasesPage = URL(string: "https://github.com/\(owner)/\(repository)/releases")!
    /// The asset installed by the app (.github/workflows/release.yml).
    public static let diskImageName = "GalaxyConnect.dmg"
    /// The disk image is a few MB; a release announcing more than this is not believed.
    public static let maxDownloadSize = 512 * 1024 * 1024

    private struct Release: Decodable {
        let tag_name: String
        let html_url: String?
        let draft: Bool?
        let prerelease: Bool?
        let assets: [Asset]?
    }

    private struct Asset: Decodable {
        let name: String
        let size: Int?
        let digest: String?
        let browser_download_url: String?
    }

    /// The newest release newer than `current`, or nil when `current` is the newest. Pre-releases
    /// are offered only with `betas` (the "Ricevi versioni beta" switch); without it a beta user
    /// waits for the next final release. Throws when `data` is not a list of releases.
    public static func newest(in data: Data, newerThan current: AppVersion, betas: Bool) throws -> UpdateOffer? {
        let releases = try JSONDecoder().decode([Release].self, from: data)
        var best: (AppVersion, Release)?
        for release in releases where release.draft != true {
            guard let version = AppVersion(release.tag_name), version > current else { continue }
            if version.isPreRelease && !betas { continue }
            if let (top, _) = best, top >= version { continue }
            best = (version, release)
        }
        guard let (version, release) = best else { return nil }
        let page = release.html_url.flatMap(URL.init(string:)).flatMap(projectURL(_:)) ?? releasesPage
        return UpdateOffer(version: version, page: page, download: download(of: release))
    }

    /// Betas only for a beta: what a copy that never chose gets.
    public static func newest(in data: Data, newerThan current: AppVersion) throws -> UpdateOffer? {
        try newest(in: data, newerThan: current, betas: current.isPreRelease)
    }

    /// Nil without a disk image with its checksum and its signature: such a release (one published
    /// before updates were signed, or by something other than release.yml) is only reported.
    private static func download(of release: Release) -> UpdateOffer.Download? {
        guard let signature = release.assets?.first(where: { $0.name == UpdateSignature.assetName })?
                .browser_download_url.flatMap(URL.init(string:)), isTrustedDownload(signature),
              let asset = release.assets?.first(where: { $0.name == diskImageName }),
              let size = asset.size, size > 0, size <= maxDownloadSize,
              let digest = asset.digest?.lowercased(), digest.hasPrefix("sha256:"),
              let link = asset.browser_download_url.flatMap(URL.init(string:)), isTrustedDownload(link)
        else { return nil }
        let hash = String(digest.dropFirst("sha256:".count))
        guard hash.count == 64, hash.allSatisfy({ $0.isHexDigit }) else { return nil }
        return .init(url: link, sha256: hash, size: size, signature: signature)
    }

    /// `url` if it is an https link into this project on github.com.
    static func projectURL(_ url: URL) -> URL? {
        guard url.scheme == "https", url.host?.lowercased() == "github.com", url.user == nil, url.port == nil,
              url.path.lowercased().hasPrefix("/\(owner)/\(repository)/".lowercased())
        else { return nil }
        return url
    }

    /// Only files of this project's releases, over https, are downloaded.
    public static func isTrustedDownload(_ url: URL) -> Bool {
        guard projectURL(url) != nil, url.query == nil, url.fragment == nil, !url.path.contains("/../") else { return false }
        return url.path.hasPrefix("/\(owner)/\(repository)/releases/download/")
    }
}
