import Foundation
import CGtk
import GalaxyCore

/// The Mac's menu bar window (Views/MenuBarMenu.swift), opened by a click on the tray icon: the
/// devices with their actions, the recent clipboard, Impostazioni and Esci. On Wayland it is a
/// layer-shell surface placed by the icon (above a bottom panel, below a top one); where layer shell
/// is missing (GNOME, X11) it is a small window the desktop places.
final class TrayPanel {
    let window: Widget
    private let content: Widget
    private let store: Store
    private let main: MainWindow
    private let layered: Bool

    init(app: UnsafeMutablePointer<GtkApplication>, store: Store, main: MainWindow) {
        self.store = store
        self.main = main
        window = gtk_application_window_new(app)
        gtk_window_set_title(cast(window), "Galaxy Connect")
        gtk_window_set_decorated(cast(window), 0)
        gtk_window_set_resizable(cast(window), 0)
        window.css("galaxy", "traypanel")
        layered = gtk_layer_is_supported() != 0
        if layered {
            gtk_layer_init_for_window(cast(window))
            gtk_layer_set_namespace(cast(window), "galaxy-connect")
            gtk_layer_set_layer(cast(window), GTK_LAYER_SHELL_LAYER_TOP)
            gtk_layer_set_keyboard_mode(cast(window), GTK_LAYER_SHELL_KEYBOARD_MODE_ON_DEMAND)
        }
        content = vbox().css("menupanel")
        gtk_window_set_child(cast(window), content)
        // Closes like a menu: clicking elsewhere, Esc, or closing the window.
        on(window, "notify::is-active", arity: 1) { [weak self] in
            guard let self, gtk_window_is_active(cast(window)) == 0, !submenuOpen else { return }
            hide()
        }
        on(window, "close-request", arity: 2) { [weak self] in self?.hide() }
        shortcut(window, "Escape") { [weak self] in self?.hide() }
        shortcut(window, "<Control>comma") { [weak self] in self?.openSettings() }
        shortcut(window, "<Control>q") { g_application_quit(g_application_get_default()) }
        store.observe { [weak self] in
            guard let self, gtk_widget_get_visible(window) != 0, !submenuOpen else { return }
            render()
        }
    }

    private var submenuOpen = false
    private var dark: Bool {
        switch store.settings.appearance {
        case 1: false
        case 2: true
        default: gc_prefers_dark() != 0
        }
    }

    /// Opens by the icon clicked at (x, y), or closes if already open.
    func toggle(x: Int32, y: Int32) {
        if gtk_widget_get_visible(window) != 0 { return hide() }
        render()
        if layered { place(x: x, y: y) }
        gtk_window_present(cast(window))
    }

    private func hide() { gtk_widget_set_visible(window, 0) }

    /// Anchored to the screen's corner nearest the icon, then moved along the edge to sit under
    /// (or above) it. Panels' reserved space keeps it clear of the panel itself.
    private func place(x: Int32, y: Int32) {
        let monitors = gdk_display_get_monitors(gdk_display_get_default())
        var chosen: OpaquePointer?
        var area = GdkRectangle()
        for index in 0..<g_list_model_get_n_items(monitors) {
            let monitor = OpaquePointer(g_list_model_get_item(monitors, index))
            var geometry = GdkRectangle()
            gdk_monitor_get_geometry(monitor, &geometry)
            let inside = x >= geometry.x && x < geometry.x + geometry.width && y >= geometry.y && y < geometry.y + geometry.height
            if chosen == nil || inside { chosen = monitor; area = geometry }
            g_object_unref(raw(monitor))
            if inside { break }
        }
        guard let chosen else { return }
        gtk_layer_set_monitor(cast(window), chosen)
        let known = x != 0 || y != 0
        let bottom = known && y - area.y > area.height / 2
        let right = !known || x - area.x > area.width / 2
        gtk_layer_set_anchor(cast(window), GTK_LAYER_SHELL_EDGE_TOP, bottom ? 0 : 1)
        gtk_layer_set_anchor(cast(window), GTK_LAYER_SHELL_EDGE_BOTTOM, bottom ? 1 : 0)
        gtk_layer_set_anchor(cast(window), GTK_LAYER_SHELL_EDGE_RIGHT, right ? 1 : 0)
        gtk_layer_set_anchor(cast(window), GTK_LAYER_SHELL_EDGE_LEFT, right ? 0 : 1)
        let half: Int32 = 154   // half the panel's width: centred on the icon where it fits
        let offset = right ? area.x + area.width - x - half : x - area.x - half
        gtk_layer_set_margin(cast(window), right ? GTK_LAYER_SHELL_EDGE_RIGHT : GTK_LAYER_SHELL_EDGE_LEFT, known ? max(6, offset) : 6)
        gtk_layer_set_margin(cast(window), bottom ? GTK_LAYER_SHELL_EDGE_BOTTOM : GTK_LAYER_SHELL_EDGE_TOP, 6)
    }

    private func openSettings() {
        hide()
        main.show(.general)
    }

    // MARK: Content

    private func render() {
        gtk_widget_remove_css_class(window, dark ? "light" : "dark")
        gtk_widget_add_css_class(window, dark ? "dark" : "light")
        clear(content)
        if store.devices.isEmpty {
            let text = switch store.account {
            case .unreadable: "Non riesco a leggere l'account"
            case .signedOut: "Accedi per collegare il telefono"
            case .signingIn, .signedIn: "Nessun telefono"
            }
            append(content, label(text, "menulabel"))
        } else {
            append(content, label("Dispositivi", "menulabel"))
            store.devices.forEach { append(content, deviceRow($0)) }
        }
        if let peer = store.linkedDevice, store.mediaOn(peer) {
            append(content, separator())
            append(content, label("In riproduzione", "menulabel"))
            append(content, nowPlaying(store, peer).css("nowplaying"))
        }
        let history = store.settings.clipboardHistory
        if history > 0, !store.clips.isEmpty {
            append(content, separator())
            append(content, label("Appunti recenti", "menulabel"))
            store.clips.prefix(history).forEach { append(content, clipRow($0)) }
        }
        append(content, separator())
        append(content, menuRow("Impostazioni…", icon: "emblem-system-symbolic", shortcut: "Ctrl+,") { [weak self] in self?.openSettings() })
        append(content, menuRow("Esci da Galaxy Connect", icon: "system-shutdown-symbolic", shortcut: "Ctrl+Q") {
            g_application_quit(g_application_get_default())
        })
    }

    private func separator() -> Widget { vbox().css("menuseparator") }

    private func menuRow(_ title: String, icon name: String, shortcut: String? = nil, enabled: Bool = true,
                         action: @escaping () -> Void) -> Widget {
        let row = hbox(spacing: 8, [icon(name, size: 14, "menuicon").size(width: 16), label(title, "menutitle").expand(h: true),
                                    shortcut.map { label($0, "menushortcut") }])
        return button(row, "menurow", action: action).sensitive(enabled)
    }

    /// A device: its glyph, name and link dot. Click for its actions, in a submenu to the right.
    private func deviceRow(_ peer: AccountProfile.Peer) -> Widget {
        let tablet = ["tablet", "tab"].contains(peer.deviceType?.lowercased() ?? "")
        let linked = store.linkedDevice?.address == peer.address
        let searching = !linked && store.link?.target.address == peer.address
        let glyph = drawing(width: 16, height: 16) { [weak self] cr, width, height in
            let muted = self?.dark ?? true ? 0.63 : 0.44
            cairo_set_source_rgb(cr, muted, muted, muted + 0.03)
            Glyph.draw(cr, tablet ? .tablet : .phone, size: 16, x: width / 2, y: height / 2)
        }
        let dot = vbox().css("statusdot", linked ? "connected" : (searching ? "searching" : "")).size(width: 7, height: 7)
            .align(v: GTK_ALIGN_CENTER)
        let row = hbox(spacing: 8, [glyph, label(peer.name, "menutitle", lines: 1).expand(h: true), dot,
                                    icon("go-next-symbolic", size: 10, "menuchevron")])
        let menu = gtk_popover_new()!
        let item = button(row, "menurow") {}
        gtk_widget_set_parent(menu, item)
        gtk_popover_set_position(cast(menu), GTK_POS_RIGHT)
        gtk_popover_set_has_arrow(cast(menu), 0)
        gtk_popover_set_child(cast(menu), deviceMenu(peer, tablet: tablet, reachable: linked) { gtk_popover_popdown(cast(menu)) })
        menu.css("submenu")
        on(menu, "closed") { [weak self] in self?.submenuOpen = false }
        on(item, "clicked") { [weak self] in
            self?.submenuOpen = true
            gtk_popover_popup(cast(menu))
        }
        // The popover is a child of the row: it goes when the row is rebuilt.
        on(item, "destroy") { gtk_widget_unparent(menu) }
        return item
    }

    /// The Mac's device menu. What doesn't run on Linux yet (all but the hotspot) is shown greyed out.
    private func deviceMenu(_ peer: AccountProfile.Peer, tablet: Bool, reachable: Bool, close: @escaping () -> Void) -> Widget {
        var rows: [Widget] = []
        if reachable {
            rows.append(menuRow("Collega file nel file manager", icon: "folder-symbolic", enabled: false) {})
            rows.append(menuRow("Attiva Multi Control", icon: "input-mouse-symbolic", enabled: false) {})
            rows.append(menuRow("Scatta foto", icon: "camera-photo-symbolic", enabled: false) {})
            rows.append(menuRow("Scansiona documento", icon: "scanner-symbolic", enabled: false) {})
            if tablet {
                rows.append(menuRow("Secondo schermo: collega il cavo USB", icon: "video-display-symbolic", enabled: false) {})
            } else {
                rows.append(menuRow("Condividi fotocamera", icon: "camera-web-symbolic", enabled: false) {})
                // As on the Mac: while a request or join is under way, picking it again would only restart it.
                switch store.hotspot {
                case .joined:
                    rows.append(menuRow("Scollega dall'hotspot", icon: "network-wireless-hotspot-symbolic") { [weak self] in close(); self?.store.disconnectHotspot() })
                case .requesting, .joining:
                    rows.append(menuRow("Collegamento all'hotspot…", icon: "network-wireless-hotspot-symbolic", enabled: false) {})
                case .idle, .failed:
                    rows.append(menuRow("Usa hotspot", icon: "network-wireless-hotspot-symbolic") { [weak self] in close(); self?.store.connectToHotspot() })
                }
            }
        } else {
            rows.append(menuRow("Non raggiungibile", icon: "network-wireless-offline-symbolic", enabled: false) {})
        }
        rows.append(separator())
        rows.append(menuRow("Impostazioni dispositivo…", icon: "emblem-system-symbolic") { [weak self] in
            close()
            self?.hide()
            self?.main.show(.devices, device: peer)
        })
        return vbox(rows).css("submenupanel")
    }

    /// A clipboard entry: preview, where and when it was copied. Click to copy it again.
    private func clipRow(_ clip: ClipItem) -> Widget {
        let preview: Widget
        if case .image(let data, _) = clip.content, let thumbnail = Pages.thumbnail(data, size: 26) {
            preview = thumbnail
        } else {
            preview = icon(clip.content.isImage ? "image-x-generic-symbolic" : "format-justify-left-symbolic", size: 12, "menuicon")
                .size(width: 26, height: 26)
        }
        let title = label(clip.title.replacingOccurrences(of: "\n", with: " "), "menutitle", lines: 1)
        gtk_label_set_ellipsize(cast(title), PANGO_ELLIPSIZE_MIDDLE)
        let text = vbox(spacing: 1, [title, label("\(clip.source ?? "Questo computer") · \(Pages.when(clip.receivedAt))", "menushortcut", lines: 1)])
        let row = hbox(spacing: 8, [preview, text.expand(h: true).align(v: GTK_ALIGN_CENTER)])
        return button(row, "menurow", "cliprow") { [weak self] in self?.store.copyAgain(clip) }.tooltip("Copia di nuovo")
    }
}
