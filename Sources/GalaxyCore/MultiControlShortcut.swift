import Foundation

/// The global shortcut that moves the input to the device and back: one key
/// with modifiers, as macOS virtual key code and `CGEventFlags` bits.
public struct MultiControlShortcut: Equatable, Sendable {
    public static let shift: UInt64 = 0x0002_0000
    public static let control: UInt64 = 0x0004_0000
    public static let option: UInt64 = 0x0008_0000
    public static let command: UInt64 = 0x0010_0000
    static let allModifiers = shift | control | option | command

    public let keyCode: UInt16
    public let modifiers: UInt64

    /// nil unless it has at least two modifiers, one of them Control or Command:
    /// anything less is typing, or a shortcut apps use themselves (⌘C, ⌥E).
    public init?(keyCode: UInt16, flags: UInt64) {
        let modifiers = flags & Self.allModifiers
        guard modifiers.nonzeroBitCount >= 2, modifiers & (Self.control | Self.command) != 0,
              ScanCodes.modifier(ofKeyCode: keyCode) == nil else { return nil }
        self.keyCode = keyCode
        self.modifiers = modifiers
    }

    /// As saved in the preferences: "keyCode:modifiers".
    public init?(saved: String) {
        let parts = saved.split(separator: ":")
        guard parts.count == 2, let code = UInt16(parts[0]), let flags = UInt64(parts[1]) else { return nil }
        self.init(keyCode: code, flags: flags)
    }

    public var saved: String { "\(keyCode):\(modifiers)" }

    func matches(keyCode: UInt16, flags: UInt64) -> Bool {
        keyCode == self.keyCode && flags & Self.allModifiers == modifiers
    }
}

/// Finds the shortcut in the keys captured while the phone has the input, so that
/// none of them reaches it. The modifiers go down before the key tells whether it
/// is the shortcut, so those it uses are held back until something else needs them.
/// The caller sends `takeHeldBack()` to the phone first whenever it gets `.pass`.
public struct MultiControlShortcutFilter: Sendable {
    public enum Result: Equatable, Sendable {
        /// Not the shortcut: handle the event as usual.
        case pass
        /// Part of the shortcut: for neither side.
        case swallow
        /// The shortcut was pressed and its key came up: go back to the Mac.
        /// On release, so the Mac doesn't get the key's repeats or its release.
        case trigger
    }

    public var shortcut: MultiControlShortcut? { didSet { if shortcut != oldValue { pressed = false } } }
    /// Modifiers down that the phone doesn't know about yet, in the order pressed.
    private var heldBack: [UInt16] = []
    private var pressed = false

    public init() {}

    public mutating func key(_ code: UInt16, down: Bool, autorepeat: Bool, flags: UInt64) -> Result {
        guard let shortcut else { return .pass }
        if pressed, code == shortcut.keyCode {
            if down { return .swallow }
            pressed = false
            return .trigger
        }
        // A repeat is the shortcut that gave the phone the input, still held.
        guard down, !autorepeat, shortcut.matches(keyCode: code, flags: flags) else { return .pass }
        heldBack = []
        pressed = true
        return .swallow
    }

    /// A modifier went down: `.swallow` holds it back.
    public mutating func modifierDown(_ code: UInt16) -> Result {
        guard let shortcut, let bit = ScanCodes.modifier(ofKeyCode: code), shortcut.modifiers & bit != 0 else { return .pass }
        if !heldBack.contains(code) { heldBack.append(code) }
        return .swallow
    }

    /// Whether the phone still has to be told that this modifier went down.
    public func isHeldBack(_ code: UInt16) -> Bool { heldBack.contains(code) }

    /// The modifiers to press on the phone now, before anything else.
    public mutating func takeHeldBack() -> [UInt16] {
        defer { heldBack = [] }
        return heldBack
    }

    /// The capture starts or ends: nothing is under way.
    public mutating func reset() {
        heldBack = []
        pressed = false
    }
}
