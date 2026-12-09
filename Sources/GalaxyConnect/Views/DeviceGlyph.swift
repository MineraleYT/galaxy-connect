import SwiftUI

/// One UI's device pictograms rather than Apple's: a phone is a tall rounded
/// slab with a punch-hole camera, a tablet a wide one with the camera centred
/// on its long edge, a computer a rounded screen over a separate base bar.
/// Outlined where a device waits (tray, menus), filled inside an orb, as on
/// Galaxy devices. Buds use SF Symbols.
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

    private var laptop: some View {
        let screen = CGSize(width: size * 0.84, height: size * 0.6)
        let line = max(1.2, size * 0.075)
        let gap = size * 0.09
        let height = screen.height + gap + line
        return Canvas { context, _ in
            let rect = CGRect(x: (size - screen.width) / 2, y: 0, width: screen.width, height: screen.height)
            let corner = screen.height * 0.24
            if filled {
                context.fill(Path(roundedRect: rect, cornerRadius: corner, style: .continuous), with: .foreground)
            } else {
                context.stroke(Path(roundedRect: rect.insetBy(dx: line / 2, dy: line / 2), cornerRadius: corner - line / 2, style: .continuous),
                               with: .foreground, lineWidth: line)
            }
            // The base: a separate bar as wide as the screen, with round ends.
            let base = CGRect(x: rect.minX, y: screen.height + gap, width: screen.width, height: line)
            context.fill(Path(roundedRect: base, cornerRadius: line / 2), with: .foreground)
        }
        .frame(width: size, height: height)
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
