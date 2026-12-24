import SwiftUI
import AppKit

/// Shown in the main window until the user presses Fine: a welcome (with the
/// note that the app is not Samsung's), sign-in, a pretend device hub to try the
/// drag-to-connect gesture on, then where to find the project on GitHub.
/// Nothing in the demo really connects.
/// The step is not saved: quitting before Fine starts it over next time.
struct OnboardingView: View {
    enum Step: Int, CaseIterable { case welcome, account, demo, github }

    @Environment(AppModel.self) private var model
    /// The user moved past the welcome.
    let begin: () -> Void
    let finish: () -> Void
    @State private var step: Step = .welcome
    @State private var connectedOnce = false
    @State private var disconnectedOnce = false

    var body: some View {
        VStack(spacing: 0) {
            Group {
                switch step {
                case .welcome: WelcomeStep()
                // Only if still on this step: sign-in may finish after the user went back.
                case .account: AccountStep { if step == .account { go(to: .demo) } }
                case .demo: demo
                case .github: GitHubStep()
                }
            }
            .id(step)
            .transition(.asymmetric(insertion: .opacity.combined(with: .offset(x: 24)), removal: .opacity))
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            footer
        }
        // Clear of the traffic lights in the transparent title bar.
        .padding(.top, 44)
        // The same for everyone: the first look at the app does not depend on the desktop picture.
        .background { OnboardingBackground() }
        .environment(\.colorScheme, .dark)
    }

    // MARK: Demo

    /// The account's phones and tablets once signed in, or two examples.
    private var demoDevices: (devices: [Device], example: Bool) {
        if model.isSignedIn, !model.devices.isEmpty { return (Array(model.devices.prefix(4)), false) }
        return ([Device(id: "example.phone", name: "Galaxy S25 Ultra", kind: .phone),
                 Device(id: "example.tablet", name: "Galaxy Tab S10", kind: .tablet)], true)
    }

    private var demo: some View {
        let (devices, example) = demoDevices
        return VStack(spacing: 14) {
            VStack(spacing: 6) {
                Text("Prova come funziona")
                    .font(.system(size: 22, weight: .bold))
                Text(example ? "Una prova con dispositivi di esempio: non si collega niente davvero."
                             : "Questi sono i tuoi dispositivi. È solo una prova: non si collega niente davvero.")
                    .font(.system(size: 13))
                    .foregroundStyle(.white.opacity(0.7))
                    .multilineTextAlignment(.center)
            }
            .foregroundStyle(.white)
            HStack(spacing: 24) {
                GoalChip(done: connectedOnce, text: "Trascina un dispositivo sul cerchio")
                GoalChip(done: disconnectedOnce, text: "Trascinalo fuori per scollegarlo")
            }
            DemoHub(devices: devices, connectedOnce: $connectedOnce, disconnectedOnce: $disconnectedOnce)
                .id(example)
        }
        .padding(.horizontal, 28)
        .padding(.top, 8)
        .frame(maxWidth: 820)
    }

    // MARK: Footer

    private var footer: some View {
        ZStack {
            HStack(spacing: 6) {
                ForEach(Step.allCases, id: \.self) { item in
                    Capsule()
                        .fill(.white.opacity(item == step ? 0.9 : 0.25))
                        .frame(width: item == step ? 18 : 6, height: 6)
                }
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Text("Passaggio \(step.rawValue + 1) di \(Step.allCases.count)"))
            HStack {
                if step != .welcome {
                    Button("Indietro") { go(to: Step(rawValue: step.rawValue - 1) ?? .welcome) }
                        .buttonStyle(OnboardingButtonStyle(prominent: false))
                }
                Spacer()
                switch step {
                case .welcome:
                    Button("Inizia") { go(to: .account) }
                        .buttonStyle(OnboardingButtonStyle())
                        .keyboardShortcut(.defaultAction)
                case .account:
                    Button("Continua") { go(to: .demo) }
                        .buttonStyle(OnboardingButtonStyle())
                        .keyboardShortcut(.defaultAction)
                        .disabled(!model.isSignedIn)
                case .demo:
                    Button("Continua") { go(to: .github) }
                        .buttonStyle(OnboardingButtonStyle())
                        .keyboardShortcut(.defaultAction)
                case .github:
                    Button("Fine") { finish() }
                        .buttonStyle(OnboardingButtonStyle())
                        .keyboardShortcut(.defaultAction)
                }
            }
        }
        .padding(.horizontal, 28)
        .padding(.vertical, 20)
    }

    private func go(to next: Step) {
        if next != .welcome { begin() }
        withAnimation(.easeInOut(duration: 0.3)) { step = next }
    }
}

/// While the saved account is read at the first launch: whether the welcome is for
/// this user is not known yet, so only its backdrop (macOS may be asking for the
/// Keychain password meanwhile). If it can't be read, why, with a retry; signing out is
/// there too, so an item that never reads does not leave the window stuck here.
struct OnboardingWaitingView: View {
    @Environment(AppModel.self) private var model
    @State private var confirmSignOut = false

    var body: some View {
        VStack(spacing: 10) {
            if case .unreadable(let error) = model.account {
                Text("Non riesco a leggere l'account").font(.system(size: 13, weight: .medium))
                Text(verbatim: error)
                    .font(.system(size: 12))
                    .foregroundStyle(.white.opacity(0.6))
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 10) {
                    Button("Esci dall'account…") { confirmSignOut = true }
                        .buttonStyle(OnboardingButtonStyle(prominent: false))
                    Button("Riprova") { model.retryRestore() }
                        .buttonStyle(OnboardingButtonStyle())
                        .keyboardShortcut(.defaultAction)
                }
                .padding(.top, 6)
            } else {
                ProgressView().controlSize(.small)
                Text("Carico l'account…").font(.system(size: 13, weight: .medium))
                Text("Se macOS chiede la password del Portachiavi, consenti l'accesso a Galaxy Connect.")
                    .font(.system(size: 12))
                    .foregroundStyle(.white.opacity(0.6))
                    .multilineTextAlignment(.center)
            }
        }
        .frame(maxWidth: 440)
        .foregroundStyle(.white)
        .padding(28)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background { OnboardingBackground() }
        .environment(\.colorScheme, .dark)
        .confirmationDialog("Uscire dall'account Samsung?", isPresented: $confirmSignOut) {
            Button("Esci", role: .destructive) { model.signOut() }
        } message: {
            Text("Galaxy Connect rimuove chiavi e token da questo Mac. Gli altri dispositivi non cambiano.")
        }
    }
}

// MARK: Welcome

private struct WelcomeStep: View {
    var body: some View {
        ScrollView {
            VStack(spacing: 22) {
                Orb(size: 84, kind: .pc, glow: 0.75)
                    .frame(width: 120, height: 120)
                VStack(spacing: 8) {
                    Text("Benvenuto in Galaxy Connect")
                        .font(.system(size: 26, weight: .bold))
                    Text("Il tuo Mac insieme ai tuoi telefoni e tablet Galaxy.")
                        .font(.system(size: 14))
                        .foregroundStyle(.white.opacity(0.72))
                }
                .multilineTextAlignment(.center)
                Grid(horizontalSpacing: 36, verticalSpacing: 20) {
                    GridRow {
                        FeatureTile(symbol: "cursorarrow.motionlines", title: "Multi Control",
                                    detail: "Mouse e tastiera del Mac sul telefono o sul tablet")
                        FeatureTile(symbol: "doc.on.clipboard", title: "Appunti condivisi",
                                    detail: "Copia su un dispositivo, incolla sull'altro")
                    }
                    GridRow {
                        FeatureTile(symbol: "externaldrive.connected.to.line.below", title: "File nel Finder",
                                    detail: "La memoria del telefono come un disco")
                        FeatureTile(symbol: "phone", title: "Chiamate",
                                    detail: "Le chiamate al telefono squillano anche sul Mac")
                    }
                }
                .frame(maxWidth: 520)
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Image(systemName: "info.circle")
                    Text("Galaxy Connect è un progetto indipendente: non è affiliato a Samsung né approvato da Samsung. Galaxy è un marchio di Samsung Electronics.")
                        .fixedSize(horizontal: false, vertical: true)
                }
                .font(.system(size: 11.5))
                .foregroundStyle(.white.opacity(0.6))
                .frame(maxWidth: 520, alignment: .leading)
            }
            .foregroundStyle(.white)
            .padding(.horizontal, 28)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity)
        }
        .scrollBounceBehavior(.basedOnSize)
        .defaultScrollAnchor(.center)
    }
}

private struct FeatureTile: View {
    let symbol: String
    let title: LocalizedStringKey
    let detail: LocalizedStringKey

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: symbol)
                .font(.system(size: 15))
                .foregroundStyle(Color(red: 0.55, green: 0.65, blue: 1))
                .frame(width: 22)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.system(size: 13, weight: .semibold))
                Text(detail).font(.system(size: 12)).foregroundStyle(.white.opacity(0.65))
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}

// MARK: Account

private struct AccountStep: View {
    @Environment(AppModel.self) private var model
    /// Moves on to the demo (after signing in, or without an account).
    let next: () -> Void

    var body: some View {
        ScrollView {
            VStack(spacing: 22) {
                Image(systemName: "person.crop.circle")
                    .font(.system(size: 44, weight: .light))
                    .foregroundStyle(.white.opacity(0.9))
                    .frame(width: 96, height: 96)
                    .background(Circle().fill(.black.opacity(0.3)))
                    .overlay(Circle().strokeBorder(.white.opacity(0.1)))
                VStack(spacing: 8) {
                    Text("Accedi con il tuo account Samsung")
                        .font(.system(size: 24, weight: .bold))
                    Text("Usa lo stesso account del tuo telefono: così Galaxy Connect trova i tuoi telefoni e tablet. La password la inserisci solo sulla pagina di Samsung.")
                        .font(.system(size: 13.5))
                        .foregroundStyle(.white.opacity(0.72))
                        .fixedSize(horizontal: false, vertical: true)
                }
                .multilineTextAlignment(.center)
                .frame(maxWidth: 480)
                state
                    .frame(maxWidth: 440)
            }
            .foregroundStyle(.white)
            .padding(.horizontal, 28)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity)
        }
        .scrollBounceBehavior(.basedOnSize)
        .defaultScrollAnchor(.center)
        // Straight on to the demo, with the devices just found.
        .onChange(of: model.isSignedIn) { _, signedIn in
            guard signedIn else { return }
            Task {
                try? await Task.sleep(for: .seconds(1.2))
                if model.isSignedIn { next() }
            }
        }
    }

    @ViewBuilder private var state: some View {
        switch model.account {
        case .loading:
            HStack(spacing: 10) {
                ProgressView().controlSize(.small)
                Text("Carico l'account…").font(.system(size: 13))
            }
        case .signedOut:
            VStack(spacing: 12) {
                Button("Accedi con Samsung…") { model.signIn() }
                    .buttonStyle(OnboardingButtonStyle())
                if let error = model.accountError {
                    Text(error)
                        .font(.system(size: 12))
                        .foregroundStyle(Color(red: 1, green: 0.5, blue: 0.48))
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Label("Tieni acceso il Bluetooth del Mac: serve per registrarlo sul tuo account.", systemImage: "dot.radiowaves.left.and.right")
                    .font(.system(size: 12))
                    .foregroundStyle(.white.opacity(0.6))
                Button("Continua senza accedere") { next() }
                    .buttonStyle(.plain)
                    .font(.system(size: 12.5))
                    .foregroundStyle(.white.opacity(0.75))
                    .padding(.top, 4)
                    .help("Potrai accedere più tardi in Generale.")
            }
        case .unreadable(let error):
            VStack(spacing: 12) {
                Button("Riprova") { model.retryRestore() }
                    .buttonStyle(OnboardingButtonStyle())
                Text(verbatim: error)
                    .font(.system(size: 12))
                    .foregroundStyle(Color(red: 1, green: 0.5, blue: 0.48))
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
        case .signingIn(let text):
            HStack(spacing: 12) {
                ProgressView().controlSize(.small)
                Text(text).font(.system(size: 13))
                Button("Annulla") { model.cancelSignIn() }
                    .buttonStyle(OnboardingButtonStyle(prominent: false))
            }
        case .signedIn(let login):
            VStack(spacing: 12) {
                HStack(spacing: 8) {
                    Image(systemName: "checkmark.circle.fill").foregroundStyle(Theme.success)
                    Text("Account collegato").font(.system(size: 14, weight: .semibold))
                    RevealableText(text: login)
                }
                if model.devices.isEmpty {
                    Text("Nessun dispositivo Galaxy è registrato su questo account.")
                        .font(.system(size: 12.5))
                        .foregroundStyle(.white.opacity(0.65))
                } else {
                    HStack(spacing: 18) {
                        ForEach(model.devices.prefix(4)) { device in
                            HStack(spacing: 6) {
                                DeviceGlyph(kind: device.kind, size: 14)
                                Text(device.name).font(.system(size: 12.5)).lineLimit(1)
                            }
                            .foregroundStyle(.white.opacity(0.8))
                        }
                    }
                }
            }
        }
    }
}

// MARK: Demo hub

/// A ticked or open goal above the demo hub.
private struct GoalChip: View {
    let done: Bool
    let text: LocalizedStringKey

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: done ? "checkmark.circle.fill" : "circle")
                .foregroundStyle(done ? Theme.success : .white.opacity(0.45))
                .contentTransition(.symbolEffect(.replace))
            Text(text)
        }
        .font(.system(size: 12))
        .foregroundStyle(.white.opacity(done ? 0.9 : 0.75))
        .animation(.easeInOut(duration: 0.25), value: done)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(done ? .isSelected : [])
    }
}

/// The Dispositivi hub in miniature, with nothing behind it: dropping a device on
/// the orb pretends to start Multi Control, dragging it out lets it go.
private struct DemoHub: View {
    let devices: [Device]
    @Binding var connectedOnce: Bool
    @Binding var disconnectedOnce: Bool

    @State private var drag: (id: String, location: CGPoint)?
    @State private var sky: CGRect = .zero
    /// Docked devices and where they sit, as an offset from the orb's centre.
    @State private var spots: [String: CGSize] = [:]
    @State private var connecting: Set<String> = []
    @State private var flare = Date.distantPast
    @State private var bubbleChange = Date.distantPast
    @State private var message: String?
    @State private var messageVersion = 0
    /// Bumped with every drop of a device on the orb, so a pretend connection from an
    /// earlier drop does not finish a later one.
    @State private var drops: [String: Int] = [:]

    static let orbSize: CGFloat = 88
    static let bubbleSize: CGFloat = orbSize * 2.8
    static let deviceSize: CGFloat = 46
    static let dockDistance: CGFloat = orbSize / 2 + deviceSize / 2 + 24
    static let space = "onboarding.hub"

    @AppStorage(Prefs.deviceName) private var customName = ""
    private var macName: String { customName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? MacName.system : customName }
    private var docked: [Device] { devices.filter { spots[$0.id] != nil } }
    private var waiting: [Device] { devices.filter { spots[$0.id] == nil } }
    private var orbCenter: CGPoint { CGPoint(x: sky.midX, y: sky.midY) }
    private var bubbleOpen: Bool { drag != nil }
    private var draggingWaiting: Bool { drag.map { spots[$0.id] == nil } ?? false }

    private var overBubble: Bool {
        guard let drag else { return false }
        return hypot(drag.location.x - orbCenter.x, drag.location.y - orbCenter.y) < Self.bubbleSize / 2
    }

    var body: some View {
        VStack(spacing: 0) {
            ZStack {
                ParticleField(orbRadius: Self.orbSize / 2, gatherRadius: Self.bubbleSize / 2,
                              gathered: bubbleOpen, since: bubbleChange, flare: flare)
                Bubble(size: Self.bubbleSize, lit: overBubble)
                    .frame(width: Self.bubbleSize, height: Self.bubbleSize)
                    .opacity(bubbleOpen ? 1 : 0)
                    .scaleEffect(bubbleOpen ? (overBubble && draggingWaiting ? 1.03 : 1) : Self.orbSize / Self.bubbleSize)
                Orb(size: Self.orbSize, kind: .pc, glow: overBubble ? 1 : (bubbleOpen ? 0.8 : 0.55), flare: flare)
                ForEach(docked) { dockedDevice($0) }
                Text(macName)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.white)
                    .shadow(color: .black.opacity(0.4), radius: 4)
                    .offset(y: Self.orbSize / 2 + 20)
                    .opacity(docked.isEmpty ? 1 : 0)
                    .allowsHitTesting(false)
            }
            .frame(maxWidth: .infinity, minHeight: 200, maxHeight: .infinity)
            .onGeometryChange(for: CGRect.self) { $0.frame(in: .named(Self.space)) } action: { sky = $0 }

            Text(hint)
                .font(.system(size: 13))
                .foregroundStyle(.white.opacity(0.85))
                .multilineTextAlignment(.center)
                .contentTransition(.opacity)
                .animation(.easeInOut(duration: 0.25), value: hint)
                .padding(.horizontal, 24)
                .padding(.bottom, 12)

            tray
                .padding(.horizontal, 10)
                .padding(.bottom, 10)
        }
        .overlay(alignment: .topLeading) {
            if let drag, let device = waiting.first(where: { $0.id == drag.id }) {
                DeviceGlyph(kind: device.kind, size: 20)
                    .foregroundStyle(.white)
                    .frame(width: 48, height: 48)
                    .background(Circle().fill(Color(white: overBubble ? 0.24 : 0.2)))
                    .overlay(Circle().strokeBorder(.white.opacity(overBubble ? 0.4 : 0.12)))
                    .shadow(color: .black.opacity(0.35), radius: 10, y: 4)
                    .position(drag.location)
                    .allowsHitTesting(false)
                    .transition(.identity)
            }
        }
        .coordinateSpace(.named(Self.space))
        .animation(.spring(duration: 0.5, bounce: 0.25), value: docked.map(\.id))
        .animation(.spring(duration: 0.45, bounce: 0.2), value: bubbleOpen)
        .animation(.spring(duration: 0.3, bounce: 0.2), value: overBubble)
        .onChange(of: bubbleOpen) { bubbleChange = .now }
    }

    private var hint: String {
        if draggingWaiting { return String(localized: "Verrà avviato Multi Control.") }
        if drag != nil {
            return overBubble ? String(localized: "Trascinalo fuori dal cerchio per scollegarlo.") : String(localized: "Rilascia per scollegarlo.")
        }
        if let message { return message }
        if !connectedOnce { return String(localized: "Trascina un dispositivo sul cerchio per connetterlo.") }
        if !disconnectedOnce { return String(localized: "Ora trascinalo fuori dal cerchio per scollegarlo.") }
        return String(localized: "Ecco fatto. Premi Fine per iniziare a usare Galaxy Connect.")
    }

    @ViewBuilder private func dockedDevice(_ device: Device) -> some View {
        let spot = spots[device.id] ?? .zero
        let held = drag?.id == device.id
        let place = held ? (drag.map { offset(of: $0.location) } ?? spot) : spot
        let live = !connecting.contains(device.id)
        ZStack {
            Tether(offset: place, from: Self.orbSize / 2, to: Self.deviceSize / 2)
                .stroke(.white.opacity(0.7), lineWidth: 1.2)
                .opacity(live && !held ? 1 : 0)
                .allowsHitTesting(false)
            Circle()
                .strokeBorder(.white.opacity(0.22), lineWidth: 1)
                .frame(width: Self.deviceSize, height: Self.deviceSize)
                .offset(spot)
                .opacity(held ? 1 : 0)
                .allowsHitTesting(false)
            DemoDockedDevice(device: device, connecting: !live)
                .offset(place)
                .dragOrTap(in: Self.space) {
                    tapped(device)
                } moved: { location in
                    pickUp(device, at: location)
                } ended: {
                    dockedDropped(device)
                }
                .accessibilityAction(named: Text("Disconnetti")) { release(device) }
        }
        .transition(.asymmetric(insertion: .identity, removal: .scale(scale: 0.3).combined(with: .opacity)))
    }

    private var tray: some View {
        HStack(alignment: .top, spacing: 28) {
            ForEach(waiting) { device in
                DemoTrayItem(device: device, lifted: drag?.id == device.id)
                    .dragOrTap(in: Self.space) { tapped(device) } moved: { pickUp(device, at: $0) } ended: { trayDropped(device) }
                    .accessibilityAction(named: Text("Connetti")) { land(device, at: dock(freeAngle(near: .pi * 0.75, excluding: device.id))) }
                    .transition(.scale(scale: 0.5).combined(with: .opacity))
            }
            if waiting.isEmpty {
                Text("Tutti i dispositivi sono collegati.")
                    .font(.system(size: 12))
                    .foregroundStyle(.white.opacity(0.5))
                    .frame(maxWidth: .infinity, minHeight: 70)
            }
        }
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity)
    }

    // MARK: Gestures

    private func tapped(_ device: Device) {
        show(String(localized: "Nell'app, un clic apre il pannello con tutte le funzioni di \(device.name)."), for: 4)
    }

    private func pickUp(_ device: Device, at location: CGPoint) {
        if drag?.id != device.id {
            withAnimation(.spring(duration: 0.3, bounce: 0.15)) { drag = (device.id, location) }
        }
        drag = (device.id, location)
    }

    private func trayDropped(_ device: Device) {
        guard let drag, drag.id == device.id else { return }
        guard overBubble else {
            withAnimation(.spring(duration: 0.35, bounce: 0.2)) { self.drag = nil }
            return
        }
        self.drag = nil
        land(device, at: offset(of: drag.location))
    }

    /// Docks a device where it was let go (or, from VoiceOver's Connetti action, down and to
    /// the left of the orb) and pretends to connect it.
    private func land(_ device: Device, at landing: CGSize) {
        spots[device.id] = landing
        connecting.insert(device.id)
        show(String(localized: "Mi collego a \(device.name)…"))
        DispatchQueue.main.async {
            withAnimation(.spring(duration: 0.6, bounce: 0.22)) {
                spots[device.id] = dock(freeAngle(near: angle(of: landing), excluding: device.id))
            }
        }
        // A pretend connection: a moment of "connecting", then the flare as in the real hub.
        let drop = (drops[device.id] ?? 0) + 1
        drops[device.id] = drop
        Task {
            try? await Task.sleep(for: .seconds(1.3))
            guard drops[device.id] == drop, spots[device.id] != nil, connecting.contains(device.id) else { return }
            _ = withAnimation(.easeInOut(duration: 0.35)) { connecting.remove(device.id) }
            flare = .now
            show(String(localized: "Multi Control attivato"), for: 3)
            withAnimation { connectedOnce = true }
        }
    }

    private func dockedDropped(_ device: Device) {
        guard let drag, drag.id == device.id else { return }
        let inside = overBubble
        let at = offset(of: drag.location)
        // Pulled out while still "connecting", it was never connected: no goal ticked.
        let wasConnected = !connecting.contains(device.id)
        withAnimation(.spring(duration: 0.45, bounce: 0.25)) {
            if inside {
                spots[device.id] = dock(freeAngle(near: angle(of: at), excluding: device.id))
            } else {
                spots[device.id] = nil
                connecting.remove(device.id)
            }
            self.drag = nil
        }
        guard !inside else { return }
        show(String(localized: "\(device.name) scollegato"), for: 3)
        if wasConnected { withAnimation { disconnectedOnce = true } }
    }

    /// What dragging a docked device out of the bubble does, for VoiceOver's Disconnetti action.
    private func release(_ device: Device) {
        let wasConnected = !connecting.contains(device.id)
        withAnimation(.spring(duration: 0.45, bounce: 0.25)) {
            spots[device.id] = nil
            connecting.remove(device.id)
        }
        show(String(localized: "\(device.name) scollegato"), for: 3)
        if wasConnected { withAnimation { disconnectedOnce = true } }
    }

    private func show(_ text: String?, for seconds: Double? = nil) {
        messageVersion += 1
        message = text
        guard let seconds else { return }
        let version = messageVersion
        Task {
            try? await Task.sleep(for: .seconds(seconds))
            if messageVersion == version { message = nil }
        }
    }

    // MARK: Docking places

    private func offset(of point: CGPoint) -> CGSize { CGSize(width: point.x - orbCenter.x, height: point.y - orbCenter.y) }
    private func angle(of offset: CGSize) -> Double { atan2(offset.height, offset.width) }
    private func dock(_ angle: Double) -> CGSize { CGSize(width: cos(angle) * Self.dockDistance, height: sin(angle) * Self.dockDistance) }

    private func freeAngle(near wanted: Double, excluding id: String) -> Double {
        let others = docked.filter { $0.id != id }.compactMap { spots[$0.id] }.map(angle(of:))
        let gap = 0.8
        func free(_ a: Double) -> Bool { others.allSatisfy { abs(remainder(a - $0, 2 * .pi)) >= gap } }
        for step in 0..<13 {
            for sign in [1.0, -1.0] where free(wanted + sign * Double(step) * 0.25) {
                return wanted + sign * Double(step) * 0.25
            }
        }
        return wanted
    }
}

private struct DemoDockedDevice: View {
    let device: Device
    let connecting: Bool
    private static let size = DemoHub.deviceSize

    var body: some View {
        ZStack {
            if connecting {
                Circle().fill(Color(white: 0.2)).frame(width: Self.size, height: Self.size)
                DeviceGlyph(kind: device.kind, size: 18).foregroundStyle(.white)
                ConnectingArc().frame(width: Self.size + 6, height: Self.size + 6)
            } else {
                Orb(size: Self.size, kind: device.kind, glow: 0.4)
                    .frame(width: Self.size, height: Self.size)
                    .transition(.opacity)
            }
        }
        .frame(width: Self.size + 10, height: Self.size + 10)
        .contentShape(Circle())
        .help(device.name)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: device.name))
        .accessibilityValue(connecting ? Text("Connessione in corso") : Text("Connesso"))
    }
}

private struct DemoTrayItem: View {
    let device: Device
    let lifted: Bool
    @State private var hovering = false

    var body: some View {
        VStack(spacing: 7) {
            ZStack {
                Circle()
                    .strokeBorder(.white.opacity(0.18), lineWidth: 1)
                    .opacity(lifted ? 1 : 0)
                DeviceGlyph(kind: device.kind, size: 20)
                    .foregroundStyle(.white)
                    .frame(width: 48, height: 48)
                    .background(Circle().fill(.white.opacity(hovering ? 0.2 : 0.12)))
                    .opacity(lifted ? 0 : 1)
            }
            .frame(width: 48, height: 48)
            Text(device.name)
                .font(.system(size: 11.5))
                .foregroundStyle(.white.opacity(0.9))
                .multilineTextAlignment(.center)
                .lineLimit(2)
                .frame(width: 92)
        }
        .contentShape(Rectangle())
        // The keyboard focus ring follows a rounded shape, like the hub's own corners.
        .contentShape(.focusEffect, RoundedRectangle(cornerRadius: 14, style: .continuous))
        .onHover { hovering = $0 }
        .help("Trascinalo sul cerchio per collegarlo")
        .accessibilityElement(children: .combine)
    }
}

// MARK: Background

/// Deep night sky in the orb's colours: violet light above, where the orb sits,
/// blue rising from the bottom corners, and still stars that slowly twinkle.
private struct OnboardingBackground: View {
    private static let violet = Color(red: 0.45, green: 0.3, blue: 0.95)
    private static let blue = Color(red: 0.22, green: 0.42, blue: 1)

    var body: some View {
        GeometryReader { proxy in
            let size = max(proxy.size.width, proxy.size.height)
            ZStack {
                Color(red: 0.02, green: 0.02, blue: 0.05)
                RadialGradient(colors: [Self.violet.opacity(0.32), Self.violet.opacity(0.08), .clear],
                               center: UnitPoint(x: 0.5, y: 0.22), startRadius: 0, endRadius: size * 0.55)
                RadialGradient(colors: [Self.blue.opacity(0.22), .clear],
                               center: UnitPoint(x: 0.05, y: 1.05), startRadius: 0, endRadius: size * 0.6)
                RadialGradient(colors: [Self.violet.opacity(0.16), .clear],
                               center: UnitPoint(x: 0.98, y: 0.95), startRadius: 0, endRadius: size * 0.45)
                StarField()
            }
        }
        .ignoresSafeArea()
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

/// The hub's specks of light, standing still: scattered over the whole window,
/// each twinkling at its own pace.
private struct StarField: View {
    @Environment(\.ambientMotion) private var motion
    @Environment(\.ambientClock) private var clock

    private struct Star { var x, y, size, phase, speed, brightness: Double }

    private static let stars: [Star] = {
        var seed: UInt64 = 0x9E3779B97F4A7C15
        func next() -> Double {
            seed = seed &* 6364136223846793005 &+ 1442695040888963407
            return Double(seed >> 11) / Double(1 << 53)
        }
        return (0..<170).map { _ in
            let big = next() < 0.12
            return Star(x: next(), y: next(), size: big ? 2.2 + next() * 0.9 : 0.9 + next() * 1.0,
                        phase: next() * 2 * .pi, speed: 0.6 + next() * 1.4, brightness: 0.35 + next() * 0.55)
        }
    }()

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 20, paused: motion.isPaused)) { context in
            // With Reduce Motion the stars keep a fixed brightness.
            let t = motion == .reduced ? 0 : clock.time(at: context.date, motion: motion)
            Canvas { canvas, size in
                for star in Self.stars {
                    let twinkle = 0.55 + 0.45 * sin(t * star.speed + star.phase)
                    let opacity = star.brightness * twinkle
                    let point = CGPoint(x: star.x * size.width, y: star.y * size.height)
                    canvas.fill(Path(ellipseIn: CGRect(x: point.x - star.size / 2, y: point.y - star.size / 2,
                                                       width: star.size, height: star.size)),
                                with: .color(.white.opacity(opacity)))
                }
            }
        }
    }
}

// MARK: GitHub

/// The last step: a star for the project, and where to report problems.
private struct GitHubStep: View {
    private static let repository = URL(string: "https://github.com/MineraleYT/galaxy-connect")!
    /// Goes up each time the star's animation should play.
    @State private var plays = 0

    var body: some View {
        ScrollView {
            VStack(spacing: 22) {
                StarBurst(plays: plays)
                    .frame(width: 96, height: 96)
                    .background(Circle().fill(.black.opacity(0.3)))
                    .overlay(Circle().strokeBorder(.white.opacity(0.1)))
                    .accessibilityHidden(true)
                VStack(spacing: 8) {
                    Text("Tutto pronto!")
                        .font(.system(size: 24, weight: .bold))
                    Text("Galaxy Connect è gratuito e open source. Se ti piace, metti una stella al progetto su GitHub: aiuta altre persone a trovarlo.")
                        .font(.system(size: 13.5))
                        .foregroundStyle(.white.opacity(0.72))
                        .fixedSize(horizontal: false, vertical: true)
                }
                // GitHub has no address that adds the star by itself: it is a click on the project's page.
                Link(destination: Self.repository) {
                    Label("Metti una stella su GitHub", systemImage: "star")
                }
                .buttonStyle(OnboardingButtonStyle())
                .onHover { if $0 { plays += 1 } }
                VStack(spacing: 10) {
                    Text("Qualcosa non funziona? Apri una issue su GitHub e descrivi il problema.")
                        .font(.system(size: 12.5))
                        .foregroundStyle(.white.opacity(0.72))
                        .fixedSize(horizontal: false, vertical: true)
                    Link("Apri una issue", destination: Self.repository.appending(path: "issues/new/choose"))
                        .buttonStyle(OnboardingButtonStyle(prominent: false))
                }
                .padding(.top, 8)
            }
            .multilineTextAlignment(.center)
            .frame(maxWidth: 480)
            .foregroundStyle(.white)
            .padding(.horizontal, 28)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity)
        }
        .scrollBounceBehavior(.basedOnSize)
        .defaultScrollAnchor(.center)
        .task {
            // Once the step has slid in.
            try? await Task.sleep(for: .seconds(0.5))
            if !Task.isCancelled { plays += 1 }
        }
    }
}

/// A star being given, like on GitHub: the outline shrinks, then pops back filled
/// in gold while a ring and sparks fly out. With Reduce Motion it is just the gold star.
private struct StarBurst: View {
    let plays: Int
    @Environment(\.ambientMotion) private var motion

    private struct Pose {
        var scale = 1.0
        var angle = 0.0
        /// 0 outline, 1 gold.
        var fill = 0.0
        /// How far the ring and the sparks have gone, 0 to 1; they show only in between.
        var burst = 0.0
    }

    private static let gold = Color(red: 1, green: 0.8, blue: 0.35)
    private static let sparkColors = [gold, Color(red: 0.55, green: 0.65, blue: 1), Color(red: 1, green: 0.55, blue: 0.7)]

    var body: some View {
        if motion == .reduced {
            star(Pose(fill: 1))
        } else {
            Color.clear
                .keyframeAnimator(initialValue: Pose(), trigger: plays) { content, pose in
                    content
                        .overlay { sparks(pose.burst) }
                        .overlay { star(pose) }
                } keyframes: { _ in
                    // Each track starts with a move, so a replay begins from the outline again.
                    KeyframeTrack(\.scale) {
                        MoveKeyframe(1)
                        CubicKeyframe(0.45, duration: 0.18)
                        SpringKeyframe(1, duration: 0.7, spring: .bouncy(duration: 0.4, extraBounce: 0.2))
                    }
                    KeyframeTrack(\.angle) {
                        MoveKeyframe(0)
                        CubicKeyframe(-36, duration: 0.18)
                        SpringKeyframe(0, duration: 0.7, spring: .bouncy(duration: 0.45))
                    }
                    KeyframeTrack(\.fill) {
                        MoveKeyframe(0)
                        LinearKeyframe(0, duration: 0.16)
                        LinearKeyframe(1, duration: 0.06)
                    }
                    KeyframeTrack(\.burst) {
                        MoveKeyframe(0)
                        LinearKeyframe(0, duration: 0.18)
                        LinearKeyframe(1, duration: 0.65, timingCurve: .easeOut)
                    }
                }
        }
    }

    private func star(_ pose: Pose) -> some View {
        ZStack {
            Image(systemName: "star").foregroundStyle(.white.opacity(0.7)).opacity(1 - pose.fill)
            Image(systemName: "star.fill").foregroundStyle(Self.gold).opacity(pose.fill)
        }
        .font(.system(size: 40))
        .scaleEffect(pose.scale)
        .rotationEffect(.degrees(pose.angle))
    }

    /// Reaches past the circle around the star, without taking room in the layout.
    private func sparks(_ progress: Double) -> some View {
        let fade = 1 - progress
        let diameter = 28 + 84 * progress
        return ZStack {
            Circle()
                .stroke(Self.gold.opacity(0.7 * fade), lineWidth: 5 * fade)
                .frame(width: diameter, height: diameter)
            ForEach(0..<12, id: \.self) { index in
                let long = index.isMultiple(of: 2)
                let dot = (long ? 6 : 4) * fade
                Circle()
                    .fill(Self.sparkColors[index % 3].opacity(min(1, fade * 2)))
                    .frame(width: dot, height: dot)
                    .offset(y: -(22 + (long ? 54 : 40) * progress))
                    .rotationEffect(.degrees(Double(index) * 30))
            }
        }
        .frame(width: 170, height: 170)
        .opacity(progress > 0 && progress < 1 ? 1 : 0)
        .allowsHitTesting(false)
    }
}

// MARK: Buttons

/// A pill on the onboarding's dark backdrop: filled blue, or a quiet outline.
private struct OnboardingButtonStyle: ButtonStyle {
    var prominent = true
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 13, weight: .semibold))
            .foregroundStyle(.white)
            .padding(.horizontal, prominent ? 22 : 16)
            .frame(minWidth: prominent ? 120 : 0, minHeight: 34)
            .background {
                Capsule().fill(prominent ? AnyShapeStyle(Theme.primary) : AnyShapeStyle(.white.opacity(0.08)))
                    .opacity(configuration.isPressed ? 0.8 : 1)
            }
            .overlay(Capsule().strokeBorder(.white.opacity(prominent ? 0 : 0.14)))
            .opacity(isEnabled ? 1 : 0.4)
            .contentShape(Capsule())
    }
}
