import Foundation

/// The app's log as a user can post it in a public bug report: what can identify them or their devices is
/// replaced, and only the newest lines are kept, as many as a GitHub issue holds.
public enum LogReport {
    /// An issue takes 65,536 characters in all: this leaves room for the rest of the form.
    public static let maximumLength = 55_000

    /// - header: about the app and the Mac, written by the app: left as it is.
    /// - names: what the user called their Mac, devices, networks and account.
    public static func text(header: [String], lines: [String], names: [String], limit: Int = maximumLength) -> String {
        var redactor = LogRedactor(names: names)
        var kept: [String] = []
        var length = 0
        for line in lines.reversed() {
            let safe = redactor.redact(line)
            length += safe.count + 1
            guard length <= limit else { break }
            kept.append(safe)
        }
        var out = header + [""]
        if kept.count < lines.count { out.append("… \(lines.count - kept.count) older lines left out") }
        return (out + kept.reversed()).joined(separator: "\n") + "\n"
    }
}

/// Replaces personal data in log lines with a label. The same value always gets the same one (`<ip-1>`), so the
/// log can still be followed. A second barrier: the lines themselves should not hold secrets.
public struct LogRedactor {
    private let names: Regex<AnyRegexOutput>?
    private var labels: [String: String] = [:]
    private var counts: [String: Int] = [:]

    /// In this order: a MAC address would look like an IPv6 one, and a UUID holds long numbers.
    private let patterns: [(kind: String, regex: Regex<AnyRegexOutput>)] = [
        ("email", #"[A-Za-z0-9._%+\-]+@[A-Za-z0-9.\-]+\.[A-Za-z]{2,}"#),
        ("id", #"\b[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}\b"#),
        ("mac", #"\b[0-9A-Fa-f]{2}(?:[:\-][0-9A-Fa-f]{2}){5}\b"#),
        ("ip", #"\b\d{1,3}(?:\.\d{1,3}){3}\b"#),
        ("ip", #"\b[0-9A-Fa-f]{1,4}(?::[0-9A-Fa-f]{1,4})*::(?:[0-9A-Fa-f]{1,4}(?::[0-9A-Fa-f]{1,4})*)?"#),
        ("ip", #"\b[0-9A-Fa-f]{1,4}(?::[0-9A-Fa-f]{1,4}){7}\b"#),
        ("id", #"\b[0-9A-Fa-f]{16,}\b"#),
        ("id", #"\b(?=[A-Za-z_\-]*[0-9])[A-Za-z0-9_\-]{32,}"#),
        ("serial", #"\bR[0-9][0-9A-Z]{9}\b"#),
        ("number", #"\+?\b[0-9]{9,}\b"#),
    ].map { ($0.0, try! Regex($0.1).wordBoundaryKind(.simple)) }

    private let home = try! Regex(#"/Users/[^/\s"']+"#)

    /// Names shorter than three characters are left: they would match parts of ordinary text.
    public init(names: [String]) {
        let known = Set(names.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { $0.count >= 3 })
        let choices = known.sorted { ($0.count, $0) > ($1.count, $1) }.map(NSRegularExpression.escapedPattern(for:))
        self.names = choices.isEmpty ? nil : (try? Regex("(?:" + choices.joined(separator: "|") + ")"))?.ignoresCase()
    }

    public mutating func redact(_ line: String) -> String {
        var text = line
        if let names { text = replace(names, in: text, kind: "name", wholeWords: true) }
        text = text.replacing(home, with: "/Users/<user>")
        for (kind, regex) in patterns { text = replace(regex, in: text, kind: kind) }
        return text
    }

    private mutating func replace(_ regex: Regex<AnyRegexOutput>, in text: String, kind: String, wholeWords: Bool = false) -> String {
        var out = "", end = text.startIndex
        for match in text.matches(of: regex) {
            let value = String(text[match.range])
            if kind == "ip", Self.isPlainAddress(value) { continue }
            if wholeWords, !Self.standsAlone(match.range, in: text) { continue }
            out += text[end..<match.range.lowerBound] + label(kind, value)
            end = match.range.upperBound
        }
        return out + text[end...]
    }

    private mutating func label(_ kind: String, _ value: String) -> String {
        let key = kind + value.lowercased()
        if let known = labels[key] { return known }
        counts[kind, default: 0] += 1
        let new = "<\(kind)-\(counts[kind]!)>"
        labels[key] = new
        return new
    }

    /// Network masks, "any" and this Mac itself: the same for everyone.
    private static func isPlainAddress(_ value: String) -> Bool {
        value.hasPrefix("255.") || value.hasPrefix("127.") || value == "0.0.0.0" || value == "::"
    }

    /// Not a piece of a longer word.
    private static func standsAlone(_ range: Range<String.Index>, in text: String) -> Bool {
        func isWord(_ c: Character) -> Bool { c.isLetter || c.isNumber }
        if range.lowerBound > text.startIndex, isWord(text[text.index(before: range.lowerBound)]) { return false }
        return range.upperBound == text.endIndex || !isWord(text[range.upperBound])
    }
}
