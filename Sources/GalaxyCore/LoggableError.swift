import Foundation

/// The text of an error as it may go into a public log line.
///
/// `String(describing:)` of a URL loading error prints its `userInfo`, failing URL included, and Samsung's
/// URLs carry the account, line and device IDs. URL loading errors become domain, code and description,
/// and any URL left in the text keeps only its scheme and host.
public enum LoggableError {
    public static func describe(_ error: Error) -> String {
        let ns = error as NSError
        // Literal domain: on Linux NSURLErrorDomain lives in FoundationNetworking.
        let text = ns.domain == "NSURLErrorDomain"
            ? "\(ns.domain) \(ns.code): \(ns.localizedDescription)"
            : String(describing: error)
        return withoutURLPaths(text)
    }

    /// For callbacks that report an optional error.
    public static func describe(_ error: Error?) -> String {
        error.map { describe($0) } ?? "no error"
    }

    /// `https://host/path?query` → `https://host/…`.
    public static func withoutURLPaths(_ text: String) -> String {
        text.replacing(/(?<origin>[A-Za-z][A-Za-z0-9+.\-]*:\/\/[^\/?#\s"'<>,;)]+)[^\s"'<>,;)]*/) { match in
            match.output.0 == match.output.origin ? String(match.output.0) : match.output.origin + "/…"
        }
    }
}
