import SwiftUI

/// The menu bar window. Styled after T3 Code's dropdown menus:
/// 28 pt rows, muted icons, shortcuts aligned right, group labels.
struct MenuBarMenu: View {
    @Environment(AppModel.self) private var model
    @AppStorage(Prefs.clipboardHistory) private var history = 5

    private var noDevice: LocalizedStringKey {
        switch model.account {
        case .loading: "Carico l'account…"
        case .unreadable: "Non riesco a leggere l'account"
        case .signedOut: "Accedi per collegare il telefono"
        case .signingIn, .signedIn: "Nessun telefono"
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if !model.continueSuggestions.isEmpty {
                Text("Continua app").menuLabel()
                ForEach(model.continueSuggestions) { suggestion in
                    ContinueRow(suggestion: suggestion)
                }
                MenuSeparator()
            }

            if model.devices.isEmpty {
                Text(noDevice).menuLabel()
            } else {
                Text("Dispositivi").menuLabel()
                ForEach(model.devices) { device in
                    DeviceMenuRow(device: device)
                }
            }

            let playing = model.devices.filter { $0.connected && $0.kind == .phone && model.phoneMediaOn($0) }
            if !playing.isEmpty {
                MenuSeparator()
                Text("In riproduzione").menuLabel()
                ForEach(playing) { device in
                    NowPlayingView(device: device)
                        .padding(.horizontal, 8)
                        .padding(.bottom, 4)
                }
            }

            if history > 0 && !model.recentClips.isEmpty {
                MenuSeparator()
                Text("Appunti recenti").menuLabel()
                TimelineView(.periodic(from: .now, by: 30)) { context in
                    VStack(spacing: 0) {
                        ForEach(model.recentClips.prefix(history)) { clip in
                            ClipRow(clip: clip, now: context.date)
                        }
                    }
                }
            }

            MenuSeparator()
            OpenMainWindowButton(page: .general, title: "Impostazioni…")
                .buttonStyle(MenuRowButtonStyle(symbol: "gearshape", shortcut: "⌘,"))
            MenuRow(title: "Esci da Galaxy Connect", symbol: "power", shortcut: "⌘Q") {
                NSApp.terminate(nil)
            }
        }
        .padding(4)
        .frame(width: 300)
    }
}

enum MenuTrailing { case none, progress, check }

private extension View {
    func menuLabel() -> some View {
        self
            .font(.system(size: 12, weight: .medium))
            .foregroundStyle(Theme.mutedForeground)
            .padding(.horizontal, 8)
            .padding(.top, 6)
            .padding(.bottom, 4)
    }
}

private struct MenuSeparator: View {
    var body: some View {
        Rectangle().fill(Theme.border).frame(height: 1).padding(.vertical, 4).padding(.horizontal, -4)
    }
}

private struct MenuRow: View {
    let title: LocalizedStringKey
    let symbol: String
    var shortcut: String?
    var trailing: MenuTrailing = .none
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack {
                Text(title)
                Spacer(minLength: 8)
                switch trailing {
                case .none: EmptyView()
                case .progress: ProgressView().controlSize(.mini)
                case .check: Image(systemName: "checkmark").font(.system(size: 11, weight: .semibold)).foregroundStyle(Theme.success)
                }
            }
        }
        .buttonStyle(MenuRowButtonStyle(symbol: symbol, shortcut: shortcut))
    }
}

struct MenuRowButtonStyle: ButtonStyle {
    let symbol: String
    var shortcut: String?

    func makeBody(configuration: Configuration) -> some View {
        MenuRowBody(symbol: symbol, shortcut: shortcut, pressed: configuration.isPressed) {
            configuration.label
        }
    }
}

private struct MenuRowBody<Label: View>: View {
    let symbol: String
    var shortcut: String?
    var pressed: Bool
    @ViewBuilder var label: Label
    @State private var hovering = false
    @Environment(\.isEnabled) private var enabled

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: symbol)
                .font(.system(size: 13))
                .frame(width: 16)
                .foregroundStyle(Theme.mutedForeground)
            label
                .font(.system(size: 13))
                .foregroundStyle(Theme.foreground)
            Spacer(minLength: 8)
            if let shortcut {
                Text(shortcut).font(.system(size: 11)).tracking(0.4).foregroundStyle(Theme.mutedForeground)
            }
        }
        .padding(.horizontal, 8)
        .frame(height: Theme.rowHeight)
        .background((hovering || pressed) && enabled ? Theme.hover : .clear, in: RoundedRectangle(cornerRadius: 4, style: .continuous))
        .contentShape(Rectangle())
        .opacity(enabled ? 1 : 0.5)
        .onHover { hovering = $0 }
    }
}

private struct MenuSwitchRow: View {
    let title: LocalizedStringKey
    let symbol: String
    @Binding var isOn: Bool
    @Environment(\.isEnabled) private var enabled

    var body: some View {
        Button { isOn.toggle() } label: {
            HStack {
                Text(title)
                Spacer()
                Toggle(title, isOn: $isOn)
                    .labelsHidden().toggleStyle(.switch).controlSize(.mini).tint(Theme.primary)
                    .allowsHitTesting(false)
            }
        }
        .buttonStyle(MenuRowButtonStyle(symbol: symbol))
        .accessibilityRepresentation { Toggle(title, isOn: $isOn) }
    }
}

/// A history entry: preview, where it was copied and how long ago. Click to copy it again.
private struct ClipRow: View {
    @Environment(AppModel.self) private var model
    let clip: ClipItem
    let now: Date
    @State private var hovering = false

    var body: some View {
        Button { model.copyAgain(clip) } label: {
            HStack(spacing: 8) {
                preview
                VStack(alignment: .leading, spacing: 1) {
                    Text(clip.title).lineLimit(1).truncationMode(.middle).foregroundStyle(Theme.foreground)
                    Text(clip.subtitle(at: now)).font(.system(size: 11)).monospacedDigit().foregroundStyle(Theme.mutedForeground).lineLimit(1)
                }
                Spacer(minLength: 0)
            }
            .font(.system(size: 13))
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(hovering ? Theme.hover : .clear, in: RoundedRectangle(cornerRadius: 4, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help("Copia di nuovo")
    }

    @ViewBuilder private var preview: some View {
        if let thumbnail = clip.thumbnail {
            Image(nsImage: thumbnail)
                .resizable()
                .aspectRatio(contentMode: .fill)
                .frame(width: 26, height: 26)
                .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 4, style: .continuous).strokeBorder(Theme.border))
        } else {
            Image(systemName: clip.isImage ? "photo" : "text.alignleft")
                .font(.system(size: 12))
                .foregroundStyle(Theme.mutedForeground)
                .frame(width: 26, height: 26)
        }
    }
}

/// A page open on a device: click to open it in the Mac's default browser.
/// Its domain appears once the device has sent the page (asked while the row is shown).
private struct ContinueRow: View {
    @Environment(AppModel.self) private var model
    let suggestion: ContinueSuggestion
    @State private var hovering = false

    var body: some View {
        Button { model.continueApp(suggestion) } label: {
            HStack(spacing: 8) {
                ZStack(alignment: .bottomTrailing) {
                    Image(systemName: "globe")
                        .font(.system(size: 15))
                        .foregroundStyle(Theme.mutedForeground)
                        .frame(width: 26, height: 26)
                    // The device's badge, like Windows' taskbar icon.
                    DeviceGlyph(kind: suggestion.deviceKind, size: 9, filled: true)
                        .foregroundStyle(Theme.foreground)
                        .padding(2)
                        .background(Theme.ground, in: Circle())
                        .offset(x: 3, y: 3)
                }
                VStack(alignment: .leading, spacing: 1) {
                    Text(suggestion.domain ?? suggestion.appName)
                        .lineLimit(1).truncationMode(.middle).foregroundStyle(Theme.foreground)
                    Text(subtitle).font(.system(size: 11)).foregroundStyle(Theme.mutedForeground).lineLimit(1)
                }
                Spacer(minLength: 8)
                if suggestion.opening {
                    ProgressView().controlSize(.mini)
                } else {
                    Image(systemName: "arrow.up.forward.app")
                        .font(.system(size: 12))
                        .foregroundStyle(Theme.mutedForeground)
                }
            }
            .font(.system(size: 13))
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(hovering ? Theme.hover : .clear, in: RoundedRectangle(cornerRadius: 4, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help("Apri nel browser del Mac")
        // Again when the device moves to another page.
        .task(id: suggestion.announcement) { await model.loadPage(for: suggestion) }
    }

    private var subtitle: String {
        suggestion.domain == nil
            ? String(localized: "Da \(suggestion.deviceName)")
            : "\(suggestion.appName) · \(suggestion.deviceName)"
    }
}

/// A device in the menu. Clicking it opens its actions in a native menu to the
/// right of the row, like a macOS submenu (a SwiftUI `Menu` would drop down below).
private struct DeviceMenuRow: View {
    @Environment(AppModel.self) private var model
    @Environment(\.openWindow) private var openWindow
    let device: Device
    @State private var hovering = false
    @State private var anchor = ViewAnchor()

    var body: some View {
        Button { showMenu() } label: {
            HStack(spacing: 8) {
                DeviceGlyph(kind: device.kind, size: 16)
                    .frame(width: 16)
                    .foregroundStyle(Theme.mutedForeground)
                Text(device.name).font(.system(size: 13)).foregroundStyle(Theme.foreground).lineLimit(1)
                Spacer(minLength: 8)
                if let battery = device.battery { BatteryLabel(percent: battery) }
                StatusDot(link: model.link(for: device))
                Image(systemName: "chevron.right")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(Theme.faint)
            }
            .padding(.horizontal, 8)
            .frame(height: Theme.rowHeight)
            .background(hovering ? Theme.hover : .clear, in: RoundedRectangle(cornerRadius: 4, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .background(ViewAnchorView(anchor: anchor))
        .onHover { hovering = $0 }
    }

    private func showMenu() {
        guard let view = anchor.view else { return }
        let menu = NSMenu()
        menu.autoenablesItems = false
        if device.connected {
            if model.storageDeviceID == device.id, case .mounted(let url) = model.storage {
                menu.add("Apri file nel Finder", symbol: "folder") { NSWorkspace.shared.open(url) }
                menu.add("Scollega file", symbol: "eject") { model.disconnectStorage() }
            } else {
                menu.add("Collega file nel Finder", symbol: "folder") { model.connectStorage(on: device) }
            }
            let multiOn = model.multiControlDeviceID == device.id
                && [.ready, .controlling, .connecting].contains(model.multiControl)
            if multiOn {
                menu.add("Disattiva Multi Control", symbol: "cursorarrow.motionlines") { model.disconnectMultiControl() }
            } else {
                menu.add("Attiva Multi Control", symbol: "cursorarrow.motionlines") { model.connectMultiControl(on: device) }
            }
            if device.kind == .phone || device.kind == .tablet {
                // Photo or document scan taken on the device, delivered to the clipboard and Downloads.
                if model.remoteMedia.deviceID == device.id {
                    menu.add("Annulla scatto in corso", symbol: "xmark.circle") { model.cancelRemoteMedia() }
                } else {
                    menu.add("Scatta foto", symbol: "camera") { model.takeRemoteMedia(.photo, on: device) }
                    menu.add("Scansiona documento", symbol: "doc.viewfinder") { model.takeRemoteMedia(.documentScan, on: device) }
                }
            }
            if device.kind == .phone {
                // Only phones host Camera share; tablets are guests like the Mac.
                let cameraOn = model.cameraShareDeviceID == device.id
                    && [.connecting, .ready, .starting, .streaming].contains(model.cameraShare)
                if cameraOn {
                    menu.add("Mostra fotocamera", symbol: "web.camera") { model.showCameraPreview() }
                    menu.add("Interrompi condivisione fotocamera", symbol: "video.slash") { model.stopCameraShare() }
                } else {
                    menu.add("Condividi fotocamera", symbol: "web.camera") { model.startCameraShare(on: device) }
                }
                // While a request or join is under way, picking it again would only restart it.
                if model.hotspotDeviceID == device.id, model.hotspot.isJoined {
                    menu.add("Scollega dall'hotspot", symbol: "personalhotspot.slash") { model.disconnectHotspot() }
                } else if model.hotspotDeviceID == device.id, model.hotspot.isBusy {
                    menu.add("Collegamento all'hotspot…", symbol: "personalhotspot", enabled: false) {}
                } else {
                    menu.add("Usa hotspot", symbol: "personalhotspot", enabled: !model.hotspot.isBusy) {
                        model.connectToHotspot(on: device)
                    }
                }
            }
            if device.kind == .tablet {
                switch model.secondScreen {
                case .off, .failed:
                    let cabled = model.usbCableAttached
                    menu.add(cabled ? "Avvia secondo schermo" : "Secondo schermo: collega il cavo USB", symbol: "display.2", enabled: cabled) {
                        model.requestSecondScreen()
                    }
                case .starting, .streaming: menu.add("Interrompi secondo schermo", symbol: "display.2") { model.stopSecondScreen() }
                }
            }
        } else {
            menu.add("Non raggiungibile", symbol: "antenna.radiowaves.left.and.right.slash", enabled: false) {}
        }
        menu.addItem(.separator())
        menu.add("Impostazioni dispositivo…", symbol: "gearshape") {
            model.page = .devices
            model.presentedDeviceID = device.id
            openWindow(id: WindowID.main)
            NSApp.activate()
        }
        // Top-left of the menu at the row's top-right corner (just past the window's padding).
        let point = NSPoint(x: view.bounds.maxX + 6, y: view.isFlipped ? view.bounds.minY - 4 : view.bounds.maxY + 4)
        menu.popUp(positioning: nil, at: point, in: view)
    }
}

/// Menu items that run a closure.
private final class ClosureMenuItem: NSMenuItem {
    private let handler: () -> Void

    init(title: String, handler: @escaping () -> Void) {
        self.handler = handler
        super.init(title: title, action: #selector(run), keyEquivalent: "")
        target = self
    }

    required init(coder: NSCoder) { fatalError("not used") }

    @objc private func run() { handler() }
}

private extension NSMenu {
    func add(_ title: String.LocalizationValue, symbol: String, enabled: Bool = true, action: @escaping () -> Void) {
        let item = ClosureMenuItem(title: String(localized: title), handler: action)
        item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
        item.isEnabled = enabled
        addItem(item)
    }
}
