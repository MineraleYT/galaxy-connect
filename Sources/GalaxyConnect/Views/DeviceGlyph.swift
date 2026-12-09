import SwiftUI

/// One UI's device pictograms rather than Apple's: a phone is a tall rounded
/// slab with a punch-hole camera, a tablet a wide one with the camera centred
/// on its long edge: outlined where a device waits (tray, menus), filled
/// inside an orb, as on Galaxy devices. A computer is a rounded screen over a
/// separate base bar, always outlined. Buds use SF Symbols.
struct DeviceGlyph: View {
    let kind: Device.Kind
    /// The glyph's longest side, in points.
    var size: CGFloat = 20
    var filled = false

    var body: some View {
        switch kind {
        case .phone, .other: slab(width: size * 0.64, height: size)
        case .tablet: slab(width: size, height: size * 0.68)
        case .pc: laptop
        case .buds: Image(systemName: "earbuds").font(.system(size: size * 0.85))
        }
    }

    /// Always outlined: One UI never fills it (a filled screen reads as a blank
    /// slab). Proportions measured on the phone's own hub.
    private var laptop: some View {
        let screen = CGSize(width: size, height: size * 0.67)
        let line = max(1.2, size * 0.073)
        let gap = size * 0.089
        let bar = max(1.2, size * 0.083)
        let corner = size * 0.19
        return Canvas { context, _ in
            let rect = CGRect(origin: .zero, size: screen)
            context.stroke(Path(roundedRect: rect.insetBy(dx: line / 2, dy: line / 2), cornerRadius: corner - line / 2, style: .continuous),
                           with: .foreground, lineWidth: line)
            // The base: a separate bar as wide as the screen, with round ends.
            let base = CGRect(x: 0, y: screen.height + gap, width: screen.width, height: bar)
            context.fill(Path(roundedRect: base, cornerRadius: bar / 2), with: .foreground)
        }
        .frame(width: size, height: screen.height + gap + bar)
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }

    private func slab(width: CGFloat, height: CGFloat) -> some View {
        let short = min(width, height)
        let corner = short * 0.2
        let dot = short * 0.15
        // The camera sits on the short axis, near the top edge.
        let dotY = height * (kind == .tablet ? 0.22 : 0.13)
        return Canvas { context, _ in
            let rect = CGRect(x: 0, y: 0, width: width, height: height)
            let camera = Path(ellipseIn: CGRect(x: width / 2 - dot / 2, y: dotY - dot / 2, width: dot, height: dot))
            if filled {
                var body = Path(roundedRect: rect, cornerRadius: corner, style: .continuous)
                body.addPath(camera)
                context.fill(body, with: .foreground, style: FillStyle(eoFill: true))
            } else {
                let line = max(1.2, short * 0.11)
                context.stroke(Path(roundedRect: rect.insetBy(dx: line / 2, dy: line / 2), cornerRadius: corner - line / 2, style: .continuous),
                               with: .foreground, lineWidth: line)
                context.fill(camera, with: .foreground)
            }
        }
        .frame(width: width, height: height)
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}
