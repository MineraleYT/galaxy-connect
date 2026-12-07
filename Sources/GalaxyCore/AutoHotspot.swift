import Foundation

/// Samsung Auto Hotspot over the authenticated command channel.
/// Handler 6 (SDK client), command 3, event; payload `04 00` (app id 4,
/// simple message 0) followed by JSON. Documented by galaxy-continuity-mac (MIT).
public enum AutoHotspot {
    static let command: UInt64 = 3
    static let prefix: [UInt8] = [4, 0]

    /// Wi-Fi credentials returned by the phone (message type 4).
    public struct Credentials: Decodable, Equatable, Sendable {
        public var messagetype: Int
        public var isSuccess: Bool?
        public var ssid: String?
        public var password: String?
        public var mhsfailed_reason: Int?

        public var usable: Bool { isSuccess == true && !(ssid ?? "").isEmpty && password != nil }
    }

    /// Non-activating status reply (message type 2). Also carries the phone battery.
    public struct Status: Decodable, Equatable, Sendable {
        public var messagetype: Int
        public var batteryLevel: Int?
        public var internet_availablity: Bool?
        public var backhaulnetworktype: Int?

        public var battery: Int? { batteryLevel.flatMap { (0...100).contains($0) ? $0 : nil } }
    }

    public enum Reply: Equatable, Sendable {
        case credentials(Credentials)
        case status(Status)
    }

    /// Asks the phone to turn on its hotspot and send credentials.
    /// Capabilities: 2.4/5 GHz, WPA2 only (conservative, as Galaxy Connect for Windows).
    public static func activationRequest() -> Command {
        message(["version": 1, "messagetype": 3, "membertype": 1, "clientsupportedhighband": 5,
                 "clientsupportedband": 3, "wpa3personalsupport": 0, "owesupport": 0])
    }

    /// Asks for status and battery without turning the hotspot on.
    public static func statusRequest() -> Command {
        message(["version": 1, "messagetype": 1, "membertype": 1])
    }

    static func message(_ object: [String: Int]) -> Command {
        let json = (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])) ?? Data()
        return Command(id: command, kind: .event, payload: Data(prefix) + json)
    }

    public static func parse(handler: UInt64, command: Command) -> Reply? {
        guard handler == CommandPacket.Handler.sdkClient.rawValue, command.id == Self.command,
              command.payload.count > 2, Array(command.payload.prefix(2)) == prefix else { return nil }
        let json = Data(command.payload.dropFirst(2))
        struct Kind: Decodable { var messagetype: Int }
        guard let kind = try? JSONDecoder().decode(Kind.self, from: json) else { return nil }
        switch kind.messagetype {
        case 4: return (try? JSONDecoder().decode(Credentials.self, from: json)).map(Reply.credentials)
        case 2: return (try? JSONDecoder().decode(Status.self, from: json)).map(Reply.status)
        default: return nil
        }
    }
}
