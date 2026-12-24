import SwiftUI
import AppKit

/// Color and size tokens, taken from T3 Code's `apps/web/src/index.css`
/// (dark: pure black ground, white 8% borders, blue primary).
enum Theme {
    static let ground = dynamic(light: 0xFCFCFD, dark: 0x000000)
    static let sidebar = dynamic(light: 0xF7F7F8, dark: 0x0A0A0B)
    static let card = dynamic(light: 0xFFFFFF, dark: 0x0E0E10)
    static let groupFill = dynamic(light: 0xFFFFFF, dark: 0x0E0E10, lightAlpha: 0.6, darkAlpha: 0.4)
    static let foreground = dynamic(light: 0x18181B, dark: 0xF1F3F7)
    static let mutedForeground = dynamic(light: 0x71717A, dark: 0xA1A1AA)
    /// For decoration only (idle icons, chevrons, status dots): it is too light for
    /// text, which uses `mutedForeground` to stay readable (WCAG 4.5:1).
    static let faint = dynamic(light: 0xA1A1AA, dark: 0x71717A)
    static let border = dynamic(light: 0xE4E4E7, dark: 0xFFFFFF, darkAlpha: 0.08)
    static let borderSoft = dynamic(light: 0xEFEFF1, dark: 0xFFFFFF, darkAlpha: 0.05)
    static let input = dynamic(light: 0xD4D4D8, dark: 0xFFFFFF, darkAlpha: 0.11)
    static let hover = dynamic(light: 0xF4F4F5, dark: 0x191A1D)
    static let rowSelected = dynamic(light: 0xECECEE, dark: 0xFFFFFF, darkAlpha: 0.07)
    static let primary = dynamic(light: 0x2F4FD9, dark: 0x4F6EF0)
    static let destructive = dynamic(light: 0xDC2626, dark: 0xF87171)
    static let success = dynamic(light: 0x059669, dark: 0x34D399)
    static let warning = dynamic(light: 0xB45309, dark: 0xFBBF24)

    static let radius: CGFloat = 8
    static let groupRadius: CGFloat = 12
    static let rowHeight: CGFloat = 28

    private static func dynamic(light: UInt32, dark: UInt32, lightAlpha: CGFloat = 1, darkAlpha: CGFloat = 1) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            return rgb(isDark ? dark : light, alpha: isDark ? darkAlpha : lightAlpha)
        })
    }

    private static func rgb(_ hex: UInt32, alpha: CGFloat) -> NSColor {
        NSColor(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255,
                green: CGFloat((hex >> 8) & 0xFF) / 255,
                blue: CGFloat(hex & 0xFF) / 255,
                alpha: alpha)
    }
}

extension Font {
    static let rowTitle = Font.system(size: 13, weight: .medium)
    static let rowDetail = Font.system(size: 12)
    static let sectionTitle = Font.system(size: 14, weight: .semibold)
    static let groupLabel = Font.system(size: 11, weight: .medium)
}
