import AppKit
import GalaxyCore
import QuartzCore
import SwiftUI

/// The blue bar Samsung's Multi Control slides in on the screen edge a device
/// sits behind, so you know where to push the pointer to reach it.
///
/// A copy of One UI's "SlickBar" (com.samsung.android.inputshare, `focus.l`):
/// a 16 pt pill 14 pt inside the edge on a blue glow, with the device's orb in
/// the middle. It springs in from outside the screen, stays a second and
/// slides back out. Samsung shows it when a device connects and each time the
/// input focus moves between devices.
@MainActor
final class EdgeBar {
    // Sizes from the app's resources (dp, used here as points).
    private static let barWidth: CGFloat = 16          // progress_bar_width
    private static let barMargin: CGFloat = 14         // slick_bar_margin: from the edge
    private static let endInset: CGFloat = 24          // top and bottom clearance
    private static let glowWidth: CGFloat = 120        // vi_background
    private static let orbSize: CGFloat = 58           // searched_device_circle_size
    private static let orbBox: CGFloat = 130           // connection_bar_icon_bg_size: orb centred in it
    private static let glyphSize: CGFloat = 32
    private static let travel: CGFloat = 94            // slickbar_icon_margin: slides in from this far out

    // Colours: searched_device_blue_bg, the glow's #0062FF at 40 %, the 80 % white rim.
    private static let blue = NSColor(srgbRed: 0x1D / 255, green: 0x45 / 255, blue: 0xE8 / 255, alpha: 1)
    private static let glowBlue = NSColor(srgbRed: 0, green: 0x62 / 255, blue: 1, alpha: 1)
    private static let rim = NSColor(srgbRed: 0xFC / 255, green: 0xFC / 255, blue: 1, alpha: 0.8)

    // Timing: spring (stiffness 200, damping ratio 0.7), then 1 s, then 300 ms out.
    private static let fadeIn: TimeInterval = 0.3
    private static let hold: TimeInterval = 1
    private static let out: TimeInterval = 0.3
    private static let outCurve = CAMediaTimingFunction(controlPoints: 0.22, 0.25, 0, 1)

    private(set) var edge: MultiControlSide = .right
    private var panel: NSPanel?
    private let glow = CAGradientLayer()
    private let slider = CALayer()      // the bar and the orb, which move together
    private let bar = CALayer()
    private let orb = CALayer()
    private let glyph = CALayer()
    private var kind: Device.Kind = .phone
    private var glyphImage: (image: CGImage, scale: CGFloat)?
    private var hideWork: DispatchWorkItem?
    private var generation = 0

    /// The edge the bar shows on, from the next `flash`.
    func setEdge(_ edge: MultiControlSide) {
        guard edge != self.edge else { return }
        dismiss()
        self.edge = edge
    }

    /// The device behind the edge, for the icon in the orb.
    func setDevice(_ kind: Device.Kind) {
        guard kind != self.kind else { return }
        self.kind = kind
        glyphImage = nil
    }

    /// Slides the bar in on `screen`, holds it a moment and slides it out.
    /// Called again while showing, it just stays up a little longer.
    func flash(on screen: NSScreen) {
        generation += 1
        let token = generation
        hideWork?.cancel()
        let panel = panel ?? makePanel()
        let alreadyUp = panel.isVisible && slider.opacity == 1 && slider.animation(forKey: "out") == nil
        if !alreadyUp || panel.frame != frame(on: screen) {
            place(panel, on: screen)
            slideIn()
        }
        panel.orderFrontRegardless()
        // Out a second after the spring has settled.
        let settle = spring(from: 0, to: 0).settlingDuration
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.generation == token else { return }
                self.slideOut(duration: Self.out)
            }
        }
        hideWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + (alreadyUp ? 0 : settle) + Self.hold, execute: work)
    }

    /// Hides quickly: the session ended.
    func dismiss() {
        hideWork?.cancel()
        hideWork = nil
        guard panel?.isVisible == true else { return }
        generation += 1
        slideOut(duration: 0.15)
    }

    // MARK: Animation

    /// Outward along x: right for the right edge.
    private var outward: CGFloat { edge == .right ? Self.travel : -Self.travel }

    private func spring(from: CGFloat, to: CGFloat) -> CASpringAnimation {
        let animation = CASpringAnimation(keyPath: "transform.translation.x")
        animation.mass = 1
        animation.stiffness = 200
        animation.damping = 2 * 0.7 * sqrt(200)   // damping ratio 0.7
        animation.fromValue = from
        animation.toValue = to
        animation.duration = animation.settlingDuration
        return animation
    }

    private func slideIn() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for layer in [glow, slider] { layer.removeAllAnimations() }
        glow.opacity = 1
        slider.opacity = 1
        slider.transform = CATransform3DIdentity
        CATransaction.commit()

        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 0
        fade.toValue = 1
        fade.duration = Self.fadeIn
        glow.add(fade, forKey: "in")
        slider.add(spring(from: outward, to: 0), forKey: "in")
    }

    private func slideOut(duration: TimeInterval) {
        let token = generation
        CATransaction.begin()
        CATransaction.setAnimationDuration(duration)
        CATransaction.setAnimationTimingFunction(Self.outCurve)
        CATransaction.setCompletionBlock { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.generation == token else { return }
                self.panel?.orderOut(nil)
            }
        }
        for layer in [glow, slider] {
            let fade = CABasicAnimation(keyPath: "opacity")
            fade.fromValue = layer.presentation()?.opacity ?? layer.opacity
            fade.toValue = 0
            layer.opacity = 0
            layer.add(fade, forKey: "out")
        }
        let move = CABasicAnimation(keyPath: "transform.translation.x")
        move.fromValue = slider.presentation()?.value(forKeyPath: "transform.translation.x") ?? 0
        move.toValue = outward
        slider.transform = CATransform3DMakeTranslation(outward, 0, 0)
        slider.add(move, forKey: "out")
        CATransaction.commit()
    }

    // MARK: Layout

    private func frame(on screen: NSScreen) -> NSRect {
        let width = Self.orbBox
        let x = edge == .right ? screen.frame.maxX - width : screen.frame.minX
        return NSRect(x: x, y: screen.frame.minY, width: width, height: screen.frame.height)
    }

    private func place(_ panel: NSPanel, on screen: NSScreen) {
        let frame = frame(on: screen)
        panel.setFrame(frame, display: false)
        let scale = screen.backingScaleFactor
        // Keep the bar clear of the menu bar, as One UI keeps it clear of the status bar.
        let menuBar = max(0, screen.frame.maxY - screen.visibleFrame.maxY)
        let top = max(Self.endInset, menuBar + 4)
        let height = frame.height - top - Self.endInset
        // In the panel, x runs from its inner side (0) to the screen edge (width), mirrored for the left edge.
        func fromEdge(_ distance: CGFloat, _ size: CGFloat) -> CGFloat {
            edge == .right ? frame.width - distance - size : distance
        }

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        // A frame set under a transform is shifted to compensate for it: the
        // slide-out leaves the slider moved out, so clear that first.
        for layer in [glow, slider] { layer.removeAllAnimations() }
        slider.transform = CATransform3DIdentity
        for layer in [glow, slider, bar, orb, glyph] { layer.contentsScale = scale }
        glow.startPoint = CGPoint(x: edge == .right ? 0 : 1, y: 0.5)
        glow.endPoint = CGPoint(x: edge == .right ? 1 : 0, y: 0.5)
        glow.frame = CGRect(x: fromEdge(0, Self.glowWidth), y: 0, width: Self.glowWidth, height: frame.height)
        slider.frame = CGRect(origin: .zero, size: frame.size)
        bar.frame = CGRect(x: fromEdge(Self.barMargin, Self.barWidth), y: Self.endInset, width: Self.barWidth, height: height)
        bar.shadowPath = CGPath(roundedRect: bar.bounds, cornerWidth: Self.barWidth / 2, cornerHeight: Self.barWidth / 2, transform: nil)
        let orbCenter = fromEdge(Self.orbBox / 2, 0)
        orb.frame = CGRect(x: orbCenter - Self.orbSize / 2, y: Self.endInset + height / 2 - Self.orbSize / 2, width: Self.orbSize, height: Self.orbSize)
        orb.shadowPath = CGPath(ellipseIn: orb.bounds, transform: nil)
        if glyphImage?.scale != scale { glyphImage = renderGlyph(scale: scale).map { ($0, scale) } }
        glyph.contents = glyphImage?.image
        let glyphSize = glyphImage.map { CGSize(width: CGFloat($0.image.width) / scale, height: CGFloat($0.image.height) / scale) } ?? .zero
        glyph.frame = CGRect(x: (Self.orbSize - glyphSize.width) / 2, y: (Self.orbSize - glyphSize.height) / 2,
                             width: glyphSize.width, height: glyphSize.height)
        CATransaction.commit()
    }

    private func renderGlyph(scale: CGFloat) -> CGImage? {
        let renderer = ImageRenderer(content: DeviceGlyph(kind: kind, size: Self.glyphSize, filled: true)
            .foregroundStyle(.white)
            .environment(\.displayScale, scale))
        renderer.scale = scale
        return renderer.cgImage
    }

    private func makePanel() -> NSPanel {
        let panel = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.level = .screenSaver
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.ignoresMouseEvents = true
        panel.isReleasedWhenClosed = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]

        let view = NSView()
        view.wantsLayer = true
        panel.contentView = view

        // vi_background: transparent a quarter of the way in, #0062FF at 40 % on the edge.
        glow.colors = [Self.glowBlue.withAlphaComponent(0).cgColor, Self.glowBlue.withAlphaComponent(0.4).cgColor]
        glow.locations = [0.26, 1]
        glow.opacity = 0

        // searched_progress_bg: 8 pt corners, a 0.4 pt light rim; a soft 15 % shadow.
        for layer in [bar, orb] {
            layer.backgroundColor = Self.blue.cgColor
            layer.borderColor = Self.rim.cgColor
            layer.borderWidth = 0.4
            layer.shadowColor = NSColor.black.cgColor
            layer.shadowOpacity = 0.15
            layer.shadowRadius = 8
            layer.shadowOffset = CGSize(width: 0, height: -2)
        }
        bar.cornerRadius = Self.barWidth / 2
        orb.cornerRadius = Self.orbSize / 2
        orb.addSublayer(glyph)
        slider.addSublayer(bar)
        slider.addSublayer(orb)
        slider.opacity = 0
        view.layer?.addSublayer(glow)
        view.layer?.addSublayer(slider)
        self.panel = panel
        return panel
    }
}
