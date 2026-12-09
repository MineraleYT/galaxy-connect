import AppKit
import QuartzCore

/// Applies the Tema setting to the whole app (windows, sheets, menus, alerts)
/// through NSApp.appearance. SwiftUI's preferredColorScheme only reached the
/// main window's content and, once set, never went back to following macOS
/// when Sistema was chosen again; a nil NSApp.appearance does.
@MainActor
enum ThemeSwitcher {
    static func nsAppearance(for appearance: Appearance) -> NSAppearance? {
        switch appearance {
        case .system: nil
        case .light: NSAppearance(named: .aqua)
        case .dark: NSAppearance(named: .darkAqua)
        }
    }

    /// The saved choice, applied at launch.
    static func applySaved() {
        let demo = ProcessInfo.processInfo.environment["GALAXY_CONNECT_DEMO_APPEARANCE"].flatMap(Appearance.init(rawValue:))
        // Demo screenshots may force a theme without touching the saved one.
        let saved = demo ?? UserDefaults.standard.string(forKey: Prefs.appearance).flatMap(Appearance.init(rawValue:)) ?? .system
        NSApp.appearance = nsAppearance(for: saved)
    }

    /// Switches theme with a circular reveal: the new colours grow from where
    /// the pointer is (the button just clicked) until they cover the window.
    static func switchTo(_ appearance: Appearance, save: () -> Void) {
        let target = nsAppearance(for: appearance)
        // A click during a reveal still in flight: drop the old cover first, or it would
        // end up inside the new snapshot and stay stacked under the new cover, flashing
        // the previous colours back once the new reveal opens over it.
        if let previous = activeCover {
            previous.layer?.mask?.removeAllAnimations()
            previous.removeFromSuperview()
            activeCover = nil
        }
        guard let window = NSApp.keyWindow, let content = window.contentView,
              !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion,
              // Nothing to animate if the colours stay the same (e.g. Sistema while macOS is already dark).
              isDark(target ?? systemAppearance) != isDark(content.effectiveAppearance),
              let snapshot = snapshot(of: content)
        else {
            save()
            NSApp.appearance = target
            return
        }

        // The old look, frozen on top of the window while the new one is laid out beneath it.
        let cover = NSView(frame: content.bounds)
        cover.wantsLayer = true
        cover.autoresizingMask = [.width, .height]
        cover.layer?.contents = snapshot
        cover.layer?.contentsGravity = .resize
        cover.layer?.contentsScale = window.backingScaleFactor
        content.addSubview(cover, positioned: .above, relativeTo: nil)
        activeCover = cover

        save()
        NSApp.appearance = target

        let bounds = cover.bounds
        let mouse = cover.convert(window.mouseLocationOutsideOfEventStream, from: nil)
        let origin = bounds.contains(mouse) ? mouse : CGPoint(x: bounds.midX, y: bounds.midY)
        let corners = [CGPoint(x: bounds.minX, y: bounds.minY), CGPoint(x: bounds.maxX, y: bounds.minY),
                       CGPoint(x: bounds.minX, y: bounds.maxY), CGPoint(x: bounds.maxX, y: bounds.maxY)]
        let radius = corners.map { hypot($0.x - origin.x, $0.y - origin.y) }.max()! + 2

        // The cover shows everywhere except inside a growing circle (even-odd: rect minus circle).
        func hole(_ r: CGFloat) -> CGPath {
            let path = CGMutablePath()
            path.addRect(bounds)
            path.addEllipse(in: CGRect(x: origin.x - r, y: origin.y - r, width: r * 2, height: r * 2))
            return path
        }
        // Starts fully covering the window: until the reveal begins on the next turn of
        // the run loop the old look must stay on screen, not flash the new one for a frame.
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let mask = CAShapeLayer()
        mask.frame = bounds
        mask.fillRule = .evenOdd
        mask.path = hole(0.5)
        cover.layer?.mask = mask
        CATransaction.commit()

        // Let SwiftUI redraw in the new colours under the cover before revealing them.
        DispatchQueue.main.async {
            // Replaced by a newer click before the reveal even started.
            guard activeCover === cover else { return }
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            CATransaction.setCompletionBlock {
                cover.removeFromSuperview()
                if activeCover === cover { activeCover = nil }
            }
            mask.path = hole(radius)
            let grow = CABasicAnimation(keyPath: "path")
            grow.fromValue = hole(0.5)
            grow.toValue = hole(radius)
            grow.duration = 0.55
            grow.timingFunction = CAMediaTimingFunction(controlPoints: 0.4, 0, 0.2, 1)
            mask.add(grow, forKey: "reveal")
            CATransaction.commit()
        }
    }

    /// The cover of the reveal currently on screen, if any.
    private static weak var activeCover: NSView?

    private static func isDark(_ appearance: NSAppearance) -> Bool {
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
    }

    private static var systemAppearance: NSAppearance {
        UserDefaults.standard.string(forKey: "AppleInterfaceStyle") == "Dark" ? NSAppearance(named: .darkAqua)! : NSAppearance(named: .aqua)!
    }

    private static func snapshot(of view: NSView) -> NSImage? {
        guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return nil }
        view.cacheDisplay(in: view.bounds, to: rep)
        let image = NSImage(size: view.bounds.size)
        image.addRepresentation(rep)
        return image
    }
}
