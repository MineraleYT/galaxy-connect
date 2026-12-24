import Foundation
#if canImport(CoreGraphics)
import CoreGraphics
#endif

/// Multi Control (SDK app 1): newline-terminated JSON control messages and
/// big-endian binary input packets over the feature channel.
/// Documented by galaxy-continuity-mac (MIT), see NOTICE.md.
public enum MultiControlWire {
    public static let appID: UInt8 = 1

    /// Java `String.hashCode()` of the lower-case address, as a decimal string.
    public static func deviceID(_ address: BluetoothAddress) -> String { String(SecondScreen.deviceID(address)) }

    public static func message(_ name: String, _ parameters: [String: Any] = [:], from: String) throws -> Data {
        try JSONSerialization.data(withJSONObject: ["MSG": name, "PARAM": parameters, "FROM": from], options: [.sortedKeys]) + Data([10])
    }

    /// `K` + up/down + Windows scan code (big-endian).
    public static func key(scanCode: UInt16, down: Bool) -> Data { Data([0x4B, down ? 0 : 1, UInt8(scanCode >> 8), UInt8(scanCode & 0xFF)]) }

    /// `C` + up/down + button (1 left, 2 right, 3 middle).
    public static func click(button: UInt8, down: Bool) -> Data { Data([0x43, down ? 0 : 1, button]) }

    /// `M` (move) or `W` (wheel) + Int16 dx + Int16 dy + elapsed ms.
    public static func motion(dx: Int, dy: Int, wheel: Bool = false, elapsed: UInt8 = 0) -> Data {
        let x = UInt16(bitPattern: Int16(clamping: dx)), y = UInt16(bitPattern: Int16(clamping: dy))
        return Data([wheel ? 0x57 : 0x4D, UInt8(x >> 8), UInt8(x & 0xFF), UInt8(y >> 8), UInt8(y & 0xFF), elapsed])
    }

    /// (-100, -100) is a reserved "focus returned" marker on the phone; split it.
    public static func moves(dx: Int, dy: Int, elapsed: UInt8 = 0) -> [Data] {
        if dx == -100 && dy == -100 {
            return [motion(dx: -50, dy: -50, elapsed: elapsed), motion(dx: -50, dy: -50)]
        }
        return [motion(dx: dx, dy: dy, elapsed: elapsed)]
    }

    public static var focusReleaseMarker: Data { motion(dx: -100, dy: -100) }

    /// Media keys. The phone (`com.samsung.android.inputshare`) writes the code of a
    /// `K` packet unchanged to a uinput keyboard, so these are Linux input codes;
    /// Android's key layout turns them into media keys for the playing app. The
    /// phone ignores keys while it does not have the focus.
    public enum MediaKey: UInt16, Sendable, CaseIterable {
        case playPause = 164    // KEY_PLAYPAUSE
        case next = 163         // KEY_NEXTSONG
        case previous = 165     // KEY_PREVIOUSSONG
        case volumeUp = 115     // KEY_VOLUMEUP
        case volumeDown = 114   // KEY_VOLUMEDOWN
    }

    /// Press and release of a media key.
    public static func press(_ key: MediaKey) -> [Data] {
        [self.key(scanCode: key.rawValue, down: true), self.key(scanCode: key.rawValue, down: false)]
    }
}

/// The side of the Mac the phone or tablet sits on.
public enum MultiControlSide: String, CaseIterable, Sendable {
    case left, right
}

/// Control-plane state: device information exchange, layout, focus.
public struct MultiControlSession: Sendable {
    public enum Output: Equatable, Sendable {
        case send(Data)
        case phoneReady(width: Int, height: Int)
        case focusReturned
        case disconnected
    }

    public let ownID: String
    let hostWidth: Int
    let hostHeight: Int
    public private(set) var side: MultiControlSide
    public private(set) var phoneID: String?
    public private(set) var phoneSize = (width: 1080, height: 2400)
    /// The phone's display entry, kept as JSON so the struct stays Sendable.
    private var phoneDisplay = Data()
    private var buffer = Data()
    private var sequence = 0
    private var resends = 0
    public private(set) var controlling = false

    public init(local: BluetoothAddress, hostWidth: Int, hostHeight: Int, side: MultiControlSide = .right) {
        ownID = MultiControlWire.deviceID(local)
        self.hostWidth = hostWidth
        self.hostHeight = hostHeight
        self.side = side
    }

    /// Moves the phone to the other side of the Mac, telling it if it is there already.
    public mutating func move(to side: MultiControlSide) throws -> [Output] {
        guard side != self.side else { return [] }
        self.side = side
        return phoneID == nil ? [] : try layout()
    }

    var ownDisplay: [String: Any] {
        ["DEVICE_ID": ownID, "DEVICE_TYPE": 5, "DISPLAY_NUMBER": 1, "LEFT": 0, "TOP": 0, "RIGHT": hostWidth, "BOTTOM": hostHeight, "ROTATION": 0]
    }

    var information: [String: Any] {
        let features: [String: Int] = ["FEATURE_INPUT": 1, "FEATURE_WIFI_DIRECT": 0, "FEATURE_FOLDER_DND": 0, "FEATURE_MULTI_CONNECTION": 0,
                                        "FEATURE_ALIVE_CHECK": 1, "FEATURE_FOCUS_SEQ": 1, "FEATURE_CCP_SUPPORT": 0]
        let version: [String: Any] = ["DEVICE_ID": ownID, "APP_VERSION": "0.5.19", "PROTOCOL_VERSION": 1.7, "MIN_PROTOCOL_VERSION": 0.0, "FEATURES": features]
        // STATUS_LIST must contain our own entry or the phone's service stalls.
        return ["DEVICE_LIST": [ownDisplay], "MC_VERSION_LIST": [version],
                "STATUS_LIST": [["DEVICE_ID": ownID, "STATUS": 0, "FDS_STATUS": 1]], "CONNECTION_TYPE": 0]
    }

    /// Messages to send once the feature channel is authenticated.
    public func opening() throws -> [Output] {
        [.send(try MultiControlWire.message("DEVICE_INFORMATION", information, from: ownID)),
         .send(try MultiControlWire.message("NETWORK_INFORMATION", ["NETWORK_INFO": ["DEVICE_ID": ownID, "IS_MCC": 0]], from: ownID))]
    }

    public mutating func receive(_ data: Data) throws -> [Output] {
        guard buffer.count + data.count <= 1 << 20 else { throw GalaxyError.malformed("Messaggio Multi Control troppo grande.") }
        buffer += data
        var out: [Output] = []
        // Some phones send a whole JSON object without the trailing newline.
        if let object = (try? JSONSerialization.jsonObject(with: buffer)) as? [String: Any] {
            buffer = Data()
            return try handle(object)
        }
        while let end = buffer.firstIndex(of: 10) {
            let line = Data(buffer[buffer.startIndex..<end])
            buffer = Data(buffer[(end + 1)...])
            guard !line.isEmpty, let object = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any] else { continue }
            out += try handle(object)
        }
        return out
    }

    mutating func handle(_ object: [String: Any]) throws -> [Output] {
        guard let name = object["MSG"] as? String else { return [] }
        let parameters = object["PARAM"] as? [String: Any] ?? [:]
        var out: [Output] = []
        switch name {
        case "MSG_ALIVE_CHECK":
            out.append(.send(try MultiControlWire.message("MSG_ACK_ALIVE_CHECK", from: ownID)))
        case "DEVICE_INFORMATION", "DEVICE_LAYOUT_CHANGED":
            if let devices = parameters["DEVICE_LIST"] as? [[String: Any]],
               let phone = devices.first(where: { $0["DEVICE_TYPE"] as? Int == 1 }) ?? devices.first(where: { $0["DEVICE_ID"] as? String != ownID }),
               let id = phone["DEVICE_ID"] as? String {
                let first = phoneID == nil
                phoneID = id
                phoneDisplay = (try? JSONSerialization.data(withJSONObject: phone)) ?? Data()
                phoneSize = (Self.span(from: phone["LEFT"], to: phone["RIGHT"], default: 1080),
                             Self.span(from: phone["TOP"], to: phone["BOTTOM"], default: 2400))
                out += try layout()
                if first { out.append(.phoneReady(width: phoneSize.width, height: phoneSize.height)) }
            }
            // A tablet's service may start after our first message and keep asking.
            if name == "DEVICE_INFORMATION", !controlling, resends < 5 {
                resends += 1
                out += try opening()
            }
        case "FOCUS_DEVICE_CHANGED":
            // Focus changes share one sequence; the phone ignores a change whose
            // SEQ is not newer than the last one it saw (including its own).
            // Clamped like a Java int, so counting on from it can't overflow.
            if let seq = parameters["SEQ"] as? Int { sequence = max(sequence, Int(Int32(clamping: seq))) }
            if parameters["TARGET"] as? String == ownID, controlling {
                controlling = false
                out.append(.focusReturned)
            }
        case "REQUEST_DISCONNECTION":
            out.append(.disconnected)
        default:
            break
        }
        return out
    }

    /// Largest screen side, in pixels, taken from the phone. Real screens are far
    /// smaller; the limit keeps the layout arithmetic away from overflow.
    static let maxScreenSide = 16384

    /// `to - from` for two edges of the phone's screen, kept in `1...maxScreenSide`.
    /// The edges are clamped first, so even `Int.min` and `Int.max` can't overflow.
    static func span(from: Any?, to: Any?, default fallback: Int) -> Int {
        let limit = 1 << 32
        func edge(_ value: Any?, _ fallback: Int) -> Int { min(max(value as? Int ?? fallback, -limit), limit) }
        return min(max(edge(to, fallback) - edge(from, 0), 1), maxScreenSide)
    }

    /// Top-left corner of the phone screen in the shared layout. The Mac stays at
    /// (0, 0), so a phone on the left has negative x: the phone only takes signed
    /// differences from its own LEFT (see "Multi Control layout" in Research/README.md).
    var phoneOrigin: (x: Int, y: Int) {
        (side == .right ? hostWidth : -phoneSize.width, max(0, (hostHeight - phoneSize.height) / 2))
    }

    /// The phone sits beside the Mac screen, vertically centered. It gives the
    /// focus back at the edge that touches the Mac.
    func layout() throws -> [Output] {
        var remote = ((try? JSONSerialization.jsonObject(with: phoneDisplay)) as? [String: Any]) ?? [:]
        let origin = phoneOrigin
        remote["LEFT"] = origin.x
        remote["TOP"] = origin.y
        remote["RIGHT"] = origin.x + phoneSize.width
        remote["BOTTOM"] = origin.y + phoneSize.height
        return [.send(try MultiControlWire.message("DEVICE_LAYOUT_CHANGED", ["DEVICE_LIST": [ownDisplay, remote]], from: ownID))]
    }

    /// Move input focus to the phone; `entry` is the vertical position (0...1) on the edge that touches the Mac.
    public mutating func takeControl(entry: Double = 0.5) throws -> [Output] {
        // Coordinates are in the shared layout (see `layout()`). Enter 2 px inside
        // the edge that touches the Mac: that edge itself already counts as
        // leaving the phone.
        let origin = phoneOrigin
        let fraction = entry.isFinite ? min(max(entry, 0), 1) : 0.5
        let y = origin.y + Int(Double(max(0, phoneSize.height - 1)) * fraction)
        let inset = min(2, max(0, phoneSize.width - 1))
        let x = side == .right ? origin.x + inset : origin.x + phoneSize.width - 1 - inset
        return try focusPhone(x: x, y: y)
    }

    /// Move input focus to the middle of the phone's screen: the pointer didn't
    /// cross an edge, and next to one it would be easy to leave again by mistake.
    public mutating func takeControlAtCenter() throws -> [Output] {
        let origin = phoneOrigin
        return try focusPhone(x: origin.x + phoneSize.width / 2, y: origin.y + phoneSize.height / 2)
    }

    private mutating func focusPhone(x: Int, y: Int) throws -> [Output] {
        guard let phoneID else { throw GalaxyError.rejected("Aspetto le informazioni sullo schermo del telefono.") }
        sequence += 1
        controlling = true
        return [.send(try MultiControlWire.message("FOCUS_DEVICE_CHANGED", ["TARGET": phoneID, "X": x, "Y": y, "SEQ": sequence], from: ownID))]
    }

    /// Give focus back to the Mac.
    public mutating func release() throws -> [Output] {
        guard controlling else { return [] }
        controlling = false
        sequence += 1
        return [.send(MultiControlWire.focusReleaseMarker),
                .send(try MultiControlWire.message("FOCUS_DEVICE_CHANGED", ["TARGET": ownID, "X": 0, "Y": 0, "SEQ": sequence], from: ownID))]
    }
}

/// The keys and mouse buttons pressed on the phone while it has the input, and
/// where each press or release goes. A key or button already held on the Mac
/// when control moved to the phone went down on the Mac, so its release goes
/// back to the Mac rather than to a phone that never saw it go down.
public struct MultiControlHeldInput: Sendable {
    public enum Route: Equatable, Sendable {
        /// Send it to the phone (and hold it back from the Mac).
        case phone
        /// Let the Mac have it.
        case mac
        /// Neither: hold it back from the Mac and send nothing.
        case drop
    }

    /// macOS virtual key codes pressed while the phone had the input.
    public private(set) var keys: Set<UInt16> = []
    /// Mouse buttons (1 left, 2 right, 3 other) pressed while the phone had the input.
    public private(set) var buttons: Set<UInt8> = []

    public init() {}

    /// A key going down or up. `autorepeat` is a repeat macOS generates while
    /// the key stays down.
    public mutating func key(_ code: UInt16, down: Bool, autorepeat: Bool = false) -> Route {
        if down {
            // Repeats of a key pressed on the Mac before crossing: the Mac must
            // not type them, and the phone never had the key down.
            if autorepeat && !keys.contains(code) { return .drop }
            keys.insert(code)
            return .phone
        }
        return keys.remove(code) != nil ? .phone : .mac
    }

    /// A mouse button going down or up.
    public mutating func button(_ button: UInt8, down: Bool) -> Route {
        if down {
            buttons.insert(button)
            return .phone
        }
        return buttons.remove(button) != nil ? .phone : .mac
    }

    /// Everything still held on the phone, forgotten: the caller sends the releases.
    public mutating func releaseAll() -> (keys: Set<UInt16>, buttons: Set<UInt8>) {
        defer { keys = []; buttons = [] }
        return (keys, buttons)
    }
}

/// macOS virtual key code -> Windows "Set 1" scan code (what the phone expects).
public enum ScanCodes {
    public static let table: [UInt16: UInt16] = [
        0x00: 0x1E, 0x01: 0x1F, 0x02: 0x20, 0x03: 0x21, 0x04: 0x23, 0x05: 0x22, 0x06: 0x2C, 0x07: 0x2D,  // A S D F H G Z X
        0x08: 0x2E, 0x09: 0x2F, 0x0B: 0x30, 0x0C: 0x10, 0x0D: 0x11, 0x0E: 0x12, 0x0F: 0x13, 0x10: 0x15,  // C V B Q W E R Y
        0x11: 0x14, 0x12: 0x02, 0x13: 0x03, 0x14: 0x04, 0x15: 0x05, 0x16: 0x07, 0x17: 0x06, 0x18: 0x0D,  // T 1 2 3 4 6 5 =
        0x19: 0x0A, 0x1A: 0x08, 0x1B: 0x0C, 0x1C: 0x09, 0x1D: 0x0B, 0x1E: 0x1B, 0x1F: 0x18, 0x20: 0x16,  // 9 7 - 8 0 ] O U
        0x21: 0x1A, 0x22: 0x17, 0x23: 0x19, 0x24: 0x1C, 0x25: 0x26, 0x26: 0x24, 0x27: 0x28, 0x28: 0x25,  // [ I P Ret L J ' K
        0x29: 0x27, 0x2A: 0x2B, 0x2B: 0x33, 0x2C: 0x35, 0x2D: 0x31, 0x2E: 0x32, 0x2F: 0x34, 0x30: 0x0F,  // ; \ , / N M . Tab
        0x31: 0x39, 0x32: 0x29, 0x33: 0x0E, 0x35: 0x01, 0x37: 0xE05B, 0x38: 0x2A, 0x39: 0x3A, 0x3A: 0x38, // Space ` Bksp Esc Cmd Shift Caps Opt
        0x3B: 0x1D, 0x3C: 0x36, 0x3D: 0xE038, 0x3E: 0xE01D, 0x36: 0xE05C, 0x0A: 0x56,                    // Ctrl RShift ROpt RCtrl RCmd ISO
        0x7A: 0x3B, 0x78: 0x3C, 0x63: 0x3D, 0x76: 0x3E, 0x60: 0x3F, 0x61: 0x40, 0x62: 0x41, 0x64: 0x42,  // F1-F8
        0x65: 0x43, 0x6D: 0x44, 0x67: 0x57, 0x6F: 0x58,                                                  // F9-F12
        0x7B: 0xE04B, 0x7C: 0xE04D, 0x7D: 0xE050, 0x7E: 0xE048,                                          // arrows
        0x73: 0xE047, 0x77: 0xE04F, 0x74: 0xE049, 0x79: 0xE051, 0x75: 0xE053,                            // Home End PgUp PgDn Del
    ]

    public static func scanCode(forKeyCode code: UInt16) -> UInt16? { table[code] }

    /// What a macOS `flagsChanged` event did to its modifier key.
    public enum ModifierChange: Equatable, Sendable {
        case pressed
        case released
        /// Caps Lock: macOS reports only the press that toggles it, never the
        /// release, so the phone gets a whole press and release.
        case tapped
    }

    /// Per-key modifier bits of `CGEventFlags` (IOKit `NX_DEVICE*KEYMASK`): left
    /// and right keys have their own bit, so one can be released while the other
    /// is still held. Paired with the shared bit of the same modifier.
    private static let modifierMasks: [UInt16: (device: UInt64, shared: UInt64)] = [
        0x3B: (0x0000_0001, 0x0004_0000),   // left Control
        0x3E: (0x0000_2000, 0x0004_0000),   // right Control
        0x38: (0x0000_0002, 0x0002_0000),   // left Shift
        0x3C: (0x0000_0004, 0x0002_0000),   // right Shift
        0x3A: (0x0000_0020, 0x0008_0000),   // left Option
        0x3D: (0x0000_0040, 0x0008_0000),   // right Option
        0x37: (0x0000_0008, 0x0010_0000),   // left Command
        0x36: (0x0000_0010, 0x0010_0000),   // right Command
    ]
    private static let capsLock: UInt16 = 0x39

    /// The shared flag bit of a modifier key; nil for other keys.
    static func modifier(ofKeyCode code: UInt16) -> UInt64? { modifierMasks[code]?.shared }

    /// Reads from the event's flags whether the modifier `keyCode` went down or
    /// up; nil for keys that are not modifiers. Keyboards that leave the per-key
    /// bits empty are read from the shared bit instead.
    public static func modifierChange(keyCode: UInt16, flags: UInt64) -> ModifierChange? {
        if keyCode == capsLock { return .tapped }
        guard let mask = modifierMasks[keyCode] else { return nil }
        let sameModifier = modifierMasks.values.filter { $0.shared == mask.shared }.reduce(UInt64(0)) { $0 | $1.device }
        let down = flags & sameModifier == 0 ? flags & mask.shared != 0 : flags & mask.device != 0
        return down ? .pressed : .released
    }
}

/// Which Mac screen edge the phone sits behind, and where the pointer comes back.
/// Screens are display bounds in global display coordinates (origin at the top
/// left of the main display, y growing down), as `CGDisplayBounds` gives them.
public enum MultiControlEdge {
    /// The index of the screen under `point` whose edge on `side` it is at (within
    /// `margin`) with no other screen beyond it at that height; nil elsewhere.
    public static func edgeScreen(at point: CGPoint, side: MultiControlSide = .right, among screens: [CGRect], margin: CGFloat = 2) -> Int? {
        func contains(_ rect: CGRect, _ p: CGPoint) -> Bool {
            p.x >= rect.minX && p.x < rect.maxX && p.y >= rect.minY && p.y < rect.maxY
        }
        guard let index = screens.firstIndex(where: { contains($0, point) }) else { return nil }
        let screen = screens[index]
        let atEdge = side == .right ? point.x >= screen.maxX - margin : point.x < screen.minX + margin
        guard atEdge else { return nil }
        let beyond = CGPoint(x: side == .right ? screen.maxX + margin : screen.minX - margin, y: point.y)
        guard !screens.indices.contains(where: { $0 != index && contains(screens[$0], beyond) }) else { return nil }
        return index
    }

    /// The screen behind whose edge the phone is for someone at `point`, anywhere on
    /// a screen: that screen, or the outermost one if another continues it on `side`.
    public static func nearestEdgeScreen(to point: CGPoint, side: MultiControlSide, among screens: [CGRect]) -> Int? {
        for screen in screens where screen.contains(point) {
            let edge = CGPoint(x: side == .right ? screen.maxX - 1 : screen.minX, y: point.y)
            if let index = edgeScreen(at: edge, side: side, among: screens) { return index }
        }
        return outermostScreen(on: side, among: screens)
    }

    /// The index of the screen furthest out on `side`.
    public static func outermostScreen(on side: MultiControlSide, among screens: [CGRect]) -> Int? {
        side == .right ? screens.indices.max { screens[$0].maxX < screens[$1].maxX }
                       : screens.indices.min { screens[$0].minX < screens[$1].minX }
    }

    /// Where the pointer goes when control comes back: `inset` inside the edge on
    /// `side` of the screen it left from, at the height it left at, kept on that
    /// screen (it may have been rearranged meanwhile).
    public static func returnPoint(leftAt anchor: CGPoint, on screen: CGRect, side: MultiControlSide = .right, inset: CGFloat = 20) -> CGPoint {
        let x = side == .right ? max(screen.minX, screen.maxX - inset) : min(screen.minX + inset, max(screen.minX, screen.maxX - 1))
        let y = min(max(anchor.y, screen.minY), max(screen.minY, screen.maxY - 1))
        return CGPoint(x: x, y: y)
    }
}

/// How hard the pointer has to be pushed against the edge before it crosses.
/// Normally touching it is enough. With the Dock on that edge the pointer goes
/// there to use the Dock, so it crosses only after being pushed on for a while.
public struct MultiControlEdgePush: Sendable {
    /// How far (in points) the mouse has to keep pushing past an edge that has the Dock.
    public static let dockResistance: CGFloat = 250
    /// A pause this long starts the push over.
    static let pause: TimeInterval = 0.4

    private var pushed: CGFloat = 0
    private var last = -TimeInterval.infinity

    public init() {}

    /// A movement of `outward` points at the edge, at `time` (seconds, any origin).
    /// True when the pointer crosses.
    public mutating func push(_ outward: CGFloat, at time: TimeInterval, dock: Bool) -> Bool {
        if time - last > Self.pause { pushed = 0 }
        last = time
        pushed += max(0, outward)
        guard outward > 0, !dock || pushed >= Self.dockResistance else { return false }
        reset()
        return true
    }

    /// The pointer moved away from the edge.
    public mutating func reset() { pushed = 0 }
}
