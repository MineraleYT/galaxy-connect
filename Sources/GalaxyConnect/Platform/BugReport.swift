import AppKit
import Foundation
import GalaxyCore

/// What a bug report needs from the app: the log, and what the form on GitHub asks about the app and the Mac.
@MainActor enum BugReport {
    /// Puts the log on the clipboard. Nothing is sent.
    static func copyLog(_ model: AppModel) async throws {
        let text = try await log(model)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    /// The log without what identifies the user (`LogRedactor`).
    static func log(_ model: AppModel) async throws -> String {
        let header = ["Galaxy Connect \(version)", AppArchitecture.current.reportName, "\(system), \(machine)", devices(model).joined(separator: ", ")]
            .filter { !$0.isEmpty }
        let names = privateNames(model)
        let lines = try await DebugLog.shared.lines()
        return await Task.detached(priority: .userInitiated) { LogReport.text(header: header, lines: lines, names: names) }.value
    }

    /// The bug form with what the app knows filled in. The names are the `id`s in .github/ISSUE_TEMPLATE/bug_report.yml.
    static func form(_ model: AppModel) -> URL {
        var url = URLComponents(string: "https://github.com/MineraleYT/galaxy-connect/issues/new")!
        let devices = devices(model).map { "\($0), One UI " }.joined(separator: "\n")
        url.queryItems = [("template", "bug_report.yml"), ("app-version", version), ("architecture", AppArchitecture.current.reportName),
                          ("macos", "\(system), \(machine)"), ("devices", devices)]
            .filter { !$0.1.isEmpty }.map { URLQueryItem(name: $0.0, value: $0.1) }
        // A plus sign (a build from source: 0.1.7+g1234567) would be read as a space.
        url.percentEncodedQuery = url.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        return url.url!
    }

    private static var version: String {
        let updater = Updater.shared
        guard updater.isReleaseBuild else { return updater.currentVersionString + " (built from source)" }
        return updater.currentVersionString + (updater.buildNumber.map { " (build \($0))" } ?? "")
    }

    private static var system: String {
        let version = ProcessInfo.processInfo.operatingSystemVersion
        let patch = version.patchVersion > 0 ? ".\(version.patchVersion)" : ""
        return "macOS \(version.majorVersion).\(version.minorVersion)\(patch) (\(sysctl("kern.osversion")))"
    }

    /// The Mac's model, such as Mac16,1.
    private static var machine: String { sysctl("hw.model") }

    private static func sysctl(_ name: String) -> String {
        var size = 0
        guard sysctlbyname(name, nil, &size, nil, 0) == 0, size > 0 else { return "?" }
        var value = [UInt8](repeating: 0, count: size)
        guard sysctlbyname(name, &value, &size, nil, 0) == 0 else { return "?" }
        return String(decoding: value.prefix { $0 != 0 }, as: UTF8.self)
    }

    /// Models only: the names are the user's own.
    private static func devices(_ model: AppModel) -> [String] {
        model.devices.map { "\($0.model ?? "Galaxy") (\($0.kind.rawValue))" } + (model.pairedBuds.isEmpty ? [] : ["Galaxy Buds"])
    }

    private static func privateNames(_ model: AppModel) -> [String] {
        var names = model.devices.map(\.name) + model.pairedBuds.map(\.name) + [MacName.system, MacName.current, NSFullUserName()]
        if case .signedIn(let login) = model.account { names.append(login) }
        switch model.hotspot {
        case .joining(let ssid), .joined(let ssid): names.append(ssid)
        default: break
        }
        return names
    }
}
