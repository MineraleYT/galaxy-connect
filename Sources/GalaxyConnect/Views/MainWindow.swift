import SwiftUI
import AppKit

struct MainWindow: View {
    @Environment(AppModel.self) private var model
    @SceneStorage("sidebarVisible") private var sidebarVisible = true

    @State private var titleBar = TitleBarMetrics()
    @AppStorage("window.sidebarWidth") private var storedWidth = Double(MainWindow.defaultSidebarWidth)
    /// Where the app name in the title bar ends: the sidebar never gets narrower, so the name stays on one colour.
    @State private var titleEnd: CGFloat = 260
    @State private var dragStart: CGFloat?

    static let defaultSidebarWidth: CGFloat = 280
    static let maxSidebarWidth: CGFloat = 420

    private var minSidebarWidth: CGFloat { max(220, titleEnd + 20) }
    private var sidebarWidth: CGFloat { min(max(CGFloat(storedWidth), minSidebarWidth), Self.maxSidebarWidth) }

    // A hand-made split instead of NavigationSplitView: its sidebar stuttered while
    // sliding back in. Here the sidebar keeps its width and is only uncovered, so
    // nothing inside it re-lays out during the animation.
    var body: some View {
        @Bindable var model = model
        HStack(spacing: 0) {
            Sidebar(selection: $model.page)
                .frame(width: sidebarWidth)
                .frame(width: sidebarVisible ? sidebarWidth : 0, alignment: .trailing)
                .clipped()
                // Outside the clip so the colour also runs under the title bar.
                .background(Theme.sidebar.ignoresSafeArea())
            PageContainer(page: model.page)
        }
        // Above both columns, so the edge can be grabbed from either side.
        .overlay(alignment: .leading) {
            if sidebarVisible { resizeHandle.padding(.leading, sidebarWidth - 4) }
        }
        .background(Theme.ground.ignoresSafeArea())
        .overlay(alignment: .topLeading) {
            // Same row as the traffic lights, centred on them.
            HStack(spacing: 14) {
                SidebarToggle(visible: $sidebarVisible)
                AppTitle()
            }
            .padding(.leading, titleBar.lightsEnd + 16)
            .onGeometryChange(for: CGFloat.self) { $0.frame(in: .local).maxX } action: { titleEnd = $0 }
            .frame(height: titleBar.height)
            .offset(y: -titleBar.height)
        }
        .background(WindowChrome(metrics: $titleBar))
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
                        storedWidth = Double(min(max(start + value.translation.width, minSidebarWidth), Self.maxSidebarWidth))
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
}

/// Gives the window a tall, transparent title bar (an empty unified toolbar), so
/// macOS centres the traffic lights in it as in Finder or Xcode, and reports
/// where they ended up so the sidebar button and title line up with them.
private struct WindowChrome: NSViewRepresentable {
    @Binding var metrics: TitleBarMetrics

    func makeNSView(context: Context) -> NSView { NSView() }

    func updateNSView(_ view: NSView, context: Context) {
        DispatchQueue.main.async { configure(view.window) }
    }

    private func configure(_ window: NSWindow?) {
        guard let window else { return }
        if window.toolbar == nil {
            window.toolbar = NSToolbar(identifier: "GalaxyConnect.main")
            window.toolbarStyle = .unified
        }
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.titlebarSeparatorStyle = .none
        let height = window.frame.height - window.contentLayoutRect.height
        let lightsEnd = window.standardWindowButton(.zoomButton)?.frame.maxX ?? metrics.lightsEnd
        let measured = TitleBarMetrics(height: height, lightsEnd: lightsEnd)
        if measured != metrics { metrics = measured }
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

    var body: some View {
        Button {
            withAnimation(.smooth(duration: 0.28)) { visible.toggle() }
        } label: {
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
        .help(visible ? "Nascondi barra laterale" : "Mostra barra laterale")
        .accessibilityLabel(visible ? Text("Nascondi barra laterale") : Text("Mostra barra laterale"))
    }
}

// MARK: Sidebar

struct Sidebar: View {
    @Environment(AppModel.self) private var model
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
                    .foregroundStyle(Theme.faint)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                ForEach(features) { NavRow(page: $0, selection: $selection) }
            }
            Spacer(minLength: 0)
            NavRow(page: .about, selection: $selection)
        }
        .padding(.horizontal, 10)
        .padding(.top, 6)
        .padding(.bottom, 10)
        .frame(maxHeight: .infinity, alignment: .top)
        .onChange(of: model.pairedBuds.isEmpty, initial: true) { _, none in
            if none, selection == .buds { selection = .devices }
        }
    }

    /// Buds appear once a pair is paired with this Mac: before that the page
    /// could only say there are none.
    private var features: [Page] {
        Page.features.filter { $0 != .buds || !model.pairedBuds.isEmpty }
    }
}

/// A quiet tag for the sidebar: a bordered badge on every row made it look busy.
private struct SidebarBadge: View {
    let text: LocalizedStringKey
    init(_ text: LocalizedStringKey) { self.text = text }

    var body: some View {
        Text(text)
            .font(.system(size: 9.5, weight: .semibold))
            .foregroundStyle(Theme.faint)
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
    let page: Page
    @State private var viewport: CGFloat = 0

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                PageContent(page: page)
            }
            // Grows with the window up to a comfortable reading width, then stays centred.
            .frame(maxWidth: 860, alignment: .leading)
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

private struct PageContent: View {
    let page: Page

    var body: some View {
        switch page {
        case .general: GeneralPage()
        case .devices: DevicesPage()
        case .clipboard: ClipboardPage()
        case .buds: BudsPage()
        case .calls: CallsPage()
        case .about: AboutPage()
        }
    }
}
