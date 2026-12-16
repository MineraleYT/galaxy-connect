import Foundation
import CLinuxBT
import GalaxyCore

/// BlueZ over the system D-Bus: the adapter's address, and LE discovery that reports every
/// Samsung advertisement. Values read from D-Bus come back as String, UInt16, UInt8, Bool,
/// [UInt8], [Any] or [AnyHashable: Any].
final class BlueZ {
    struct Sighting {
        let address: BluetoothAddress
        let random: Bool
        /// Manufacturer data as CoreBluetooth gives it: company id 0x0075 (LE) first.
        let data: Data
    }

    private static let samsung: UInt16 = 0x0075
    private let connection: OpaquePointer
    let adapter: String
    /// Device object path -> its address, from the objects BlueZ announced.
    private var devices: [String: (BluetoothAddress, Bool)] = [:]
    /// Samsung devices already linked when we started (left over by an earlier run, perhaps).
    private(set) var linked: [Sighting] = []
    /// Method calls go on their own connection: the scan thread blocks on the first one.
    private var control: OpaquePointer?

    init() throws {
        dbus_threads_init_default()
        var error = DBusError()
        dbus_error_init(&error)
        guard let connection = dbus_bus_get_private(DBUS_BUS_SYSTEM, &error) else { throw Self.failure(&error, "D-Bus") }
        self.connection = connection
        let objects = try Self.call(connection, "/", "org.freedesktop.DBus.ObjectManager", "GetManagedObjects").first as? [AnyHashable: Any] ?? [:]
        guard let adapter = objects.first(where: { ($0.value as? [AnyHashable: Any])?["org.bluez.Adapter1"] != nil })?.key as? String else {
            throw GalaxyError.rejected("Nessun adattatore Bluetooth trovato (BlueZ è attivo?).")
        }
        self.adapter = adapter
        for (path, interfaces) in objects {
            guard let path = path as? String, let device = (interfaces as? [AnyHashable: Any])?["org.bluez.Device1"] as? [AnyHashable: Any] else { continue }
            remember(path, device)
            if device["Connected"] as? Bool == true, let sighting = sighting(path, device) { linked.append(sighting) }
        }
    }

    /// Drops the Bluetooth link to a device. bluetoothd keeps it after our channel closes, and a
    /// leftover link makes the phone refuse or time out the next channel once its address rotates.
    func disconnect(_ address: BluetoothAddress) {
        do {
            if control == nil {
                var error = DBusError()
                dbus_error_init(&error)
                guard let connection = dbus_bus_get_private(DBUS_BUS_SYSTEM, &error) else { throw Self.failure(&error, "D-Bus") }
                control = connection
            }
            let path = adapter + "/dev_" + address.description.replacingOccurrences(of: ":", with: "_")
            _ = try Self.call(control!, path, "org.bluez.Device1", "Disconnect")
        } catch {
            log("Non riesco a chiudere il collegamento Bluetooth: \(error)")
        }
    }

    func address() throws -> BluetoothAddress {
        let value = try Self.call(connection, adapter, "org.freedesktop.DBus.Properties", "Get") { it in
            Self.append(&it, "org.bluez.Adapter1")
            Self.append(&it, "Address")
        }.first
        guard let text = value as? String else { throw GalaxyError.rejected("BlueZ non ha dato l'indirizzo dell'adattatore.") }
        return try BluetoothAddress(text)
    }

    /// Starts LE discovery and calls `onSighting` (on a background thread) for every Samsung advertisement.
    func scan(onSighting: @escaping (Sighting) -> Void) throws {
        var error = DBusError()
        dbus_error_init(&error)
        for rule in ["type='signal',sender='org.bluez',interface='org.freedesktop.DBus.ObjectManager',member='InterfacesAdded'",
                     "type='signal',sender='org.bluez',interface='org.freedesktop.DBus.Properties',member='PropertiesChanged',arg0='org.bluez.Device1'"] {
            dbus_bus_add_match(connection, rule, &error)
            if dbus_error_is_set(&error) != 0 { throw Self.failure(&error, "D-Bus match") }
        }
        _ = try Self.call(connection, adapter, "org.bluez.Adapter1", "SetDiscoveryFilter") { it in
            var dict = DBusMessageIter()
            dbus_message_iter_open_container(&it, Self.type("a"), "{sv}", &dict)
            Self.entry(&dict, "Transport", "s") { Self.append(&$0, "le") }
            Self.entry(&dict, "DuplicateData", "b") { v in
                var on: dbus_bool_t = 1
                dbus_message_iter_append_basic(&v, Self.type("b"), &on)
            }
            dbus_message_iter_close_container(&it, &dict)
        }
        _ = try Self.call(connection, adapter, "org.bluez.Adapter1", "StartDiscovery")
        let connection = self.connection
        Thread.detachNewThread { [self] in
            while dbus_connection_read_write(connection, -1) != 0 {
                while let message = dbus_connection_pop_message(connection) {
                    if let sighting = handle(message) { onSighting(sighting) }
                    dbus_message_unref(message)
                }
            }
            log("D-Bus si è chiuso: esco.")
            exit(1)
        }
    }

    private func handle(_ message: OpaquePointer) -> Sighting? {
        let args = Self.arguments(message)
        if dbus_message_is_signal(message, "org.freedesktop.DBus.ObjectManager", "InterfacesAdded") != 0 {
            guard let path = args.first as? String,
                  let device = (args.dropFirst().first as? [AnyHashable: Any])?["org.bluez.Device1"] as? [AnyHashable: Any] else { return nil }
            remember(path, device)
            return sighting(path, device)
        }
        if dbus_message_is_signal(message, "org.freedesktop.DBus.Properties", "PropertiesChanged") != 0,
           let path = dbus_message_get_path(message).map({ String(cString: $0) }),
           let changed = args.dropFirst().first as? [AnyHashable: Any] {
            return sighting(path, changed)
        }
        return nil
    }

    private func remember(_ path: String, _ device: [AnyHashable: Any]) {
        guard let text = device["Address"] as? String, let address = try? BluetoothAddress(text) else { return }
        devices[path] = (address, device["AddressType"] as? String == "random")
    }

    private func sighting(_ path: String, _ properties: [AnyHashable: Any]) -> Sighting? {
        guard let (address, random) = devices[path],
              let bytes = (properties["ManufacturerData"] as? [AnyHashable: Any])?[Self.samsung] as? [UInt8] else { return nil }
        return Sighting(address: address, random: random, data: Data([0x75, 0x00] + bytes))
    }

    // MARK: libdbus

    static func type(_ code: Character) -> Int32 { Int32(code.asciiValue!) }

    static func failure(_ error: inout DBusError, _ what: String) -> Error {
        defer { dbus_error_free(&error) }
        return GalaxyError.rejected("\(what): \(error.message.map { String(cString: $0) } ?? "errore sconosciuto")")
    }

    static func call(_ connection: OpaquePointer, _ path: String, _ interface: String, _ method: String, on service: String = "org.bluez",
                     _ build: ((inout DBusMessageIter) -> Void)? = nil) throws -> [Any] {
        guard let message = dbus_message_new_method_call(service, path, interface, method) else { throw GalaxyError.rejected("D-Bus: memoria esaurita") }
        defer { dbus_message_unref(message) }
        if let build {
            var it = DBusMessageIter()
            dbus_message_iter_init_append(message, &it)
            build(&it)
        }
        var error = DBusError()
        dbus_error_init(&error)
        guard let reply = dbus_connection_send_with_reply_and_block(connection, message, 10_000, &error) else {
            throw failure(&error, "\(service == "org.bluez" ? "BlueZ" : "D-Bus") \(method)")
        }
        defer { dbus_message_unref(reply) }
        return arguments(reply)
    }

    static func append(_ it: inout DBusMessageIter, _ text: String) {
        text.withCString { pointer in
            var value: UnsafePointer<CChar>? = pointer
            dbus_message_iter_append_basic(&it, type("s"), &value)
        }
    }

    static func entry(_ dict: inout DBusMessageIter, _ key: String, _ signature: String, _ value: (inout DBusMessageIter) -> Void) {
        var entry = DBusMessageIter()
        var variant = DBusMessageIter()
        dbus_message_iter_open_container(&dict, type("e"), nil, &entry)
        append(&entry, key)
        dbus_message_iter_open_container(&entry, type("v"), signature, &variant)
        value(&variant)
        dbus_message_iter_close_container(&entry, &variant)
        dbus_message_iter_close_container(&dict, &entry)
    }

    static func arguments(_ message: OpaquePointer) -> [Any] {
        var it = DBusMessageIter()
        guard dbus_message_iter_init(message, &it) != 0 else { return [] }
        var out: [Any] = []
        repeat { out.append(value(&it)) } while dbus_message_iter_next(&it) != 0
        return out
    }

    /// Reads the value at `it` (structs as arrays). Types we don't need come back as `()`.
    static func value(_ it: inout DBusMessageIter) -> Any {
        switch dbus_message_iter_get_arg_type(&it) {
        case type("s"), type("o"), type("g"):
            var pointer: UnsafePointer<CChar>?
            dbus_message_iter_get_basic(&it, &pointer)
            return pointer.map { String(cString: $0) } ?? ""
        case type("q"):
            var number: UInt16 = 0
            dbus_message_iter_get_basic(&it, &number)
            return number
        case type("y"):
            var byte: UInt8 = 0
            dbus_message_iter_get_basic(&it, &byte)
            return byte
        case type("b"):
            var flag: dbus_bool_t = 0
            dbus_message_iter_get_basic(&it, &flag)
            return flag != 0
        case type("i"):
            var number: Int32 = 0
            dbus_message_iter_get_basic(&it, &number)
            return number
        case type("u"):
            var number: UInt32 = 0
            dbus_message_iter_get_basic(&it, &number)
            return number
        case type("r"):
            var inner = DBusMessageIter()
            dbus_message_iter_recurse(&it, &inner)
            var fields: [Any] = []
            while dbus_message_iter_get_arg_type(&inner) != 0 {
                fields.append(value(&inner))
                dbus_message_iter_next(&inner)
            }
            return fields
        case type("v"):
            var inner = DBusMessageIter()
            dbus_message_iter_recurse(&it, &inner)
            return value(&inner)
        case type("a"):
            var inner = DBusMessageIter()
            dbus_message_iter_recurse(&it, &inner)
            let element = dbus_message_iter_get_element_type(&it)
            var list: [Any] = []
            var dict: [AnyHashable: Any] = [:]
            while dbus_message_iter_get_arg_type(&inner) != 0 {
                if element == type("e") {
                    var pair = DBusMessageIter()
                    dbus_message_iter_recurse(&inner, &pair)
                    let key = value(&pair)
                    dbus_message_iter_next(&pair)
                    if let key = key as? AnyHashable { dict[key] = value(&pair) }
                } else {
                    list.append(value(&inner))
                }
                dbus_message_iter_next(&inner)
            }
            if element == type("e") { return dict }
            if element == type("y") { return list.compactMap { $0 as? UInt8 } }
            return list
        default:
            return ()
        }
    }
}
