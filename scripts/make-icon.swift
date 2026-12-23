// Draws the Galaxy Connect app icon: the menu bar mark (an orb, its ring and the
// device beside it) in white inside the
// Devices hub's dark orb, lit blue and violet around its rim. Run through
// scripts/make-icon.sh, which compiles it together with MenuBarIcon.swift so the
// app icon and the menu bar icon are the same drawing.
import AppKit
import CoreGraphics

let resources = URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent("Resources")
let space = CGColorSpace(name: CGColorSpace.sRGB)!

func rgb(_ r: Double, _ g: Double, _ b: Double, _ a: Double = 1) -> CGColor {
    CGColor(srgbRed: r, green: g, blue: b, alpha: a)
}

/// The mark in white, `side` pixels square.
func mark(side: Int, connected: Bool = true) -> CGImage {
    let layer = CGContext(data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    layer.scaleBy(x: CGFloat(side) / 18, y: CGFloat(side) / 18)
    MenuBarIcon.draw(in: layer, connected: connected)
    layer.setBlendMode(.sourceIn)
    layer.setFillColor(rgb(1, 1, 1))
    layer.fill(CGRect(x: 0, y: 0, width: 18, height: 18))
    return layer.makeImage()!
}

func render(size: Int) -> CGImage {
    let s = CGFloat(size) / 1024
    let ctx = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    ctx.scaleBy(x: s, y: s)
    ctx.interpolationQuality = .high

    // macOS icon grid: an 824 pt rounded square centred in 1024, with a soft drop shadow.
    let tile = CGRect(x: 100, y: 100, width: 824, height: 824)
    let tilePath = CGPath(roundedRect: tile, cornerWidth: 185, cornerHeight: 185, transform: nil)
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -10), blur: 28, color: rgb(0, 0, 0, 0.45))
    ctx.addPath(tilePath)
    ctx.setFillColor(rgb(0.1, 0.1, 0.12))
    ctx.fillPath()
    ctx.restoreGState()

    ctx.saveGState()
    ctx.addPath(tilePath)
    ctx.clip()
    // Dark, like the blurred wallpaper behind the Devices hub.
    ctx.drawLinearGradient(CGGradient(colorsSpace: space, colors: [rgb(0.2, 0.19, 0.22), rgb(0.07, 0.07, 0.09)] as CFArray, locations: [0, 1])!,
                           start: CGPoint(x: 512, y: 924), end: CGPoint(x: 512, y: 100), options: [])

    let center = CGPoint(x: 512, y: 512)
    let radius: CGFloat = 250

    // Specks of light drifting in towards the orb.
    var seed: UInt64 = 0x2545F4914F6CDD1D
    func next() -> CGFloat {
        seed = seed &* 6364136223846793005 &+ 1442695040888963407
        return CGFloat(Double(seed >> 11) / Double(1 << 53))
    }
    for _ in 0..<46 {
        let angle = next() * 2 * .pi
        let distance = radius + 70 + next() * 300
        let point = CGPoint(x: center.x + cos(angle) * distance, y: center.y + sin(angle) * distance * 0.85)
        let dot = (next() < 0.2 ? 7 : 4) + next() * 3
        ctx.setFillColor(rgb(1, 1, 1, 0.3 + 0.45 * next()))
        ctx.fillEllipse(in: CGRect(x: point.x - dot / 2, y: point.y - dot / 2, width: dot, height: dot))
    }

    // Halo.
    ctx.drawRadialGradient(CGGradient(colorsSpace: space, colors: [rgb(0.3, 0.42, 1, 0.75), rgb(0.45, 0.3, 0.95, 0.22), rgb(0.45, 0.3, 0.95, 0)] as CFArray,
                                      locations: [0, 0.45, 1])!,
                           startCenter: center, startRadius: radius * 0.92, endCenter: center, endRadius: radius * 1.42, options: [])
    // Body.
    let body = CGRect(x: center.x - radius, y: center.y - radius, width: 2 * radius, height: 2 * radius)
    ctx.setFillColor(rgb(0.03, 0.03, 0.06))
    ctx.fillEllipse(in: body)
    // Light around the rim: blue and violet, brightest at the lower right, as a conic gradient seen only near the edge.
    ctx.saveGState()
    ctx.addEllipse(in: body)
    ctx.clip()
    let stops: [(CGFloat, (Double, Double, Double), Double)] = [
        (0, (0.22, 0.42, 1), 1), (0.2, (0.5, 0.35, 0.98), 1), (0.42, (0.5, 0.35, 0.98), 0.15),
        (0.6, (0.5, 0.35, 0.98), 0.15), (0.82, (0.42, 0.3, 0.9), 0.7), (1, (0.22, 0.42, 1), 1),
    ]
    let start: CGFloat = -1.2
    let segments = 720
    for i in 0..<segments {
        let f = (CGFloat(i) + 0.5) / CGFloat(segments)
        let k = stops.lastIndex { $0.0 <= f } ?? 0
        let lo = stops[k], hi = stops[min(k + 1, stops.count - 1)]
        let u = hi.0 > lo.0 ? Double((f - lo.0) / (hi.0 - lo.0)) : 0
        func mix(_ x: Double, _ y: Double) -> Double { x + (y - x) * u }
        ctx.setFillColor(rgb(mix(lo.1.0, hi.1.0), mix(lo.1.1, hi.1.1), mix(lo.1.2, hi.1.2), mix(lo.2, hi.2)))
        let a0 = start + CGFloat(i) / CGFloat(segments) * 2 * .pi
        let a1 = start + CGFloat(i + 1) / CGFloat(segments) * 2 * .pi + 0.004
        ctx.move(to: center)
        ctx.addArc(center: center, radius: radius * 1.05, startAngle: a0, endAngle: a1, clockwise: false)
        ctx.closePath()
        ctx.fillPath()
    }
    // The rim light fades into the dark body.
    ctx.drawRadialGradient(CGGradient(colorsSpace: space, colors: [rgb(0.03, 0.03, 0.06, 1), rgb(0.03, 0.03, 0.06, 1), rgb(0.03, 0.03, 0.06, 0)] as CFArray,
                                      locations: [0, 0.62, 1])!,
                           startCenter: center, startRadius: 0, endCenter: center, endRadius: radius, options: [])
    // Soft shade towards the top left, like the hub's orb.
    ctx.drawLinearGradient(CGGradient(colorsSpace: space, colors: [rgb(0, 0, 0, 0.5), rgb(0, 0, 0, 0)] as CFArray, locations: [0, 1])!,
                           start: CGPoint(x: center.x - radius, y: center.y + radius), end: center, options: [])
    ctx.restoreGState()
    ctx.setStrokeColor(rgb(1, 1, 1, 0.08))
    ctx.setLineWidth(2)
    ctx.strokeEllipse(in: body)

    // The mark in white inside the orb.
    let side: CGFloat = 330
    ctx.draw(mark(side: Int(side * s * 2)), in: CGRect(x: center.x - side / 2 - 4, y: center.y - side / 2 - 4, width: side, height: side))
    ctx.restoreGState()

    // Hairline border of the tile.
    ctx.addPath(tilePath)
    ctx.setStrokeColor(rgb(1, 1, 1, 0.1))
    ctx.setLineWidth(2)
    ctx.strokePath()
    return ctx.makeImage()!
}

func writePNG(_ image: CGImage, to url: URL) {
    try! NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])!.write(to: url)
}

let iconset = FileManager.default.temporaryDirectory.appendingPathComponent("AppIcon-\(UUID().uuidString).iconset")
try! FileManager.default.createDirectory(at: iconset, withIntermediateDirectories: true)
for base in [16, 32, 128, 256, 512] {
    writePNG(render(size: base), to: iconset.appendingPathComponent("icon_\(base)x\(base).png"))
    writePNG(render(size: base * 2), to: iconset.appendingPathComponent("icon_\(base)x\(base)@2x.png"))
}
writePNG(render(size: 1024), to: resources.appendingPathComponent("AppIcon.png"))
writePNG(render(size: 256), to: resources.appendingPathComponent("AppIcon-256.png")) // the Linux AppImage's icon
let iconutil = Process()
iconutil.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
iconutil.arguments = ["-c", "icns", iconset.path, "-o", resources.appendingPathComponent("AppIcon.icns").path]
try! iconutil.run()
iconutil.waitUntilExit()
try? FileManager.default.removeItem(at: iconset)
print(iconutil.terminationStatus == 0 ? "Wrote Resources/AppIcon.icns, AppIcon.png and AppIcon-256.png" : "iconutil failed")
