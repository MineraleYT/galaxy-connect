import Foundation

/// The "resource" tree a Galaxy device shares with the devices on its account
/// (handler 9). The phone's "My devices" panel lists a nearby computer only
/// once it holds that computer's resources, because the feature bits it shows
/// (Multi Control, second screen, ...) come from there.
///
/// Wire format, all integers big-endian:
/// - command 1 request: empty (whole tree) or a 4-byte component id.
///   Response: `[result] [id] [JSON of that component]`, result 0 = success.
/// - command 2 request: same. Response: `[result] [id]` followed by
///   `[child id (4)] [child sequence (1)]` for each child of the component.
///
/// The tree has three levels below the root (id 0): profile `XX000000`,
/// cluster `XXYY0000`, attribute `XXYYZZZZ`. Nodes are `{"ID","SEQ","CHILD"}`,
/// attributes `{"ID","VALUE"}`. The phone asks again whenever the sequence we
/// advertise in our context (LTV type 7) differs from the one it stored.
public struct DeviceResources: Equatable, Sendable {
    public static let handler: UInt64 = 9

    enum CommandID {
        static let get: UInt64 = 1
        static let sequences: UInt64 = 2
    }

    /// Attribute ids read by the phone's "My devices" (continuity) panel.
    public enum Attribute {
        /// Continuity resource format version; must be 0.
        public static let continuityVersion: UInt32 = 0x0106_0102
        /// Feature availability bits, from the top bit down: feature 1, 2, 3
        /// (one role), 3 (other role), 4, 5 ... 10. A Galaxy Tab sends DFE00000.
        public static let availability: UInt32 = 0x0106_0103
        /// Calls & texts on other devices: the device's id in Samsung's call
        /// service (CMC). The panel's "Calls" switch acts on the device with this id.
        public static let cmcDeviceID: UInt32 = 0x0106_0104
        public static let updatability: UInt32 = 0x0106_0105
        /// Storage share roles this device supports (bit 0 and bit 1); 0 lets
        /// the panel derive them from the device type. Galaxy devices send 3.
        public static let storageShareRole: UInt32 = 0x0106_0106
        public static let supportsFamily: UInt32 = 0x0106_0107
        /// Continuity service version code (a Long).
        public static let appVersion: UInt32 = 0x0106_0001
        /// One UI version as 10000 * major + 100 * minor (a Galaxy Tab on One UI 8 sends 180000).
        public static let oneUIVersion: UInt32 = 0x0102_0001
    }

    public enum Value: Equatable, Sendable {
        case int(Int32)
        case long(Int64)
        case bool(Bool)
        case string(String)

        var json: Any {
            switch self {
            case .int(let v): NSNumber(value: v)
            case .long(let v): NSNumber(value: v)
            case .bool(let v): NSNumber(value: v)
            case .string(let v): v
            }
        }
    }

    /// Sequence of every node. Bump it when a value changes so the phone asks again.
    public var sequence: UInt8
    public var attributes: [UInt32: Value]

    public init(sequence: UInt8 = 1, attributes: [UInt32: Value]) {
        self.sequence = sequence
        self.attributes = attributes
    }

    /// What this Mac declares: a computer offering `features` (1...10).
    public static func computer(features: Set<Int>, sequence: UInt8 = 1) -> DeviceResources {
        DeviceResources(sequence: sequence, attributes: [
            Attribute.continuityVersion: .int(0),
            Attribute.availability: .int(Int32(bitPattern: availabilityBits(features))),
            Attribute.updatability: .int(0),
            Attribute.storageShareRole: .int(0),
            Attribute.supportsFamily: .int(1),
            Attribute.appVersion: .long(130_703_844),
            Attribute.oneUIVersion: .int(180_000),
        ])
    }

    /// Context LTV items that make the phone treat us as a nearby continuity
    /// device: type 6 lists the apps we run (app 11 = continuity, role 1,
    /// with 2 bytes of app data = top half of the bits of the features that
    /// are switched on; app 30 = CommonId), type 7 carries the resource sequence.
    public var contextItems: [UInt8] {
        let on = UInt32(bitPattern: attributes[Attribute.availability].flatMap { if case .int(let v) = $0 { v } else { nil } } ?? 0)
        let app: UInt8 = Self.continuityApp << 3 | 1 << 1 | 1
        // App 30 (CommonId) stands for every SDK app above 31, e.g. Second
        // screen (34): the tablet only finds a PC that lists it.
        let apps: [UInt8] = [app, 2, UInt8(on >> 24), UInt8(on >> 16 & 0xFF), Self.commonIDApp << 3]
        return [UInt8(apps.count) << 4 | 6] + apps + [0x17, sequence]
    }

    static let continuityApp: UInt8 = 11
    static let commonIDApp: UInt8 = 30

    public static func availabilityBits(_ features: Set<Int>) -> UInt32 {
        features.filter { (1...10).contains($0) }.reduce(0) { $0 | (UInt32(0x8000_0000) >> UInt32($1 <= 2 ? $1 - 1 : $1)) }
    }

    // MARK: Tree

    private func children(of id: UInt32) -> [UInt32] {
        let ids = attributes.keys
        let level: Set<UInt32> = switch id {
        case 0: Set(ids.map { $0 & 0xFF00_0000 })
        case _ where id & 0x00FF_FFFF == 0: Set(ids.filter { $0 & 0xFF00_0000 == id }.map { $0 & 0xFFFF_0000 })
        case _ where id & 0x0000_FFFF == 0: Set(ids.filter { $0 & 0xFFFF_0000 == id })
        default: []
        }
        return level.sorted()
    }

    private func exists(_ id: UInt32) -> Bool {
        id == 0 || attributes[id] != nil || attributes.keys.contains { key in
            id & 0x00FF_FFFF == 0 ? key & 0xFF00_0000 == id : id & 0x0000_FFFF == 0 && key & 0xFFFF_0000 == id
        }
    }

    func json(_ id: UInt32) -> [String: Any] {
        if let value = attributes[id] { return ["ID": Int32(bitPattern: id), "VALUE": value.json] }
        return ["ID": Int32(bitPattern: id), "SEQ": Int(sequence), "CHILD": children(of: id).map { json($0) }]
    }

    // MARK: Commands

    /// Builds the reply to a handler 9 request, or nil if `command` is not one.
    public func reply(to command: Command) -> Command? {
        guard command.kind == Command.Kind.request.rawValue,
              command.id == CommandID.get || command.id == CommandID.sequences else { return nil }
        let payload = [UInt8](command.payload)
        let id: UInt32
        switch payload.count {
        case 0: id = 0
        case 4: id = payload.reduce(0) { $0 << 8 | UInt32($1) }
        default: return nil
        }
        var out = Data([0]) + Self.bigEndian(id)
        guard exists(id), attributes[id] == nil else {
            out[0] = 1
            return Command(id: command.id, kind: .response, payload: out)
        }
        if command.id == CommandID.get {
            guard let data = try? JSONSerialization.data(withJSONObject: json(id), options: [.sortedKeys]) else { return nil }
            out += data
        } else {
            for child in children(of: id) {
                out += Self.bigEndian(child) + Data([attributes[child] == nil ? sequence : 0])
            }
        }
        return Command(id: command.id, kind: .response, payload: out)
    }

    static func bigEndian(_ value: UInt32) -> Data {
        Data([UInt8(value >> 24), UInt8(value >> 16 & 0xFF), UInt8(value >> 8 & 0xFF), UInt8(value & 0xFF)])
    }
}
