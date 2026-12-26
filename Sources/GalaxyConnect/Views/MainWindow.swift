import SwiftUI
import AppKit

struct MainWindow: View {
    @Environment(AppModel.self) private var model
    @SceneStorage("sidebarVisible") private var sidebarVisible = true
    @Environment(\.colorScheme) private var colorScheme

    @State private var titleBar = TitleBarMetrics()
    @AppStorage("window.sidebarWidth") private var storedWidth = Double(MainWindow.defaultSidebarWidth)
    /// Where the app name in the title bar ends: the sidebar never gets narrower, so the name stays on one colour.
    @State private var titleEnd: CGFloat = 260
    @State private var dragStart: CGFloat?
    @State private var windowWidth: CGFloat = 0
    @AppStorage(Prefs.onboardingDone) private var onboardingDone = false
    @AppStorage(Prefs.onboardingStarted) private var onboardingStarted = false
    /// GALAXY_CONNECT_ONBOARDING=1 shows the welcome screens for this run, whatever was saved.
    @State private var forcedOnboarding = ProcessInfo.processInfo.environment["GALAXY_CONNECT_ONBOARDING"] == "1"

    static let defaultSidebarWidth: CGFloat = 280
    static let maxSidebarWidth: CGFloat = 420
    /// The page column keeps at least this width beside the sidebar, so settings rows
    /// and the debug log's toolbar fit: a wide sidebar gives way when the window narrows.
    static let minPageWidth: CGFloat = 480
    /// The narrowest window: the sidebar at its narrowest (the title bar's app name
    /// needs about 300 pt) next to the page column at its narrowest.
    static let minWindowWidth: CGFloat = 300 + minPageWidth

    /// The page is the device hub, which runs up under the title bar.
    private var overHub: Bool { model.page == .devices && !model.devices.isEmpty }
    /// Where the title bubble starts, just after the traffic lights.
    private var bubbleLeading: CGFloat { titleBar.lightsEnd + 12 }
    /// Where the hub's left edge is: past the sidebar (while shown) and the margin.
    private var hubLeading: CGFloat { (sidebarVisible ? sidebarWidth : 0) + PageContainer.hubInset }

    private var minSidebarWidth: CGFloat { max(220, titleEnd + 20) }
    /// The widest the sidebar may be in this window. The saved width is left alone,
    /// so it comes back when the window is widened again.
    private var sidebarLimit: CGFloat {
        guard windowWidth > 0 else { return Self.maxSidebarWidth }
        return max(minSidebarWidth, min(Self.maxSidebarWidth, windowWidth - Self.minPageWidth))
    }
    private var sidebarWidth: CGFloat { min(max(CGFloat(storedWidth), minSidebarWidth), sidebarLimit) }

    private static let isDemo = ProcessInfo.processInfo.environment["GALAXY_CONNECT_DEMO"] == "1"

    private enum Screen { case main, onboarding, waiting }

    /// The welcome screens, until Fine is pressed. People who were already signed in
    /// before they existed skip them; demo runs too, unless asked for. Until the saved
    /// account is read it is not known which of the two to show, so neither shows; the
    /// same while it can't be read (the waiting screen then offers a retry).
    private var screen: Screen {
        if forcedOnboarding { return .onboarding }
        if onboardingDone || Self.isDemo { return .main }
        switch model.account {
        case .loading, .unreadable: return .waiting
        case .signedIn: return onboardingStarted ? .onboarding : .main
        case .signedOut, .signingIn: return .onboarding
        }
    }

    var body: some View {
        Group {
            switch screen {
            case .onboarding:
                OnboardingView(begin: {
                    // Only once past the welcome: a launch that merely showed it (the Keychain
                    // read failing once for a signed-in user) does not count as a start.
                    if !forcedOnboarding { onboardingStarted = true }
                }, finish: {
                    model.page = .devices
                    // A forced run (screenshots, UI work) leaves what was saved alone.
                    withAnimation(.easeInOut(duration: 0.35)) {
                        if forcedOnboarding { forcedOnboarding = false } else { onboardingDone = true }
                    }
                })
                .transition(.opacity)
                .ignoresSafeArea()
            case .waiting:
                OnboardingWaitingView()
                    .transition(.opacity)
                    .ignoresSafeArea()
            case .main:
                main
            }
        }
        .animation(.easeInOut(duration: 0.3), value: screen)
        // The hub's and the welcome screens' animations stop when nobody can see them.
        .ambientMotionGate()
        .background(WindowChrome(metrics: $titleBar))
        .onChange(of: model.account, initial: true) { _, account in
            // Signed in from an earlier version: nothing to welcome them to. Demo and
            // forced runs have a made-up account and must not decide that.
            guard !forcedOnboarding, !Self.isDemo else { return }
            if case .signedIn = account, !onboardingStarted { onboardingDone = true }
        }
    }

    // A hand-made split instead of NavigationSplitView: its sidebar stuttered while
    // sliding back in. Here the sidebar keeps its width and is only uncovered, so
    // nothing inside it re-lays out during the animation.
    private var main: some View {
        @Bindable var model = model
        return HStack(spacing: 0) {
            Sidebar(selection: $model.page)
                .frame(width: sidebarWidth)
                .frame(width: sidebarVisible ? sidebarWidth : 0, alignment: .trailing)
                .clipped()
                // Outside the clip so the colour also runs under the title bar.
                .background(Theme.sidebar.ignoresSafeArea())
            PageContainer(page: model.page)
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { windowWidth = $0 }
        // Above both columns, so the edge can be grabbed from either side.
        .overlay(alignment: .leading) {
            if sidebarVisible { resizeHandle.padding(.leading, sidebarWidth - 4) }
        }
        .background(Theme.ground.ignoresSafeArea())
        .overlay(alignment: .topLeading) {
            // Same row as the traffic lights, centred on them.
            // In a small bubble while over the hub, so they stay readable on its wallpaper.
            HStack(spacing: 10) {
                SidebarToggle(visible: $sidebarVisible)
                AppTitle()
            }
            .padding(.leading, 5)
            .padding(.trailing, 14)
            .frame(height: TitleBarMetrics.controlSize)
            .background {
                Capsule()
                    .fill(.regularMaterial)
                    .overlay(Capsule().strokeBorder(Theme.foreground.opacity(0.08)))
                    // The bubble only shows where the hub is underneath: as the sidebar slides
                    // away, the hub's edge sweeps under it and draws it in (and wipes it out
                    // again as the sidebar comes back), in step with the slide. Other pages
                    // have no hub, so no bubble.
                    .mask(alignment: .leading) {
                        Rectangle().padding(.leading, max(0, hubLeading - bubbleLeading))
                    }
                    .opacity(overHub ? 1 : 0)
                    .allowsHitTesting(false)
            }
            // Over the hub (sidebar hidden) it takes the hub's dark look, whatever the theme.
            .environment(\.colorScheme, overHub && !sidebarVisible ? .dark : colorScheme)
            .padding(.leading, bubbleLeading)
            .onGeometryChange(for: CGFloat.self) { $0.frame(in: .local).maxX } action: { titleEnd = $0 }
            .frame(height: titleBar.height)
            .frame(maxHeight: .infinity, alignment: .top)
            .ignoresSafeArea(edges: .top)
        }
        // The hub's ⓘ, on the same row as the title bubble, above the hub's right edge.
        .overlay(alignment: .topTrailing) {
            if overHub {
                HubInfoButton()
                    .environment(\.colorScheme, .dark)
                    // As far from the window's right edge as from its top, so it pairs with the title bubble.
                    .padding(.trailing, titleBar.controlInset)
                    .frame(height: titleBar.height)
                    .frame(maxHeight: .infinity, alignment: .top)
                    .ignoresSafeArea(edges: .top)
            }
        }
        .onAppear {
            // Demo screenshots: start with the sidebar shown or hidden.
            if let shown = ProcessInfo.processInfo.environment["GALAXY_CONNECT_DEMO_SIDEBAR"] { sidebarVisible = shown != "0" }
        }
    }

    /// Drag the sidebar's edge to resize it; double-click puts it back to the default width.
    private var resizeHandle: some View {
        Color.clear
            .frame(width: 8)
            .contentShape(Rectangle())
            .pointerStyle(.columnResize)
            .gesture(
                DragGesture(minimumDistance: 1, coordinateSpace: .global)
                    .onChanged { value in
                        let start = dragStart ?? sidebarWidth
                        dragStart = start
                        storedWidth = Double(min(max(start + value.translation.width, minSidebarWidth), sidebarLimit))
                    }
                    .onEnded { _ in dragStart = nil }
            )
            .onTapGesture(count: 2) { storedWidth = Double(Self.defaultSidebarWidth) }
            .ignoresSafeArea()
    }
}

/// Where the title bar's controls go: its height and the right edge of the traffic lights.
struct TitleBarMetrics: Equatable {
    var height: CGFloat = 52
    var lightsEnd: CGFloat = 78

    /// Height of the title bubble and of the hub's ⓘ beside it.
    static let controlSize: CGFloat = 30
    /// How far those controls sit from the window's top edge (they are centred on the traffic lights).
    var controlInset: CGFloat { (height - Self.controlSize) / 2 }
}

/// Gives the window a tall, transparent title bar (an empty unified toolbar), so
/// macOS centres the traffic lights in it as in Finder or Xcode, and reports
/// where they ended up so the sidebar button and title line up with them.
private struct WindowChrome: NSViewRepresentable {
    @Binding var metrics: TitleBarMetrics

    func makeNSView(context: Context) -> NSView { NSView() }

    func updateNSView(_ view: NSView, context: Context) {
        let doubleClick = context.coordinator
        DispatchQueue.main.async { configure(view.window, doubleClick: doubleClick) }
    }

    func makeCoordinator() -> TitleBarDoubleClick { TitleBarDoubleClick() }

    static func dismantleNSView(_ view: NSView, coordinator: TitleBarDoubleClick) { coordinator.stop() }

    private func configure(_ window: NSWindow?, doubleClick: TitleBarDoubleClick) {
        guard let window else { return }
        var changed = false
        if window.toolbar == nil {
            window.toolbar = NSToolbar(identifier: "GalaxyConnect.main")
            window.toolbarStyle = .unified
            changed = true
        }
        if doubleClick.applyDemoSize(to: window) { changed = true }
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.titlebarSeparatorStyle = .none
        // Measured from the traffic lights themselves: the row is twice as tall as the
        // distance to their centre, so whatever sits in it is centred on them.
        guard let zoom = window.standardWindowButton(.zoomButton) else { return }
        let lights = zoom.convert(zoom.bounds, to: nil)
        let measured = TitleBarMetrics(height: ((window.frame.height - lights.midY) * 2).rounded(), lightsEnd: lights.maxX)
        if measured != metrics { metrics = measured }
        doubleClick.track(window, metrics: measured)
        // The toolbar (or a new size) moves the traffic lights only once AppKit lays the
        // title bar out again: measure once more after that.
        if changed { DispatchQueue.main.async { configure(window, doubleClick: doubleClick) } }
    }
}

/// Double-clicking the title bar zooms (or minimises) the window, as in any Mac app.
/// The SwiftUI content runs under the transparent title bar and takes its clicks, so
/// macOS never saw the double-click there: it is handled here instead.
@MainActor
final class TitleBarDoubleClick {
    private var monitor: Any?
    private weak var window: NSWindow?
    private var metrics = TitleBarMetrics()

    func track(_ window: NSWindow, metrics: TitleBarMetrics) {
        self.window = window
        self.metrics = metrics
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: .leftMouseDown) { [weak self] event in
            guard let self, self.handles(event) else { return event }
            self.perform()
            return nil
        }
    }

    private var demoSized = false

    /// Demo screenshots: GALAXY_CONNECT_DEMO_SIZE=full fills the screen, WxH sets the window's size.
    func applyDemoSize(to window: NSWindow) -> Bool {
        guard !demoSized, let size = ProcessInfo.processInfo.environment["GALAXY_CONNECT_DEMO_SIZE"],
              let screen = window.screen ?? NSScreen.main else { return false }
        demoSized = true
        let visible = screen.visibleFrame
        if size == "full" { window.setFrame(visible, display: true); return true }
        let parts = size.split(separator: "x").compactMap { Double($0) }
        guard parts.count == 2 else { return false }
        window.setFrame(NSRect(x: visible.midX - parts[0] / 2, y: visible.midY - parts[1] / 2, width: parts[0], height: parts[1]), display: true)
        return true
    }

    func stop() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
    }

    private func handles(_ event: NSEvent) -> Bool {
        guard event.clickCount == 2, let window, event.window === window,
              !window.styleMask.contains(.fullScreen) else { return false }
        let point = event.locationInWindow
        // Only the title bar band, and not the traffic lights or the sidebar button beside them.
        guard point.y >= window.contentLayoutRect.maxY else { return false }
        let x = point.x
        let toggle = (metrics.lightsEnd + 17)...(metrics.lightsEnd + 17 + 28) // SidebarToggle, inside the title bubble
        // The hub's ⓘ at the other end of the row.
        let info = (window.frame.width - metrics.controlInset - TitleBarMetrics.controlSize)...(window.frame.width - metrics.controlInset)
        return x > metrics.lightsEnd && !toggle.contains(x) && !info.contains(x)
    }

    /// Follows System Settings → Desktop & Dock → "Double-click a window's title bar to".
    private func perform() {
        guard let window else { return }
        let defaults = UserDefaults.standard
        switch defaults.string(forKey: "AppleActionOnDoubleClick") {
        case "None": return
        case "Minimize": window.performMiniaturize(nil)
        case "Maximize": window.performZoom(nil)
        default:
            if defaults.bool(forKey: "AppleMiniaturizeOnDoubleClick") { window.performMiniaturize(nil) } else { window.performZoom(nil) }
        }
    }
}

/// The app's icon and name in the title bar, next to the sidebar button.
private struct AppTitle: View {
    var body: some View {
        HStack(spacing: 7) {
            AppMark()
            Text("Galaxy Connect")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(Theme.foreground)
        }
        // Part of the title bar: dragging here still moves the window.
        .allowsHitTesting(false)
        .accessibilityElement(children: .combine)
    }
}

/// The app icon's orb at title-bar size: the full icon shrunk to 18 pt became
/// a muddy square, so the mark is drawn sharp instead, on the same dark orb with
/// its blue and violet rim.
private struct AppMark: View {
    private static let mark = MenuBarIcon.make(connected: true, size: 14)

    var body: some View {
        ZStack {
            Circle().fill(Color(red: 0.04, green: 0.04, blue: 0.08))
            Circle().strokeBorder(
                AngularGradient(colors: [Color(red: 0.25, green: 0.45, blue: 1), Color(red: 0.55, green: 0.38, blue: 0.98),
                                         Color(red: 0.25, green: 0.45, blue: 1)], center: .center),
                lineWidth: 1.5)
            Image(nsImage: Self.mark)
                .renderingMode(.template)
                .foregroundStyle(.white)
        }
        .frame(width: 22, height: 22)
    }
}

private struct SidebarToggle: View {
    @Binding var visible: Bool
    @State private var hovering = false

    private func toggle() {
        withAnimation(.smooth(duration: 0.28)) { visible.toggle() }
    }

    var body: some View {
        Button(action: toggle) {
            Image(systemName: "sidebar.left")
                .font(.system(size: 14))
                .foregroundStyle(hovering ? Theme.foreground : Theme.mutedForeground)
                .frame(width: 28, height: 22)
                .background(hovering ? Theme.hover : .clear, in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .keyboardShortcut("s", modifiers: [.control, .command])
        // A button takes one shortcut, so ⌘B gets its own invisible one.
        .background {
            Button(action: toggle) { EmptyView() }
                .keyboardShortcut("b", modifiers: .command)
                .opacity(0)
                .frame(width: 0, height: 0)
                .accessibilityHidden(true)
        }
        .help(visible ? "Nascondi barra laterale" : "Mostra barra laterale")
        .accessibilityLabel(visible ? Text("Nascondi barra laterale") : Text("Mostra barra laterale"))
    }
}

// MARK: Sidebar

struct Sidebar: View {
    @Binding var selection: Page

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(spacing: 1) {
                NavRow(page: .devices, selection: $selection)
                NavRow(page: .general, selection: $selection)
            }
            VStack(alignment: .leading, spacing: 1) {
                Text("Funzioni")
                    .font(.groupLabel)
                    .foregroundStyle(Theme.mutedForeground)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                ForEach(Page.features) { NavRow(page: $0, selection: $selection) }
            }
            Spacer(minLength: 0)
            NavRow(page: .about, selection: $selection)
        }
        .padding(.horizontal, 10)
        .padding(.top, 6)
        .padding(.bottom, 10)
        .frame(maxHeight: .infinity, alignment: .top)
    }
}

/// A quiet tag for the sidebar: a bordered badge on every row made it look busy.
private struct SidebarBadge: View {
    let text: LocalizedStringKey
    init(_ text: LocalizedStringKey) { self.text = text }

    var body: some View {
        Text(text)
            .font(.system(size: 9.5, weight: .semibold))
            .foregroundStyle(Theme.mutedForeground)
            .padding(.horizontal, 5)
            .frame(height: 15)
            .background(Theme.rowSelected, in: Capsule())
    }
}

private struct NavRow: View {
    let page: Page
    @Binding var selection: Page
    @State private var hovering = false

    private var selected: Bool { selection == page }

    var body: some View {
        Button { selection = page } label: {
            HStack(spacing: 8) {
                Image(systemName: page.symbol)
                    .font(.system(size: 13))
                    .frame(width: 16)
                    .foregroundStyle(selected ? Theme.foreground : Theme.faint)
                Text(page.title)
                    .lineLimit(1)
                Spacer(minLength: 4)
                if let badge = page.badge { SidebarBadge(badge) }
            }
            .font(.system(size: 13, weight: selected ? .medium : .regular))
            .foregroundStyle(selected || hovering ? Theme.foreground : Theme.mutedForeground)
            .padding(.horizontal, 8)
            .frame(height: Theme.rowHeight)
            .background(background, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        // macOS can miss the pointer leaving (a click that moves the page under it, the
        // window losing focus), which left a row lit. Clear it on those events too.
        .onChange(of: selection) { hovering = false }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification)) { _ in hovering = false }
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private var background: Color {
        if selected { return Theme.rowSelected }
        return hovering ? Theme.hover : .clear
    }
}

// MARK: Detail

struct PageContainer: View {
    /// The margin around the hub, which also lines the ⓘ up with its right edge.
    /// The margin around the hub, the same on every side: at the top the hub runs up
    /// under the transparent title bar, and the title bar's controls sit inside it.
    static let hubInset: CGFloat = 8
    private static let readingWidth: CGFloat = 860

    @Environment(AppModel.self) private var model
    let page: Page
    @State private var viewport: CGFloat = 0

    var body: some View {
        if page == .devices, !model.devices.isEmpty {
            // The hub fills the page, whatever the window's size, inside the usual margin.
            DevicesPage()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .padding(Self.hubInset)
                .ignoresSafeArea(edges: .top)
                .background(Theme.ground)
        } else if page.fillsWindow {
            // A `ContentPage`: it scrolls inside its box. Same margins as the other pages.
            PageContent(page: page)
                .frame(maxWidth: Self.readingWidth, maxHeight: .infinity, alignment: .top)
                .padding(.horizontal, 28)
                .padding(.top, 10)
                .padding(.bottom, 24)
                .frame(maxWidth: .infinity)
                .background(Theme.ground)
        } else {
            scrolling
        }
    }

    private var scrolling: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                PageContent(page: page)
            }
            // A page almost as tall as the window would squeeze its rows to fit.
            .fixedSize(horizontal: false, vertical: true)
            // Grows with the window up to a comfortable reading width, then stays centred.
            .frame(maxWidth: Self.readingWidth, alignment: .leading)
            .padding(.horizontal, 28)
            .padding(.top, 10)
            .padding(.bottom, 24)
            .frame(maxWidth: .infinity, minHeight: viewport, alignment: .top)
            // macOS keeps a text field focused when you click beside it; a click
            // on the page's empty space ends the editing, as in System Settings.
            .background {
                Color.clear
                    .contentShape(Rectangle())
                    .onTapGesture { NSApp.keyWindow?.makeFirstResponder(nil) }
            }
        }
        .scrollContentBackground(.hidden)
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { viewport = $0 }
        .background(Theme.ground)
    }
}

private extension Page {
    /// Whether the page has something to look at, in a box as tall as the window, and not only settings.
    var fillsWindow: Bool { self == .calls || self == .texts || self == .clipboard }
}

private struct PageContent: View {
    let page: Page

    var body: some View {
        switch page {
        case .general: GeneralPage()
        case .devices: NoDeviceView() // with devices, `PageContainer` shows the hub
        case .clipboard: ClipboardPage()
        case .buds: BudsPage()
        case .calls: CallsPage()
        case .texts: TextsPage()
        case .find: FindPage()
        case .about: AboutPage()
        }
    }
}
