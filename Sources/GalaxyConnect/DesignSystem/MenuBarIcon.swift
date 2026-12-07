import AppKit

/// The app's mark redrawn for the menu bar: the Mac as an orb, a tilted orbit and
/// the device riding it. A template image, so macOS tints it for light and dark
/// menu bars. The device is solid while one is connected, an outline otherwise.
enum MenuBarIcon {
    static let connected = make(connected: true)
    static let idle = make(connected: false)

    static func make(connected: Bool, size: CGFloat = 18) -> NSImage {
        let image = NSImage(size: NSSize(width: size, height: size), flipped: false) { rect in
            guard let ctx = NSGraphicsContext.current?.cgContext else { return false }
            ctx.scaleBy(x: rect.width / 18, y: rect.height / 18)
            draw(in: ctx, connected: connected)
            return true
        }
        image.isTemplate = true
        image.accessibilityDescription = "Galaxy Connect"
        return image
    }

    /// Drawn on an 18 × 18 grid.
    static func draw(in ctx: CGContext, connected: Bool) {
        let center = CGPoint(x: 8.8, y: 9.6)
        let tilt: CGFloat = 0.38
        let a: CGFloat = 8.3, b: CGFloat = 2.9
        let planet: CGFloat = 5.0, moon: CGFloat = 1.9
        let theta: CGFloat = 0.5
        let device = CGPoint(x: center.x + cos(theta) * a * cos(tilt) - sin(theta) * b * sin(tilt),
                             y: center.y + cos(theta) * a * sin(tilt) + sin(theta) * b * cos(tilt))

        /// Half of the orbit: the back half (behind the orb) or the front half.
        func orbitHalf(front: Bool) -> CGPath {
            let path = CGMutablePath()
            let transform = CGAffineTransform(translationX: center.x, y: center.y).rotated(by: tilt)
            for i in 0...48 {
                let t = (front ? CGFloat.pi : 0) + CGFloat(i) / 48 * .pi
                let p = CGPoint(x: cos(t) * a, y: sin(t) * b)
                if i == 0 { path.move(to: p, transform: transform) } else { path.addLine(to: p, transform: transform) }
            }
            return path
        }
        func circle(_ c: CGPoint, _ r: CGFloat) -> CGRect { CGRect(x: c.x - r, y: c.y - r, width: 2 * r, height: 2 * r) }

        ctx.setFillColor(NSColor.black.cgColor)
        ctx.setStrokeColor(NSColor.black.cgColor)
        ctx.setLineCap(.round)

        // Back of the orbit, then the orb over it with a clear margin.
        ctx.setLineWidth(1.2)
        ctx.addPath(orbitHalf(front: false))
        ctx.strokePath()
        ctx.setBlendMode(.clear)
        ctx.fillEllipse(in: circle(center, planet + 1.3))
        ctx.setBlendMode(.normal)
        ctx.fillEllipse(in: circle(center, planet))

        // Front of the orbit passes over the orb, set off by a clear outline
        // (only over the orb, so the ring stays whole where it leaves it).
        ctx.saveGState()
        ctx.addEllipse(in: circle(center, planet))
        ctx.clip()
        ctx.setBlendMode(.clear)
        ctx.setLineWidth(3.0)
        ctx.addPath(orbitHalf(front: true))
        ctx.strokePath()
        ctx.restoreGState()
        ctx.setLineWidth(1.2)
        ctx.addPath(orbitHalf(front: true))
        ctx.strokePath()

        // The device, with a clear margin around it.
        ctx.setBlendMode(.clear)
        ctx.fillEllipse(in: circle(device, moon + 1.2))
        ctx.setBlendMode(.normal)
        if connected {
            ctx.fillEllipse(in: circle(device, moon))
        } else {
            ctx.setLineWidth(1.1)
            ctx.strokeEllipse(in: circle(device, moon - 0.55))
        }
    }
}
