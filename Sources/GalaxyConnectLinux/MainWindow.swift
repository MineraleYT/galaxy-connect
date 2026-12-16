import Foundation
import CGtk
import GalaxyCore

/// The main window, as on the Mac (Views/MainWindow.swift): a sidebar that runs up under the title
/// row, the app's mark and name beside the sidebar button, and the page on the ground color.
/// The system title bar is replaced by the window's own rows (draggable, with the desktop's
/// window buttons). Rebuilt from `Store` on every change, like a SwiftUI body.
final class MainWindow {
    let window: Widget
    private let store: Store
    private let paned: Widget
    private let nav: Widget
    private let pageTitle: Widget
    private let content: Widget
    private let scroller: Widget
    private let hubFrame: Widget
    private var hub: Hub?
    private let header: Widget
    private let headerGap: Widget
    private let info: Widget
    private let sheetLayer: Widget
    private let onboardingLayer: Widget
    private(set) var onboarding: Onboarding?
    /// The device whose panel is open.
    private var presented: AccountProfile.Peer?
    private var sidebarVisible = true
    private var sidebarWidth: Int32 = 280

    init(app: UnsafeMutablePointer<GtkApplication>, store: Store) {
        self.store = store
        window = gtk_application_window_new(app)
        gtk_window_set_title(cast(window), "Galaxy Connect")
        gtk_window_set_default_size(cast(window), 1100, 720)
        gtk_window_set_icon_name(cast(window), "galaxy-connect")
        window.css("galaxy")
        // No system title bar: GTK still draws the frame (shadow, resize edges).
        gtk_window_set_titlebar(cast(window), vbox().size(height: 0))

        nav = vbox(spacing: 14).css("nav").expand(v: true)
        let sidebar = vbox([Self.handle(hbox(spacing: 10, [Self.titleGroup(nil)]).css("titlerow")), nav]).css("sidebar")

        pageTitle = hbox(spacing: 10)
        // Centred in the 52 px row: filling it, the theme's hover highlight became a tall pill.
        let controls = gtk_window_controls_new(GTK_PACK_END)!.align(v: GTK_ALIGN_CENTER)
        info = hubInfoButton()
        header = Self.handle(hbox(spacing: 8, [pageTitle, spacer(), info, controls]).css("titlerow"))
        header.align(v: GTK_ALIGN_START)
        headerGap = vbox().size(height: 52)
        content = vbox(spacing: 24).css("page")
        scroller = gtk_scrolled_window_new()!
        gtk_scrolled_window_set_policy(cast(scroller), GTK_POLICY_NEVER, GTK_POLICY_AUTOMATIC)
        gtk_scrolled_window_set_child(cast(scroller), content)
        scroller.expand(v: true)
        // The hub fills the page inside an 8 px margin and runs up under the title row, as on the Mac.
        hubFrame = vbox().expand(h: true, v: true).margins(top: 8, bottom: 8, start: 8, end: 8)
        let column = gtk_overlay_new()!
        gtk_overlay_set_child(cast(column), vbox([headerGap, scroller, hubFrame]))
        gtk_overlay_add_overlay(cast(column), header)
        column.css("ground").expand(h: true)

        paned = gtk_paned_new(GTK_ORIENTATION_HORIZONTAL)!
        gtk_paned_set_start_child(cast(paned), sidebar)
        gtk_paned_set_end_child(cast(paned), column)
        gtk_paned_set_resize_start_child(cast(paned), 0)
        gtk_paned_set_shrink_start_child(cast(paned), 0)
        gtk_paned_set_shrink_end_child(cast(paned), 0)
        gtk_paned_set_position(cast(paned), sidebarWidth)
        sidebar.size(width: 220)
        // Device panels open over the whole window, like a Mac sheet.
        let root = gtk_overlay_new()!
        gtk_overlay_set_child(cast(root), paned)
        sheetLayer = vbox().expand(h: true, v: true).visible(false)
        gtk_overlay_add_overlay(cast(root), sheetLayer)
        onboardingLayer = vbox().expand(h: true, v: true).visible(false)
        gtk_overlay_add_overlay(cast(root), onboardingLayer)
        gtk_window_set_child(cast(window), root)

        // The page grows with the window up to a reading width of 860, then stays centred.
        let adjustment = gtk_scrolled_window_get_hadjustment(cast(scroller))
        on(adjustment, "changed") { [content] in
            let width = Int32(gtk_adjustment_get_page_size(adjustment))
            let margin = max(28, (width - 860) / 2)
            content.margins(start: margin, end: margin)
        }
        on(gtk_settings_get_default(), "notify::gtk-interface-color-scheme", arity: 1) { [weak self] in self?.applyTheme() }
        store.observe { [weak self] in self?.render() }
        render()
    }

    /// Brings the window up on `page`, with `device`'s panel open if given.
    func show(_ page: Page, device: AccountProfile.Peer? = nil) {
        presented = device
        store.page = page
        render()
        present()
    }

    func present() { gtk_window_present(cast(window)) }

    /// A row that moves the window when dragged and maximizes it on double-click.
    static func handle(_ child: Widget) -> Widget {
        let handle = gtk_window_handle_new()!
        gtk_window_handle_set_child(cast(handle), child)
        return handle
    }

    /// The sidebar button, the app's mark and its name (`toggle` nil: no button).
    private static func titleGroup(_ toggle: Widget?) -> Widget {
        hbox(spacing: 7, [toggle, appMark(), label("Galaxy Connect", "apptitle")]).align(v: GTK_ALIGN_CENTER)
    }

    private func sidebarToggle() -> Widget {
        button(icon("sidebar-show-symbolic", size: 14), "sidebartoggle") { [weak self] in
            guard let self else { return }
            sidebarVisible.toggle()
            if !sidebarVisible { sidebarWidth = gtk_paned_get_position(cast(paned)) }
            gtk_widget_set_visible(gtk_paned_get_start_child(cast(paned)), sidebarVisible ? 1 : 0)
            if sidebarVisible { gtk_paned_set_position(cast(paned), sidebarWidth) }
            render()
        }.tooltip(sidebarVisible ? "Nascondi barra laterale" : "Mostra barra laterale")
    }

    private func applyTheme() {
        let dark = switch store.settings.appearance {
        case 1: false
        case 2: true
        default: gc_prefers_dark() != 0
        }
        gtk_widget_remove_css_class(window, dark ? "light" : "dark")
        gtk_widget_add_css_class(window, dark ? "dark" : "light")
    }

    // MARK: Rendering

    private func render() {
        applyTheme()
        if store.onboarding, onboarding == nil {
            onboarding = Onboarding(store: store)
            append(onboardingLayer, onboarding!.widget)
        } else if !store.onboarding, onboarding != nil {
            clear(onboardingLayer)
            onboarding = nil
        }
        onboarding?.update()
        onboardingLayer.visible(store.onboarding)
        // Hidden under it: no focus or hub animation behind the onboarding.
        paned.visible(!store.onboarding)
        // The toggle lives in the sidebar's title row while it shows, else in the page's.
        let sidebarTitle = gtk_widget_get_first_child(gtk_widget_get_first_child(gtk_paned_get_start_child(cast(paned))))!
        clear(sidebarTitle)
        clear(pageTitle)
        append(sidebarVisible ? sidebarTitle : pageTitle, Self.titleGroup(sidebarToggle()))
        renderNav()
        clear(content)
        let page = Pages(store: store)
        let overHub = store.page == .devices && !store.devices.isEmpty
        scroller.visible(!overHub)
        headerGap.visible(!overHub)
        hubFrame.visible(overHub)
        info.visible(overHub)
        // Over the hub the title row takes the hub's dark look, and the title sits in a bubble.
        gtk_widget_remove_css_class(header, "overhub")
        gtk_widget_remove_css_class(pageTitle, "titlebubble")
        if overHub { header.css("overhub"); if !sidebarVisible { pageTitle.css("titlebubble") } }
        if overHub {
            if hub == nil {
                let made = Hub(store: store)
                made.open = { [weak self] peer in self?.presented = peer; self?.render() }
                append(hubFrame, made.widget)
                hub = made
            }
            hub?.update()
        } else {
            for section in page.sections(store.page) { append(content, section) }
        }
        clear(sheetLayer)
        if let peer = presented, store.devices.contains(where: { $0.address == peer.address }) {
            append(sheetLayer, deviceSheet(store, peer) { [weak self] in self?.presented = nil; self?.render() })
            sheetLayer.visible(true)
        } else {
            presented = nil
            sheetLayer.visible(false)
        }
    }

    private func renderNav() {
        clear(nav)
        append(nav, vbox(spacing: 1, [navRow(.devices), navRow(.general)]))
        append(nav, vbox(spacing: 1, [label("Funzioni", "grouplabel")] + Page.features.map(navRow)))
        append(nav, spacer())
        append(nav, navRow(.about))
    }

    private func navRow(_ page: Page) -> Widget {
        let row = hbox(spacing: 8, [icon(page.icon, size: 14), label(page.title).expand(h: true),
                                    page.badge.map { label($0, "sidebarbadge").align(v: GTK_ALIGN_CENTER) }])
        return button(row, "navrow", store.page == page ? "selected" : "") { [weak self] in self?.store.page = page }
    }
}
