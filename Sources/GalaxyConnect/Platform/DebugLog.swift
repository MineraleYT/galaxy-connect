import Foundation
import OSLog

/// The app's own diagnostics: the `Log` messages, info level and up, as macOS keeps them for this process.
/// "Copia log" in Informazioni puts them on the clipboard (`BugReport`), and GALAXY_CONNECT_DEBUG=1 also prints
/// them on stderr, so a run from Terminal shows everything live.
///
/// They come from the unified log (OSLogStore), so they are exactly what `log show` would print: anything not
/// marked public, such as tokens or clipboard contents, is already redacted as <private>.
@MainActor
final class DebugLog {
    static let shared = DebugLog()
    nonisolated static let subsystem = "io.github.mineraleyt.galaxyconnect"
    private static let environmentKey = "GALAXY_CONNECT_DEBUG"

    private nonisolated let launchDate = Date().addingTimeInterval(-1)
    private var printer: Task<Void, Never>?

    /// Called at launch: records how the app started, and prints the log if asked to.
    func start() {
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev"
        let os = ProcessInfo.processInfo.operatingSystemVersionString
        Log.app.notice("Galaxy Connect \(version, privacy: .public) (\(AppArchitecture.current.logName, privacy: .public)) avviato su macOS \(os, privacy: .public)")
        let value = ProcessInfo.processInfo.environment[Self.environmentKey]?.lowercased() ?? ""
        guard ["1", "true", "yes"].contains(value), printer == nil else { return }
        FileHandle.standardError.write(Data("Galaxy Connect: i log seguono qui sotto.\n".utf8))
        printer = Task.detached(priority: .utility) { [launchDate] in await Self.printAll(since: launchDate) }
    }

    /// Every line since the app was opened that macOS still has. Throws when the log can't be read.
    nonisolated func lines() async throws -> [String] {
        let since = launchDate
        return try await Task.detached(priority: .userInitiated) { try Self.read(since: since).map(\.line) }.value
    }

    private nonisolated static func printAll(since start: Date) async {
        var since = start
        /// Lines at exactly `since` were printed last time.
        var printed: Set<String> = []
        while !Task.isCancelled {
            for (date, line) in (try? read(since: since)) ?? [] {
                if date == since, printed.contains(line) { continue }
                if date != since { since = date; printed = [] }
                printed.insert(line)
                FileHandle.standardError.write(Data((line + "\n").utf8))
            }
            try? await Task.sleep(for: .seconds(1))
        }
    }

    private nonisolated static func format(_ log: OSLogEntryLog) -> String {
        let time = log.date.formatted(Date.VerbatimFormatStyle(
            format: "\(hour: .twoDigits(clock: .twentyFourHour, hourCycle: .zeroBased)):\(minute: .twoDigits):\(second: .twoDigits).\(secondFraction: .fractional(3))",
            locale: Locale(identifier: "en_US_POSIX"), timeZone: .current, calendar: Calendar(identifier: .gregorian)))
        let level = switch log.level {
        case .fault: "FAULT"
        case .error: "ERR "
        case .notice: "NOTE"
        default: "INFO"
        }
        return "\(time) \(level) [\(log.category)] \(log.composedMessage)"
    }

    private nonisolated static func read(since: Date) throws -> [(date: Date, line: String)] {
        let store = try OSLogStore(scope: .currentProcessIdentifier)
        let position = store.position(date: since)
        let predicate = NSPredicate(format: "subsystem == %@", subsystem)
        var out: [(date: Date, line: String)] = []
        for case let log as OSLogEntryLog in try store.getEntries(at: position, matching: predicate) where log.date >= since {
            out.append((log.date, format(log)))
        }
        return out
    }
}
