import Foundation

/// Handler 11: the phone's "My devices" panel asking this computer to switch
/// a continuity feature on or off (e.g. feature 2, Multi Control, when the
/// user drags the Mac onto the circle or flips its switch).
///
/// The panel lists a feature for this Mac only if its bit is set in our
/// resources (`DeviceResources.Attribute.availability`) and the device's own
/// rules allow it for a PC: Multi Control on phones and tablets, Second screen
/// on tablets. Camera share (5) and Storage share (6) are never offered to a PC
/// there before a session runs, since the PC starts those.
///
/// Command 2 request: `[feature] [sequence] [value]`, value 1 = on, 0 = off.
/// Response: `[feature] [sequence] [value] [result] [reason]`, result 1 = done,
/// 2 = failed.
public enum MyDeviceCommand {
    public static let handler: UInt64 = 11
    static let connect: UInt64 = 2

    public enum Feature: UInt8, Sendable {
        case multiControl = 2
        case cameraShare = 5
        /// Sent by a tablet when "Second screen" is tapped under this Mac.
        case secondScreen = 9
    }

    public struct Request: Equatable, Sendable {
        public let feature: UInt8
        public let sequence: UInt8
        public let on: Bool

        public func reply(success: Bool, reason: UInt8 = 0) -> Command {
            Command(id: MyDeviceCommand.connect, kind: .response,
                    payload: Data([feature, sequence, on ? 1 : 0, success ? 1 : 2, success ? 0 : (reason == 0 ? 100 : reason)]))
        }
    }

    public static func request(handler: UInt64, command: Command) -> Request? {
        guard handler == Self.handler, command.id == connect, command.kind == Command.Kind.request.rawValue else { return nil }
        let bytes = [UInt8](command.payload)
        guard bytes.count >= 3 else { return nil }
        return Request(feature: bytes[0], sequence: bytes[1], on: bytes[2] == 1)
    }
}
