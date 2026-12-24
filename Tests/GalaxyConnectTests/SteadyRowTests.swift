import AppKit
import GalaxyCore
import SwiftUI
import Testing
@testable import GalaxyConnect

/// A row keeps its height whatever its state: when it doesn't, everything below it on the page jumps.
/// Laid out in Italian and English, as narrow as the window gets and as wide as a page grows.
@Suite(.serialized) @MainActor struct SteadyRowTests {
    /// The rows' width in the narrowest window, in the default one and in a wide one (`PageContainer`).
    private static let pageWidths: [CGFloat] = [MainWindow.minPageWidth - 56, 544, 804]
    private static let longError = "Impossibile scaricare la firma dell'aggiornamento: la connessione è stata interrotta mentre il Mac aspettava la risposta del server, e i tentativi successivi non sono riusciti. Controlla la rete e riprova tra qualche minuto."

    @Test func languagesAreReallyApplied() throws {
        try #require(TestLanguage.table != nil)
        #expect(TestLanguage.text("Aggiornamenti") == "Updates")
        for language in TestLanguage.allCases {
            TestLanguage.current = language
            let shown = language == .english ? TestLanguage.text("Copia di nuovo negli appunti del Mac") : "Copia di nuovo negli appunti del Mac"
            #expect(size(Text("Copia di nuovo negli appunti del Mac"), width: nil) == size(Text(verbatim: shown), width: nil))
        }
    }

    @Test func updateRow() {
        let page = URL(string: "https://github.com")!
        let offer = UpdateOffer(version: AppVersion("0.1.8-beta.31")!, page: page, download: .init(url: page, sha256: "", size: 0, signature: page))
        let states: [Updater.Status] = [.idle, .checking, .upToDate, .available(offer), .downloading(offer, progress: 0), .downloading(offer, progress: 0.57),
                                        .installing(offer), .ready(offer), .failed("GitHub: 403"), .failed(Self.longError)]
        for (release, installs) in [(true, true), (true, false), (false, false)] {
            assertSteady("Updates", widths: Self.pageWidths, states: states) { status in
                UpdateRow(status: status, isReleaseBuild: release, canInstall: installs, check: {}, install: {}, restart: {})
            }
        }
    }

    @Test func generalRows() {
        assertSteady("Login item", widths: Self.pageWidths, states: [(false, nil), (true, nil), (false, Self.longError), (true, Self.longError)]) { state in
            LoginItemRow(needsApproval: state.0, error: state.1, isOn: .constant(state.0))
        }
        assertSteady("Language", widths: Self.pageWidths, states: [(false, AppLanguage.system), (true, .english), (true, .italian)]) { state in
            LanguageRow(changed: state.0, language: .constant(state.1))
        }
    }

    @Test func budsRow() {
        let states: [BudsController.State] = [.idle, .switching, .onMac, .failed("No"), .failed(Self.longError)]
        assertSteady("Buds", widths: Self.pageWidths, states: states) { BudsRow(name: "Galaxy Buds3 Pro", state: $0) {} }
    }

    @Test func reportRow() {
        assertSteady("Report", widths: Self.pageWidths, states: [ReportProblemRow.Status.idle, .copied, .failed]) {
            ReportProblemRow(status: $0, form: URL(string: "https://github.com")!) {}
        }
    }

    @Test func featureRow() {
        let button = AnyView(Button("Apri") {}.buttonStyle(OutlineButtonStyle()))
        let faces: [FeatureRow.Face] = [.init(Text("Collegamento a \("Galaxy S25 Ultra")…")),
                                        .init(Text("Collegamento a \("Galaxy S25 Ultra")…"), extra: button)]
        let shown = faces.map { ($0, false) } + [(.init(.failure(Self.longError)), false), (faces[0], true)]
        assertSteady("Feature", widths: [412], states: shown) { state in
            FeatureRow(symbol: "folder", title: "Hotspot", face: state.0, among: faces + [.unknown()], busy: state.1, isOn: false) { _ in }
        }
    }

    /// The name can be found while the call rings: Accept and Decline must not move.
    @Test func incomingCallCard() {
        assertSteady("Call", widths: [nil], states: [("", ""), ("", "+12025550143"), ("Alex Morgan", "+12025550143")]) { state in
            IncomingCallCard(caller: .init(name: state.0, number: state.1), accept: {}, decline: {}, open: {}, close: {})
        }
    }

    @Test func offPage() {
        let states: [(LocalizedStringKey?, String?, LocalizedStringKey?)] = [
            (nil, nil, nil), ("Collegamento a Samsung…", nil, nil), (nil, Self.longError, nil), (nil, nil, "Accedi con Samsung in Generale per usare i messaggi."),
        ]
        assertSteady("Off", widths: [424, 804], states: states) { state in
            ContentOff(icon: "message", title: "Messaggi su questo Mac", detail: "Scegli una conversazione o cerca un contatto.", isOn: .constant(false),
                       progress: state.0, error: state.1, hint: state.2)
        }
    }

    /// The whole panel of a device, in the app's demo mode: nothing is read from the account, and no device is asked.
    @Test func devicePanel() {
        setenv("GALAXY_CONNECT_DEMO", "1", 1)
        setenv("GALAXY_CONNECT_DEMO_DOCKED", "1", 1)
        setenv("GALAXY_CONNECT_DEMO_HOTSPOT", "1", 1)
        let changes: [(AppModel) -> Void] = [
            { _ in },
            { $0.multiControl = .off }, { $0.multiControl = .connecting }, { $0.multiControl = .controlling }, { $0.multiControl = .failed(Self.longError) },
            { $0.secondScreen = .starting("Aspetto il tablet…") }, { $0.secondScreen = .streaming }, { $0.secondScreen = .failed(Self.longError) },
            { $0.usbCableAttached = true },
            { $0.hotspot = .idle }, { $0.hotspot = .requesting }, { $0.hotspot = .failed(Self.longError) },
            { $0.cameraInstall = .failed(Self.longError) },
            { $0.devices[0].battery = nil; $0.devices[1].battery = 40 },
        ]
        for device in ["phone", "tab"] {
            assertSteady("Panel \(device)", widths: [nil], states: changes) { change in
                let model = AppModel()
                change(model)
                return DeviceSheet(deviceID: device).environment(model)
            }
        }
    }

    // MARK: Helpers

    private func size(_ view: some View, width: CGFloat?) -> CGSize {
        NSHostingController(rootView: view.frame(width: width).fixedSize(horizontal: false, vertical: true))
            .sizeThatFits(in: CGSize(width: width ?? 2000, height: 10_000))
    }

    private func assertSteady<State>(_ name: String, widths: [CGFloat?], states: [State], at location: SourceLocation = #_sourceLocation,
                                     row: (State) -> some View) {
        for language in TestLanguage.allCases {
            TestLanguage.current = language
            for width in widths {
                let heights = states.map { size(row($0), width: width).height }
                if ProcessInfo.processInfo.environment["PRINT_HEIGHTS"] == "1" { print("HEIGHTS", name, language, width ?? 0, heights) }
                #expect(heights[0] > 0, sourceLocation: location)
                #expect(Set(heights).count == 1, "\(name) at \(width ?? 0) pt in \(language): \(heights)", sourceLocation: location)
            }
        }
    }
}

/// The app finds its texts in the main bundle, which here is the test runner: this gives `Text` the app's own tables.
/// `String(localized:)` doesn't ask it and stays in Italian.
enum TestLanguage: CaseIterable {
    case italian, english

    static var current = TestLanguage.italian { didSet { _ = installed } }

    /// Beside the tests, where SwiftPM puts the app's resources, or inside their bundle.
    static let table: Bundle? = {
        let tests = Bundle(for: MainBundle.self)
        let folders = [tests.bundleURL.deletingLastPathComponent(), tests.resourceURL].compactMap { $0 }
        return folders.lazy.compactMap { Bundle(url: $0.appendingPathComponent("GalaxyConnect_GalaxyConnect.bundle"))?.path(forResource: "en", ofType: "lproj") }
            .compactMap(Bundle.init(path:)).first
    }()
    static func text(_ key: String) -> String { table?.localizedString(forKey: key, value: nil, table: nil) ?? key }
    private static let installed: Void = MainBundle.install()
}

private final class MainBundle: Bundle, @unchecked Sendable {
    /// Answers `Text`, which asks with a method Swift can't override.
    static func install() {
        let lookUp: @convention(block) (AnyObject, NSString, AnyObject?, AnyObject?) -> NSAttributedString = { _, key, _, _ in
            NSAttributedString(string: TestLanguage.current == .english ? TestLanguage.text(key as String) : key as String)
        }
        class_addMethod(MainBundle.self, NSSelectorFromString("localizedAttributedStringForKey:value:table:"), imp_implementationWithBlock(lookUp), "@@:@@@")
        object_setClass(Bundle.main, MainBundle.self)
    }
}
