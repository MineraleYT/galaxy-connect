import SwiftUI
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
            DeviceHub()
                // Fills the window's height (like the full-screen One UI hub), never shorter than 560 pt.
                .containerRelativeFrame(.vertical) { length, _ in max(560, length - 130) }
                .sheet(item: Binding(
                    get: { model.devices.first { $0.id == model.presentedDeviceID } },
                    set: { model.presentedDeviceID = $0?.id }
                )) { device in
                    DeviceSheet(deviceID: device.id)
                        .environment(model)
                }
            Text("Galaxy Connect si collega da solo ai telefoni e tablet del tuo account quando sono vicini. Appunti, chiamate e Buds valgono per tutti: li trovi sotto Funzioni.")
                .font(.rowDetail)
                .foregroundStyle(Theme.faint)
                .padding(.horizontal, 12)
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
    /// The device just dropped, to open its panel once it is connected.
    @State private var pendingID: String?
    @State private var message: String?
    @State private var flare = Date.distantPast

    static let orbSize: CGFloat = 124
    static let bubbleSize: CGFloat = orbSize * 2.5
    static let space = "hub"

    @AppStorage(Prefs.deviceName) private var customName = ""
    private var macName: String { customName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? MacName.system : customName }
    private var docked: [Device] { model.devices.filter { model.session(with: $0) != .none } }
    private var waiting: [Device] { model.devices.filter { model.session(with: $0) == .none } }
    private var orbCenter: CGPoint { CGPoint(x: sky.midX, y: sky.midY) }

    /// Whether the dragged device is over the bubble, where letting go connects it.
    private var overBubble: Bool {
        guard let drag else { return false }
        return hypot(drag.location.x - orbCenter.x, drag.location.y - orbCenter.y) < Self.bubbleSize / 2
    }

    private var draggingWaiting: Bool { drag.map { id in waiting.contains { $0.id == id.id } } ?? false }

    var body: some View {
        VStack(spacing: 0) {
            ZStack {
                ParticleField(orbRadius: Self.orbSize / 2, flare: flare)

                Bubble(lit: overBubble)
                    .frame(width: Self.bubbleSize, height: Self.bubbleSize)
                    .opacity(draggingWaiting ? 1 : 0)
                    .scaleEffect(draggingWaiting ? (overBubble ? 1.04 : 1) : 0.6)

                Orb(size: Self.orbSize, symbol: "laptopcomputer", glow: overBubble ? 1 : (draggingWaiting ? 0.8 : 0.55), flare: flare)

                DockedLayer(devices: docked, drag: $drag, orbCenter: orbCenter, bubbleRadius: Self.bubbleSize / 2) { device in
                    model.presentedDeviceID = device.id
                } release: { device in
                    model.disconnectAll(from: device)
                    message = String(localized: "\(device.name) scollegato")
                    clearMessage(after: 3)
                }

                Text(macName)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(.white)
                    .shadow(color: .black.opacity(0.4), radius: 4)
                    .offset(y: Self.orbSize / 2 + 22)
                    .opacity(docked.isEmpty ? 1 : 0)
            }
            .frame(maxWidth: .infinity, minHeight: 360, maxHeight: .infinity)
            .onGeometryChange(for: CGRect.self) { $0.frame(in: .named(Self.space)) } action: { sky = $0 }

            Text(hint)
                .font(.system(size: 13))
                .foregroundStyle(.white.opacity(0.85))
                .multilineTextAlignment(.center)
                .contentTransition(.opacity)
                .animation(.easeInOut(duration: 0.25), value: hint)
                .padding(.horizontal, 24)
                .padding(.bottom, 14)

            Tray(devices: waiting, dragging: drag?.id) { device in
                model.presentedDeviceID = device.id
            } moved: { device, location in
                withAnimation(.spring(duration: 0.3, bounce: 0.15)) {
                    if drag?.id != device.id { drag = (device.id, location) }
                }
                drag = (device.id, location)
            } dropped: { device in
                let connect = overBubble && device.connected
                withAnimation(.spring(duration: 0.35, bounce: 0.2)) { drag = nil }
                if connect { self.connect(device) }
                else if overBubble { message = String(localized: "\(device.name) non è raggiungibile."); clearMessage(after: 3) }
            }
            .padding(.horizontal, 12)
            .padding(.bottom, 12)
        }
        // The device follows the pointer while it is dragged.
        .overlay(alignment: .topLeading) {
            if let drag, let device = model.devices.first(where: { $0.id == drag.id }), waiting.contains(where: { $0.id == drag.id }) {
                Image(systemName: device.symbol)
                    .font(.system(size: 19))
                    .foregroundStyle(.white)
                    .frame(width: 54, height: 54)
                    .background(Circle().fill(Color(white: overBubble ? 0.3 : 0.22)))
                    .overlay(Circle().strokeBorder(.white.opacity(overBubble ? 0.5 : 0.15)))
                    .shadow(color: .black.opacity(0.35), radius: 10, y: 4)
                    .scaleEffect(overBubble ? 1.1 : 1)
                    .position(drag.location)
                    .allowsHitTesting(false)
            }
        }
        .coordinateSpace(.named(Self.space))
        .background { WallpaperBackground() }
        .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 22, style: .continuous).strokeBorder(.white.opacity(0.08)))
        .environment(\.colorScheme, .dark)
        .animation(.spring(duration: 0.5, bounce: 0.25), value: docked.map(\.id))
        .animation(.spring(duration: 0.35, bounce: 0.2), value: draggingWaiting)
        .animation(.spring(duration: 0.3, bounce: 0.2), value: overBubble)
        .onChange(of: model.multiControl) { _, state in follow(state) }
    }

    private var hint: String {
        if draggingWaiting {
            return overBubble ? String(localized: "Rilascia per avviare Multi Control.") : String(localized: "Verrà avviato Multi Control.")
        }
        if drag != nil { return String(localized: "Trascinalo fuori dal cerchio per scollegarlo.") }
        if let message { return message }
        return String(localized: "Trascina un dispositivo sul cerchio per connetterlo.")
    }

    /// Dropping a device starts Multi Control with it, as on Galaxy devices.
    private func connect(_ device: Device) {
        pendingID = device.id
        message = String(localized: "Mi collego a \(device.name)…")
        model.connectMultiControl(on: device)
    }

    private func clearMessage(after seconds: Double) {
        let current = message
        Task {
            try? await Task.sleep(for: .seconds(seconds))
            if message == current { message = nil }
        }
    }

    private func follow(_ state: MultiControlController.State) {
        guard let id = pendingID else { return }
        switch state {
        case .ready, .controlling:
            guard model.multiControlDeviceID == id else { return }
            pendingID = nil
            flare = .now
            message = String(localized: "Multi Control attivato")
            Task {
                try? await Task.sleep(for: .seconds(1.4))
                model.presentedDeviceID = id
            }
            clearMessage(after: 3.5)
        case .failed(let reason):
            pendingID = nil
            message = reason
            clearMessage(after: 4)
        default:
            break
        }
    }
}

/// Click to open a device, drag it to move it. One drag gesture does both: a
/// tap gesture next to a drag on the same view wins the click on macOS and the
/// drag never starts, so a press that barely moves counts as the click instead.
private struct DragOrTap: ViewModifier {
    let tap: () -> Void
    let moved: (CGPoint) -> Void
    let ended: () -> Void
    @State private var dragging = false

    func body(content: Content) -> some View {
        content
            .gesture(
                DragGesture(minimumDistance: 0, coordinateSpace: .named(DeviceHub.space))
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
    }
}

private extension View {
    func dragOrTap(tap: @escaping () -> Void, moved: @escaping (CGPoint) -> Void, ended: @escaping () -> Void) -> some View {
        modifier(DragOrTap(tap: tap, moved: moved, ended: ended))
    }
}

// MARK: Orb

/// A dark sphere whose rim is lit blue and violet by a light that slowly circles it.
private struct Orb: View {
    let size: CGFloat
    let symbol: String
    /// 0…1: how strongly it glows (a drag over the hub raises it).
    var glow: Double = 0.55
    var flare: Date = .distantPast

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30)) { context in
            let t = context.date.timeIntervalSinceReferenceDate
            let sinceFlare = context.date.timeIntervalSince(flare)
            let burst = sinceFlare >= 0 && sinceFlare < 1.2 ? 1 - sinceFlare / 1.2 : 0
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
                Image(systemName: symbol)
                    .font(.system(size: size * 0.3, weight: .regular))
                    .foregroundStyle(.white)
            }
        }
        .frame(width: size * 2.2, height: size * 2.2)
        .allowsHitTesting(false)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text("Questo Mac"))
    }
}

/// The frosted bubble that opens around the orb while a device is dragged; it
/// brightens when letting go would connect.
private struct Bubble: View {
    var lit = false

    var body: some View {
        Circle()
            .fill(RadialGradient(colors: [Color(red: 0.35, green: 0.45, blue: 1).opacity(lit ? 0.4 : 0.26), .white.opacity(lit ? 0.14 : 0.08), .white.opacity(lit ? 0.22 : 0.14)],
                                 center: .center, startRadius: 30, endRadius: 160))
            .overlay(Circle().strokeBorder(.white.opacity(lit ? 0.35 : 0.16), lineWidth: 1))
            .allowsHitTesting(false)
    }
}

/// Devices in use by this Mac, each tied to the orb by a thin line and floating
/// gently around their place below it. While connecting, a coloured arc spins
/// around the device; once connected it becomes a small orb itself. Drag one
/// out of the bubble to disconnect it.
private struct DockedLayer: View {
    @Environment(AppModel.self) private var model
    let devices: [Device]
    @Binding var drag: (id: String, location: CGPoint)?
    let orbCenter: CGPoint
    let bubbleRadius: CGFloat
    let open: (Device) -> Void
    let release: (Device) -> Void

    static let size: CGFloat = 50

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30)) { context in
            let t = context.date.timeIntervalSinceReferenceDate
            ZStack {
                ForEach(Array(devices.enumerated()), id: \.element.id) { index, device in
                    let offset = currentOffset(device, index: index, time: t)
                    Tether(offset: offset, from: DeviceHub.orbSize / 2, to: Self.size / 2 + 4)
                    DockedDevice(device: device, session: model.session(with: device))
                        .offset(offset)
                        .dragOrTap {
                            open(device)
                        } moved: { location in
                            drag = (device.id, location)
                        } ended: {
                            let out = drag.map { hypot($0.location.x - orbCenter.x, $0.location.y - orbCenter.y) > bubbleRadius } ?? false
                            withAnimation(.spring(duration: 0.4, bounce: 0.3)) { drag = nil }
                            if out { release(device) }
                        }
                        .transition(.scale(scale: 0.3).combined(with: .opacity))
                }
            }
        }
    }

    /// Where the device sits: following the pointer while held, otherwise drifting
    /// slowly around its resting place below the orb.
    private func currentOffset(_ device: Device, index: Int, time t: Double) -> CGSize {
        if let drag, drag.id == device.id {
            return CGSize(width: drag.location.x - orbCenter.x, height: drag.location.y - orbCenter.y)
        }
        let count = devices.count
        let base = 90.0 + (Double(index) - Double(count - 1) / 2) * 50
        let seed = Double(index) * 1.7
        let angle = (base + 14 * sin(t * 0.45 + seed)) * .pi / 180
        let distance = DeviceHub.orbSize / 2 + 58 + 6 * sin(t * 0.8 + seed * 2)
        return CGSize(width: cos(angle) * distance, height: sin(angle) * distance)
    }
}

private struct DockedDevice: View {
    let device: Device
    let session: AppModel.Session
    private static let size = DockedLayer.size

    var body: some View {
        ZStack {
            if session == .active {
                Orb(size: Self.size, symbol: device.symbol, glow: 0.4)
                    .frame(width: Self.size, height: Self.size)
            } else {
                Circle().fill(Color(white: 0.16)).frame(width: Self.size, height: Self.size)
                Image(systemName: device.symbol).font(.system(size: 17)).foregroundStyle(.white)
                ConnectingArc().frame(width: Self.size + 8, height: Self.size + 8)
            }
        }
        .frame(width: Self.size + 10, height: Self.size + 10)
        .contentShape(Circle())
        .help(device.name)
    }
}

/// A thin line from the orb's rim to a docked device's rim.
private struct Tether: View {
    let offset: CGSize
    let from: CGFloat
    let to: CGFloat

    var body: some View {
        Canvas { canvas, size in
            let center = CGPoint(x: size.width / 2, y: size.height / 2)
            let length = hypot(offset.width, offset.height)
            guard length > from + to else { return }
            let ux = offset.width / length, uy = offset.height / length
            var path = Path()
            path.move(to: CGPoint(x: center.x + ux * from, y: center.y + uy * from))
            path.addLine(to: CGPoint(x: center.x + ux * (length - to), y: center.y + uy * (length - to)))
            canvas.stroke(path, with: .color(.white.opacity(0.7)), lineWidth: 1.2)
        }
        .allowsHitTesting(false)
    }
}

private struct ConnectingArc: View {
    var body: some View {
        TimelineView(.animation) { context in
            let t = context.date.timeIntervalSinceReferenceDate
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
/// them up and brightens the ones near the rim.
private struct ParticleField: View {
    let orbRadius: CGFloat
    var flare: Date = .distantPast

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
        TimelineView(.animation(minimumInterval: 1.0 / 30)) { context in
            let t = context.date.timeIntervalSinceReferenceDate
            let sinceFlare = context.date.timeIntervalSince(flare)
            let burst = sinceFlare >= 0 && sinceFlare < 1.5 ? 1 - sinceFlare / 1.5 : 0
            Canvas { canvas, size in
                let center = CGPoint(x: size.width / 2, y: size.height / 2)
                let outer = min(size.width, size.height * 1.6) * 0.5
                let inner = Double(orbRadius) * 0.95
                for particle in Self.particles {
                    // 0 at the edge of the field, 1 when it reaches the orb.
                    let progress = (t / particle.period + particle.phase).truncatingRemainder(dividingBy: 1)
                    let eased = pow(progress, 1.6)
                    let startRadius = inner + (outer - inner) * particle.start
                    let radius = startRadius + (inner - startRadius) * eased
                    let swirl = particle.angle + eased * 0.35
                    let point = CGPoint(x: center.x + cos(swirl) * radius, y: center.y + sin(swirl) * radius * 0.82)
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
private struct WallpaperBackground: View {
    @State private var image: NSImage?

    var body: some View {
        ZStack {
            LinearGradient(colors: [Color(red: 0.2, green: 0.17, blue: 0.2), Color(red: 0.07, green: 0.08, blue: 0.11)],
                           startPoint: .top, endPoint: .bottom)
            if let image {
                Image(nsImage: image)
                    .resizable()
                    .interpolation(.high)
                    .aspectRatio(contentMode: .fill)
                    .blur(radius: 40, opaque: true)
                    .transition(.opacity)
            }
            Color.black.opacity(0.38)
        }
        .task { image = await Self.loadWallpaper() }
    }

    /// A small copy of the wallpaper (blurring a tiny image is cheap and looks the same).
    private static func loadWallpaper() async -> NSImage? {
        guard let screen = NSScreen.main, let url = NSWorkspace.shared.desktopImageURL(for: screen) else { return nil }
        return await Task.detached(priority: .utility) { () -> NSImage? in
            guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
                  let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                      kCGImageSourceCreateThumbnailFromImageAlways: true,
                      kCGImageSourceThumbnailMaxPixelSize: 160,
                  ] as CFDictionary) else { return nil }
            return NSImage(cgImage: thumbnail, size: NSSize(width: thumbnail.width, height: thumbnail.height))
        }.value
    }
}

// MARK: Tray

/// Devices not in use yet. Drag one onto the orb to connect, or click it for its panel.
private struct Tray: View {
    let devices: [Device]
    let dragging: String?
    let tap: (Device) -> Void
    let moved: (Device, CGPoint) -> Void
    let dropped: (Device) -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 22) {
            ForEach(devices) { device in
                TrayItem(device: device, lifted: dragging == device.id)
                    .dragOrTap { tap(device) } moved: { moved(device, $0) } ended: { dropped(device) }
                    .transition(.scale(scale: 0.5).combined(with: .opacity))
            }
            if devices.isEmpty {
                Text("Tutti i dispositivi sono collegati.")
                    .font(.system(size: 12))
                    .foregroundStyle(.white.opacity(0.5))
                    .frame(maxWidth: .infinity, minHeight: 78)
            }
            Spacer(minLength: 0)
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
                Image(systemName: device.symbol)
                    .font(.system(size: 19))
                    .foregroundStyle(.white)
                    .frame(width: 54, height: 54)
                    .background(Circle().fill(.white.opacity(hovering ? 0.2 : 0.12)))
                    .opacity(lifted ? 0 : 1)
            }
            .frame(width: 54, height: 54)
            Text(device.name)
                .font(.system(size: 11.5))
                .foregroundStyle(.white.opacity(0.9))
                .multilineTextAlignment(.center)
                .lineLimit(2)
                .frame(width: 96)
        }
        .opacity(device.connected ? 1 : 0.45)
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
        .help(device.connected ? "Trascinalo sul cerchio per collegarlo" : "Non raggiungibile: accendi il Bluetooth sul dispositivo")
    }
}

// MARK: Device panel

/// Everything this Mac can do with one device, shown after connecting (or when a
/// device is clicked), like the panel One UI opens after a drop.
private struct DeviceSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let deviceID: String

    var body: some View {
        if let device = model.devices.first(where: { $0.id == deviceID }) {
            VStack(spacing: 18) {
                header(device)
                if device.connected {
                    SettingsGroup { rows(device) }
                    if let note = note(device) {
                        Text(note.text)
                            .font(.rowDetail)
                            .foregroundStyle(note.isError ? Theme.destructive : Theme.mutedForeground)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 12)
                    }
                } else {
                    SettingsGroup {
                        SettingsRow("Non raggiungibile",
                                    detail: "Accendi il Bluetooth sul dispositivo e tienilo vicino al Mac: si collega da solo.") { EmptyView() }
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
            .onAppear { model.refreshWebcam() }
            // OBS's camera appears after its virtual camera was started once.
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in model.refreshWebcam() }
        }
    }

    private func header(_ device: Device) -> some View {
        VStack(spacing: 10) {
            HStack(spacing: 10) {
                MiniOrb(symbol: "laptopcomputer")
                Image(systemName: "ellipsis").font(.system(size: 14, weight: .bold)).foregroundStyle(Theme.mutedForeground)
                MiniOrb(symbol: device.symbol)
            }
            Text(device.name).font(.system(size: 16, weight: .semibold)).foregroundStyle(Theme.foreground)
            HStack(spacing: 8) {
                Text([device.model, status(device)].compactMap { $0 }.joined(separator: " · "))
                    .font(.rowDetail).foregroundStyle(Theme.mutedForeground)
                if let battery = device.battery { BatteryLabel(percent: battery) }
            }
        }
    }

    @ViewBuilder private func rows(_ device: Device) -> some View {
        let multiHere = model.multiControlDeviceID == device.id
        FeatureRow(symbol: "cursorarrow.motionlines", title: "Multi Control", detail: "Condividi tastiera e mouse",
                   busy: multiHere && model.multiControl == .connecting,
                   isOn: multiHere && (model.multiControl == .ready || model.multiControl == .controlling)) { on in
            on ? model.connectMultiControl(on: device) : model.disconnectMultiControl()
        }
        let storageHere = model.storageDeviceID == device.id
        let mountedURL: URL? = if storageHere, case .mounted(let url) = model.storage { url } else { nil }
        FeatureRow(symbol: "externaldrive.connected.to.line.below", title: "Condivisione archiviazione",
                   detail: "Accedi ai file di \(device.name) dal Finder",
                   busy: storageHere && { if case .connecting = model.storage { true } else { false } }(),
                   isOn: mountedURL != nil,
                   extra: mountedURL.map { url in AnyView(Button("Apri") { NSWorkspace.shared.open(url) }.buttonStyle(OutlineButtonStyle())) }) { on in
            on ? model.connectStorage(on: device) : model.disconnectStorage()
        }
        if device.kind == .phone {
            // Only phones host Camera share; tablets are guests like the Mac.
            let cameraHere = model.cameraShareDeviceID == device.id
            let cameraOn = cameraHere && [.ready, .starting, .streaming].contains(model.cameraShare)
            FeatureRow(symbol: "web.camera", title: "Condivisione fotocamera",
                       detail: cameraOn && model.webcam != nil ? "Scegli \"\(model.webcam!.name)\" nelle app video"
                                                               : "Usa la fotocamera di \(device.name) come webcam",
                       busy: cameraHere && [.connecting, .starting].contains(model.cameraShare),
                       isOn: cameraOn, extra: cameraExtra(cameraOn)) { on in
                on ? model.startCameraShare(on: device) : model.stopCameraShare()
            }
            FeatureRow(symbol: "personalhotspot", title: "Hotspot", detail: "Usa la connessione di \(device.name), senza password",
                       busy: model.hotspot == .requesting || { if case .joining = model.hotspot { true } else { false } }(),
                       isOn: model.hotspot.isJoined) { on in
                if on { model.connectToHotspot() }
            }
        }
        if device.kind == .tablet {
            let starting = { if case .starting = model.secondScreen { true } else { false } }()
            let screenOn = model.secondScreen == .streaming
            let supported = model.secondScreenSupported
            // Second screen runs over the cable (through adb for now): offered only
            // once adb is installed and a cable is really plugged in.
            FeatureRow(symbol: "display.2", title: "Secondo schermo",
                       detail: !supported
                           ? "Per ora richiede adb (Android platform-tools) sul Mac e il debug USB attivo sul tablet"
                           : model.usbCableAttached || screenOn
                           ? "Usa \(device.name) come schermo del Mac, con un cavo USB"
                           : "Collega \(device.name) al Mac con un cavo USB per usarlo come schermo",
                       busy: starting,
                       isOn: screenOn,
                       enabled: screenOn || starting || (supported && model.usbCableAttached)) { on in
                on ? model.requestSecondScreen() : model.stopSecondScreen()
            }
        }
    }

    /// Anteprima while on; otherwise how to get a system camera if there is none.
    private func cameraExtra(_ on: Bool) -> AnyView? {
        if on { return AnyView(Button("Anteprima") { model.showCameraPreview() }.buttonStyle(OutlineButtonStyle())) }
        if model.webcamAvailable != nil { return nil }
        if VirtualCamera.isBundled {
            return AnyView(Button("Installa webcam") { model.installVirtualCamera() }.buttonStyle(OutlineButtonStyle()))
        }
        if VirtualCamera.obsInstalled {
            return AnyView(Button("Apri OBS") {
                if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.obsproject.obs-studio") {
                    NSWorkspace.shared.openApplication(at: url, configuration: .init())
                }
            }.buttonStyle(OutlineButtonStyle()))
        }
        return AnyView(Button("Scarica OBS") { NSWorkspace.shared.open(URL(string: "https://obsproject.com/download")!) }
            .buttonStyle(OutlineButtonStyle()))
    }

    private func status(_ device: Device) -> String {
        switch model.link(for: device) {
        case .connected: String(localized: "Connesso")
        case .searching(let text): text
        case .waiting(let reason): reason
        case .off: String(localized: "Non connesso")
        }
    }

    /// The latest message from whatever is running with this device.
    private func note(_ device: Device) -> (text: String, isError: Bool)? {
        if model.multiControlDeviceID == device.id {
            switch model.multiControl {
            case .ready: return (String(localized: "Multi Control: spingi il puntatore oltre il bordo destro dello schermo. Esc tre volte per tornare al Mac."), false)
            case .controlling: return (String(localized: "Stai controllando \(device.name). Esc tre volte per tornare al Mac."), false)
            case .failed(let reason): return (reason, true)
            default: break
            }
        }
        if model.storageDeviceID == device.id {
            switch model.storage {
            case .connecting(let text): return (text, false)
            case .failed(let reason): return (reason, true)
            default: break
            }
        }
        switch model.cameraInstall {
        case .installing: return (String(localized: "Installazione della webcam…"), false)
        case .needsApproval: return (String(localized: "Consenti l'estensione in Impostazioni di Sistema > Generali > Elementi login ed estensioni."), false)
        case .installed: if device.kind == .phone && model.cameraShare == .off { return (String(localized: "Webcam installata: attiva Condivisione fotocamera."), false) }
        case .failed(let reason): if device.kind == .phone { return (reason, true) }
        case .unknown:
            if device.kind == .phone, model.webcamAvailable == nil, !VirtualCamera.isBundled, model.cameraShare == .off {
                return (VirtualCamera.obsInstalled
                    ? String(localized: "Per usarla come webcam: in OBS premi una volta \"Avvia fotocamera virtuale\", poi chiudi OBS.")
                    : String(localized: "Per usarla come webcam installa OBS (gratuito) e avvia una volta la sua fotocamera virtuale."), false)
            }
        }
        if model.cameraShareDeviceID == device.id {
            switch model.cameraShare {
            case .connecting: return (String(localized: "Collegamento alla fotocamera… Se il telefono chiede il permesso, consentilo."), false)
            case .starting: return (String(localized: "Avvio della fotocamera del telefono…"), false)
            case .failed(let reason): return (reason, true)
            default: break
            }
        }
        if device.kind == .phone {
            switch model.hotspot {
            case .joined(let ssid): return (String(localized: "Collegato a \(ssid)."), false)
            case .failed(let reason): return (reason, true)
            default: break
            }
        }
        if device.kind == .tablet {
            switch model.secondScreen {
            case .starting(let text): return (text, false)
            case .failed(let reason): return (reason, true)
            default: break
            }
        }
        return nil
    }
}

private struct MiniOrb: View {
    let symbol: String

    var body: some View {
        ZStack {
            Circle().fill(LinearGradient(stops: [
                .init(color: Color(red: 0.03, green: 0.03, blue: 0.07), location: 0.35),
                .init(color: Color(red: 0.22, green: 0.42, blue: 1), location: 1),
            ], startPoint: .topLeading, endPoint: .bottomTrailing))
            Image(systemName: symbol).font(.system(size: 16)).foregroundStyle(.white)
        }
        .frame(width: 48, height: 48)
    }
}

/// Icon, title, subtitle and a switch, separated from the switch by a hairline like One UI.
private struct FeatureRow: View {
    let symbol: String
    let title: LocalizedStringKey
    let detail: LocalizedStringKey
    var busy = false
    let isOn: Bool
    var extra: AnyView? = nil
    var enabled = true
    let set: (Bool) -> Void

    var body: some View {
        HStack(spacing: 14) {
            Image(systemName: symbol)
                .font(.system(size: 15))
                .foregroundStyle(Theme.mutedForeground)
                .frame(width: 22)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.rowTitle).foregroundStyle(Theme.foreground)
                Text(detail).font(.rowDetail).foregroundStyle(Theme.mutedForeground)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if let extra { extra }
            Rectangle().fill(Theme.border).frame(width: 1, height: 26)
            if busy {
                ProgressView().controlSize(.small).frame(width: 40)
            } else {
                Toggle(title, isOn: Binding(get: { isOn }, set: set))
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    .tint(Theme.primary)
                    .disabled(!enabled)
            }
        }
        .opacity(enabled ? 1 : 0.55)
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
    }
}

// MARK: Shared pieces

struct HotspotButton: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        switch model.hotspot {
        case .requesting, .joining:
            ProgressView().controlSize(.small)
        case .joined:
            Image(systemName: "checkmark").foregroundStyle(Theme.success)
                .accessibilityLabel(Text("Collegato"))
        default:
            Button("Connetti") { model.connectToHotspot() }
                .buttonStyle(OutlineButtonStyle())
        }
    }
}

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
