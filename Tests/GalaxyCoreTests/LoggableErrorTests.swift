import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Testing
@testable import GalaxyCore

/// IDs are synthetic.
@Suite struct LoggableErrorTests {
    let failing = "https://es-central-ec1.example.com/1.0/users/u123/lines/line456_0_u123/devices/pc_dev789"

    @Test func urlErrorKeepsDomainCodeAndDescriptionOnly() {
        let error = NSError(domain: "NSURLErrorDomain", code: -1009, userInfo: [
            NSLocalizedDescriptionKey: "The Internet connection appears to be offline.",
            "NSErrorFailingURLStringKey": failing,
            NSUnderlyingErrorKey: NSError(domain: "kCFErrorDomainCFNetwork", code: -1009),
        ])
        let text = LoggableError.describe(error)
        #expect(text == "NSURLErrorDomain -1009: The Internet connection appears to be offline.")
    }

    /// What `URLSession`'s async API throws.
    @Test func swiftURLErrorIsTreatedTheSame() {
        let error = URLError(.notConnectedToInternet, userInfo: [NSURLErrorFailingURLStringErrorKey: failing])
        let text = LoggableError.describe(error)
        #expect(text.hasPrefix("NSURLErrorDomain -1009: "))
        #expect(!text.contains("u123"))
    }

    @Test func urlsInOtherErrorsKeepOnlySchemeAndHost() {
        let error = GalaxyError.rejected("HTTP 500 from \(failing)?token=abc, retry later")
        let text = LoggableError.describe(error)
        #expect(text == "HTTP 500 from https://es-central-ec1.example.com/…, retry later")
        for id in ["u123", "line456", "dev789", "abc"] { #expect(!text.contains(id)) }
    }

    @Test func queryWithoutPathIsDropped() {
        #expect(LoggableError.withoutURLPaths("see https://host.example?id=42 now") == "see https://host.example/… now")
    }

    @Test func textWithoutURLsIsUnchanged() {
        let error = GalaxyError.rejected("Il server delle chiamate ha chiuso la connessione.")
        #expect(LoggableError.describe(error) == "Il server delle chiamate ha chiuso la connessione.")
        #expect(LoggableError.withoutURLPaths("https://host.example") == "https://host.example")
    }
}
