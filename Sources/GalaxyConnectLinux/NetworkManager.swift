import Foundation
import CLinuxBT
import GalaxyCore

/// Joins the phone's hotspot through NetworkManager on the system D-Bus: the Mac's HotspotJoiner.
/// The connection is volatile, so NetworkManager forgets it, password included, once it goes down.
/// Blocking: call off the main queue.
enum NetworkManager {
    private static let service = "org.freedesktop.NetworkManager"
    private static let root = "/org/freedesktop/NetworkManager"

    /// Joins `ssid` and returns the active connection's path, for `leave`.
    static func join(ssid: String, password: String) throws -> String {
        let bus = try open()
        defer { close(bus) }
        if try get(bus, root, service, "WirelessEnabled") as? Bool == false {
            _ = try call(bus, root, "org.freedesktop.DBus.Properties", "Set") { it in
                BlueZ.append(&it, service)
                BlueZ.append(&it, "WirelessEnabled")
                var variant = DBusMessageIter()
                dbus_message_iter_open_container(&it, BlueZ.type("v"), "b", &variant)
                var on: dbus_bool_t = 1
                dbus_message_iter_append_basic(&variant, BlueZ.type("b"), &on)
                dbus_message_iter_close_container(&it, &variant)
            }
            Thread.sleep(forTimeInterval: 3)
        }
        let devices = try call(bus, root, service, "GetDevices").first as? [Any] ?? []
        guard let device = try devices.compactMap({ $0 as? String })
            .first(where: { try get(bus, $0, service + ".Device", "DeviceType") as? UInt32 == 2 /* NM_DEVICE_TYPE_WIFI */ }) else {
            throw GalaxyError.rejected("Questo computer non ha un'interfaccia Wi-Fi disponibile.")
        }
        let wireless = service + ".Device.Wireless"
        let name = Array(ssid.utf8)
        if let current = try get(bus, device, wireless, "ActiveAccessPoint") as? String, current != "/",
           try get(bus, current, service + ".AccessPoint", "Ssid") as? [UInt8] == name,
           let active = try get(bus, device, service + ".Device", "ActiveConnection") as? String, active != "/" {
            return active
        }
        // The phone just turned the hotspot on: scan until its network shows up.
        var accessPoint: String?
        for attempt in 0..<20 where accessPoint == nil {
            if attempt > 0 { Thread.sleep(forTimeInterval: 1) }
            // NetworkManager refuses a scan while one runs or ran moments ago: the next try asks again.
            if attempt % 5 == 0 { _ = try? call(bus, device, wireless, "RequestScan") { dictionary(&$0) { _ in } } }
            let points = try call(bus, device, wireless, "GetAllAccessPoints").first as? [Any] ?? []
            accessPoint = try points.compactMap { $0 as? String }
                .first { try get(bus, $0, service + ".AccessPoint", "Ssid") as? [UInt8] == name }
        }
        guard let accessPoint else { throw GalaxyError.rejected("Il telefono ha acceso l'hotspot, ma il computer non vede ancora la rete.") }
        let reply = try call(bus, root, service, "AddAndActivateConnection2") { it in
            var settings = DBusMessageIter()
            dbus_message_iter_open_container(&it, BlueZ.type("a"), "{sa{sv}}", &settings)
            group(&settings, "connection") { d in
                BlueZ.entry(&d, "id", "s") { BlueZ.append(&$0, ssid) }
                BlueZ.entry(&d, "type", "s") { BlueZ.append(&$0, "802-11-wireless") }
            }
            group(&settings, "802-11-wireless") { d in
                BlueZ.entry(&d, "ssid", "ay") { bytes(&$0, name) }
                BlueZ.entry(&d, "mode", "s") { BlueZ.append(&$0, "infrastructure") }
            }
            // WPA2: the activation request offers no WPA3 (AutoHotspot.activationRequest).
            group(&settings, "802-11-wireless-security") { d in
                BlueZ.entry(&d, "key-mgmt", "s") { BlueZ.append(&$0, "wpa-psk") }
                BlueZ.entry(&d, "psk", "s") { BlueZ.append(&$0, password) }
            }
            dbus_message_iter_close_container(&it, &settings)
            path(&it, device)
            path(&it, accessPoint)
            dictionary(&it) { BlueZ.entry(&$0, "persist", "s") { BlueZ.append(&$0, "volatile") } }
        }
        guard let active = reply.dropFirst().first as? String else { throw GalaxyError.rejected("NetworkManager non ha avviato il collegamento.") }
        // NM_ACTIVE_CONNECTION_STATE: 2 activated, 3 deactivating, 4 deactivated. A wrong password
        // ends in deactivation, and the volatile connection (with its path) goes away.
        for _ in 0..<60 {
            switch try? get(bus, active, service + ".Connection.Active", "State") as? UInt32 {
            case 2?: return active
            case 3?, 4?, nil: throw GalaxyError.rejected("Collegamento all'hotspot non riuscito.")
            default: Thread.sleep(forTimeInterval: 0.5)
            }
        }
        throw GalaxyError.rejected("Collegamento all'hotspot non completato.")
    }

    /// Ends the connection `join` returned. Gone already (the user switched network): nothing to do.
    static func leave(_ active: String) {
        guard let bus = try? open() else { return }
        defer { close(bus) }
        _ = try? call(bus, root, service, "DeactivateConnection") { path(&$0, active) }
    }

    // MARK: libdbus

    private static func open() throws -> OpaquePointer {
        dbus_threads_init_default()
        var error = DBusError()
        dbus_error_init(&error)
        guard let bus = dbus_bus_get_private(DBUS_BUS_SYSTEM, &error) else { throw BlueZ.failure(&error, "D-Bus") }
        return bus
    }

    private static func close(_ bus: OpaquePointer) {
        dbus_connection_close(bus)
        dbus_connection_unref(bus)
    }

    private static func call(_ bus: OpaquePointer, _ path: String, _ interface: String, _ method: String,
                             _ build: ((inout DBusMessageIter) -> Void)? = nil) throws -> [Any] {
        try BlueZ.call(bus, path, interface, method, on: service, build)
    }

    private static func get(_ bus: OpaquePointer, _ path: String, _ interface: String, _ property: String) throws -> Any? {
        try call(bus, path, "org.freedesktop.DBus.Properties", "Get") { it in
            BlueZ.append(&it, interface)
            BlueZ.append(&it, property)
        }.first
    }

    private static func path(_ it: inout DBusMessageIter, _ value: String) {
        value.withCString { pointer in
            var value: UnsafePointer<CChar>? = pointer
            dbus_message_iter_append_basic(&it, BlueZ.type("o"), &value)
        }
    }

    private static func bytes(_ it: inout DBusMessageIter, _ value: [UInt8]) {
        var array = DBusMessageIter()
        dbus_message_iter_open_container(&it, BlueZ.type("a"), "y", &array)
        value.withUnsafeBufferPointer { buffer in
            var pointer = buffer.baseAddress
            dbus_message_iter_append_fixed_array(&array, BlueZ.type("y"), &pointer, Int32(buffer.count))
        }
        dbus_message_iter_close_container(&it, &array)
    }

    /// An a{sv} whose entries `fill` adds with BlueZ.entry.
    private static func dictionary(_ it: inout DBusMessageIter, _ fill: (inout DBusMessageIter) -> Void) {
        var dict = DBusMessageIter()
        dbus_message_iter_open_container(&it, BlueZ.type("a"), "{sv}", &dict)
        fill(&dict)
        dbus_message_iter_close_container(&it, &dict)
    }

    /// One `name: a{sv}` entry of a connection's settings.
    private static func group(_ settings: inout DBusMessageIter, _ name: String, _ fill: (inout DBusMessageIter) -> Void) {
        var entry = DBusMessageIter()
        dbus_message_iter_open_container(&settings, BlueZ.type("e"), nil, &entry)
        BlueZ.append(&entry, name)
        dictionary(&entry, fill)
        dbus_message_iter_close_container(&settings, &entry)
    }
}
