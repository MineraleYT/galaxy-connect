import SwiftUI
import GalaxyCore
import AppKit

/// The account's phones and tablets, laid out like One UI's device hub: this Mac
/// is an orb in a field of drifting particles, the devices wait in a tray, and
/// dragging one onto the orb starts Multi Control with it. A device is drawn
/// docked to the Mac only while the Mac is really using it (Multi Control, its
/// files, second screen). Its panel holds every switch for that device.
struct DevicesPage: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model
        if model.devices.isEmpty {
            NoDeviceView()
        } else {
            // Fills the whole page, edge to edge, like the full-screen One UI hub.
            DeviceHub()
                .sheet(item: Binding(
                    get: { model.devices.first { $0.id == model.presentedDeviceID } },
                    set: { model.presentedDeviceID = $0?.id }
                )) { device in
                    DeviceSheet(deviceID: device.id)
                        .environment(model)
                }
        }
    }
}

// MARK: Hub

private struct DeviceHub: View {
    @Environment(AppModel.self) private var model
    /// A device being dragged, in hub coordinates.
    @State private var drag: (id: String, location: CGPoint)?
    /// The sky's frame in hub coordinates; its centre is the orb's centre.
    @State private var sky: CGRect = .zero
    /// The device just dropped: drawn docked (connecting) until Multi Control
    /// answers, then its panel opens.
    @State private var pendingID: String?
    /// Where each docked device sits, as an offset from the orb's centre. As on
    /// the phone, a device docks in the direction it was dropped in.
    @State private var spots: [String: CGSize] = [:]
    /// A docked device dragged out of the bubble, waiting for confirmation.
    @State private var releasing: Device?
    @State private var message = HubMessage()
    /// Bumped with every drop on the orb, so a late timer from an earlier try does nothing.
    @State private var attempt = 0
    @State private var flare = Date.distantPast
    /// When the bubble last opened or closed (the particles gather into it).
    @State private var bubbleChange = Date.distantPast

    static let geometry = HubGeometry(orbSize: 124, deviceSize: 50, gap: 26)
    static let space = "hub"

    @AppStorage(Prefs.deviceName) private var customName = ""
    private var macName: String { customName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? MacName.system : customName }
    private var docked: [Device] { model.devices.filter { model.session(with: $0) != .none || $0.id == pendingID } }
    private var waiting: [Device] { model.devices.filter { model.session(with: $0) == .none && $0.id != pendingID } }
    private var bubbleOpen: Bool { drag != nil }
    /// Where the dragged device is, as an offset from the orb's centre.
    private var dragOffset: CGSize? { drag.map { HubGeometry.offset(of: $0.location, in: sky) } }
    /// Whether the dragged device is over the bubble: letting go there connects
    /// it (or keeps it docked); outside, a docked device is let go.
    private var overBubble: Bool { dragOffset.map(Self.geometry.isOverBubble) ?? false }

    private var draggingWaiting: Bool { drag.map { id in waiting.contains { $0.id == id.id } } ?? false }

    var body: some View {
        VStack(spacing: 0) {
            ZStack {
                ParticleField(orbRadius: Self.geometry.orbSize / 2, gatherRadius: Self.geometry.bubbleSize / 2,
                              gathered: bubbleOpen, since: bubbleChange, flare: flare)

                // Opens out of the orb as a device is picked up, like on the phone.
                Bubble(size: Self.geometry.bubbleSize, lit: overBubble)
                    .frame(width: Self.geometry.bubbleSize, height: Self.geometry.bubbleSize)
                    .opacity(bubbleOpen ? 1 : 0)
                    .scaleEffect(bubbleOpen ? (overBubble && draggingWaiting ? 1.03 : 1) : Self.geometry.orbSize / Self.geometry.bubbleSize)

                Orb(size: Self.geometry.orbSize, kind: .pc, glow: overBubble ? 1 : (bubbleOpen ? 0.8 : 0.55), flare: flare)

                DockedLayer(devices: docked, spots: spots, landingID: pendingID, heldID: drag?.id, heldOffset: dragOffset) { device in
                    model.presentedDeviceID = device.id
                } moved: { device, location in
                    pickUp(device, at: location)
                } ended: { device in
                    dockedDropped(device)
                } release: { device in
                    releasing = device
                }

                Text(macName)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(.white)
                    .shadow(color: .black.opacity(0.4), radius: 4)
                    .offset(y: Self.geometry.orbSize / 2 + 22)
                    .opacity(docked.isEmpty ? 1 : 0)
            }
            .frame(maxWidth: .infinity, minHeight: 360, maxHeight: .infinity)
            .onGeometryChange(for: CGRect.self) { $0.frame(in: .named(Self.space)) } action: { sky = $0 }

            HubHint(text: hint)
                .padding(.horizontal, 24)
                .padding(.bottom, 14)

            Tray(devices: waiting, all: model.devices, dragging: drag?.id) { device in
                model.presentedDeviceID = device.id
            } moved: { device, location in
                pickUp(device, at: location)
            } dropped: { device in
                trayDropped(device)
            } connect: { device in
                connectFromTray(device)
            }
            .padding(.horizontal, 12)
            .padding(.bottom, 12)
        }
        // A device from the tray follows the pointer while it is dragged.
        .overlay(alignment: .topLeading) {
            if let drag, let device = waiting.first(where: { $0.id == drag.id }) {
                DeviceGlyph(kind: device.kind, size: 22)
                    .foregroundStyle(.white)
                    .frame(width: 54, height: 54)
                    .background(Circle().fill(Color(white: overBubble ? 0.24 : 0.2)))
                    .overlay(Circle().strokeBorder(.white.opacity(overBubble ? 0.4 : 0.12)))
                    .shadow(color: .black.opacity(0.35), radius: 10, y: 4)
                    .position(drag.location)
                    .allowsHitTesting(false)
                    // Dropped on the orb it becomes the docked device in place.
                    .transition(.identity)
            }
        }
        .coordinateSpace(.named(Self.space))
        .background { WallpaperBackground() }
        // Follows the window's own rounded corners, a margin inside them.
        .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).strokeBorder(.white.opacity(0.08)))
        .environment(\.colorScheme, .dark)
        .animation(.spring(duration: 0.5, bounce: 0.25), value: docked.map(\.id))
        .animation(.spring(duration: 0.45, bounce: 0.2), value: bubbleOpen)
        .animation(.spring(duration: 0.3, bounce: 0.2), value: overBubble)
        .onChange(of: bubbleOpen) { bubbleChange = .now }
        .onChange(of: docked.map(\.id), initial: true) { _, ids in placeNewcomers(ids) }
        .onChange(of: model.multiControl) { _, state in follow(state) }
        .alert(Text(releasing.map { String(localized: "Disconnettere \($0.name)?") } ?? ""),
               isPresented: Binding(get: { releasing != nil }, set: { if !$0 { releasing = nil } }),
               presenting: releasing) { device in
            Button("Annulla", role: .cancel) {}
            Button("Disconnetti", role: .destructive) {
                model.disconnectAll(from: device)
                message.show(String(localized: "\(device.name) scollegato"), for: 3)
            }
        } message: { _ in
            Text("Multi Control e le altre funzioni in uso con questo dispositivo non saranno più disponibili.")
        }
    }

    private var hint: String {
        if draggingWaiting { return String(localized: "Verrà avviato Multi Control.") }
        if drag != nil {
            return overBubble ? String(localized: "Trascinalo fuori dal cerchio per scollegarlo.") : String(localized: "Rilascia per scollegarlo.")
        }
        if let text = message.text { return text }
        return String(localized: "Trascina un dispositivo sul cerchio per connetterlo.")
    }

    // MARK: Dragging

    private func pickUp(_ device: Device, at location: CGPoint) {
        if drag?.id != device.id {
            withAnimation(.spring(duration: 0.3, bounce: 0.15)) { drag = (device.id, location) }
        }
        drag = (device.id, location)
    }

    /// Dropped on the bubble, a device lands right where it was let go (already
    /// showing that it is connecting) and glides to its place by the orb.
    private func trayDropped(_ device: Device) {
        guard drag?.id == device.id, let landing = dragOffset else { return }
        let inside = overBubble
        guard inside, device.connected else {
            withAnimation(.spring(duration: 0.35, bounce: 0.2)) { drag = nil }
            if inside { message.show(String(localized: "\(device.name) non è raggiungibile."), for: 3) }
            return
        }
        spots[device.id] = landing
        drag = nil
        connect(device)
        DispatchQueue.main.async {
            withAnimation(.spring(duration: 0.6, bounce: 0.22)) {
                spots[device.id] = place(device.id, near: landing.angle)
            }
        }
    }

    /// What dropping a device on the orb does, for VoiceOver's Connetti action: it docks
    /// down and to the left of the orb (`placeNewcomers`), as a device connected from its panel.
    private func connectFromTray(_ device: Device) {
        guard device.connected else {
            message.show(String(localized: "\(device.name) non è raggiungibile."), for: 3)
            return
        }
        connect(device)
    }

    /// Let go inside the bubble, a docked device moves to that side of the orb;
    /// outside, it springs back and asks before disconnecting.
    private func dockedDropped(_ device: Device) {
        guard drag?.id == device.id, let at = dragOffset else { return }
        let inside = overBubble
        withAnimation(.spring(duration: 0.45, bounce: 0.25)) {
            if inside { spots[device.id] = place(device.id, near: at.angle) }
            drag = nil
        }
        if !inside { releasing = device }
    }

    // MARK: Docking places

    /// The place by the orb closest to `angle` that keeps clear of the other docked devices.
    private func place(_ id: String, near angle: Double) -> CGSize {
        Self.geometry.dock(near: angle, clearOf: docked.filter { $0.id != id }.compactMap { spots[$0.id] })
    }

    /// Devices docked from elsewhere (their panel, the menu) go down and to the
    /// left of the orb, like the phone's first device; places of devices that
    /// left are forgotten.
    private func placeNewcomers(_ ids: [String]) {
        for id in spots.keys where !ids.contains(id) { spots[id] = nil }
        for id in ids where spots[id] == nil { spots[id] = place(id, near: .pi * 0.75) }
    }

    // MARK: Connecting

    /// Dropping a device starts Multi Control with it, as on Galaxy devices.
    private func connect(_ device: Device) {
        attempt += 1
        let thisAttempt = attempt
        pendingID = device.id
        message.show(String(localized: "Mi collego a \(device.name)…"))
        model.connectMultiControl(on: device)
        // Never leave a device hanging by the orb if no answer comes. Only for this try:
        // dropping the same device again starts a new 30 s wait.
        Task {
            try? await Task.sleep(for: .seconds(30))
            if attempt == thisAttempt, pendingID == device.id, model.session(with: device) == .none {
                withAnimation(.spring(duration: 0.45, bounce: 0.2)) { pendingID = nil }
                message.show(nil)
            }
        }
    }

    private func follow(_ state: MultiControlController.State) {
        guard let id = pendingID else { return }
        switch state {
        case .ready, .controlling:
            guard model.multiControlDeviceID == id else { return }
            pendingID = nil
            flare = .now
            message.show(String(localized: "Multi Control attivato"), for: 3.5)
            let thisAttempt = attempt
            Task {
                try? await Task.sleep(for: .seconds(1.4))
                // Only if nothing changed meanwhile: still on the hub, still connected to
                // this device, no other try started and no panel opened by hand.
                let live = model.multiControl == .ready || model.multiControl == .controlling
                guard attempt == thisAttempt, live, model.multiControlDeviceID == id,
                      model.page == .devices, model.presentedDeviceID == nil else { return }
                model.presentedDeviceID = id
            }
        case .failed(let reason):
            // Back to the tray.
            withAnimation(.spring(duration: 0.45, bounce: 0.2)) { pendingID = nil }
            message.show(reason, for: 4)
        default:
            break
        }
    }
}

/// A hub's sizes, and where its docked devices go. Places are offsets from the orb's centre.
struct HubGeometry {
    let orbSize: CGFloat
    let deviceSize: CGFloat
    /// Between the orb's rim and a docked device's.
    let gap: CGFloat
    var bubbleSize: CGFloat { orbSize * 2.8 }

    /// The orb is in the middle of the sky.
    static func offset(of point: CGPoint, in sky: CGRect) -> CGSize { CGSize(width: point.x - sky.midX, height: point.y - sky.midY) }

    func isOverBubble(_ offset: CGSize) -> Bool { hypot(offset.width, offset.height) < bubbleSize / 2 }

    /// The place by the orb closest to the direction `wanted` that keeps clear of the `others`.
    func dock(near wanted: Double, clearOf others: [CGSize]) -> CGSize {
        let clearance = 0.8   // ≈ 46°, enough for two devices side by side
        let tries = (0..<13).flatMap { [wanted + Double($0) * 0.25, wanted - Double($0) * 0.25] }
        let angle = tries.first { angle in
            others.allSatisfy { abs(remainder(angle - $0.angle, 2 * .pi)) >= clearance }
        } ?? wanted
        let distance = orbSize / 2 + deviceSize / 2 + gap
        return CGSize(width: cos(angle) * distance, height: sin(angle) * distance)
    }
}

extension CGSize {
    /// The direction this offset points in.
    var angle: Double { atan2(height, width) }
}

/// What a hub says under the orb instead of its hint.
@MainActor @Observable final class HubMessage {
    private(set) var text: String?
    @ObservationIgnored private let clearing = LatestTask()

    /// Clears the text after `seconds`, unless another message replaced it meanwhile
    /// (even with the same text, like a second "Multi Control attivato").
    func show(_ text: String?, for seconds: Double? = nil) {
        self.text = text
        clearing.cancel()
        guard let seconds else { return }
        clearing.run { isCurrent in
            try? await Task.sleep(for: .seconds(seconds))
            if isCurrent() { self.text = nil }
        }
    }
}

/// The line under the orb. A longer one grows upwards over the sky: the orb and the tray stay where they are.
struct HubHint: View {
    let text: String

    var body: some View {
        Text(verbatim: " ")
            .accessibilityHidden(true)
            .frame(maxWidth: .infinity)
            .overlay(alignment: .bottom) {
                Text(verbatim: text)
                    .foregroundStyle(.white.opacity(0.85))
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .contentTransition(.opacity)
                    .animation(.easeInOut(duration: 0.25), value: text)
            }
            .font(.system(size: 13))
    }
}

/// ⓘ: how the hub works, in a popover. It sits in the hub's top-right corner, level
/// with the title bubble and drawn the same way.
struct HubInfoButton: View {
    @State private var shown = false
    @State private var hovering = false

    var body: some View {
        Button { shown.toggle() } label: {
            Image(systemName: "info")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(hovering ? Theme.foreground : Theme.mutedForeground)
                .frame(width: TitleBarMetrics.controlSize, height: TitleBarMetrics.controlSize)
                .background {
                    Circle()
                        .fill(.regularMaterial)
                        .overlay(Circle().strokeBorder(Theme.foreground.opacity(0.08)))
                }
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help("Come funziona")
        .accessibilityLabel(Text("Come funziona"))
            .popover(isPresented: $shown, arrowEdge: .bottom) {
                VStack(alignment: .leading, spacing: 10) {
                    Text("Come funziona").font(.system(size: 13, weight: .semibold))
                    tip("hand.draw", "Trascina un dispositivo sul cerchio per avviare Multi Control.")
                    tip("cursorarrow.click", "Fai clic su un dispositivo per vedere tutte le sue funzioni.")
                    tip("arrow.up.and.down.and.arrow.left.and.right", "Sposta un dispositivo collegato dentro il cerchio per cambiargli posto.")
                    tip("xmark.circle", "Trascinalo fuori dal cerchio per scollegarlo.")
                }
                .padding(16)
                .frame(width: 300, alignment: .leading)
            }
    }

    private func tip(_ symbol: String, _ text: LocalizedStringKey) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Image(systemName: symbol).frame(width: 18).foregroundStyle(.secondary)
            Text(text).font(.system(size: 12)).fixedSize(horizontal: false, vertical: true)
        }
    }
}

/// Click to open a device, drag it to move it. One drag gesture does both: a
/// tap gesture next to a drag on the same view wins the click on macOS and the
/// drag never starts, so a press that barely moves counts as the click instead.
///
/// Dragging needs a pointer, so the view also works as a button: it takes keyboard
/// focus (with keyboard navigation on), Space or Return does what a click does, and
/// VoiceOver sees a button whose action is the click. Whatever the drag does is
/// offered as named accessibility actions where the view is used.
struct DragOrTap: ViewModifier {
    /// The coordinate space `moved` reports locations in.
    let space: String
    let tap: () -> Void
    let moved: (CGPoint) -> Void
    let ended: () -> Void
    @State private var dragging = false

    func body(content: Content) -> some View {
        content
            .gesture(
                DragGesture(minimumDistance: 0, coordinateSpace: .named(space))
                    .onChanged { value in
                        if !dragging, hypot(value.translation.width, value.translation.height) < 4 { return }
                        dragging = true
                        moved(value.location)
                    }
                    .onEnded { _ in
                        if dragging { ended() } else { tap() }
                        dragging = false
                    }
            )
            .focusable(interactions: .activate)
            .onKeyPress(keys: [.space, .return]) { _ in
                tap()
                return .handled
            }
            .accessibilityAddTraits(.isButton)
            .accessibilityAction { tap() }
    }
}

extension View {
    func dragOrTap(in space: String, tap: @escaping () -> Void, moved: @escaping (CGPoint) -> Void, ended: @escaping () -> Void) -> some View {
        modifier(DragOrTap(space: space, tap: tap, moved: moved, ended: ended))
    }
}

// MARK: Orb

/// A dark sphere whose rim is lit blue and violet by a light that slowly circles it.
struct Orb: View {
    let size: CGFloat
    let kind: Device.Kind
    /// 0…1: how strongly it glows (a drag over the hub raises it).
    var glow: Double = 0.55
    var flare: Date = .distantPast
    @Environment(\.ambientMotion) private var motion
    @Environment(\.ambientClock) private var clock

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30, paused: motion.isPaused)) { context in
            // With Reduce Motion the light stays put and flares are left out.
            let still = motion == .reduced
            let t = still ? 0 : clock.time(at: context.date, motion: motion)
            let sinceFlare = context.date.timeIntervalSince(flare)
            let burst = !still && sinceFlare >= 0 && sinceFlare < 1.2 ? 1 - sinceFlare / 1.2 : 0
            ZStack {
                // Halo.
                Circle()
                    .fill(RadialGradient(colors: [Color(red: 0.3, green: 0.42, blue: 1).opacity(0.75), Color(red: 0.45, green: 0.3, blue: 0.95).opacity(0.25), .clear],
                                         center: .center, startRadius: size * 0.42, endRadius: size * (0.78 + 0.25 * glow + 0.3 * burst)))
                    .frame(width: size * 2.2, height: size * 2.2)
                    .opacity(0.35 + 0.65 * max(glow, burst))
                // Body.
                Circle()
                    .fill(Color(red: 0.03, green: 0.03, blue: 0.06))
                    .frame(width: size, height: size)
                // Light circling the rim.
                Circle()
                    .fill(AngularGradient(stops: [
                        .init(color: Color(red: 0.22, green: 0.42, blue: 1), location: 0.0),
                        .init(color: Color(red: 0.5, green: 0.35, blue: 0.98), location: 0.18),
                        .init(color: .clear, location: 0.42),
                        .init(color: .clear, location: 0.62),
                        .init(color: Color(red: 0.42, green: 0.3, blue: 0.9).opacity(0.7), location: 0.82),
                        .init(color: Color(red: 0.22, green: 0.42, blue: 1), location: 1.0),
                    ], center: .center))
                    .rotationEffect(.degrees(t * 36))
                    .mask(RadialGradient(colors: [.clear, .clear, .white], center: .center, startRadius: 0, endRadius: size * 0.5))
                    .frame(width: size, height: size)
                // Soft shade towards the top left, like the reference sphere.
                Circle()
                    .fill(LinearGradient(colors: [.black.opacity(0.55), .clear], startPoint: .topLeading, endPoint: .center))
                    .frame(width: size, height: size)
                Circle()
                    .strokeBorder(.white.opacity(0.08 + 0.4 * burst), lineWidth: 1)
                    .frame(width: size, height: size)
                // Filled, as One UI draws devices inside their orbs.
                DeviceGlyph(kind: kind, size: size * 0.36, filled: true)
                    .foregroundStyle(.white)
            }
        }
        .frame(width: size * 2.2, height: size * 2.2)
        .allowsHitTesting(false)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text("Questo Mac"))
    }
}

/// The frosted sphere that opens around the orb while a device is dragged: blue
/// light from the orb in the middle, frosted glass towards the rim. It brightens
/// while the device is over it.
struct Bubble: View {
    let size: CGFloat
    var lit = false

    var body: some View {
        ZStack {
            Circle()
                .fill(RadialGradient(stops: [
                    .init(color: Color(red: 0.3, green: 0.45, blue: 1).opacity(lit ? 0.55 : 0.42), location: 0.25),
                    .init(color: Color(red: 0.4, green: 0.45, blue: 0.85).opacity(lit ? 0.22 : 0.15), location: 0.6),
                    .init(color: .white.opacity(lit ? 0.13 : 0.09), location: 1),
                ], center: .center, startRadius: 0, endRadius: size / 2))
            Circle().strokeBorder(.white.opacity(lit ? 0.22 : 0.1), lineWidth: 1)
        }
        .allowsHitTesting(false)
    }
}

/// Devices in use by this Mac, each resting by the orb on the side it was
/// dropped on. While connecting, a coloured arc spins around the device; once
/// connected it becomes a small orb tied to the Mac by a thin line. Drag one
/// within the bubble to move it, or out of it to disconnect.
private struct DockedLayer: View {
    @Environment(AppModel.self) private var model
    let devices: [Device]
    let spots: [String: CGSize]
    /// The device just dropped: it appears right where it was let go.
    let landingID: String?
    /// The device being dragged, if any, and where it is.
    let heldID: String?
    let heldOffset: CGSize?
    let open: (Device) -> Void
    let moved: (Device, CGPoint) -> Void
    let ended: (Device) -> Void
    /// Asks before disconnecting, as dragging it out of the bubble does.
    let release: (Device) -> Void

    private static let geometry = DeviceHub.geometry

    var body: some View {
        ZStack {
            ForEach(devices) { device in
                let spot = spots[device.id] ?? CGSize(width: -80, height: 80)
                let held = heldID == device.id
                let offset = held ? heldOffset ?? spot : spot
                let session = model.session(with: device)
                Tether(offset: offset, from: Self.geometry.orbSize / 2, to: Self.geometry.deviceSize / 2)
                    .stroke(.white.opacity(0.7), lineWidth: 1.2)
                    .opacity(session == .active && !held ? 1 : 0)
                    .allowsHitTesting(false)
                // The empty place it was picked up from, as on the phone.
                Circle()
                    .strokeBorder(.white.opacity(0.22), lineWidth: 1)
                    .frame(width: Self.geometry.deviceSize, height: Self.geometry.deviceSize)
                    .offset(spot)
                    .opacity(held ? 1 : 0)
                    .allowsHitTesting(false)
                DockedDevice(device: device, connecting: session != .active, size: Self.geometry.deviceSize, glyphSize: 20)
                    .animation(.easeInOut(duration: 0.35), value: session == .active)
                    .accessibilityHint(Text("Apre il pannello del dispositivo"))
                    .offset(offset)
                    .dragOrTap(in: DeviceHub.space) {
                        open(device)
                    } moved: { location in
                        moved(device, location)
                    } ended: {
                        ended(device)
                    }
                    .accessibilityAction(named: Text("Disconnetti")) { release(device) }
                    .transition(.asymmetric(insertion: device.id == landingID ? .identity : .scale(scale: 0.3).combined(with: .opacity),
                                            removal: .scale(scale: 0.3).combined(with: .opacity)))
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// A device by the orb: an arc spins around it while it connects, then it is a small orb.
struct DockedDevice: View {
    let device: Device
    let connecting: Bool
    let size: CGFloat
    let glyphSize: CGFloat

    var body: some View {
        ZStack {
            if connecting {
                Circle().fill(Color(white: 0.2)).frame(width: size, height: size)
                DeviceGlyph(kind: device.kind, size: glyphSize).foregroundStyle(.white)
                ConnectingArc().frame(width: size + 6, height: size + 6)
            } else {
                Orb(size: size, kind: device.kind, glow: 0.4)
                    .frame(width: size, height: size)
                    .transition(.opacity)
            }
        }
        .frame(width: size + 10, height: size + 10)
        .contentShape(Circle())
        .help(device.name)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: device.name))
        .accessibilityValue(connecting ? Text("Connessione in corso") : Text("Connesso"))
    }
}

/// A thin line from the orb's rim to a docked device's rim; it follows the
/// device as it glides into place.
struct Tether: Shape {
    var offset: CGSize
    let from: CGFloat
    let to: CGFloat

    var animatableData: AnimatablePair<CGFloat, CGFloat> {
        get { AnimatablePair(offset.width, offset.height) }
        set { offset = CGSize(width: newValue.first, height: newValue.second) }
    }

    func path(in rect: CGRect) -> Path {
        var path = Path()
        let length = hypot(offset.width, offset.height)
        guard length > from + to else { return path }
        let ux = offset.width / length, uy = offset.height / length
        path.move(to: CGPoint(x: rect.midX + ux * from, y: rect.midY + uy * from))
        path.addLine(to: CGPoint(x: rect.midX + ux * (length - to), y: rect.midY + uy * (length - to)))
        return path
    }
}

/// Turns while a device connects. Being a progress indicator, it keeps turning with
/// Reduce Motion on, like the system's spinner; it only stops while the window is hidden.
struct ConnectingArc: View {
    @Environment(\.ambientMotion) private var motion
    @Environment(\.ambientClock) private var clock

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30, paused: motion == .paused)) { context in
            let t = clock.time(at: context.date, motion: motion)
            Circle()
                .trim(from: 0, to: 0.32)
                .stroke(AngularGradient(colors: [Color(red: 0.2, green: 0.85, blue: 0.75), Color(red: 0.25, green: 0.45, blue: 1)], center: .center),
                        style: StrokeStyle(lineWidth: 3, lineCap: .round))
                .rotationEffect(.degrees(t * 300))
                .background(Circle().stroke(.white.opacity(0.12), lineWidth: 3))
        }
    }
}

// MARK: Particles

/// Specks of light drifting slowly in towards the orb, fading in at the edge of
/// the field and fading out as the orb takes them in. A flare briefly speeds
/// them up and brightens the ones near the rim. While the bubble is open they
/// gather inside it, as on the phone.
struct ParticleField: View {
    let orbRadius: CGFloat
    let gatherRadius: CGFloat
    var gathered = false
    /// When `gathered` last changed: the field eases in or out from then.
    var since: Date = .distantPast
    var flare: Date = .distantPast

    @Environment(\.ambientMotion) private var motion
    @Environment(\.ambientClock) private var clock

    private struct Particle { var angle, start, period, phase, size, twinkle: Double }

    private static let particles: [Particle] = {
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

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30, paused: motion.isPaused)) { context in
            // With Reduce Motion the specks stand still, gather or spread at once, and don't flare.
            let still = motion == .reduced
            let t = still ? 0 : clock.time(at: context.date, motion: motion)
            let sinceFlare = context.date.timeIntervalSince(flare)
            let burst = !still && sinceFlare >= 0 && sinceFlare < 1.5 ? 1 - sinceFlare / 1.5 : 0
            Canvas { canvas, size in
                let center = CGPoint(x: size.width / 2, y: size.height / 2)
                let step = still ? 1 : min(1, max(0, context.date.timeIntervalSince(since) / 0.5))
                let eased = step * step * (3 - 2 * step)
                let gather = gathered ? eased : 1 - eased
                let open = min(size.width, size.height * 1.6) * 0.5
                let outer = open + (Double(gatherRadius) * 0.9 - open) * gather
                let squash = 0.82 + 0.18 * gather
                let inner = Double(orbRadius) * 0.95
                for particle in Self.particles {
                    // 0 at the edge of the field, 1 when it reaches the orb.
                    let progress = (t / particle.period + particle.phase).truncatingRemainder(dividingBy: 1)
                    let eased = pow(progress, 1.6)
                    let startRadius = inner + (outer - inner) * particle.start
                    let radius = startRadius + (inner - startRadius) * eased
                    let swirl = particle.angle + eased * 0.35
                    let point = CGPoint(x: center.x + cos(swirl) * radius, y: center.y + sin(swirl) * radius * squash)
                    let fadeIn = min(1, progress / 0.12)
                    let fadeOut = min(1, (radius - inner) / 40)
                    let twinkle = 0.7 + 0.3 * sin(t * 2.2 + particle.twinkle)
                    let nearRim = max(0, 1 - (radius - inner) / 80)
                    let opacity = fadeIn * fadeOut * twinkle * (0.85 + 0.6 * burst * nearRim)
                    guard opacity > 0.01 else { continue }
                    let dot = particle.size * (0.6 + 0.4 * fadeOut)
                    canvas.fill(Path(ellipseIn: CGRect(x: point.x - dot / 2, y: point.y - dot / 2, width: dot, height: dot)),
                                with: .color(.white.opacity(min(1, opacity))))
                }
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

// MARK: Background

/// The Mac's desktop picture, heavily blurred and darkened, like One UI uses the
/// phone's wallpaper. Falls back to a dark gradient.
///
/// Wallpapers go from near black to bright yellow, and white text and the orb have to
/// read on all of them: the picture keeps only a hint of its colour and is dimmed by as
/// much as it needs to end up as dark as any other, darker still in the middle where
/// the orb and the text are.
struct WallpaperBackground: View {
    @State private var wallpaper: Wallpaper?

    /// How bright the dimmed wallpaper ends up, whatever it was (0…1, average luminance).
    private static let targetLuminance = 0.13

    var body: some View {
        ZStack {
            LinearGradient(colors: [Color(red: 0.2, green: 0.17, blue: 0.2), Color(red: 0.07, green: 0.08, blue: 0.11)],
                           startPoint: .top, endPoint: .bottom)
            if let wallpaper {
                Image(nsImage: wallpaper.image)
                    .resizable()
                    .interpolation(.high)
                    .aspectRatio(contentMode: .fill)
                    .blur(radius: 40, opaque: true)
                    .saturation(0.45)
                    .transition(.opacity)
            }
            Color.black.opacity(dim)
            // A darker middle, so the orb's glow and the text always stand out.
            RadialGradient(colors: [.black.opacity(0.35), .clear], center: .center, startRadius: 0, endRadius: 520)
        }
        // Filled, the picture is wider than the hub and runs out past its left edge, over
        // the sidebar: the hub's clip hides that part but it still took the clicks there,
        // so most of a sidebar row did nothing while the hub was shown. Only a backdrop.
        .allowsHitTesting(false)
        .task {
            let loaded = await Self.loadWallpaper()
            withAnimation(.easeOut(duration: 0.3)) { wallpaper = loaded }
        }
    }

    /// The fallback gradient was drawn for 0.38; a wallpaper gets what takes it to the target.
    private var dim: Double {
        guard let wallpaper else { return 0.38 }
        return min(0.88, max(0.3, 1 - Self.targetLuminance / max(wallpaper.luminance, 0.01)))
    }

    struct Wallpaper {
        let image: NSImage
        /// Average luminance, 0…1.
        let luminance: Double
    }

    /// A small copy of the wallpaper (blurring a tiny image is cheap and looks the same).
    /// GALAXY_CONNECT_WALLPAPER=<path> uses that picture instead, `none` the fallback gradient (screenshots, UI work).
    private static func loadWallpaper() async -> Wallpaper? {
        let override = ProcessInfo.processInfo.environment["GALAXY_CONNECT_WALLPAPER"]
        if override == "none" { return nil }
        guard let url = override.map(URL.init(fileURLWithPath:))
                ?? NSScreen.main.flatMap({ NSWorkspace.shared.desktopImageURL(for: $0) }) else { return nil }
        return await Task.detached(priority: .utility) { () -> Wallpaper? in
            guard let source = CGImageSourceCreateWithURL(picture(at: url) as CFURL, nil),
                  let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                      kCGImageSourceCreateThumbnailFromImageAlways: true,
                      kCGImageSourceThumbnailMaxPixelSize: 160,
                  ] as CFDictionary) else { return nil }
            return Wallpaper(image: NSImage(cgImage: thumbnail, size: NSSize(width: thumbnail.width, height: thumbnail.height)),
                             luminance: averageLuminance(thumbnail))
        }.value
    }

    /// Every pixel of the (small) thumbnail counts: shrinking it to one pixel lets
    /// Core Graphics sample just a few, and a dark patch could pass for the whole picture.
    nonisolated private static func averageLuminance(_ image: CGImage) -> Double {
        let width = image.width, height = image.height
        guard width > 0, height > 0 else { return 0.3 }
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        let drawn = pixels.withUnsafeMutableBytes { bytes -> Bool in
            guard let context = CGContext(data: bytes.baseAddress, width: width, height: height, bitsPerComponent: 8,
                                          bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return false }
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard drawn else { return 0.3 }
        var total = 0.0
        for index in stride(from: 0, to: pixels.count, by: 4) {
            total += 0.2126 * Double(pixels[index]) + 0.7152 * Double(pixels[index + 1]) + 0.0722 * Double(pixels[index + 2])
        }
        return total / Double(width * height) / 255
    }

    /// Most of macOS's own wallpapers (the default ones, the aerials) are `.madesktop`
    /// files: a small property list, not a picture. It names a still of the wallpaper.
    nonisolated private static func picture(at url: URL) -> URL {
        guard url.pathExtension == "madesktop",
              let data = try? Data(contentsOf: url),
              let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let still = plist["thumbnailPath"] as? String else { return url }
        return URL(fileURLWithPath: still)
    }
}

// MARK: Tray

/// Devices not in use yet. Drag one onto the orb to connect, or click it for its panel.
private struct Tray: View {
    let devices: [Device]
    /// Those in use too: the tray has room for them, so it stays as tall when they leave it.
    let all: [Device]
    let dragging: String?
    let tap: (Device) -> Void
    let moved: (Device, CGPoint) -> Void
    let dropped: (Device) -> Void
    /// Connects without dragging: what dropping it on the orb does.
    let connect: (Device) -> Void

    var body: some View {
        Steady(devices, among: all.map { [$0] }) { devices in
            HStack(alignment: .top, spacing: 22) {
                ForEach(devices) { device in
                    TrayItem(device: device, lifted: dragging == device.id)
                        .dragOrTap(in: DeviceHub.space) { tap(device) } moved: { moved(device, $0) } ended: { dropped(device) }
                        .accessibilityAction(named: Text("Connetti")) { connect(device) }
                        .transition(.scale(scale: 0.5).combined(with: .opacity))
                }
                if devices.isEmpty {
                    Text("Tutti i dispositivi sono collegati.")
                        .font(.system(size: 12))
                        .foregroundStyle(.white.opacity(0.5))
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                Spacer(minLength: 0)
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.black.opacity(0.28), in: RoundedRectangle(cornerRadius: 22, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 22, style: .continuous).strokeBorder(.white.opacity(0.06)))
    }
}

private struct TrayItem: View {
    let device: Device
    /// Being dragged: an empty ring stays behind, as in One UI.
    let lifted: Bool
    @State private var hovering = false

    var body: some View {
        VStack(spacing: 8) {
            ZStack {
                Circle()
                    .strokeBorder(.white.opacity(0.18), lineWidth: 1)
                    .opacity(lifted ? 1 : 0)
                DeviceGlyph(kind: device.kind, size: 22)
                    .foregroundStyle(.white)
                    .frame(width: 54, height: 54)
                    .background(Circle().fill(.white.opacity(hovering ? 0.2 : 0.12)))
                    .opacity(lifted ? 0 : 1)
            }
            .frame(width: 54, height: 54)
            VStack(spacing: 3) {
                Text(verbatim: device.name)
                    .font(.system(size: 11.5))
                    .foregroundStyle(.white.opacity(0.9))
                    .multilineTextAlignment(.center)
                    .lineLimit(2)
                // As tall with the battery, without it or out of reach.
                status.frame(height: 14)
            }
            .frame(width: 96)
        }
        .opacity(device.connected ? 1 : 0.45)
        .contentShape(Rectangle())
        // The keyboard focus ring follows a rounded shape, like the hub's own corners.
        .contentShape(.focusEffect, RoundedRectangle(cornerRadius: 14, style: .continuous))
        .onHover { hovering = $0 }
        .help(device.connected ? "Trascinalo sul cerchio per collegarlo" : "Non raggiungibile: accendi il Bluetooth sul dispositivo")
        // One element: the name, then the battery or why it can't be connected.
        .accessibilityElement(children: .combine)
        .accessibilityHint(Text("Apre il pannello del dispositivo"))
    }

    /// Battery when it is known, or why the device can't be dragged in. Drawn in
    /// the hub's own light-on-dark colours, whatever the app's theme.
    @ViewBuilder private var status: some View {
        if !device.connected {
            Text("Non raggiungibile")
                .font(.system(size: 10.5))
                .foregroundStyle(.white.opacity(0.75))
        } else if let battery = device.battery {
            HStack(spacing: 3) {
                Image(systemName: BatteryLabel.symbol(for: battery))
                    .symbolRenderingMode(.palette)
                    .foregroundStyle(battery <= 20 ? Color(red: 1, green: 0.42, blue: 0.4) : .white.opacity(0.85), .white.opacity(0.45))
                Text("\(battery)%").monospacedDigit()
            }
            .font(.system(size: 10.5))
            .foregroundStyle(.white.opacity(0.65))
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Text("Batteria \(battery)%"))
        } else if device.showsAutoHotspotHint {
            Image(systemName: "info.circle")
                .font(.system(size: 11))
                .foregroundStyle(.white.opacity(0.65))
                .help(Device.autoHotspotHint)
                .accessibilityLabel(Text(Device.autoHotspotHint))
        }
    }
}

// MARK: Device panel

/// Everything this Mac can do with one device, shown after connecting (or when a
/// device is clicked), like the panel One UI opens after a drop.
struct DeviceSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let deviceID: String
    /// Read when the panel appears and when the app comes back to the front
    /// (the user may have just installed OBS), not on every redraw.
    @State private var obsInstalled = false
    /// There was no system camera since the panel opened: its row keeps the room of how to get one.
    @State private var webcamMissing = false
    /// How tall the features were: a connection that drops for a moment leaves the panel as it is.
    @State private var rowsHeight: CGFloat?

    var body: some View {
        if let device = model.devices.first(where: { $0.id == deviceID }) {
            VStack(spacing: 18) {
                header(device)
                if device.connected {
                    SettingsGroup { rows(device) }
                        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { rowsHeight = $0 }
                } else {
                    SettingsGroup {
                        SettingsRow("Non raggiungibile",
                                    detail: "Accendi il suo Bluetooth e avvicinalo al Mac.") { EmptyView() }
                            .frame(minHeight: rowsHeight)
                    }
                }
                Button { dismiss() } label: {
                    Text("Fatto").font(.system(size: 14, weight: .semibold)).frame(width: 160, height: 36)
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .background(Theme.hover, in: Capsule())
                .overlay(Capsule().strokeBorder(Theme.border))
                .keyboardShortcut(.defaultAction)
            }
            .padding(24)
            .frame(width: 460)
            .background(Theme.ground)
            .onAppear {
                obsInstalled = VirtualCamera.obsInstalled
                model.refreshWebcam()
                webcamMissing = model.webcamAvailable == nil
                retryBattery(device)
            }
            // OBS's camera appears after its virtual camera was started once;
            // the battery once Auto Hotspot is back on.
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
                obsInstalled = VirtualCamera.obsInstalled
                model.refreshWebcam()
                retryBattery(device)
            }
        }
    }

    private func retryBattery(_ device: Device) {
        if device.batteryNeedsAutoHotspot { model.refreshBattery(device) }
    }

    private func header(_ device: Device) -> some View {
        VStack(spacing: 10) {
            HStack(spacing: 10) {
                MiniOrb(kind: .pc)
                Image(systemName: "ellipsis").font(.system(size: 14, weight: .bold)).foregroundStyle(Theme.mutedForeground)
                MiniOrb(kind: device.kind)
            }
            Text(device.name).font(.system(size: 16, weight: .semibold)).foregroundStyle(Theme.foreground)
            HStack(spacing: 8) {
                FittedText(Text(verbatim: [device.model, status(device)].compactMap { $0 }.joined(separator: " · ")))
                    .font(.rowDetail).foregroundStyle(Theme.mutedForeground)
                if let battery = device.battery {
                    BatteryLabel(percent: battery)
                } else if device.showsAutoHotspotHint {
                    AutoHotspotHintButton()
                }
            }
            // One line, whatever the status and with or without the battery.
            .frame(height: 18)
        }
    }

    /// Each feature says in its own row how it is doing and why it failed: a line under the list would move what is below.
    @ViewBuilder private func rows(_ device: Device) -> some View {
        let multiHere = model.multiControlDeviceID == device.id
        let side = AnyView(sidePicker(device))
        FeatureRow(symbol: "cursorarrow.motionlines", title: "Multi Control",
                   face: .init(multiControlDetail(device, multiHere ? model.multiControl : .off), extra: side),
                   among: multiControlDetails.map { .init($0, extra: side) } + [.unknown(extra: side)],
                   busy: multiHere && model.multiControl == .connecting,
                   isOn: multiHere && (model.multiControl == .ready || model.multiControl == .controlling)) { on in
            on ? model.connectMultiControl(on: device) : model.disconnectMultiControl()
        }
        let storage = model.storageDeviceID == device.id ? model.storage : .idle
        let mountedURL: URL? = if case .mounted(let url, _) = storage { url } else { nil }
        let openButton = AnyView(Button("Apri") { if let mountedURL { NSWorkspace.shared.open(mountedURL) } }.buttonStyle(OutlineButtonStyle()))
        let storageUse = Text("I suoi file nel Finder")
        let storageDetail: Text = switch storage {
        case .connecting(let step): Text(verbatim: step)
        case .failed(let reason): .failure(reason)
        case .mounted(_, busy: true): .failure(AppModel.storageBusyReason)
        default: storageUse
        }
        FeatureRow(symbol: "externaldrive.connected.to.line.below", title: "Condivisione archiviazione",
                   face: .init(storageDetail, extra: mountedURL == nil ? nil : openButton),
                   among: [.init(storageUse), .init(storageUse, extra: openButton), .unknown(), .unknown(extra: openButton)],
                   busy: { if case .connecting = storage { true } else { false } }(),
                   isOn: mountedURL != nil) { on in
            on ? model.connectStorage(on: device) : model.disconnectStorage()
        }
        if device.kind == .phone {
            // Only phones host Camera share; tablets are guests like the Mac.
            let camera = model.cameraShareDeviceID == device.id ? model.cameraShare : .off
            let cameraOn = [.ready, .starting, .streaming].contains(camera)
            FeatureRow(symbol: "web.camera", title: "Condivisione fotocamera",
                       face: .init(cameraDetail(camera), extra: cameraExtra(cameraOn)),
                       among: cameraFaces(),
                       busy: [.connecting, .starting].contains(camera),
                       isOn: cameraOn) { on in
                on ? model.startCameraShare(on: device) : model.stopCameraShare()
            }
            // Only the phone the Mac asked: another phone's switch stays off.
            let hotspotHere = model.hotspotDeviceID == device.id
            let hotspotUse = Text("La sua connessione, senza password")
            let hotspotDetail: Text = switch hotspotHere ? model.hotspot : .idle {
            case .joined(let ssid): Text("Collegato a \(ssid).")
            case .failed(let reason): .failure(reason)
            default: hotspotUse
            }
            FeatureRow(symbol: "personalhotspot", title: "Hotspot", face: .init(hotspotDetail), among: [.init(hotspotUse), .unknown()],
                       busy: hotspotHere && model.hotspot.isBusy,
                       isOn: hotspotHere && model.hotspot.isJoined,
                       enabled: hotspotHere || !model.hotspot.isBusy) { on in
                on ? model.connectToHotspot(on: device) : model.disconnectHotspot()
            }
            let mediaOn = model.phoneMediaOn(device)
            let mediaOnText = Text("Anche nella barra dei menu")
            let mediaOffText = Text("Vedi e controlla cosa suona")
            FeatureRow(symbol: "music.note", title: "Controllo multimediale", face: .init(mediaOn ? mediaOnText : mediaOffText),
                       among: [.init(mediaOnText), .init(mediaOffText)], isOn: mediaOn) { on in
                model.setPhoneMedia(on, for: device)
            }
            if mediaOn {
                NowPlayingView(device: device)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 12)
            }
        }
        let continueUse = FeatureRow.Face(Text("Le sue pagine di Samsung Internet sul Mac"))
        FeatureRow(symbol: "arrow.up.forward.app", title: "Continua app", face: continueUse, among: [continueUse],
                   isOn: model.continueAppsEnabled(for: device)) { on in
            model.setContinueApps(on, for: device)
        }
        if device.kind == .tablet {
            let starting = { if case .starting = model.secondScreen { true } else { false } }()
            let screenOn = model.secondScreen == .streaming
            let cabled = Text("Usalo come schermo del Mac")
            let uncabled = Text("Collegalo con un cavo USB")
            let screenDetail: Text = switch model.secondScreen {
            case .starting(let step): Text(verbatim: step)
            case .failed(let reason): .failure(reason)
            default: model.usbCableAttached || screenOn ? cabled : uncabled
            }
            // Second screen runs over the cable (Samsung's USB channel, adb as a
            // fallback): offered once a cable is really plugged in.
            FeatureRow(symbol: "display.2", title: "Secondo schermo", face: .init(screenDetail),
                       among: [.init(cabled), .init(uncabled), .unknown()],
                       busy: starting,
                       isOn: screenOn,
                       enabled: screenOn || starting || model.usbCableAttached) { on in
                on ? model.requestSecondScreen() : model.stopSecondScreen()
            }
        }
    }

    // MARK: Multi Control

    private static let multiControlUse = Text("Con mouse e tastiera del Mac")

    /// How to use it goes in the row itself while it is on.
    private func multiControlDetail(_ device: Device, _ state: MultiControlController.State) -> Text {
        switch state {
        case .ready: pushDetail(device)
        case .controlling: controllingDetail
        case .failed(let reason): .failure(reason)
        case .off, .connecting: Self.multiControlUse
        }
    }

    private var multiControlDetails: [Text] {
        [Self.multiControlUse, controllingDetail] + MultiControlSide.allCases.flatMap { [Self.push($0, dock: false), Self.push($0, dock: true)] }
    }

    private func pushDetail(_ device: Device) -> Text {
        let side = model.multiControlSide(of: device.id)
        return Self.push(side, dock: DockSide.current == side)
    }

    private static func push(_ side: MultiControlSide, dock: Bool) -> Text {
        if dock { return Text("Insisti sul Dock · Esc ×3 per uscire") }
        return side == .right
            ? Text("Vai a destra · Esc ×3 per uscire")
            : Text("Vai a sinistra · Esc ×3 per uscire")
    }

    private var controllingDetail: Text {
        if let shortcut = model.multiControlShortcut?.label { return Text("Esc ×3 o \(shortcut) per uscire") }
        return Text("Esc ×3 per uscire")
    }

    /// Which side of the Mac the device is on, in Multi Control's own row. Arrows, to leave the text its room.
    private func sidePicker(_ device: Device) -> some View {
        Picker("Lato del Mac", selection: Binding(get: { model.multiControlSide(of: device.id) },
                                                  set: { model.setMultiControlSide($0, of: device.id) })) {
            Image(systemName: "arrow.left").accessibilityLabel("Sinistra").tag(MultiControlSide.left)
            Image(systemName: "arrow.right").accessibilityLabel("Destra").tag(MultiControlSide.right)
        }
        .labelsHidden()
        .pickerStyle(.segmented)
        .fixedSize()
        .help("Da che parte tieni \(device.name)")
    }

    // MARK: Camera

    /// Anteprima while on; otherwise how to get a system camera if there is none.
    private func cameraExtra(_ on: Bool) -> AnyView? {
        if on { return AnyView(Button("Anteprima") { model.showCameraPreview() }.buttonStyle(OutlineButtonStyle())) }
        if model.webcamAvailable != nil { return nil }
        if VirtualCamera.isBundled {
            // Already asked for: macOS is installing it or waiting for the user.
            if [.installing, .needsApproval].contains(model.cameraInstall) { return nil }
            return AnyView(Button("Installa webcam") { model.installVirtualCamera() }.buttonStyle(OutlineButtonStyle()))
        }
        return obsButton(installed: obsInstalled)
    }

    private func obsButton(installed: Bool) -> AnyView {
        AnyView(Button(installed ? "Apri OBS" : "Scarica OBS") {
            if !installed {
                NSWorkspace.shared.open(URL(string: "https://obsproject.com/download")!)
            } else if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.obsproject.obs-studio") {
                NSWorkspace.shared.openApplication(at: url, configuration: .init())
            }
        }.buttonStyle(OutlineButtonStyle()))
    }

    private static let cameraConnecting = Text("Consentilo sul telefono, se lo chiede.")
    private static let cameraStarting = Text("Avvio della fotocamera…")
    private static let webcamInstalling = Text("Installazione della webcam…")
    private static let webcamApproval = Text("Consentila in Elementi login ed estensioni.")
    private static let webcamInstalled = Text("Webcam installata: attivala qui.")
    private static let cameraUse = Text("Usala come webcam")
    private static func pick(_ webcam: VirtualCamera.Target) -> Text { Text("Scegli \"\(webcam.name)\"") }
    private static func obsHint(installed: Bool) -> Text {
        installed ? Text("In OBS avvia una volta la fotocamera virtuale.")
                  : Text("Per la webcam serve OBS, gratuito.")
    }

    /// The camera's own state first, then what the webcam still needs.
    private func cameraDetail(_ state: CameraShareController.State) -> Text {
        switch state {
        case .connecting: return Self.cameraConnecting
        case .starting: return Self.cameraStarting
        case .failed(let reason): return .failure(reason)
        default: break
        }
        if state != .off, let webcam = model.webcam { return Self.pick(webcam) }
        switch model.cameraInstall {
        case .installing: return Self.webcamInstalling
        case .needsApproval: return Self.webcamApproval
        case .failed(let reason): return .failure(reason)
        case .installed where state == .off: return Self.webcamInstalled
        case .unknown where state == .off && model.webcamAvailable == nil && !VirtualCamera.isBundled: return Self.obsHint(installed: obsInstalled)
        default: return Self.cameraUse
        }
    }

    private func cameraFaces() -> [FeatureRow.Face] {
        let use = Self.cameraUse, preview = cameraExtra(true)
        var faces: [FeatureRow.Face] = [.init(use), .init(use, extra: preview), .init(Self.cameraStarting, extra: preview),
                                        .init(Self.pick(.obs), extra: preview), .init(Self.cameraConnecting), .unknown()]
        guard webcamMissing else { return faces }
        if VirtualCamera.isBundled {
            faces += [.init(use, extra: cameraExtra(false)), .init(Self.webcamInstalling), .init(Self.webcamApproval), .init(Self.webcamInstalled)]
        } else {
            faces += [false, true].flatMap { installed in
                [Self.obsHint(installed: installed), Self.cameraConnecting].map { .init($0, extra: obsButton(installed: installed)) }
            }
        }
        return faces
    }

    private func status(_ device: Device) -> String {
        switch model.link(for: device) {
        case .connected: String(localized: "Connesso")
        case .searching(let text): text
        case .waiting(let reason): reason
        case .off: String(localized: "Non connesso")
        }
    }
}

/// The ⓘ shown instead of the battery when the phone needs Auto Hotspot: click (or hover) for how.
private struct AutoHotspotHintButton: View {
    @State private var shown = false

    var body: some View {
        Button { shown.toggle() } label: {
            Image(systemName: "info.circle").font(.system(size: 12))
        }
        .buttonStyle(.plain)
        .foregroundStyle(Theme.mutedForeground)
        .help(Device.autoHotspotHint)
        .accessibilityLabel(Text(Device.autoHotspotHint))
        .popover(isPresented: $shown, arrowEdge: .bottom) {
            Text(Device.autoHotspotHint)
                .font(.rowDetail)
                .fixedSize(horizontal: false, vertical: true)
                .frame(width: 260)
                .padding(12)
        }
    }
}

extension Device {
    /// Wi-Fi-only tablets never answer the status request, whatever their settings.
    var showsAutoHotspotHint: Bool { kind == .phone && connected && battery == nil && batteryNeedsAutoHotspot }

    static var autoHotspotHint: String {
        String(localized: "Per vedere la batteria attiva \"Hotspot automatico\" sul telefono: Impostazioni > Connessioni > Hotspot mobile e tethering > Hotspot mobile. La modalità aereo lo disattiva.")
    }
}

private struct MiniOrb: View {
    let kind: Device.Kind

    var body: some View {
        ZStack {
            Circle().fill(LinearGradient(stops: [
                .init(color: Color(red: 0.03, green: 0.03, blue: 0.07), location: 0.35),
                .init(color: Color(red: 0.22, green: 0.42, blue: 1), location: 1),
            ], startPoint: .topLeading, endPoint: .bottomTrailing))
            DeviceGlyph(kind: kind, size: 18, filled: true).foregroundStyle(.white)
        }
        .frame(width: 48, height: 48)
    }
}

/// Icon, title, subtitle and a switch, separated from the switch by a hairline like One UI.
struct FeatureRow: View {
    /// What changes with the feature's state: the text and the button beside it.
    struct Face {
        let detail: Text
        var extra: AnyView?

        init(_ detail: Text, extra: AnyView? = nil) {
            self.detail = detail
            self.extra = extra
        }

        /// Room for a message from the phone, or for an error.
        static func unknown(extra: AnyView? = nil) -> Face { Face(Text(verbatim: blankLines(2)), extra: extra) }
    }

    let symbol: String
    let title: LocalizedStringKey
    let face: Face
    /// Everything `face` can be: the row is as tall as the tallest.
    let among: [Face]
    var busy = false
    let isOn: Bool
    var enabled = true
    let set: (Bool) -> Void

    var body: some View {
        Steady(face, among: among) { face in
            HStack(spacing: 14) {
                Image(systemName: symbol)
                    .font(.system(size: 15))
                    .foregroundStyle(Theme.mutedForeground)
                    .frame(width: 22)
                RowText(title: Text(title), spacing: 2) { FittedText(face.detail) }
                if let extra = face.extra { extra }
                Rectangle().fill(Theme.border).frame(width: 1, height: 26)
                // The spinner takes the switch's place, as wide: the text keeps its lines.
                RowSwitch(title, isOn: Binding(get: { isOn }, set: set))
                    .disabled(!enabled || busy)
                    .opacity(busy ? 0 : 1)
                    .accessibilityHidden(busy)
                    .overlay { if busy { ProgressView().controlSize(.small) } }
            }
            .opacity(enabled ? 1 : 0.55)
            .settingsRow()
        }
    }
}

// MARK: Shared pieces

/// Green when connected, amber while looking for the device, grey otherwise.
struct StatusDot: View {
    let link: AppModel.Link

    var body: some View {
        Circle()
            .fill(color)
            .frame(width: 7, height: 7)
            .accessibilityLabel(Text(link == .connected ? "Connesso" : "Non connesso"))
    }

    private var color: Color {
        switch link {
        case .connected: Theme.success
        case .searching: .orange
        case .waiting, .off: Theme.faint
        }
    }
}
