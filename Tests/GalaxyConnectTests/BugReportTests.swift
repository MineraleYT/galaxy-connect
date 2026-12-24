import Foundation
import Testing
@testable import GalaxyConnect

/// In the app's demo mode: made-up devices, and nothing is copied or sent.
@Suite(.serialized) @MainActor struct BugReportTests {
    private func demo() -> AppModel {
        setenv("GALAXY_CONNECT_DEMO", "1", 1)
        return AppModel()
    }

    /// Read back from macOS's log, like the button does.
    @Test func logIsReadAndRedacted() async throws {
        _ = DebugLog.shared
        Log.link.info("Test: \("Galaxy S25 Ultra", privacy: .public) at \("192.168.1.20", privacy: .public), key \("hunter2")")
        let text = try await BugReport.log(demo())
        #expect(text.hasPrefix("Galaxy Connect "))
        #expect(text.contains("macOS "))
        #expect(text.contains("SM-S938B (phone)"))
        #expect(text.contains(#/\[link\] Test: <name-\d+> at <ip-\d+>, key /#))
        #expect(!text.contains("Galaxy S25 Ultra") && !text.contains("192.168.1.20") && !text.contains("hunter2"))
    }

    @Test func formIsFilledIn() throws {
        let url = BugReport.form(demo())
        let query = try #require(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems)
        let fields = Dictionary(uniqueKeysWithValues: query.map { ($0.name, $0.value ?? "") })
        #expect(fields["template"] == "bug_report.yml")
        #expect(fields["macos"]?.hasPrefix("macOS ") == true)
        #expect(fields["devices"]?.contains("SM-S938B (phone), One UI ") == true)
        #expect(!url.absoluteString.contains("+"))
        // Each one must be a field of the form.
        let form = URL(filePath: #filePath).deletingLastPathComponent().appending(path: "../../.github/ISSUE_TEMPLATE/bug_report.yml").standardized
        let yaml = try String(contentsOf: form, encoding: .utf8)
        for name in fields.keys where name != "template" { #expect(yaml.contains("id: \(name)\n"), "\(name)") }
    }
}
