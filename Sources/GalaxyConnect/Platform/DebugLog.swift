import Foundation
import OSLog
import Observation

/// Debug mode: shows the app's own diagnostics (the `Log` messages, info level
/// and up) in Informazioni, and with GALAXY_CONNECT_DEBUG=1 also prints them on
/// stderr so a run from Terminal shows everything live.
///
/// The messages come from the unified log of this process (OSLogStore), so they
/// are exactly what `log show` would print: anything not marked public, such as
/// tokens or clipboard contents, is already redacted as <private>.
@MainActor @Observable
final class DebugLog {
    static let shared = DebugLog()
    nonisolated static let subsystem = "io.github.mineraleyt.galaxyconnect"
    nonisolated static let environmentKey = "GALAXY_CONNECT_DEBUG"
    /// Older lines are dropped past this many.
    static let capacity = 3000

    struct Entry: Identifiable, Sendable {
        let id: Int
        let date: Date
        let level: Level
        let category: String
        let message: String
    }

    enum Level: Int, Sendable, Comparable {
        case info, notice, error, fault
        static func < (a: Level, b: Level) -> Bool { a.rawValue < b.rawValue }

        var label: String {
            switch self {
            case .info: "INFO"
            case .notice: "NOTE"
            case .error: "ERR "
            case .fault: "FAULT"
            }
        }
    }

    private nonisolated static let environmentValue = ProcessInfo.processInfo.environment[environmentKey]?.lowercased() ?? ""
    /// Turned on for this run by the environment (1, or 2 for the detailed log); the switch in Informazioni can't turn it off.
    nonisolated static let enabledByEnvironment = ["1", "2", "true", "yes"].contains(environmentValue)
    nonisolated static let verboseByEnvironment = environmentValue == "2"
    let fromEnvironment = DebugLog.enabledByEnvironment

    /// Detailed log: every packet exchanged with phones and tablets and other chatty lines.
    /// Read from any thread by the code that logs them.
    nonisolated static var verbose: Bool {
        if verboseByEnvironment { return true }
        let defaults = UserDefaults.standard
        return (enabledByEnvironment || defaults.bool(forKey: Prefs.debugMode)) && defaults.bool(forKey: Prefs.debugVerbose)
    }

    var verboseInSettings = UserDefaults.standard.bool(forKey: Prefs.debugVerbose) {
        didSet {
            UserDefaults.standard.set(verboseInSettings, forKey: Prefs.debugVerbose)
            Log.app.notice("Log dettagliato \(self.verboseInSettings ? "attivato" : "disattivato", privacy: .public)")
        }
    }

    var enabledInSettings = UserDefaults.standard.bool(forKey: Prefs.debugMode) {
        didSet {
            UserDefaults.standard.set(enabledInSettings, forKey: Prefs.debugMode)
            if enabledInSettings { Log.app.notice("Modalità debug attivata dalle impostazioni") }
            updatePolling()
        }
    }

    var isEnabled: Bool { fromEnvironment || enabledInSettings }

    private(set) var entries: [Entry] = []
    private var nextID = 0
    private var lastDate: Date
    private var lastIDsAtDate: Set<String> = []
    private var poller: Task<Void, Never>?
    private let launchDate = Date()

    private init() {
        lastDate = launchDate.addingTimeInterval(-1)
    }

    /// Called at launch: records how the app started and begins collecting if debug mode is on.
    func start() {
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev"
        let os = ProcessInfo.processInfo.operatingSystemVersionString
        Log.app.notice("Galaxy Connect \(version, privacy: .public) (\(AppArchitecture.current.logName, privacy: .public)) avviato su macOS \(os, privacy: .public)")
        if fromEnvironment {
            Log.app.notice("Modalità debug attivata da \(DebugLog.environmentKey, privacy: .public)=\(DebugLog.verboseByEnvironment ? "2 (log dettagliato)" : "1", privacy: .public)")
            FileHandle.standardError.write(Data("Galaxy Connect: modalità debug, i log seguono qui sotto.\n".utf8))
        }
        updatePolling()
    }

    /// Hides the lines collected so far.
    func clear() { entries.removeAll() }

    /// All lines as plain text, for copying or saving.
    func text(minimum: Level = .info) -> String {
        entries.filter { $0.level >= minimum }.map(Self.format).joined(separator: "\n") + "\n"
    }

    static func format(_ entry: Entry) -> String {
        "\(timeFormat.string(from: entry.date)) \(entry.level.label) [\(entry.category)] \(entry.message)"
    }

    private static let timeFormat: DateFormatter = {
        let format = DateFormatter()
        format.dateFormat = "HH:mm:ss.SSS"
        return format
    }()

    private func updatePolling() {
        if isEnabled, poller == nil {
            poller = Task { [weak self] in
                while !Task.isCancelled {
                    await self?.poll()
                    try? await Task.sleep(for: .seconds(1))
                }
            }
        } else if !isEnabled {
            poller?.cancel()
            poller = nil
        }
    }

    private func poll() async {
        let since = lastDate
        let fresh = await Task.detached(priority: .utility) { Self.read(since: since) }.value
        // Entries at exactly `since` were seen last time; skip those already shown.
        let new = fresh.filter { !($0.date == since && lastIDsAtDate.contains(Self.key($0))) }
        guard !new.isEmpty else { return }
        if let last = new.last?.date {
            if last != lastDate { lastIDsAtDate = [] }
            lastDate = last
            for item in new where item.date == last { lastIDsAtDate.insert(Self.key(item)) }
        }
        let echo = fromEnvironment
        for item in new {
            let entry = Entry(id: nextID, date: item.date, level: item.level, category: item.category, message: item.message)
            nextID += 1
            entries.append(entry)
            if echo { FileHandle.standardError.write(Data((Self.format(entry) + "\n").utf8)) }
        }
        if entries.count > Self.capacity { entries.removeFirst(entries.count - Self.capacity) }
    }

    private struct Raw: Sendable {
        let date: Date
        let level: Level
        let category: String
        let message: String
    }

    private static func key(_ raw: Raw) -> String { "\(raw.category)|\(raw.message)" }

    private nonisolated static func read(since: Date) -> [Raw] {
        guard let store = try? OSLogStore(scope: .currentProcessIdentifier) else { return [] }
        let position = store.position(date: since)
        let predicate = NSPredicate(format: "subsystem == %@", subsystem)
        guard let found = try? store.getEntries(at: position, matching: predicate) else { return [] }
        var out: [Raw] = []
        for case let log as OSLogEntryLog in found where log.date >= since {
            let level: Level
            switch log.level {
            case .fault: level = .fault
            case .error: level = .error
            case .notice: level = .notice
            default: level = .info
            }
            out.append(Raw(date: log.date, level: level, category: log.category, message: log.composedMessage))
        }
        return out
    }
}
