// Draws the background of the DMG window: a pale sky with faint specks, a soft
// blue and violet glow under each icon slot and a blue-violet arrow from the app to
// Applications, with a line of help under it. Light on purpose: Finder draws the
// icons' names in black on a background picture, even in Dark Mode. Run with `swift scripts/make-dmg-background.swift` from
// the repository root; it writes Resources/DMGBackground.tiff (1x and 2x in one
// file, so the window stays sharp on Retina screens). The layout (window size and
// icon positions) must match scripts/dmg-settings.py.
import AppKit
import CoreGraphics

let width: CGFloat = 660, height: CGFloat = 400
/// Icon centres, in Finder's top-left coordinates (as in dmg-settings.py).
let appSlot = CGPoint(x: 170, y: 170), applicationsSlot = CGPoint(x: 490, y: 170)

let space = CGColorSpace(name: CGColorSpace.sRGB)!
func rgb(_ r: Double, _ g: Double, _ b: Double, _ a: Double = 1) -> CGColor {
    CGColor(srgbRed: r, green: g, blue: b, alpha: a)
}
/// Finder's top-left point to the bottom-left drawing space.
func flip(_ p: CGPoint) -> CGPoint { CGPoint(x: p.x, y: height - p.y) }

func render(scale: CGFloat) -> CGImage {
    let ctx = CGContext(data: nil, width: Int(width * scale), height: Int(height * scale), bitsPerComponent: 8, bytesPerRow: 0,
                        space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    ctx.scaleBy(x: scale, y: scale)
    ctx.interpolationQuality = .high

    // Sky: near white, cool at the top left and faintly violet at the bottom right.
    ctx.drawLinearGradient(CGGradient(colorsSpace: space, colors: [rgb(0.95, 0.96, 1), rgb(0.97, 0.96, 0.99)] as CFArray, locations: [0, 1])!,
                           start: CGPoint(x: 0, y: height), end: CGPoint(x: width, y: 0), options: [])

    // Specks of colour, kept away from the icons and the text.
    var seed: UInt64 = 0x9E3779B97F4A7C15
    func next() -> CGFloat {
        seed = seed &* 6364136223846793005 &+ 1442695040888963407
        return CGFloat(Double(seed >> 11) / Double(1 << 53))
    }
    var placed = 0
    while placed < 70 {
        let p = CGPoint(x: next() * width, y: next() * height)
        let top = CGPoint(x: p.x, y: height - p.y)
        let nearIcon = [appSlot, applicationsSlot].contains { hypot($0.x - top.x, $0.y - top.y) < 110 }
        let nearText = top.y > 282 && top.y < 332 && abs(top.x - width / 2) < 230
        if nearIcon || nearText { _ = next(); _ = next(); continue }
        let dot = (next() < 0.15 ? 2.6 : 1.4) + next() * 1.0
        ctx.setFillColor(next() < 0.5 ? rgb(0.32, 0.45, 1, 0.12 + 0.25 * next()) : rgb(0.55, 0.4, 0.98, 0.12 + 0.25 * next()))
        ctx.fillEllipse(in: CGRect(x: p.x - dot / 2, y: p.y - dot / 2, width: dot, height: dot))
        placed += 1
    }

    // A soft blue-violet glow under each icon.
    for (slot, color) in [(appSlot, rgb(0.36, 0.5, 1, 0.22)), (applicationsSlot, rgb(0.58, 0.42, 1, 0.2))] {
        let c = flip(slot)
        ctx.drawRadialGradient(CGGradient(colorsSpace: space, colors: [color, color.copy(alpha: 0)!] as CFArray, locations: [0, 1])!,
                               startCenter: c, startRadius: 0, endCenter: c, endRadius: 105, options: [])
    }

    // The arrow: a gentle arc between the two icons, blue to violet.
    let from = flip(CGPoint(x: appSlot.x + 92, y: appSlot.y - 4))
    let to = flip(CGPoint(x: applicationsSlot.x - 96, y: applicationsSlot.y - 4))
    let control = CGPoint(x: (from.x + to.x) / 2, y: from.y + 34)
    let head: CGFloat = 13
    // Direction of the curve at its end, for the arrowhead.
    let angle = atan2(to.y - control.y, to.x - control.x)
    let shaftEnd = CGPoint(x: to.x - cos(angle) * head * 0.6, y: to.y - sin(angle) * head * 0.6)
    let arrow = CGMutablePath()
    arrow.move(to: from)
    arrow.addQuadCurve(to: shaftEnd, control: control)
    let headPath = CGMutablePath()
    headPath.move(to: to)
    headPath.addLine(to: CGPoint(x: to.x - cos(angle - 0.5) * head * 1.3, y: to.y - sin(angle - 0.5) * head * 1.3))
    headPath.addLine(to: CGPoint(x: to.x - cos(angle + 0.5) * head * 1.3, y: to.y - sin(angle + 0.5) * head * 1.3))
    headPath.closeSubpath()

    let gradient = CGGradient(colorsSpace: space, colors: [rgb(0.32, 0.5, 1), rgb(0.6, 0.42, 1)] as CFArray, locations: [0, 1])!
    /// The arrow's shape in any colour, then the gradient painted only where it is.
    func paintArrow() {
        ctx.beginTransparencyLayer(auxiliaryInfo: nil)
        ctx.setStrokeColor(rgb(1, 1, 1))
        ctx.setFillColor(rgb(1, 1, 1))
        ctx.setLineCap(.round)
        ctx.setLineJoin(.round)
        ctx.setLineWidth(4)
        ctx.addPath(arrow)
        ctx.strokePath()
        ctx.setLineWidth(3)
        ctx.addPath(headPath)
        ctx.drawPath(using: .fillStroke)
        ctx.setBlendMode(.sourceIn)
        ctx.drawLinearGradient(gradient, start: from, end: to, options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
        ctx.endTransparencyLayer()
    }
    // Glow, then the arrow itself.
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -2), blur: 10, color: rgb(0.4, 0.4, 1, 0.45))
    paintArrow()
    ctx.restoreGState()
    paintArrow()

    // Help text under the icons' names.
    func text(_ string: String, size: CGFloat, weight: NSFont.Weight, alpha: CGFloat, centerY: CGFloat) {
        let attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: size, weight: weight),
            .foregroundColor: NSColor(srgbRed: 0.1, green: 0.1, blue: 0.16, alpha: alpha),
            .kern: 0.2,
        ]
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: string, attributes: attributes))
        let bounds = CTLineGetBoundsWithOptions(line, .useOpticalBounds)
        ctx.textPosition = CGPoint(x: (width - bounds.width) / 2 - bounds.minX, y: height - centerY - bounds.midY)
        CTLineDraw(line, ctx)
    }
    text("Drag Galaxy Connect onto Applications to install it", size: 14, weight: .medium, alpha: 0.85, centerY: 296)
    text("Then open it from your Applications folder", size: 11.5, weight: .regular, alpha: 0.5, centerY: 318)

    return ctx.makeImage()!
}

let resources = URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent("Resources")
let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("dmg-bg-\(UUID().uuidString)")
try! FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
var pngs: [String] = []
for scale: CGFloat in [1, 2] {
    let rep = NSBitmapImageRep(cgImage: render(scale: scale))
    rep.size = NSSize(width: width, height: height) // 144 dpi for the 2x image
    let url = tmp.appendingPathComponent(scale == 1 ? "bg.png" : "bg@2x.png")
    try! rep.representation(using: .png, properties: [:])!.write(to: url)
    pngs.append(url.path)
}
let tiffutil = Process()
tiffutil.executableURL = URL(fileURLWithPath: "/usr/bin/tiffutil")
tiffutil.arguments = ["-cathidpicheck"] + pngs + ["-out", resources.appendingPathComponent("DMGBackground.tiff").path]
try! tiffutil.run()
tiffutil.waitUntilExit()
try? FileManager.default.removeItem(at: tmp)
print(tiffutil.terminationStatus == 0 ? "Wrote Resources/DMGBackground.tiff" : "tiffutil failed")
