import Testing
@testable import GalaxyCore

/// Names, addresses and IDs are synthetic.
@Suite struct LogReportTests {
    private func redact(_ line: String, names: [String] = []) -> String {
        var redactor = LogRedactor(names: names)
        return redactor.redact(line)
    }

    @Test func addressesAreHidden() {
        #expect(redact("offer 192.168.1.0/255.255.255.0 port 5000, 192.168.1.20:7236") == "offer <ip-1>/255.255.255.0 port 5000, <ip-2>:7236")
        #expect(redact("via fe80::1c2d:3eff:fe4f:5a6b, 2001:db8:0:1:2:3:4:5") == "via <ip-1>, <ip-2>")
        #expect(redact("from A1:B2:C3:D4:E5:F6 to a1-b2-c3-d4-e5-f6") == "from <mac-1> to <mac-2>")
    }

    @Test func accountAndIDsAreHidden() {
        #expect(redact("login someone@example.com") == "login <email-1>")
        #expect(redact("id 0F8FAD5B-D9CB-469F-A165-70867728950E key deadbeefdeadbeef00") == "id <id-1> key <id-2>")
        #expect(redact("token eyJhbGciOiJIUzI1NiJ9abcdefghij_KLMN-9") == "token <id-1>")
        #expect(redact("adb R5CX12ABCDE call +12025550143") == "adb <serial-1> call <number-1>")
        #expect(redact("no file /Users/alex.morgan/Downloads/a.png") == "no file /Users/<user>/Downloads/a.png")
    }

    @Test func namesTheUserChoseAreHidden() {
        let names = ["Alex", "Alex's S25 (work)", "Al", ""]
        #expect(redact("joined alex's s25 (work) by Alex, Alexandria, Al", names: names) == "joined <name-1> by <name-2>, Alexandria, Al")
    }

    /// The same value keeps its label, so what happened can still be followed.
    @Test func labelsAreConsistent() {
        var redactor = LogRedactor(names: [])
        #expect(redactor.redact("10.0.0.2 then 10.0.0.3") == "<ip-1> then <ip-2>")
        #expect(redactor.redact("again 10.0.0.3") == "again <ip-2>")
    }

    @Test func whatHelpsStays() {
        for line in ["18:00:42.095 NOTE [app] Galaxy Connect 0.1.7-beta.32+gdda8ee2e (arm64)",
                     "RX[phone/ble] handler 3 command 12 kind 1 bytes 2048",
                     "NSURLErrorDomain -1009: https://example.com/…",
                     "Second screen sink: wfd_video_formats = 00 00 02 10 0001DEFF 1FFFFFFF",
                     "listening on 0.0.0.0 and 127.0.0.1"] {
            #expect(redact(line) == line)
        }
    }

    @Test func keepsTheNewestLinesThatFit() {
        let lines = (1...100).map { "line \($0) from 10.0.0.1" }
        let text = LogReport.text(header: ["App 1.2.3.4"], lines: lines, names: [], limit: 100)
        #expect(text.hasPrefix("App 1.2.3.4\n\n… 96 older lines left out\nline 97 from <ip-1>\n"))
        #expect(text.hasSuffix("line 100 from <ip-1>\n"))
        #expect(LogReport.text(header: ["App"], lines: ["a"], names: []) == "App\n\na\n")
    }
}
