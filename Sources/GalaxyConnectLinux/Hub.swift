import Foundation
import CGtk
import GalaxyCore

/// The Devices page as on the Mac (Views/DevicesPage.swift): this computer is an orb in a field of
/// drifting particles over the blurred desktop picture, the devices wait in a tray, and dragging
/// one onto the orb would start Multi Control with it. Built once; `update()` follows the store.
/// shortcut: nothing docks by the orb (the Mac's DockedLayer), since no feature that docks a device
/// (Multi Control, files, second screen) runs on Linux yet. Port it with the first of them.
final class Hub {
    typealias Peer = AccountProfile.Peer

    let widget: Widget
    /// Opens a device's panel (a click on it).
    var open: (Peer) -> Void = { _ in }

    private let store: Store
    private let canvas: Widget
    private let lifted: Widget
    private let sky: Widget
    private let name: Widget
    private let hint: Widget
    private let tray: Widget
    private var wallpaper: Wallpaper?
    /// A device being dragged, in hub coordinates.
    private var drag: (peer: Peer, x: Double, y: Double)?
    private var hovered: String?
    /// When the bubble last opened or closed.
    private var bubbleChange = -Double.infinity
    private var message: String?
    private var messageVersion = 0
    private var items: [Widget] = []

    static let orbSize = 124.0
    static let bubbleSize = orbSize * 2.8

    init(store: Store) {
        self.store = store
        let overlay = gtk_overlay_new()!
        widget = overlay
        widget.css("hub").expand(h: true, v: true)
        gtk_widget_set_overflow(widget, GTK_OVERFLOW_HIDDEN)

        canvas = vbox()
        sky = gtk_overlay_new()!
        sky.expand(h: true, v: true).size(height: 360)
        name = label("", "hubname")
        gtk_label_set_xalign(cast(name), 0.5)
        // Centred on the orb, then moved down by half the orb plus 22, as on the Mac.
        name.align(h: GTK_ALIGN_CENTER, v: GTK_ALIGN_CENTER).margins(top: Int32(2 * (Self.orbSize / 2 + 22)))
        gtk_overlay_set_child(cast(sky), name)
        hint = label("", "hubhint", wrap: true)
        gtk_label_set_xalign(cast(hint), 0.5)
        gtk_label_set_justify(cast(hint), GTK_JUSTIFY_CENTER)
        hint.margins(bottom: 14, start: 24, end: 24)
        tray = hbox(spacing: 22).css("hubtray").margins(bottom: 12, start: 12, end: 12)
        let column = vbox([sky, hint, tray])

        // The dragged device floats over everything and never takes the pointer.
        lifted = vbox()
        // The sky and the dragged device are drawn through GtkSnapshot, by the GPU: with cairo the
        // whole hub was rasterized on the CPU 30 times a second.
        let skyArea = painted(animated: true) { [weak self] snap, width, height in self?.drawSky(snap, width, height) }
        let floating = painted { [weak self] snap, _, _ in self?.drawLifted(snap) }
        append(canvas, skyArea.expand(h: true, v: true))
        append(lifted, floating.expand(h: true, v: true))
        canvas.expand(h: true, v: true)

        gtk_overlay_set_child(cast(overlay), canvas)
        gtk_overlay_add_overlay(cast(overlay), column)
        gtk_overlay_add_overlay(cast(overlay), lifted)
        gtk_widget_set_can_target(lifted, 0)

        let wallpaperPath = Wallpaper.path()
        DispatchQueue.global(qos: .utility).async {
            let loaded = wallpaperPath.flatMap(Wallpaper.init(path:))
            DispatchQueue.main.async { [weak self] in self?.wallpaper = loaded }
        }
        update()
    }

    // MARK: State

    private var computerName: String {
        let custom = store.settings.deviceName.trimmingCharacters(in: .whitespacesAndNewlines)
        return custom.isEmpty ? ProcessInfo.processInfo.hostName : custom
    }

    private func reachable(_ peer: Peer) -> Bool { store.linkedDevice?.address == peer.address }

    /// Over the bubble: letting go there would connect it.
    private var overBubble: Bool {
        guard let drag, let center = orbCenter else { return false }
        return hypot(drag.x - center.x, drag.y - center.y) < Self.bubbleSize / 2
    }

    private var orbCenter: (x: Double, y: Double)? {
        var bounds = graphene_rect_t()
        guard gtk_widget_compute_bounds(sky, widget, &bounds) != 0 else { return nil }
        return (Double(bounds.origin.x + bounds.size.width / 2), Double(bounds.origin.y + bounds.size.height / 2))
    }

    func update() {
        gtk_label_set_text(cast(name), computerName)
        updateHint()
        clear(tray)
        items = store.devices.map(trayItem)
        items.forEach { append(tray, $0) }
        if items.isEmpty { append(tray, label("Tutti i dispositivi sono collegati.", "traystatus").size(height: 78).expand(h: true)) }
    }

    private func updateHint() {
        let text: String
        if drag != nil { text = "Multi Control non è ancora disponibile su Linux." }
        else if let message { text = message }
        // Why there is no link (Bluetooth off, another copy running…): the hub has no other place for it.
        else if let error = store.linkError { text = error }
        else { text = "Trascina un dispositivo sul cerchio per connetterlo." }
        gtk_label_set_text(cast(hint), text)
    }

    /// A message under the orb, cleared after `seconds` unless another replaced it.
    private func show(_ text: String, for seconds: Double) {
        messageVersion += 1
        message = text
        updateHint()
        let version = messageVersion
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { [weak self] in
            guard let self, messageVersion == version else { return }
            message = nil
            updateHint()
        }
    }

    // MARK: Tray

    private func trayItem(_ peer: Peer) -> Widget {
        let tablet = ["tablet", "tab"].contains(peer.deviceType?.lowercased() ?? "")
        let circle = drawing(width: 54, height: 54) { [weak self] cr, width, height in
            guard let self else { return }
            let lifted = drag?.peer.address == peer.address
            cairo_arc(cr, width / 2, height / 2, 27, 0, 2 * .pi)
            if lifted {
                // An empty ring stays behind, as in One UI.
                cairo_arc(cr, width / 2, height / 2, 26.5, 0, 2 * .pi)
                cairo_set_source_rgba(cr, 1, 1, 1, 0.18)
                cairo_set_line_width(cr, 1)
                cairo_stroke(cr)
                return
            }
            cairo_set_source_rgba(cr, 1, 1, 1, hovered == peer.address.description ? 0.2 : 0.12)
            cairo_fill(cr)
            cairo_set_source_rgb(cr, 1, 1, 1)
            Glyph.draw(cr, tablet ? .tablet : .phone, size: 22, x: width / 2, y: height / 2)
        }.align(h: GTK_ALIGN_CENTER)
        let title = label(peer.name, "trayname", lines: 2)
        gtk_label_set_wrap(cast(title), 1)
        gtk_label_set_xalign(cast(title), 0.5)
        gtk_label_set_justify(cast(title), GTK_JUSTIFY_CENTER)
        // As on the Mac: why it can't be dragged in, else the battery, else the Auto Hotspot hint.
        let status: Widget? = if !reachable(peer) {
            label("Non raggiungibile", "traystatus").align(h: GTK_ALIGN_CENTER)
        } else if let battery = store.battery {
            hbox(spacing: 4, [batteryGlyph(battery).align(v: GTK_ALIGN_CENTER), label("\(battery)%", "traystatus")])
                .align(h: GTK_ALIGN_CENTER).tooltip("Batteria \(battery)%")
        } else if store.batteryNeedsAutoHotspot, !tablet {
            icon("dialog-information-symbolic", size: 11, "traystatus").align(h: GTK_ALIGN_CENTER).tooltip(autoHotspotHint)
        } else { nil }
        let item = vbox(spacing: 8, [circle, vbox(spacing: 3, [title, status]).size(width: 96)]).css("trayitem")
        gtk_widget_set_opacity(item, reachable(peer) ? 1 : 0.45)
        item.tooltip(reachable(peer) ? "Trascinalo sul cerchio per collegarlo" : "Non raggiungibile: accendi il Bluetooth sul dispositivo")

        let motion = gtk_event_controller_motion_new()!
        on(motion, "enter", arity: 4) { [weak self] in self?.hovered = peer.address.description; gtk_widget_queue_draw(circle) }
        on(motion, "leave") { [weak self] in self?.hovered = nil; gtk_widget_queue_draw(circle) }
        gtk_widget_add_controller(item, motion)

        // One gesture both clicks and drags: a press that barely moves is the click.
        let gesture = gtk_gesture_drag_new()!
        on(gesture, "drag-update", arity: 4) { [weak self] in
            guard let self else { return }
            var x = 0.0, y = 0.0, dx = 0.0, dy = 0.0
            gtk_gesture_drag_get_start_point(gesture, &x, &y)
            gtk_gesture_drag_get_offset(gesture, &dx, &dy)
            guard drag != nil || hypot(dx, dy) > 4 else { return }
            var point = graphene_point_t(x: Float(x + dx), y: Float(y + dy)), out = graphene_point_t()
            guard gtk_widget_compute_point(item, widget, &point, &out) != 0 else { return }
            if drag == nil { bubbleChange = now() }
            drag = (peer, Double(out.x), Double(out.y))
            updateHint()
            gtk_widget_queue_draw(circle)
            queueLifted()
        }
        on(gesture, "drag-end", arity: 4) { [weak self] in
            guard let self else { return }
            guard drag != nil else { return open(peer) }
            let inside = overBubble
            drag = nil
            bubbleChange = now()
            gtk_widget_queue_draw(circle)
            queueLifted()
            if inside {
                show(reachable(peer) ? "Multi Control non è ancora disponibile su Linux." : "\(peer.name) non è raggiungibile.", for: 3)
            } else {
                updateHint()
            }
        }
        gtk_widget_add_controller(item, gesture)
        return item
    }

    // MARK: Drawing

    private func now() -> Double { Date().timeIntervalSinceReferenceDate }

    private func queueLifted() {
        if let floating = gtk_widget_get_first_child(lifted) { gtk_widget_queue_draw(floating) }
    }

    private func drawSky(_ snap: Snap, _ width: Double, _ height: Double) {
        Wallpaper.drawBackground(snap, wallpaper, width: width, height: height)
        guard let center = orbCenter else { return }
        var bounds = graphene_rect_t()
        gtk_widget_compute_bounds(sky, widget, &bounds)
        let t = now()
        // Opens out of the orb while a device is dragged (the Mac's spring, as an ease-out).
        let step = min(1, max(0, (t - bubbleChange) / 0.45))
        let eased = 1 - pow(1 - step, 3)
        let open = drag != nil ? eased : 1 - eased
        Particles.draw(snap, center: center, width: Double(bounds.size.width), height: Double(bounds.size.height),
                       orbRadius: Self.orbSize / 2, gatherRadius: Self.bubbleSize / 2, gather: open, time: t)
        if open > 0.001 {
            let lit = overBubble
            let scale = (Self.orbSize / Self.bubbleSize) + (1 - Self.orbSize / Self.bubbleSize) * open
                * (lit && drag.map { !reachable($0.peer) } == false ? 1.03 : 1)
            Orb.bubble(snap, x: center.x, y: center.y, radius: Self.bubbleSize / 2 * scale, lit: lit, opacity: open)
        }
        let glow = overBubble ? 1 : (drag != nil ? 0.8 : 0.55)
        Orb.draw(snap, x: center.x, y: center.y, size: Self.orbSize, glow: glow, time: t)
        snap.cairo(x: center.x, y: center.y, size: Self.orbSize * 0.4) { cr, x, y in
            cairo_set_source_rgb(cr, 1, 1, 1)
            Glyph.draw(cr, .laptop, size: Self.orbSize * 0.36, x: x, y: y)
        }
    }

    private func drawLifted(_ snap: Snap) {
        guard let drag else { return }
        let over = overBubble
        let tablet = ["tablet", "tab"].contains(drag.peer.deviceType?.lowercased() ?? "")
        snap.fill(circle: drag.x, drag.y + 4, 29, Snap.rgba(0, 0, 0, 0.2))
        let shade = over ? 0.24 : 0.2
        snap.fill(circle: drag.x, drag.y, 27, Snap.rgba(shade, shade, shade))
        snap.ring(drag.x, drag.y, 27, width: 1, Snap.rgba(1, 1, 1, over ? 0.4 : 0.12))
        snap.cairo(x: drag.x, y: drag.y, size: 26) { cr, x, y in
            cairo_set_source_rgb(cr, 1, 1, 1)
            Glyph.draw(cr, tablet ? .tablet : .phone, size: 22, x: x, y: y)
        }
    }
}

/// Drawing into a GtkSnapshot: render nodes the GPU draws, with native gradients.
struct Snap {
    let snapshot: OpaquePointer

    static func rect(_ x: Double, _ y: Double, _ width: Double, _ height: Double) -> graphene_rect_t {
        graphene_rect_t(origin: graphene_point_t(x: Float(x), y: Float(y)), size: graphene_size_t(width: Float(width), height: Float(height)))
    }

    static func rgba(_ red: Double, _ green: Double, _ blue: Double, _ alpha: Double = 1) -> GdkRGBA {
        GdkRGBA(red: Float(red), green: Float(green), blue: Float(blue), alpha: Float(alpha))
    }

    private static func circle(_ x: Double, _ y: Double, _ r: Double) -> GskRoundedRect {
        var bounds = rect(x - r, y - r, 2 * r, 2 * r), rounded = GskRoundedRect()
        gsk_rounded_rect_init_from_rect(&rounded, &bounds, Float(r))
        return rounded
    }

    private static func stops(_ stops: [(Double, GdkRGBA)]) -> [GskColorStop] {
        stops.map { GskColorStop(offset: Float($0.0), color: $0.1) }
    }

    func clip(circle x: Double, _ y: Double, _ r: Double, _ body: () -> Void) {
        var rounded = Self.circle(x, y, r)
        gtk_snapshot_push_rounded_clip(snapshot, &rounded)
        body()
        gtk_snapshot_pop(snapshot)
    }

    func color(_ color: GdkRGBA, _ bounds: graphene_rect_t) {
        var color = color, bounds = bounds
        gtk_snapshot_append_color(snapshot, &color, &bounds)
    }

    func fill(circle x: Double, _ y: Double, _ r: Double, _ color: GdkRGBA) {
        clip(circle: x, y, r) { self.color(color, Self.rect(x - r, y - r, 2 * r, 2 * r)) }
    }

    /// A line of `width` just inside the circle.
    func ring(_ x: Double, _ y: Double, _ r: Double, width: Double, _ color: GdkRGBA) {
        var rounded = Self.circle(x, y, r)
        var widths = [Float](repeating: Float(width), count: 4), colors = [GdkRGBA](repeating: color, count: 4)
        gtk_snapshot_append_border(snapshot, &rounded, &widths, &colors)
    }

    func opacity(_ alpha: Double, _ body: () -> Void) {
        gtk_snapshot_push_opacity(snapshot, alpha)
        body()
        gtk_snapshot_pop(snapshot)
    }

    /// From `start` (a fraction of `radius`) out to the radius; the first colour also fills the middle.
    func radial(_ x: Double, _ y: Double, radius: Double, start: Double = 0, _ stops: [(Double, GdkRGBA)], in bounds: graphene_rect_t) {
        var bounds = bounds, center = graphene_point_t(x: Float(x), y: Float(y)), stops = Self.stops(stops)
        gtk_snapshot_append_radial_gradient(snapshot, &bounds, &center, Float(radius), Float(radius), Float(start), 1, &stops, gsize(stops.count))
    }

    func linear(from: (Double, Double), to: (Double, Double), _ stops: [(Double, GdkRGBA)], in bounds: graphene_rect_t) {
        var bounds = bounds, start = graphene_point_t(x: Float(from.0), y: Float(from.1)), end = graphene_point_t(x: Float(to.0), y: Float(to.1))
        var stops = Self.stops(stops)
        gtk_snapshot_append_linear_gradient(snapshot, &bounds, &start, &end, &stops, gsize(stops.count))
    }

    /// `angle` in degrees, 0 pointing right and turning clockwise (SwiftUI's AngularGradient).
    func conic(_ x: Double, _ y: Double, angle: Double, _ stops: [(Double, GdkRGBA)], in bounds: graphene_rect_t) {
        var bounds = bounds, center = graphene_point_t(x: Float(x), y: Float(y)), stops = Self.stops(stops)
        // GSK's 0 is the top.
        gtk_snapshot_append_conic_gradient(snapshot, &bounds, &center, Float(angle + 90), &stops, gsize(stops.count))
    }

    /// `mask`'s alpha cuts out `source`.
    func masked(_ mask: () -> Void, _ source: () -> Void) {
        gtk_snapshot_push_mask(snapshot, GSK_MASK_MODE_ALPHA)
        mask()
        gtk_snapshot_pop(snapshot)
        source()
        gtk_snapshot_pop(snapshot)
    }

    /// A small cairo drawing around (x, y), for shapes GSK has no node for.
    func cairo(x: Double, y: Double, size: Double, _ draw: (OpaquePointer, Double, Double) -> Void) {
        var bounds = Self.rect((x - size / 2).rounded(.down), (y - size / 2).rounded(.down), size.rounded(.up) + 1, size.rounded(.up) + 1)
        guard let cr = gtk_snapshot_append_cairo(snapshot, &bounds) else { return }
        draw(cr, x, y)
        cairo_destroy(cr)
    }
}

// MARK: - Pieces drawn with cairo

/// DeviceGlyph: phone and tablet as rounded slabs with a camera dot, the computer as an outlined laptop.
enum Glyph {
    enum Kind { case phone, tablet, laptop }

    /// Centred on (x, y); `size` is the longest side. Uses the current source colour.
    static func draw(_ cr: OpaquePointer, _ kind: Kind, size: Double, x: Double, y: Double, filled: Bool = false) {
        switch kind {
        case .phone: slab(cr, aspect: 0.64, size: size, x: x, y: y, filled: filled)
        case .tablet: slab(cr, aspect: 1 / 0.68, size: size, x: x, y: y, filled: filled)
        case .laptop: laptop(cr, size: size, x: x, y: y)
        }
    }

    private static func rounded(_ cr: OpaquePointer, _ x: Double, _ y: Double, _ w: Double, _ h: Double, _ r: Double) {
        cairo_new_sub_path(cr)
        cairo_arc(cr, x + w - r, y + r, r, -.pi / 2, 0)
        cairo_arc(cr, x + w - r, y + h - r, r, 0, .pi / 2)
        cairo_arc(cr, x + r, y + h - r, r, .pi / 2, .pi)
        cairo_arc(cr, x + r, y + r, r, .pi, 3 * .pi / 2)
        cairo_close_path(cr)
    }

    private static func slab(_ cr: OpaquePointer, aspect: Double, size: Double, x: Double, y: Double, filled: Bool) {
        let width = (aspect < 1 ? size * aspect : size).rounded()
        let height = (aspect < 1 ? size : size / aspect).rounded()
        let short = min(width, height)
        let line = max((short * 0.11).rounded(), 1)
        let corner = short * 0.22
        let dot = max((short * 0.16).rounded(), 2)
        let left = (x - width / 2).rounded(), top = (y - height / 2).rounded()
        let dotTop = filled ? (height * (aspect < 1 ? 0.1 : 0.17)).rounded() : line + max((short * 0.08).rounded(), 1)
        cairo_save(cr)
        if filled {
            rounded(cr, left, top, width, height, corner)
            cairo_new_sub_path(cr)
            cairo_arc(cr, left + width / 2, top + dotTop + dot / 2, dot / 2, 0, 2 * .pi)
            cairo_set_fill_rule(cr, CAIRO_FILL_RULE_EVEN_ODD)
            cairo_fill(cr)
        } else {
            rounded(cr, left + line / 2, top + line / 2, width - line, height - line, max(0, corner - line / 2))
            cairo_set_line_width(cr, line)
            cairo_stroke(cr)
            cairo_arc(cr, left + width / 2, top + dotTop + dot / 2, dot / 2, 0, 2 * .pi)
            cairo_fill(cr)
        }
        cairo_restore(cr)
    }

    /// Always outlined, as One UI draws it.
    private static func laptop(_ cr: OpaquePointer, size: Double, x: Double, y: Double) {
        let width = size.rounded()
        let line = max((size * 0.073).rounded(), 1)
        let gap = max((size * 0.089).rounded(), 1)
        let bar = max((size * 0.083).rounded(), 1)
        let screen = (size * 0.67).rounded()
        let corner = size * 0.19
        let height = screen + gap + bar
        let left = (x - width / 2).rounded(), top = (y - height / 2).rounded()
        cairo_save(cr)
        rounded(cr, left + line / 2, top + line / 2, width - line, screen - line, max(0, corner - line / 2))
        cairo_set_line_width(cr, line)
        cairo_stroke(cr)
        rounded(cr, left, top + screen + gap, width, bar, bar / 2)
        cairo_fill(cr)
        cairo_restore(cr)
    }
}

/// The Mac's Orb and Bubble.
enum Orb {
    static func draw(_ snap: Snap, x: Double, y: Double, size: Double, glow: Double, time t: Double) {
        let r = size / 2
        // Halo.
        let haloEnd = size * (0.78 + 0.25 * glow)
        snap.opacity(0.35 + 0.65 * glow) {
            snap.clip(circle: x, y, size * 1.1) {
                snap.radial(x, y, radius: haloEnd, start: size * 0.42 / haloEnd, [
                    (0, Snap.rgba(0.3, 0.42, 1, 0.75)), (0.5, Snap.rgba(0.45, 0.3, 0.95, 0.25)), (1, Snap.rgba(0.45, 0.3, 0.95, 0)),
                ], in: Snap.rect(x - size * 1.1, y - size * 1.1, size * 2.2, size * 2.2))
            }
        }
        // Body.
        snap.fill(circle: x, y, r, Snap.rgba(0.03, 0.03, 0.06))
        let box = Snap.rect(x - r, y - r, size, size)
        snap.clip(circle: x, y, r) {
            // Light circling the rim, faded towards the middle.
            snap.masked({
                snap.radial(x, y, radius: r, start: 0.5, [(0, Snap.rgba(0, 0, 0, 0)), (1, Snap.rgba(0, 0, 0, 1))], in: box)
            }, {
                snap.conic(x, y, angle: (t * 36).truncatingRemainder(dividingBy: 360), [
                    (0, Snap.rgba(0.22, 0.42, 1)), (0.18, Snap.rgba(0.5, 0.35, 0.98)), (0.42, Snap.rgba(0.5, 0.35, 0.98, 0)),
                    (0.62, Snap.rgba(0.42, 0.3, 0.9, 0)), (0.82, Snap.rgba(0.42, 0.3, 0.9, 0.7)), (1, Snap.rgba(0.22, 0.42, 1)),
                ], in: box)
            })
            // Soft shade towards the top left.
            snap.linear(from: (x - r, y - r), to: (x, y), [(0, Snap.rgba(0, 0, 0, 0.55)), (1, Snap.rgba(0, 0, 0, 0))], in: box)
        }
        snap.ring(x, y, r, width: 1, Snap.rgba(1, 1, 1, 0.08))
    }

    /// The frosted sphere that opens around the orb while a device is dragged.
    static func bubble(_ snap: Snap, x: Double, y: Double, radius: Double, lit: Bool, opacity: Double) {
        snap.clip(circle: x, y, radius) {
            snap.radial(x, y, radius: radius, [
                (0.25, Snap.rgba(0.3, 0.45, 1, (lit ? 0.55 : 0.42) * opacity)),
                (0.6, Snap.rgba(0.4, 0.45, 0.85, (lit ? 0.22 : 0.15) * opacity)),
                (1, Snap.rgba(1, 1, 1, (lit ? 0.13 : 0.09) * opacity)),
            ], in: Snap.rect(x - radius, y - radius, 2 * radius, 2 * radius))
        }
        snap.ring(x, y, radius, width: 1, Snap.rgba(1, 1, 1, (lit ? 0.22 : 0.1) * opacity))
    }
}

/// The Mac's ParticleField: specks drifting in towards the orb, gathering into the bubble while it is open.
enum Particles {
    private struct Particle { var angle, start, period, phase, size, twinkle: Double }

    private static let all: [Particle] = {
        var seed: UInt64 = 0x2545F4914F6CDD1D
        func next() -> Double {
            seed = seed &* 6364136223846793005 &+ 1442695040888963407
            return Double(seed >> 11) / Double(1 << 53)
        }
        return (0..<150).map { _ in
            let big = next() < 0.18
            return Particle(angle: next() * 2 * .pi, start: 0.55 + next() * 0.45, period: 14 + next() * 16,
                            phase: next(), size: big ? 2.6 + next() * 1.0 : 1.1 + next() * 1.1, twinkle: next() * 2 * .pi)
        }
    }()

    static func draw(_ snap: Snap, center: (x: Double, y: Double), width: Double, height: Double,
                     orbRadius: Double, gatherRadius: Double, gather: Double, time t: Double) {
        let open = min(width, height * 1.6) * 0.5
        let outer = open + (gatherRadius * 0.9 - open) * gather
        let squash = 0.82 + 0.18 * gather
        let inner = orbRadius * 0.95
        for particle in all {
            let progress = (t / particle.period + particle.phase).truncatingRemainder(dividingBy: 1)
            let eased = pow(progress, 1.6)
            let startRadius = inner + (outer - inner) * particle.start
            let radius = startRadius + (inner - startRadius) * eased
            let swirl = particle.angle + eased * 0.35
            let fadeIn = min(1, progress / 0.12)
            let fadeOut = min(1, (radius - inner) / 40)
            let twinkle = 0.7 + 0.3 * sin(t * 2.2 + particle.twinkle)
            let opacity = fadeIn * fadeOut * twinkle * 0.85
            guard opacity > 0.01 else { continue }
            let dot = particle.size * (0.6 + 0.4 * fadeOut)
            snap.fill(circle: center.x + cos(swirl) * radius, center.y + sin(swirl) * radius * squash, dot / 2,
                      Snap.rgba(1, 1, 1, min(1, opacity)))
        }
    }
}

/// The desktop picture, heavily blurred and darkened (the Mac's WallpaperBackground), or a dark gradient.
struct Wallpaper {
    let texture: OpaquePointer
    /// Average luminance, 0…1.
    let luminance: Double
    /// How bright the dimmed picture ends up, whatever it was.
    static let targetLuminance = 0.13

    /// GALAXY_CONNECT_WALLPAPER, else KDE Plasma's or GNOME's desktop picture.
    static func path() -> String? {
        let environment = ProcessInfo.processInfo.environment
        if let override = environment["GALAXY_CONNECT_WALLPAPER"] { return override == "none" ? nil : override }
        let config = (environment["XDG_CONFIG_HOME"] ?? NSHomeDirectory() + "/.config") + "/plasma-org.kde.plasma.desktop-appletsrc"
        if let text = try? String(contentsOfFile: config, encoding: .utf8) {
            var inImage = false
            for line in text.split(separator: "\n") {
                if line.hasPrefix("[") { inImage = line.hasSuffix("[Wallpaper][org.kde.image][General]") }
                else if inImage, line.hasPrefix("Image=") { return picture(String(line.dropFirst(6))) }
            }
        }
        // GNOME: only when its schema is installed (g_settings_new aborts otherwise).
        let schemas = g_settings_schema_source_get_default()
        if let schemas, let schema = g_settings_schema_source_lookup(schemas, "org.gnome.desktop.background", 1) {
            g_settings_schema_unref(schema)
            let settings = g_settings_new("org.gnome.desktop.background")
            defer { g_object_unref(settings.map(UnsafeMutableRawPointer.init)) }
            let key = gc_prefers_dark() != 0 ? "picture-uri-dark" : "picture-uri"
            if let value = g_settings_get_string(settings, key) {
                defer { g_free(value) }
                let uri = String(cString: value)
                if !uri.isEmpty { return picture(uri) }
            }
        }
        return nil
    }

    /// A file URI or path; a KDE wallpaper package (a folder) gives its first image.
    private static func picture(_ value: String) -> String {
        var path = value.hasPrefix("file://") ? (URL(string: value)?.path ?? value) : value
        var isFolder: ObjCBool = false
        if FileManager.default.fileExists(atPath: path, isDirectory: &isFolder), isFolder.boolValue {
            let images = path + "/contents/images"
            if let first = (try? FileManager.default.contentsOfDirectory(atPath: images))?.sorted().last { path = images + "/" + first }
        }
        return path
    }

    /// A tiny copy, desaturated and blurred: scaled up it is as soft as the Mac's 40 pt blur, and cheap.
    init?(path: String) {
        guard let pixbuf = gdk_pixbuf_new_from_file_at_scale(path, 96, 96, 1, nil) else { return nil }
        defer { g_object_unref(UnsafeMutableRawPointer(pixbuf)) }
        let width = Int(gdk_pixbuf_get_width(pixbuf)), height = Int(gdk_pixbuf_get_height(pixbuf))
        let channels = Int(gdk_pixbuf_get_n_channels(pixbuf)), rowstride = Int(gdk_pixbuf_get_rowstride(pixbuf))
        guard width > 0, height > 0, let source = gdk_pixbuf_get_pixels(pixbuf) else { return nil }
        var rgb = [Double](repeating: 0, count: width * height * 3)
        var total = 0.0
        for row in 0..<height {
            for column in 0..<width {
                let pixel = source + row * rowstride + column * channels
                let r = Double(pixel[0]) / 255, g = Double(pixel[1]) / 255, b = Double(pixel[2]) / 255
                let luma = 0.2126 * r + 0.7152 * g + 0.0722 * b
                total += luma
                // Saturation 0.45, as on the Mac.
                let index = (row * width + column) * 3
                rgb[index] = luma + (r - luma) * 0.45
                rgb[index + 1] = luma + (g - luma) * 0.45
                rgb[index + 2] = luma + (b - luma) * 0.45
            }
        }
        luminance = total / Double(width * height)
        for _ in 0..<3 { Self.boxBlur(&rgb, width: width, height: height, radius: 3) }
        let bytes = rgb.map { UInt8(min(255, max(0, $0 * 255))) }
        let data = bytes.withUnsafeBytes { g_bytes_new($0.baseAddress, gsize($0.count)) }
        defer { g_bytes_unref(data) }
        texture = gdk_memory_texture_new(Int32(width), Int32(height), GDK_MEMORY_R8G8B8, data, gsize(width * 3))
    }

    /// One horizontal and one vertical pass of a box blur, edges clamped.
    private static func boxBlur(_ rgb: inout [Double], width: Int, height: Int, radius: Int) {
        var out = rgb
        for (count, other, step, line) in [(width, height, 1, width), (height, width, width, 1)] {
            for o in 0..<other {
                for i in 0..<count {
                    var sum = (0.0, 0.0, 0.0)
                    for k in -radius...radius {
                        let index = (o * line + min(count - 1, max(0, i + k)) * step) * 3
                        sum = (sum.0 + rgb[index], sum.1 + rgb[index + 1], sum.2 + rgb[index + 2])
                    }
                    let index = (o * line + i * step) * 3, n = Double(2 * radius + 1)
                    out[index] = sum.0 / n; out[index + 1] = sum.1 / n; out[index + 2] = sum.2 / n
                }
            }
            rgb = out
        }
    }

    static func drawBackground(_ snap: Snap, _ wallpaper: Wallpaper?, width: Double, height: Double) {
        let all = Snap.rect(0, 0, width, height)
        snap.linear(from: (0, 0), to: (0, height), [(0, Snap.rgba(0.2, 0.17, 0.2)), (1, Snap.rgba(0.07, 0.08, 0.11))], in: all)
        var dim = 0.38
        if let wallpaper {
            let w = Double(gdk_texture_get_width(wallpaper.texture)), h = Double(gdk_texture_get_height(wallpaper.texture))
            let scale = max(width / w, height / h)
            var bounds = Snap.rect((width - w * scale) / 2, (height - h * scale) / 2, w * scale, h * scale)
            gtk_snapshot_append_scaled_texture(snap.snapshot, wallpaper.texture, GSK_SCALING_FILTER_LINEAR, &bounds)
            dim = min(0.88, max(0.3, 1 - targetLuminance / max(wallpaper.luminance, 0.01)))
        }
        snap.color(Snap.rgba(0, 0, 0, dim), all)
        // A darker middle, so the orb's glow and the text always stand out.
        snap.radial(width / 2, height / 2, radius: 520, [(0, Snap.rgba(0, 0, 0, 0.35)), (1, Snap.rgba(0, 0, 0, 0))], in: all)
    }
}

// MARK: - Around the hub

/// The hub's ⓘ: how the hub works, in a popover.
func hubInfoButton() -> Widget {
    func tip(_ symbol: String, _ text: String) -> Widget {
        hbox(spacing: 10, [icon(symbol, size: 14, "tipicon").align(v: GTK_ALIGN_START), label(text, "tiptext", wrap: true).expand(h: true)])
    }
    let content = vbox(spacing: 10, [
        label("Come funziona", "tiptitle"),
        tip("input-mouse-symbolic", "Trascina un dispositivo sul cerchio per avviare Multi Control."),
        tip("input-touchpad-symbolic", "Fai clic su un dispositivo per vedere tutte le sue funzioni."),
        tip("view-fullscreen-symbolic", "Sposta un dispositivo collegato dentro il cerchio per cambiargli posto."),
        tip("window-close-symbolic", "Trascinalo fuori dal cerchio per scollegarlo."),
    ]).size(width: 300).margins(top: 16, bottom: 16, start: 16, end: 16)
    let popover = gtk_popover_new()!
    gtk_popover_set_child(cast(popover), content)
    let button = gtk_menu_button_new()!
    gtk_menu_button_set_child(cast(button), label("i", "hubinfolabel").align(h: GTK_ALIGN_CENTER))
    gtk_menu_button_set_popover(cast(button), popover)
    return button.css("hubinfo").tooltip("Come funziona").align(v: GTK_ALIGN_CENTER)
}

let autoHotspotHint = "Per vedere la batteria attiva \"Hotspot automatico\" sul telefono: Impostazioni > Connessioni > Hotspot mobile e tethering > Hotspot mobile. La modalità aereo lo disattiva."

/// The Mac's battery symbol: an outline filled to `percent`, red at 20% or less.
func batteryGlyph(_ percent: Int) -> Widget {
    drawing(width: 20, height: 10) { cr, _, _ in
        cairo_set_line_width(cr, 1)
        cairo_rectangle(cr, 0.5, 0.5, 16, 9)
        cairo_set_source_rgba(cr, 1, 1, 1, 0.45)
        cairo_stroke(cr)
        cairo_rectangle(cr, 17.5, 3, 1.5, 4) // the nub
        cairo_fill(cr)
        if percent <= 20 { cairo_set_source_rgb(cr, 1, 0.42, 0.4) } else { cairo_set_source_rgba(cr, 1, 1, 1, 0.85) }
        cairo_rectangle(cr, 2, 2, 13 * Double(min(max(percent, 0), 100)) / 100, 6)
        cairo_fill(cr)
    }
}

/// A device's panel (the Mac's DeviceSheet): the computer and the device, then every feature
/// for it. Only the hotspot runs on Linux yet: the others are shown switched off.
func deviceSheet(_ store: Store, _ peer: AccountProfile.Peer, close: @escaping () -> Void) -> Widget {
    let tablet = ["tablet", "tab"].contains(peer.deviceType?.lowercased() ?? "")
    let linked = store.linkedDevice?.address == peer.address
    func miniOrb(_ kind: Glyph.Kind) -> Widget {
        drawing(width: 48, height: 48) { cr, width, height in
            let gradient = cairo_pattern_create_linear(0, 0, width, height)!
            cairo_pattern_add_color_stop_rgb(gradient, 0.35, 0.03, 0.03, 0.07)
            cairo_pattern_add_color_stop_rgb(gradient, 1, 0.22, 0.42, 1)
            cairo_arc(cr, width / 2, height / 2, 24, 0, 2 * .pi)
            cairo_set_source(cr, gradient)
            cairo_fill(cr)
            cairo_pattern_destroy(gradient)
            cairo_set_source_rgb(cr, 1, 1, 1)
            Glyph.draw(cr, kind, size: 18, x: width / 2, y: height / 2, filled: true)
        }
    }
    let status = linked ? "Connesso" : (store.link?.target.address == peer.address ? "Cerco…" : "Non connesso")
    // Wi-Fi-only tablets never answer the status request, whatever their settings.
    let batteryHint = linked && !tablet && store.battery == nil && store.batteryNeedsAutoHotspot
        ? label(autoHotspotHint, "rowdetail", wrap: true)
        : nil
    batteryHint.map { gtk_label_set_xalign(cast($0), 0.5); gtk_label_set_justify(cast($0), GTK_JUSTIFY_CENTER) }
    let header = vbox(spacing: 10, [
        hbox(spacing: 10, [miniOrb(.laptop), icon("view-more-horizontal-symbolic", size: 14, "muted").align(v: GTK_ALIGN_CENTER),
                           miniOrb(tablet ? .tablet : .phone)]).align(h: GTK_ALIGN_CENTER),
        label(peer.name, "sheettitle").align(h: GTK_ALIGN_CENTER),
        label([peer.model, status, linked ? store.battery.map { "Batteria \($0)%" } : nil].compactMap { $0 }.joined(separator: " · "), "rowdetail").align(h: GTK_ALIGN_CENTER),
        batteryHint,
    ])
    /// Without `action`, greyed out: not on Linux yet.
    func feature(_ symbol: String, _ title: String, _ detail: String, isOn: Bool = false, action: ((Bool) -> Void)? = nil) -> Widget {
        let control = toggle(isOn) { action?($0) }.sensitive(action != nil)
        let row = hbox(spacing: 14, [
            icon(symbol, size: 15, "muted").size(width: 22),
            vbox(spacing: 2, [label(title, "rowtitle"), label(detail, "rowdetail", wrap: true)]).expand(h: true).align(v: GTK_ALIGN_CENTER),
            vbox().css("featurerule").size(width: 1, height: 26).align(v: GTK_ALIGN_CENTER),
            control,
        ]).css("row")
        if action == nil { gtk_widget_set_opacity(row, 0.55) }
        return row
    }
    let hotspot: (detail: String, on: Bool) = switch store.hotspot {
    case .idle: ("Usa la connessione di \(peer.name), senza password", false)
    case .requesting: ("Chiedo a \(peer.name) di accendere l'hotspot…", true)
    case .joining(let ssid): ("Collegamento a \(ssid)…", true)
    case .joined(let ssid, _): ("Collegato a \(ssid)", true)
    case .failed(let reason): (reason, false)
    }
    let body: [Widget?]
    if linked {
        var rows = [
            feature("input-mouse-symbolic", "Multi Control", "Condividi tastiera e mouse"),
            feature("drive-harddisk-symbolic", "Condivisione archiviazione", "Accedi ai file di \(peer.name) dal file manager"),
        ]
        if tablet {
            rows.append(feature("video-display-symbolic", "Secondo schermo", "Collega \(peer.name) al computer con un cavo USB per usarlo come schermo"))
        } else {
            rows += [
                feature("camera-web-symbolic", "Condivisione fotocamera", "Usa la fotocamera di \(peer.name) come webcam"),
                feature("network-wireless-hotspot-symbolic", "Hotspot", hotspot.detail, isOn: hotspot.on) { on in
                    on ? store.connectToHotspot() : store.disconnectHotspot()
                },
            ]
            let mediaOn = store.mediaOn(peer)
            rows.append(feature("audio-x-generic-symbolic", "Controllo multimediale",
                                mediaOn ? "Anche nell'area di notifica e nei controlli multimediali del desktop. Da qui cambi il volume; play, pausa e cambio brano arriveranno con Multi Control."
                                        : "Vedi cosa suona su \(peer.name) e controllalo dal computer",
                                isOn: mediaOn) { store.setMedia($0, for: peer) })
            if mediaOn { rows.append(nowPlaying(store, peer).css("row")) }
        }
        body = [vbox(rows).css("settingsgroup"), label("Le funzioni in grigio non sono ancora disponibili su Linux.", "note", wrap: true)]
    } else {
        body = [vbox([vbox(spacing: 2, [label("Non raggiungibile", "rowtitle"),
                                        label("Accendi il Bluetooth sul dispositivo e tienilo vicino al computer: si collega da solo.", "rowdetail", wrap: true)])
                        .css("row")]).css("settingsgroup")]
    }
    let done = button("Fatto", "sheetdone", action: close).size(width: 160, height: 36).align(h: GTK_ALIGN_CENTER)
    let card = vbox(spacing: 18, [header] + body + [done]).css("sheet").size(width: 460).align(h: GTK_ALIGN_CENTER, v: GTK_ALIGN_START)
    // The dimmed window behind takes the clicks, as under a Mac sheet.
    let scrim = vbox([card]).css("scrim").expand(h: true, v: true)
    shortcut(scrim, "Escape", close)
    return scrim
}
