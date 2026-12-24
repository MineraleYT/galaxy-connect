import os

/// Diagnostics. Never log tokens, keys, clipboard contents or full addresses.
/// Log errors as `LoggableError.describe(error)`: `String(describing:)` can print a failing URL with account IDs.
/// Read with: log show --last 10m --predicate 'subsystem == "io.github.mineraleyt.galaxyconnect"' --info
enum Log {
    static let app = Logger(subsystem: "io.github.mineraleyt.galaxyconnect", category: "app")
    static let account = Logger(subsystem: "io.github.mineraleyt.galaxyconnect", category: "account")
    static let link = Logger(subsystem: "io.github.mineraleyt.galaxyconnect", category: "link")
    static let clipboard = Logger(subsystem: "io.github.mineraleyt.galaxyconnect", category: "clipboard")
    static let storage = Logger(subsystem: "io.github.mineraleyt.galaxyconnect", category: "storage")
    static let calls = Logger(subsystem: "io.github.mineraleyt.galaxyconnect", category: "calls")
    /// Never numbers or texts.
    static let texts = Logger(subsystem: "io.github.mineraleyt.galaxyconnect", category: "texts")
    static let hotspot = Logger(subsystem: "io.github.mineraleyt.galaxyconnect", category: "hotspot")
}
