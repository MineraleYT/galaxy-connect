import SwiftUI

/// One UI's device pictograms rather than Apple's: a phone is a tall rounded
/// slab with a punch-hole camera, a tablet a wide one with the camera centred
/// on its long edge: outlined where a device waits (tray, menus), filled
/// inside an orb, as on Galaxy devices. A computer is a rounded screen over a
/// separate base bar, always outlined. Buds use SF Symbols.
///
/// Every edge is snapped to the display's pixels: at menu size (14–16 pt, and
/// on 1× screens) a stroke straddling two pixels turned grey and blurry, and
/// the camera ran into the top edge.
struct DeviceGlyph: View {
    let kind: Device.Kind
    /// The glyph's longest side, in points.
    var size: CGFloat = 20
    var filled = false
    @Environment(\.displayScale) private var scale

    var body: some View {
        Group {
            switch kind {
            case .phone, .other: slab(aspect: 0.64)
            case .tablet: slab(aspect: 1 / 0.68)
            case .pc: laptop
            case .buds: Image(systemName: "earbuds").font(.system(size: size * 0.85))
            }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }

    // MARK: Pixel snapping

    /// To the nearest whole device pixel.
    private func px(_ value: CGFloat) -> CGFloat { (value * scale).rounded() / scale }
    /// At least `pixels` device pixels.
    private func atLeast(_ value: CGFloat, pixels: CGFloat) -> CGFloat { max(px(value), pixels / scale) }
    /// A length that centres on pixel boundaries inside `size`: the spare
    /// room on each side comes out a whole number of pixels.
    /// `grow` adds the pixel instead of removing it, for a length that must not shrink.
    private func fitted(_ value: CGFloat, grow: Bool = false) -> CGFloat {
        let box = (size * scale).rounded()
        var length = (value * scale).rounded()
        if (box - length).truncatingRemainder(dividingBy: 2) != 0 { length += grow ? 1 : -1 }
        return length / scale
    }

    // MARK: Shapes

    /// `aspect` is width / height: below 1 a phone, above 1 a tablet.
    private func slab(aspect: CGFloat) -> some View {
        let width = fitted(aspect < 1 ? size * aspect : size)
        let height = fitted(aspect < 1 ? size : size / aspect)
        let short = min(width, height)
        let line = atLeast(short * 0.11, pixels: 1)
        let corner = short * 0.22
        var dot = atLeast(short * 0.16, pixels: 2)
        // Same parity as the width, so the camera sits exactly in the middle.
        if ((width - dot) * scale).rounded().truncatingRemainder(dividingBy: 2) != 0 { dot += 1 / scale }
        // The camera keeps clear of the top edge, centred on the short axis.
        let dotTop = filled ? px(height * (aspect < 1 ? 0.1 : 0.17)) : line + atLeast(short * 0.08, pixels: 1)
        return Canvas { context, _ in
            let rect = CGRect(x: 0, y: 0, width: width, height: height)
            let camera = Path(ellipseIn: CGRect(x: px(width / 2 - dot / 2), y: dotTop, width: dot, height: dot))
            if filled {
                var body = Path(roundedRect: rect, cornerRadius: corner, style: .continuous)
                body.addPath(camera)
                context.fill(body, with: .foreground, style: FillStyle(eoFill: true))
            } else {
                context.stroke(Path(roundedRect: rect.insetBy(dx: line / 2, dy: line / 2), cornerRadius: max(0, corner - line / 2), style: .continuous),
                               with: .foreground, lineWidth: line)
                context.fill(camera, with: .foreground)
            }
        }
        .frame(width: width, height: height)
    }

    /// Always outlined: One UI never fills it (a filled screen reads as a blank
    /// slab). Proportions measured on the phone's own hub.
    private var laptop: some View {
        let width = fitted(size)
        let line = atLeast(size * 0.073, pixels: 1)
        let gap = atLeast(size * 0.089, pixels: 1)
        let bar = atLeast(size * 0.083, pixels: 1)
        let screenHeight = px(size * 0.67)
        let corner = size * 0.19
        let height = fitted(screenHeight + gap + bar, grow: true)
        return Canvas { context, _ in
            let rect = CGRect(x: 0, y: 0, width: width, height: screenHeight)
            context.stroke(Path(roundedRect: rect.insetBy(dx: line / 2, dy: line / 2), cornerRadius: max(0, corner - line / 2), style: .continuous),
                           with: .foreground, lineWidth: line)
            // The base: a separate bar as wide as the screen, with round ends.
            let base = CGRect(x: 0, y: screenHeight + gap, width: width, height: bar)
            context.fill(Path(roundedRect: base, cornerRadius: bar / 2), with: .foreground)
        }
        .frame(width: width, height: height)
    }
}
