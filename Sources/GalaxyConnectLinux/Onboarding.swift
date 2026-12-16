import Foundation
import CGtk
import GalaxyCore

/// The Mac's OnboardingView (Views/Onboarding.swift), over the whole main window until Fine: a welcome
/// (with the note that the app is not Samsung's), sign-in in the browser, then a pretend device hub
/// to try the drag-to-connect gesture on. Nothing in the demo really connects. The step is not
/// saved: quitting before Fine starts it over next time. Built once; `update()` follows the store.
final class Onboarding {
    enum Step: Int, CaseIterable { case welcome, account, demo }

    let widget: Widget
    private let store: Store
    private let stack: Widget
    private let accountState: Widget
    private let demoFrame: Widget
    private var demo: DemoHub?
    private let footer: Widget
    private var step = Step.welcome
    /// Signed in at the last update: the step moves on when this turns true.
    private var signedIn = false
    private var connectedOnce = false
    private var disconnectedOnce = false

    init(store: Store) {
        self.store = store
        stack = gtk_stack_new()!
        gtk_stack_set_transition_type(cast(stack), GTK_STACK_TRANSITION_TYPE_CROSSFADE)
        gtk_stack_set_transition_duration(cast(stack), 300)
        stack.expand(h: true, v: true)
        accountState = vbox(spacing: 12).align(h: GTK_ALIGN_CENTER)
        demoFrame = vbox()
        footer = hbox(spacing: 8).margins(top: 20, bottom: 20, start: 28, end: 28)
        let controls = gtk_window_controls_new(GTK_PACK_END)!.align(v: GTK_ALIGN_CENTER)
        widget = vbox([MainWindow.handle(hbox([spacer(), controls]).css("titlerow", "overhub")), stack, footer])
            .css("onboarding").expand(h: true, v: true)
        gtk_stack_add_named(cast(stack), Self.scrolled(welcome()), "welcome")
        gtk_stack_add_named(cast(stack), Self.scrolled(account()), "account")
        gtk_stack_add_named(cast(stack), demoFrame, "demo")
        signedIn = signedInNow
        update()
    }

    func update() {
        renderAccount()
        renderFooter()
        let now = signedInNow
        // Straight on to the demo, with the devices just found. Only if still on this step:
        // sign-in may finish after the user went back.
        if now, !signedIn, step == .account {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
                guard let self, step == .account, case .signedIn = store.account else { return }
                go(to: .demo)
            }
        }
        signedIn = now
    }

    func go(to next: Step) {
        if next != .welcome { store.beginOnboarding() }
        if next == .demo { buildDemo() }
        step = next
        gtk_stack_set_visible_child_name(cast(stack), "\(next)")
        renderFooter()
    }

    /// Centred when it fits, scrolling when the window is short.
    private static func scrolled(_ child: Widget) -> Widget {
        let scroller = gtk_scrolled_window_new()!
        gtk_scrolled_window_set_policy(cast(scroller), GTK_POLICY_NEVER, GTK_POLICY_AUTOMATIC)
        gtk_scrolled_window_set_child(cast(scroller), child.align(h: GTK_ALIGN_CENTER, v: GTK_ALIGN_CENTER).margins(start: 28, end: 28))
        return scroller
    }

    private static func centred(_ text: String, _ classes: String...) -> Widget {
        let label = label(text, wrap: true)
        classes.forEach { label.css($0) }
        gtk_label_set_xalign(cast(label), 0.5)
        gtk_label_set_justify(cast(label), GTK_JUSTIFY_CENTER)
        return limit(label, 64)
    }

    /// Wraps at about `chars` characters (the Mac's maxWidth) instead of filling the window.
    private static func limit(_ label: Widget, _ chars: Int32) -> Widget {
        gtk_label_set_max_width_chars(cast(label), chars)
        return label
    }

    // MARK: Welcome

    /// The first of `names` the icon theme has: Adwaita and Breeze name some icons differently.
    private func themed(_ names: String...) -> String {
        let theme = gtk_icon_theme_get_for_display(gdk_display_get_default())
        return names.first { gtk_icon_theme_has_icon(theme, $0) != 0 } ?? names[0]
    }

    private func welcome() -> Widget {
        let orb = painted(animated: true) { snap, width, height in
            Orb.draw(snap, x: width / 2, y: height / 2, size: 84, glow: 0.75, time: Date().timeIntervalSinceReferenceDate)
            snap.cairo(x: width / 2, y: height / 2, size: 34) { cr, x, y in
                cairo_set_source_rgb(cr, 1, 1, 1)
                Glyph.draw(cr, .laptop, size: 30, x: x, y: y)
            }
        }.size(width: 120, height: 120).align(h: GTK_ALIGN_CENTER)
        let grid = gtk_grid_new()!
        gtk_grid_set_column_spacing(cast(grid), 36)
        gtk_grid_set_row_spacing(cast(grid), 20)
        gtk_grid_set_column_homogeneous(cast(grid), 1)
        let tiles = [
            ("edit-paste-symbolic", "Appunti condivisi", "Copia su un dispositivo, incolla sull'altro"),
            ("network-wireless-hotspot-symbolic", "Hotspot del telefono", "Il computer si collega all'hotspot del telefono con un clic"),
            ("audio-x-generic-symbolic", "Musica del telefono", "Cosa suona sul telefono, con il volume, dal computer"),
            (themed("preferences-system-notifications-symbolic", "notifications-symbolic"), "Nell'area di notifica", "Galaxy Connect resta lì anche a finestra chiusa"),
        ]
        for (index, tile) in tiles.enumerated() {
            let text = vbox(spacing: 2, [label(tile.1, "onbtiletitle"), Self.limit(label(tile.2, "onbmuted", wrap: true), 36)]).expand(h: true)
            gtk_grid_attach(cast(grid), hbox(spacing: 12, [icon(tile.0, size: 15, "onbaccent").align(v: GTK_ALIGN_START), text]),
                            Int32(index % 2), Int32(index / 2), 1, 1)
        }
        let note = hbox(spacing: 8, [icon(themed("dialog-information-symbolic", "help-about-symbolic"), size: 12).align(v: GTK_ALIGN_START),
                                     Self.limit(label("Galaxy Connect è un progetto indipendente: non è affiliato a Samsung né approvato da Samsung. Galaxy è un marchio di Samsung Electronics.",
                                                      "onbnote", wrap: true), 90).expand(h: true)]).align(h: GTK_ALIGN_CENTER)
        return vbox(spacing: 22, [
            orb,
            vbox(spacing: 8, [Self.centred("Benvenuto in Galaxy Connect", "onbtitle"),
                              Self.centred("Il tuo computer insieme ai tuoi telefoni e tablet Galaxy.", "onbsubtitle")]),
            grid.align(h: GTK_ALIGN_CENTER),
            note,
        ]).margins(top: 8, bottom: 8)
    }

    // MARK: Account

    private func account() -> Widget {
        let avatar = icon("avatar-default-symbolic", size: 44).css("onbavatar").size(width: 96, height: 96).align(h: GTK_ALIGN_CENTER)
        return vbox(spacing: 22, [
            avatar,
            vbox(spacing: 8, [Self.centred("Accedi con il tuo account Samsung", "onbtitle", "small"),
                              Self.centred("Usa lo stesso account del tuo telefono: così Galaxy Connect trova i tuoi telefoni e tablet. Si apre il browser: la password la inserisci solo sulla pagina di Samsung.",
                                           "onbsubtitle")]),
            accountState,
        ]).margins(top: 8, bottom: 8)
    }

    private func renderAccount() {
        clear(accountState)
        switch store.account {
        case .signedOut:
            append(accountState, button("Accedi con Samsung…", "onbbutton", "prominent") { [store] in store.signIn() }.align(h: GTK_ALIGN_CENTER))
            if let error = store.accountError { append(accountState, Self.centred(error, "onberror")) }
            append(accountState, hbox(spacing: 6, [icon(themed("bluetooth-active-symbolic", "network-bluetooth-symbolic"), size: 12),
                                                   label("Tieni acceso il Bluetooth del computer: serve per registrarlo sul tuo account.", "onbnote")])
                .align(h: GTK_ALIGN_CENTER))
            append(accountState, button("Continua senza accedere", "onblink") { [weak self] in self?.go(to: .demo) }
                .tooltip("Potrai accedere più tardi in Generale.").align(h: GTK_ALIGN_CENTER).margins(top: 4))
        case .signingIn(let text):
            append(accountState, hbox(spacing: 12, [spinner(), label(text, "onbsubtitle"),
                                                    button("Annulla", "onbbutton") { [store] in store.cancelSignIn() }]))
        case .signedIn(let login):
            append(accountState, hbox(spacing: 8, [icon("object-select-symbolic", size: 14, "onbsuccess"),
                                                   label("Account collegato", "onbtiletitle"), label(login, "onbmuted")])
                .align(h: GTK_ALIGN_CENTER))
            if store.devices.isEmpty {
                append(accountState, Self.centred("Nessun dispositivo Galaxy è registrato su questo account.", "onbmuted"))
            } else {
                append(accountState, hbox(spacing: 18, store.devices.prefix(4).map { label($0.name, "onbmuted", lines: 1) })
                    .align(h: GTK_ALIGN_CENTER))
            }
        case .unreadable(let error):
            append(accountState, Self.centred(error, "onberror"))
        }
    }

    // MARK: Demo

    private func buildDemo() {
        clear(demoFrame)
        let devices: [DemoHub.Device]
        let example: Bool
        if case .signedIn = store.account, !store.devices.isEmpty {
            devices = store.devices.prefix(4).map {
                DemoHub.Device(id: $0.address.description, name: $0.name, tablet: ["tablet", "tab"].contains($0.deviceType?.lowercased() ?? ""))
            }
            example = false
        } else {
            devices = [DemoHub.Device(id: "example.phone", name: "Galaxy S25 Ultra", tablet: false),
                       DemoHub.Device(id: "example.tablet", name: "Galaxy Tab S10", tablet: true)]
            example = true
        }
        let goals = hbox(spacing: 24).align(h: GTK_ALIGN_CENTER)
        let renderGoals = { [weak self] in
            guard let self else { return }
            clear(goals)
            for (done, text) in [(connectedOnce, "Trascina un dispositivo sul cerchio"), (disconnectedOnce, "Trascinalo fuori per scollegarlo")] {
                let mark = done ? icon("object-select-symbolic", size: 12, "onbsuccess") : vbox().css("onbgoal").align(v: GTK_ALIGN_CENTER)
                append(goals, hbox(spacing: 6, [mark, label(text, done ? "onbgoaldone" : "onbmuted")]))
            }
        }
        let hub = DemoHub(devices: devices)
        hub.onConnected = { [weak self] in self?.connectedOnce = true; renderGoals() }
        hub.onDisconnected = { [weak self] in self?.disconnectedOnce = true; renderGoals() }
        demo = hub
        renderGoals()
        append(demoFrame, vbox(spacing: 14, [
            vbox(spacing: 6, [Self.centred("Prova come funziona", "onbtitle", "small"),
                              Self.centred(example ? "Una prova con dispositivi di esempio: non si collega niente davvero."
                                                   : "Questi sono i tuoi dispositivi. È solo una prova: non si collega niente davvero.",
                                           "onbsubtitle")]),
            goals,
            hub.widget,
        ]).size(width: 760).align(h: GTK_ALIGN_CENTER).expand(v: true).margins(top: 8, start: 28, end: 28))
    }

    // MARK: Footer

    private func renderFooter() {
        clear(footer)
        let dots = hbox(spacing: 6, Step.allCases.map { vbox().css("onbdot", $0 == step ? "current" : "").align(v: GTK_ALIGN_CENTER) })
        let back = step == .welcome ? nil : button("Indietro", "onbbutton") { [weak self] in
            guard let self else { return }
            go(to: Step(rawValue: step.rawValue - 1) ?? .welcome)
        }
        let primary = switch step {
        case .welcome: button("Inizia", "onbbutton", "prominent") { [weak self] in self?.go(to: .account) }
        case .account: button("Continua", "onbbutton", "prominent") { [weak self] in self?.go(to: .demo) }.sensitive(signedInNow)
        case .demo: button("Fine", "onbbutton", "prominent") { [store] in store.finishOnboarding() }
        }
        // The dots stay centred whatever the buttons' widths.
        let center = gtk_center_box_new()!
        gtk_center_box_set_start_widget(cast(center), back)
        gtk_center_box_set_center_widget(cast(center), dots.tooltip("Passaggio \(step.rawValue + 1) di \(Step.allCases.count)"))
        gtk_center_box_set_end_widget(cast(center), primary)
        append(footer, center.expand(h: true))
        // Return presses it, as the Mac's default action.
        if let root = gtk_widget_get_root(widget) { gtk_window_set_default_widget(cast(raw(root)), primary) }
    }

    private var signedInNow: Bool { if case .signedIn = store.account { true } else { false } }
}

/// The Devices hub in miniature, with nothing behind it: dropping a device on the orb pretends to
/// connect it, dragging it out lets it go. One drag gesture over the whole hub, hit-testing
/// the tray and the docked devices.
private final class DemoHub {
    struct Device { let id: String; let name: String; let tablet: Bool }

    let widget: Widget
    var onConnected: () -> Void = {}
    var onDisconnected: () -> Void = {}

    private let devices: [Device]
    private let sky: Widget
    private let hint: Widget
    private let tray: Widget
    private let lifted: Widget
    /// Docked devices, by the angle they sit at around the orb.
    private var docked: [String: Double] = [:]
    private var connecting: Set<String> = []
    /// Bumped with every drop, so a pretend connection from an earlier drop does not finish a later one.
    private var drops: [String: Int] = [:]
    private var pressed: (device: Device, fromDock: Bool)?
    private var drag: (device: Device, x: Double, y: Double, fromDock: Bool)?
    private var items: [(Device, Widget)] = []
    private var messageVersion = 0

    static let orbSize = 96.0
    static let bubbleRadius = orbSize * 1.4
    static let dockDistance = orbSize * 1.02

    init(devices: [Device]) {
        self.devices = devices
        widget = gtk_overlay_new()!
        widget.css("hub").expand(h: true, v: true)
        gtk_widget_set_overflow(widget, GTK_OVERFLOW_HIDDEN)
        sky = vbox().expand(h: true, v: true).size(height: 300)
        hint = Self.hintLabel()
        tray = hbox(spacing: 28).css("hubtray").margins(bottom: 12, start: 12, end: 12)
        // The dragged device floats over everything and never takes the pointer.
        lifted = vbox()
        let base = painted(animated: true) { [weak self] snap, width, height in self?.drawSky(snap, width, height) }.expand(h: true, v: true)
        append(lifted, painted { [weak self] snap, _, _ in self?.drawLifted(snap) }.expand(h: true, v: true))
        gtk_overlay_set_child(cast(widget), base)
        let column = vbox([sky, hint, tray])
        gtk_overlay_add_overlay(cast(widget), column)
        gtk_overlay_set_measure_overlay(cast(widget) as OpaquePointer, column, 1)
        gtk_overlay_add_overlay(cast(widget), lifted)
        gtk_widget_set_can_target(lifted, 0)
        show("Trascina un dispositivo sul cerchio per connetterlo.")
        renderTray()

        let gesture = gtk_gesture_drag_new()!
        on(gesture, "drag-begin", arity: 4) { [weak self] in
            guard let self else { return }
            var x = 0.0, y = 0.0
            gtk_gesture_drag_get_start_point(gesture, &x, &y)
            pressed = hit(x, y)
        }
        on(gesture, "drag-update", arity: 4) { [weak self] in
            guard let self, let pressed else { return }
            var x = 0.0, y = 0.0, dx = 0.0, dy = 0.0
            gtk_gesture_drag_get_start_point(gesture, &x, &y)
            gtk_gesture_drag_get_offset(gesture, &dx, &dy)
            // A press that barely moves is a click.
            guard drag != nil || hypot(dx, dy) > 4 else { return }
            drag = (pressed.device, x + dx, y + dy, pressed.fromDock)
            redraw()
        }
        on(gesture, "drag-end", arity: 4) { [weak self] in self?.dropped() }
        gtk_widget_add_controller(widget, gesture)
    }

    private static func hintLabel() -> Widget {
        let hint = label("", "hubhint", wrap: true)
        gtk_label_set_xalign(cast(hint), 0.5)
        gtk_label_set_justify(cast(hint), GTK_JUSTIFY_CENTER)
        return hint.margins(bottom: 14, start: 24, end: 24)
    }

    // MARK: Geometry, in hub coordinates

    private var center: (x: Double, y: Double) {
        var bounds = graphene_rect_t()
        _ = gtk_widget_compute_bounds(sky, widget, &bounds)
        return (Double(bounds.origin.x + bounds.size.width / 2), Double(bounds.origin.y + bounds.size.height / 2))
    }

    private func spot(_ angle: Double) -> (x: Double, y: Double) {
        (center.x + cos(angle) * Self.dockDistance, center.y + sin(angle) * Self.dockDistance)
    }

    private var overBubble: Bool {
        guard let drag else { return false }
        return hypot(drag.x - center.x, drag.y - center.y) < Self.bubbleRadius
    }

    private func hit(_ x: Double, _ y: Double) -> (device: Device, fromDock: Bool)? {
        for device in devices {
            if let angle = docked[device.id] {
                let at = spot(angle)
                if hypot(x - at.x, y - at.y) < 28 { return (device, true) }
            }
        }
        for (device, item) in items {
            var bounds = graphene_rect_t()
            guard gtk_widget_compute_bounds(item, widget, &bounds) != 0 else { continue }
            let point = graphene_point_t(x: Float(x), y: Float(y))
            if withUnsafePointer(to: point, { graphene_rect_contains_point(&bounds, $0) }) { return (device, false) }
        }
        return nil
    }

    /// The angle nearest `wanted` that keeps clear of the other docked devices.
    private func freeAngle(near wanted: Double, excluding id: String) -> Double {
        let others = docked.filter { $0.key != id }.map(\.value)
        for step in 0..<13 {
            for sign in [1.0, -1.0] {
                let angle = wanted + sign * Double(step) * 0.25
                if others.allSatisfy({ abs(remainder(angle - $0, 2 * .pi)) >= 0.8 }) { return angle }
            }
        }
        return wanted
    }

    // MARK: Gestures

    private func dropped() {
        defer { pressed = nil; drag = nil; redraw() }
        guard let drag else {
            if let pressed { show("Nell'app, un clic apre il pannello con tutte le funzioni di \(pressed.device.name).", for: 4) }
            return
        }
        let device = drag.device
        let angle = atan2(drag.y - center.y, drag.x - center.x)
        if overBubble {
            docked[device.id] = freeAngle(near: angle, excluding: device.id)
            if !drag.fromDock { connect(device) }
        } else if drag.fromDock {
            // Pulled out while still "connecting", it was never connected: no goal ticked.
            let wasConnected = !connecting.contains(device.id)
            docked[device.id] = nil
            connecting.remove(device.id)
            show("\(device.name) scollegato", for: 3)
            if wasConnected { onDisconnected() }
        }
        renderTray()
    }

    /// A pretend connection: a moment of "connecting", then connected.
    private func connect(_ device: Device) {
        connecting.insert(device.id)
        show("Mi collego a \(device.name)…")
        let drop = (drops[device.id] ?? 0) + 1
        drops[device.id] = drop
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.3) { [weak self] in
            guard let self, drops[device.id] == drop, docked[device.id] != nil, connecting.contains(device.id) else { return }
            connecting.remove(device.id)
            show("\(device.name) collegato. Così parte Multi Control, non ancora disponibile su Linux.", for: 4)
            onConnected()
        }
    }

    /// A message under the orb; with `seconds`, the instructions come back after them unless another message replaced it.
    private func show(_ text: String, for seconds: Double? = nil) {
        messageVersion += 1
        gtk_label_set_text(cast(hint), text)
        guard let seconds else { return }
        let version = messageVersion
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { [weak self] in
            guard let self, messageVersion == version else { return }
            gtk_label_set_text(cast(hint), "Trascina un dispositivo sul cerchio per connetterlo.")
        }
    }

    // MARK: Drawing

    private func renderTray() {
        clear(tray)
        items = devices.filter { docked[$0.id] == nil }.map { device in
            let circle = drawing(width: 54, height: 54) { [weak self] cr, width, height in
                let lifted = self?.drag?.device.id == device.id
                cairo_arc(cr, width / 2, height / 2, lifted ? 26.5 : 27, 0, 2 * .pi)
                if lifted {
                    // An empty ring stays behind, as in One UI.
                    cairo_set_source_rgba(cr, 1, 1, 1, 0.18)
                    cairo_set_line_width(cr, 1)
                    cairo_stroke(cr)
                    return
                }
                cairo_set_source_rgba(cr, 1, 1, 1, 0.12)
                cairo_fill(cr)
                cairo_set_source_rgb(cr, 1, 1, 1)
                Glyph.draw(cr, device.tablet ? .tablet : .phone, size: 22, x: width / 2, y: height / 2)
            }.align(h: GTK_ALIGN_CENTER)
            let title = label(device.name, "trayname", lines: 2)
            gtk_label_set_xalign(cast(title), 0.5)
            return (device, vbox(spacing: 8, [circle, title.size(width: 96)]))
        }
        items.forEach { append(tray, $0.1) }
        if items.isEmpty { append(tray, label("Tutti i dispositivi sono collegati.", "traystatus").size(height: 70).expand(h: true)) }
        tray.align(h: GTK_ALIGN_CENTER)
    }

    private func redraw() {
        gtk_widget_queue_draw(gtk_widget_get_first_child(lifted))
        for (_, item) in items { gtk_widget_queue_draw(gtk_widget_get_first_child(item)) }
    }

    private func drawSky(_ snap: Snap, _ width: Double, _ height: Double) {
        snap.color(Snap.rgba(0, 0, 0, 0.25), Snap.rect(0, 0, width, height))
        let center = center, t = Date().timeIntervalSinceReferenceDate
        if drag != nil { Orb.bubble(snap, x: center.x, y: center.y, radius: Self.bubbleRadius, lit: overBubble, opacity: 1) }
        Orb.draw(snap, x: center.x, y: center.y, size: Self.orbSize, glow: overBubble ? 1 : (drag != nil ? 0.8 : 0.55), time: t)
        snap.cairo(x: center.x, y: center.y, size: Self.orbSize * 0.4) { cr, x, y in
            cairo_set_source_rgb(cr, 1, 1, 1)
            Glyph.draw(cr, .laptop, size: Self.orbSize * 0.36, x: x, y: y)
        }
        for device in devices where drag?.device.id != device.id {
            guard let angle = docked[device.id] else { continue }
            let at = spot(angle)
            // Connecting pulses; connected sits solid with a brighter ring.
            let busy = connecting.contains(device.id)
            snap.opacity(busy ? 0.55 + 0.3 * sin(t * 5) : 1) { drawDevice(snap, device, at.x, at.y, lit: !busy) }
        }
    }

    private func drawLifted(_ snap: Snap) {
        guard let drag else { return }
        snap.fill(circle: drag.x, drag.y + 4, 29, Snap.rgba(0, 0, 0, 0.2))
        drawDevice(snap, drag.device, drag.x, drag.y, lit: overBubble)
    }

    private func drawDevice(_ snap: Snap, _ device: Device, _ x: Double, _ y: Double, lit: Bool) {
        snap.fill(circle: x, y, 27, Snap.rgba(lit ? 0.24 : 0.2, lit ? 0.24 : 0.2, lit ? 0.24 : 0.2))
        snap.ring(x, y, 27, width: 1, Snap.rgba(1, 1, 1, lit ? 0.4 : 0.12))
        snap.cairo(x: x, y: y, size: 26) { cr, x, y in
            cairo_set_source_rgb(cr, 1, 1, 1)
            Glyph.draw(cr, device.tablet ? .tablet : .phone, size: 22, x: x, y: y)
        }
    }
}
