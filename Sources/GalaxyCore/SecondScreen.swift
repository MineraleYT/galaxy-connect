import Foundation

/// Samsung "Second screen": a Galaxy Tab shows a PC's extra display as a
/// Wi-Fi Display (Miracast) sink. On One UI 9 the PC starts it.
///
/// The PC sends a "CommonId" simple message (handler 6, command 3, event,
/// app 30). The tablet's mcfds turns it into a broadcast to the Second
/// screen app (registered as SDK app 34), which asks the user to confirm and
/// then starts the sink: over Wi-Fi Direct, or over USB when `USB` is 1.
public enum SecondScreen {
    static let commonIDApp: UInt8 = 30
    static let secondScreenApp = 34
    static let package = "com.samsung.android.secondscreen"
    static let action = "com.samsung.android.secondscreen.mcf.message"

    /// Asks the tablet to start (or stop) a second screen session for this computer.
    public static func request(start: Bool, deviceID: Int32, deviceName: String, mcfID: String, usb: Bool) -> Command {
        let extra: [String: Any] = ["DEVICE_ID": Int(deviceID), "DEVICE_NAME": deviceName, "DEVICE_TYPE": 5,
                                    "TYPE": start ? "start" : "stop", "MCF_ID": mcfID, "USB": usb ? 1 : 0]
        let extraText = String(decoding: (try? JSONSerialization.data(withJSONObject: extra, options: [.sortedKeys])) ?? Data(), as: UTF8.self)
        let message: [String: Any] = ["APP_ID": secondScreenApp, "TYPE": 2, "PACKAGE": package, "ACTION": action, "EXTRA": extraText]
        let json = (try? JSONSerialization.data(withJSONObject: message, options: [.sortedKeys])) ?? Data()
        return Command(id: 3, kind: .event, payload: Data([commonIDApp, 0]) + json)
    }

    /// Java `String.hashCode()` of the lower-case address, like Multi Control device ids.
    public static func deviceID(_ address: BluetoothAddress) -> Int32 {
        address.description.lowercased().utf16.reduce(Int32(0)) { ($0 &* 31) &+ Int32($1) }
    }
}
