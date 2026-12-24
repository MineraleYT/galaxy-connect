import AppKit
import SwiftUI

/// The pop-up for a call ringing on this Mac: who is calling, with Accept and Decline.
/// Drawn like a macOS notification banner (same place, size, glass and type), plus the two
/// buttons, always visible: system notifications can't keep buttons on show, and the system
/// call UI (CallKit) isn't available to macOS apps. Floats over every app and Space
/// (full-screen ones too) without taking focus from the app in use.
@MainActor
final class IncomingCallPanel {
    /// Who is calling. Name and number may be empty.
    struct Caller {
        var name: String
        var number: String
        /// The contact's picture, instead of the monogram.
        var photo: NSImage?
    }

    private var panel: NSPanel?
    private var host: FirstClickHostingView<IncomingCallCard>?
    private var shownFrame: NSRect = .zero
    /// Bumped on every show and dismiss, so a slide-out that finishes late doesn't hide a newer card.
    private var generation = 0
    private var isShown = false

    /// Shows the card, or updates the one already on screen.
    /// - accept / decline: the two buttons. `open`: a click anywhere else on the card.
    func show(_ caller: Caller, accept: @escaping () -> Void, decline: @escaping () -> Void, open: @escaping () -> Void) {
        let card = IncomingCallCard(caller: caller, accept: accept, decline: decline, open: open,
                                    close: { [weak self] in self?.dismiss() })
        generation += 1
        let wasShown = isShown
        isShown = true
        let panel = panel ?? makePanel()
        let host = FirstClickHostingView(rootView: card)
        host.frame.size = host.fittingSize
        self.host = host
        panel.contentView = host
        guard let screen = NSScreen.main ?? NSScreen.screens.first else { return }
        let size = host.fittingSize
        let visible = screen.visibleFrame
        // The card sits where macOS puts notification banners; the window is larger by `inset`
        // all round, for the close button that pokes out of the corner.
        shownFrame = NSRect(x: visible.maxX - size.width - Self.rightMargin + IncomingCallCard.inset,
                            y: visible.maxY - size.height - Self.topMargin + IncomingCallCard.inset,
                            width: size.width, height: size.height)
        if wasShown {
            panel.setFrame(shownFrame, display: true)
            return
        }
        // Slides in from the right edge, like a notification.
        panel.setFrame(shownFrame.offsetBy(dx: Self.travel, dy: 0), display: false)
        panel.alphaValue = 0
        panel.orderFrontRegardless()
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.32
            context.timingFunction = CAMediaTimingFunction(controlPoints: 0.2, 0.9, 0.25, 1)
            panel.animator().setFrame(shownFrame, display: true)
            panel.animator().alphaValue = 1
        }
    }

    /// Changes who the card on screen names, in place: a click on its buttons under way still counts.
    /// Does nothing once the card is closed.
    func update(_ caller: Caller) {
        guard isShown, let panel, let host else { return }
        host.rootView.caller = caller
        let height = host.fittingSize.height
        guard height != shownFrame.height else { return }
        shownFrame.origin.y += shownFrame.height - height // the top edge stays put
        shownFrame.size.height = height
        panel.setFrame(shownFrame, display: true)
    }

    /// Slides the card out: the call stopped ringing here, or the close button was clicked.
    func dismiss() {
        guard let panel, isShown else { return }
        isShown = false
        generation += 1
        let token = generation
        let target = shownFrame.offsetBy(dx: Self.travel / 2, dy: 0)
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.2
            context.timingFunction = CAMediaTimingFunction(name: .easeIn)
            panel.animator().setFrame(target, display: true)
            panel.animator().alphaValue = 0
        } completionHandler: { [weak self] in
            MainActor.assumeIsolated {
                // Shown again while sliding out: leave it up.
                guard let self, self.generation == token else { return }
                panel.orderOut(nil)
                panel.contentView = nil
                self.host = nil
            }
        }
    }

    // Measured on macOS's own banners: 16 pt from the screen's right edge, 6 pt under the menu bar.
    private static let rightMargin: CGFloat = 16
    private static let topMargin: CGFloat = 6
    private static let travel: CGFloat = 40

    private func makePanel() -> NSPanel {
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 360, height: 140),
                            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.level = .statusBar
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.isMovable = false
        panel.hidesOnDeactivate = false
        panel.becomesKeyOnlyIfNeeded = true
        panel.isReleasedWhenClosed = false
        panel.animationBehavior = .none
        panel.acceptsMouseMovedEvents = true
        self.panel = panel
        return panel
    }
}

/// Buttons work on the first click, even though the panel never becomes key.
private final class FirstClickHostingView<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

/// A notification banner: the contact's monogram with the app's icon on it (like Messages),
/// the name in bold with the number under it (or just the number), "Incoming call", and the
/// Decline / Accept buttons under the text. Hovering shows the close button on the corner, as on
/// macOS's banners; it only hides the card (the call keeps ringing, and stays in the window).
/// Caller text is shown as given, never as Markdown.
struct IncomingCallCard: View {
    var caller: IncomingCallPanel.Caller
    let accept: () -> Void
    let decline: () -> Void
    let open: () -> Void
    let close: () -> Void
    @State private var hovering = false

    /// Room around the banner inside the window, for the close button.
    static let inset: CGFloat = 8
    // Measured on macOS's banners: 344 pt wide, 14 pt side padding, text 59 pt from the left edge.
    private static let width: CGFloat = 344
    private static let radius: CGFloat = 20
    private static let textHeight: CGFloat = 50   // three lines at 13 pt
    private static let accept = Color(nsColor: NSColor(srgbRed: 0x30 / 255, green: 0xD1 / 255, blue: 0x58 / 255, alpha: 1))   // systemGreen
    private static let decline = Color(nsColor: NSColor(srgbRed: 0xFF / 255, green: 0x45 / 255, blue: 0x3A / 255, alpha: 1))  // systemRed

    private var title: String {
        if !caller.name.isEmpty { return caller.name }
        return caller.number.isEmpty ? String(localized: "Numero sconosciuto") : caller.number
    }

    /// The number under the name; nothing when the title already is the number.
    private var subtitle: String? {
        caller.name.isEmpty || caller.number.isEmpty ? nil : caller.number
    }

    var body: some View {
        banner
            .overlay(alignment: .topLeading) {
                if hovering {
                    Button(action: close) {
                        Image(systemName: "xmark")
                            .font(.system(size: 9, weight: .bold))
                            .foregroundStyle(.secondary)
                            .frame(width: 20, height: 20)
                            .background(.regularMaterial, in: Circle())
                            .overlay(Circle().strokeBorder(.white.opacity(0.18), lineWidth: 0.5))
                            .shadow(color: .black.opacity(0.2), radius: 2, y: 1)
                    }
                    .buttonStyle(.plain)
                    // Where macOS puts its own: centred 4 pt in from the left edge and 6 pt down from the top.
                    .offset(x: -6, y: -4)
                    .help(Text("Chiudi"))
                    .transition(.opacity)
                }
            }
            .padding(Self.inset)
            .onHover { inside in withAnimation(.easeOut(duration: 0.12)) { hovering = inside } }
    }

    private var banner: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 10) {
                CallerAvatar(name: caller.name, photo: caller.photo)
                VStack(alignment: .leading, spacing: 1) {
                    Text(verbatim: title)
                        .font(.system(size: 13, weight: .semibold))
                        .lineLimit(1)
                    if let subtitle {
                        Text(verbatim: subtitle)
                            .font(.system(size: 13, weight: .semibold))
                            .lineLimit(1)
                    }
                    Text("Chiamata in arrivo")
                        .font(.system(size: 13))
                }
                .monospacedDigit()
                .foregroundStyle(.primary)
                // Room for name and number from the start: the name may be found while it rings, and the
                // buttons must not move under the pointer.
                .frame(maxWidth: .infinity, minHeight: Self.textHeight, alignment: .topLeading)
            }
            .contentShape(Rectangle())
            .onTapGesture(perform: open)

            HStack(spacing: 8) {
                Button(action: decline) {
                    Label("Rifiuta", systemImage: "phone.down.fill")
                }
                .buttonStyle(BannerButtonStyle(color: Self.decline))
                Button(action: accept) {
                    Label("Accetta", systemImage: "phone.fill")
                }
                .buttonStyle(BannerButtonStyle(color: Self.accept))
            }
        }
        .padding(.horizontal, 14)
        .padding(.top, 12)
        .padding(.bottom, 12)
        .frame(width: Self.width)
        .modifier(BannerBackground(radius: Self.radius))
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text("Chiamata in arrivo da \(title)"))
    }
}

/// The banner's glass: Liquid Glass where macOS has it (as its own banners), else the blurred material.
private struct BannerBackground: ViewModifier {
    let radius: CGFloat

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        if #available(macOS 26.0, *) {
            content
                .glassEffect(.regular, in: shape)
                .overlay(shape.strokeBorder(.white.opacity(0.12), lineWidth: 0.5))
        } else {
            content
                .background(VisualEffectBackground().clipShape(shape))
                .overlay(shape.strokeBorder(.white.opacity(0.15), lineWidth: 0.5))
        }
    }
}

/// The contact's picture, else the monogram (a person without a name), grey like Contacts', with the app's
/// icon on its corner, as macOS shows communication notifications.
private struct CallerAvatar: View {
    let name: String
    let photo: NSImage?

    private static let size: CGFloat = 35

    private var initials: String {
        let words = name.split(whereSeparator: { $0.isWhitespace }).filter { $0.first?.isLetter == true }
        return words.prefix(2).compactMap { $0.first.map { String($0).uppercased() } }.joined()
    }

    var body: some View {
        ZStack {
            Circle().fill(LinearGradient(colors: [Color(white: 0.66), Color(white: 0.52)], startPoint: .top, endPoint: .bottom))
            if let photo {
                Image(nsImage: photo)
                    .resizable()
                    .scaledToFill()
                    .frame(width: Self.size, height: Self.size)
                    .clipShape(Circle())
            } else if initials.isEmpty {
                Image(systemName: "person.fill")
                    .font(.system(size: 17, weight: .medium))
                    .foregroundStyle(.white)
            } else {
                Text(verbatim: initials)
                    .font(.system(size: 14, weight: .semibold, design: .rounded))
                    .foregroundStyle(.white)
            }
        }
        .frame(width: Self.size, height: Self.size)
        .overlay(alignment: .bottomTrailing) {
            Image(nsImage: NSApp.applicationIconImage)
                .resizable()
                .frame(width: 18, height: 18)
                .offset(x: 4, y: 4)
        }
        .accessibilityHidden(true)
    }
}

/// Decline and Accept: rounded, coloured, sharing the banner's width.
private struct BannerButtonStyle: ButtonStyle {
    let color: Color

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 13, weight: .semibold))
            .foregroundStyle(.white)
            .frame(maxWidth: .infinity)
            .frame(height: 30)
            .background(color.opacity(configuration.isPressed ? 0.75 : 1), in: Capsule())
            .contentShape(Capsule())
    }
}

/// The blurred background behind the banner before macOS 26.
private struct VisualEffectBackground: NSViewRepresentable {
    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = .popover
        view.blendingMode = .behindWindow
        view.state = .active
        return view
    }

    func updateNSView(_ view: NSVisualEffectView, context: Context) {}
}
