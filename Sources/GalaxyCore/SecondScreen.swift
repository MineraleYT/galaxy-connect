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

    /// The panel's refresh rate, from the model number ("SM-X710"); the tablet does not report it.
    /// 120 Hz: Galaxy Tab S7 and S7+ (SM-T87x, SM-T97x), and every S model since the S8
    /// (SM-X7xx, SM-X8xx, SM-X9xx). 60 for the others, which includes the FE and A models.
    public static func refreshRate(model: String?) -> Int {
        guard let model = model?.uppercased() else { return 60 }
        return ["SM-T87", "SM-T97", "SM-X7", "SM-X8", "SM-X9"].contains(where: model.hasPrefix) ? 120 : 60
    }

    /// Java `String.hashCode()` of the lower-case address, like Multi Control device ids.
    public static func deviceID(_ address: BluetoothAddress) -> Int32 {
        address.description.lowercased().utf16.reduce(Int32(0)) { ($0 &* 31) &+ Int32($1) }
    }
}
