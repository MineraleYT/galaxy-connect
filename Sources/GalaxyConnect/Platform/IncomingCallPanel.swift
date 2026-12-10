import AppKit
import SwiftUI

/// The pop-up for a call ringing on this Mac: who is calling, with Accept and Decline.
/// A small floating card at the top right of the screen, over every app and Space
/// (full-screen ones too), shown without taking focus from the app in use.
@MainActor
final class IncomingCallPanel {
    /// Who is calling, as the network gave it. Either part may be empty.
    struct Caller: Equatable {
        var name: String
        var number: String
    }

    private var panel: NSPanel?
    private var shownFrame: NSRect = .zero
    /// Bumped on every show and dismiss, so a slide-out that finishes late doesn't hide a newer card.
    private var generation = 0
    private var isShown = false

    /// Shows the card, or updates the one already on screen.
    /// - accept / decline: the two buttons. `open`: a click anywhere else on the card.
    func show(_ caller: Caller, accept: @escaping () -> Void, decline: @escaping () -> Void, open: @escaping () -> Void) {
        let card = IncomingCallCard(caller: caller, accept: accept, decline: decline, open: open)
        generation += 1
        let wasShown = isShown
        isShown = true
        let panel = panel ?? makePanel()
        let host = FirstClickHostingView(rootView: card)
        host.frame.size = host.fittingSize
        panel.contentView = host
        guard let screen = NSScreen.main ?? NSScreen.screens.first else { return }
        let size = host.fittingSize
        let visible = screen.visibleFrame
        shownFrame = NSRect(x: visible.maxX - size.width - Self.margin, y: visible.maxY - size.height - Self.margin,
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

    /// Slides the card out: the call stopped ringing here.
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
            }
        }
    }

    private static let margin: CGFloat = 12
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
        self.panel = panel
        return panel
    }
}

/// Buttons work on the first click, even though the panel never becomes key.
private final class FirstClickHostingView<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

/// The card: a pulsing avatar, the name (or the number), the number under it, and the two buttons.
/// Caller text is shown as given, never as Markdown.
private struct IncomingCallCard: View {
    let caller: IncomingCallPanel.Caller
    let accept: () -> Void
    let decline: () -> Void
    let open: () -> Void

    private static let radius: CGFloat = 18
    private static let accept = Color(nsColor: NSColor(srgbRed: 0x22 / 255, green: 0xC5 / 255, blue: 0x5E / 255, alpha: 1))
    private static let decline = Color(nsColor: NSColor(srgbRed: 0xEF / 255, green: 0x44 / 255, blue: 0x44 / 255, alpha: 1))

    private var title: String {
        if !caller.name.isEmpty { return caller.name }
        return caller.number.isEmpty ? String(localized: "Numero sconosciuto") : caller.number
    }

    /// The number under the name; nothing when the title already is the number.
    private var subtitle: String? {
        caller.name.isEmpty || caller.number.isEmpty ? nil : caller.number
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 6) {
                Image(systemName: "phone.arrow.down.left.fill")
                    .foregroundStyle(Self.accept)
                Text("Chiamata in arrivo")
                    .foregroundStyle(Theme.foreground)
                Spacer(minLength: 8)
                Text(verbatim: "Galaxy Connect")
                    .foregroundStyle(Theme.mutedForeground)
            }
            .font(.system(size: 11, weight: .semibold))

            HStack(spacing: 14) {
                CallerAvatar(name: caller.name)
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: title)
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundStyle(Theme.foreground)
                        .monospacedDigit()
                        .lineLimit(1)
                        .truncationMode(.tail)
                    if let subtitle {
                        Text(verbatim: subtitle)
                            .font(.system(size: 13))
                            .foregroundStyle(Theme.mutedForeground)
                            .monospacedDigit()
                            .lineLimit(1)
                            .textSelection(.enabled)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            HStack(spacing: 10) {
                Button(action: decline) {
                    Label("Rifiuta", systemImage: "phone.down.fill")
                }
                .buttonStyle(CallActionButtonStyle(color: Self.decline))
                .keyboardShortcut(.cancelAction)
                Button(action: accept) {
                    Label("Accetta", systemImage: "phone.fill")
                }
                .buttonStyle(CallActionButtonStyle(color: Self.accept))
            }
        }
        .padding(16)
        .frame(width: 340)
        .background {
            ZStack {
                VisualEffectBackground()
                Theme.card.opacity(0.55)
            }
            .clipShape(RoundedRectangle(cornerRadius: Self.radius, style: .continuous))
        }
        .overlay(RoundedRectangle(cornerRadius: Self.radius, style: .continuous).strokeBorder(Theme.border))
        .contentShape(RoundedRectangle(cornerRadius: Self.radius, style: .continuous))
        .onTapGesture(perform: open)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text("Chiamata in arrivo da \(title)"))
    }
}

/// Initials on a blue circle (a person glyph without a name), with rings that pulse while it rings.
private struct CallerAvatar: View {
    let name: String
    @State private var pulsing = false

    private static let size: CGFloat = 46

    private var initials: String {
        let words = name.split(whereSeparator: { $0.isWhitespace }).filter { $0.first?.isLetter == true }
        return words.prefix(2).compactMap { $0.first.map { String($0).uppercased() } }.joined()
    }

    var body: some View {
        ZStack {
            ForEach(0..<2) { ring in
                Circle()
                    .stroke(Theme.primary.opacity(0.5), lineWidth: 2)
                    .scaleEffect(pulsing ? 1.55 : 1)
                    .opacity(pulsing ? 0 : 0.9)
                    .animation(.easeOut(duration: 1.6).repeatForever(autoreverses: false).delay(Double(ring) * 0.8), value: pulsing)
            }
            Circle()
                .fill(LinearGradient(colors: [Theme.primary.opacity(0.85), Theme.primary], startPoint: .top, endPoint: .bottom))
            if initials.isEmpty {
                Image(systemName: "person.fill")
                    .font(.system(size: 20, weight: .medium))
                    .foregroundStyle(.white)
            } else {
                Text(verbatim: initials)
                    .font(.system(size: 17, weight: .semibold, design: .rounded))
                    .foregroundStyle(.white)
            }
        }
        .frame(width: Self.size, height: Self.size)
        .padding(4)
        .onAppear { pulsing = true }
        .accessibilityHidden(true)
    }
}

/// A full-width, rounded, colored button for Accept and Decline.
private struct CallActionButtonStyle: ButtonStyle {
    let color: Color

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 13, weight: .semibold))
            .foregroundStyle(.white)
            .frame(maxWidth: .infinity)
            .frame(height: 34)
            .background(color.opacity(configuration.isPressed ? 0.8 : 1),
                        in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .contentShape(Rectangle())
    }
}

/// The blurred window background behind the card.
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
