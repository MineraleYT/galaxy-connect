import Foundation
import CLinuxBT
import CGtk
import GalaxyCore

/// The icon in the desktop's system tray (the Mac's menu bar item): a StatusNotifierItem on the session
/// bus, through libdbus. Its picture is the app's mark, drawn like the Mac's menu bar icon. KDE shows
/// these natively; GNOME needs the AppIndicator extension. The D-Bus thread asks the main queue for answers.
final class Tray {
    /// Called on the main queue when the icon is clicked.
    /// The icon was clicked, at this point on the screen (0, 0 when the host doesn't say).
    var onActivate: ((Int32, Int32) -> Void)?
    /// Main queue. A device is connected: the mark's device is solid.
    var connected = false {
        didSet { if connected != oldValue { signal("/StatusNotifierItem", "org.kde.StatusNotifierItem", "NewIcon", []) } }
    }
    var tooltip = "" {
        didSet { if tooltip != oldValue { signal("/StatusNotifierItem", "org.kde.StatusNotifierItem", "NewToolTip", []) } }
    }

    let connection: OpaquePointer
    /// Main queue. What the phone plays, shown as an MPRIS player (Mpris.swift); nil: no player.
    var player: NowPlaying? { didSet { playerChanged(from: oldValue) } }
    /// The player's name in the desktop's media controls (the phone's name).
    var playerName = "Galaxy Connect"
    private let name = "org.kde.StatusNotifierItem-\(getpid())-1"
    /// White on dark panels, black on light ones.
    private var light: Bool { gc_prefers_dark() != 0 }

    init() throws {
        dbus_threads_init_default()
        var error = DBusError()
        dbus_error_init(&error)
        guard let connection = dbus_bus_get_private(DBUS_BUS_SESSION, &error) else { throw Self.failure(&error) }
        self.connection = connection
        dbus_bus_request_name(connection, name, UInt32(DBUS_NAME_FLAG_DO_NOT_QUEUE), &error)
        if dbus_error_is_set(&error) != 0 { throw Self.failure(&error) }
        // The tray host (plasmashell) may restart: register again when the watcher comes back.
        dbus_bus_add_match(connection, "type='signal',interface='org.freedesktop.DBus',member='NameOwnerChanged',arg0='org.kde.StatusNotifierWatcher'", &error)
        if dbus_error_is_set(&error) != 0 { throw Self.failure(&error) }
        Thread.detachNewThread { [self] in
            // A timeout, so messages sent from the main queue leave within 100 ms.
            while dbus_connection_read_write(connection, 100) != 0 {
                while let message = dbus_connection_pop_message(connection) {
                    handle(message)
                    dbus_message_unref(message)
                }
            }
        }
        register()
    }

    private func register() {
        guard let message = dbus_message_new_method_call("org.kde.StatusNotifierWatcher", "/StatusNotifierWatcher",
                                                         "org.kde.StatusNotifierWatcher", "RegisterStatusNotifierItem") else { return }
        defer { dbus_message_unref(message) }
        Self.append([.string(name)], to: message)
        dbus_connection_send(connection, message, nil)
        dbus_connection_flush(connection)
    }

    // MARK: Incoming calls (D-Bus thread)

    private func handle(_ message: OpaquePointer) {
        let interface = dbus_message_get_interface(message).map { String(cString: $0) } ?? ""
        let member = dbus_message_get_member(message).map { String(cString: $0) } ?? ""
        if dbus_message_get_type(message) == DBUS_MESSAGE_TYPE_SIGNAL {
            if interface == "org.freedesktop.DBus", member == "NameOwnerChanged",
               let new = BlueZ.arguments(message).last as? String, !new.isEmpty { register() }
            return
        }
        guard dbus_message_get_type(message) == DBUS_MESSAGE_TYPE_METHOD_CALL else { return }
        let path = dbus_message_get_path(message).map { String(cString: $0) } ?? ""
        let arguments = BlueZ.arguments(message)
        let answer = DispatchQueue.main.sync { self.answer(path, interface, member, arguments) }
        let reply: OpaquePointer?
        if let answer {
            reply = dbus_message_new_method_return(message)
            if let reply { Self.append(answer, to: reply) }
        } else {
            reply = dbus_message_new_error(message, "org.freedesktop.DBus.Error.UnknownMethod", "\(interface).\(member) non supportato")
        }
        guard let reply else { return }
        dbus_connection_send(connection, reply, nil)
        dbus_message_unref(reply)
    }

    /// The reply's arguments, or nil for an unknown method. Main queue.
    private func answer(_ path: String, _ interface: String, _ member: String, _ arguments: [Any]) -> [Value]? {
        switch (path, interface, member) {
        case (Self.playerPath, _, _):
            return playerAnswer(interface, member, arguments)
        case (_, "org.freedesktop.DBus.Introspectable", "Introspect"):
            return [.string(path == "/StatusNotifierItem" ? Self.introspection : "<node/>")]
        case ("/StatusNotifierItem", "org.freedesktop.DBus.Properties", "GetAll"):
            return [.dict(properties)]
        case ("/StatusNotifierItem", "org.freedesktop.DBus.Properties", "Get"):
            guard let name = arguments.last as? String, let value = properties.first(where: { $0.0 == name })?.1 else { return nil }
            return [.variant(value)]
        case ("/StatusNotifierItem", "org.kde.StatusNotifierItem", "Activate"),
             ("/StatusNotifierItem", "org.kde.StatusNotifierItem", "SecondaryActivate"),
             ("/StatusNotifierItem", "org.kde.StatusNotifierItem", "ContextMenu"):
            // After the reply: opening a window may take a moment.
            let x = arguments.first as? Int32 ?? 0, y = arguments.dropFirst().first as? Int32 ?? 0
            DispatchQueue.main.async { self.onActivate?(x, y) }
            return []
        case ("/StatusNotifierItem", "org.kde.StatusNotifierItem", _):
            return []
        default:
            return nil
        }
    }

    private var properties: [(String, Value)] {
        let pixmaps = [22, 44].map { size in
            Value.structure([.int(Int32(size)), .int(Int32(size)),
                             .bytes(Mark.pixmap(connected: connected, size: Int32(size), light: light))])
        }
        return [("Category", .string("Communications")), ("Id", .string("galaxy-connect")), ("Title", .string("Galaxy Connect")),
                ("Status", .string("Active")), ("WindowId", .int(0)), ("IconName", .string("")),
                ("IconPixmap", .array("(iiay)", pixmaps)), ("ItemIsMenu", .bool(false)),
                ("ToolTip", .structure([.string(""), .array("(iiay)", []), .string("Galaxy Connect"), .string(tooltip)]))]
    }

    func signal(_ path: String, _ interface: String, _ member: String, _ arguments: [Value]) {
        guard let message = dbus_message_new_signal(path, interface, member) else { return }
        defer { dbus_message_unref(message) }
        Self.append(arguments, to: message)
        dbus_connection_send(connection, message, nil)
    }

    // MARK: Writing D-Bus values

    indirect enum Value {
        case string(String), object(String), bool(Bool), int(Int32), uint(UInt32), int64(Int64), double(Double)
        case bytes([UInt8])
        case variant(Value)
        /// Elements of the given signature.
        case array(String, [Value])
        /// a{sv}
        case dict([(String, Value)])
        case structure([Value])

        var signature: String {
            switch self {
            case .string: "s"
            case .object: "o"
            case .bool: "b"
            case .int: "i"
            case .uint: "u"
            case .int64: "x"
            case .double: "d"
            case .bytes: "ay"
            case .variant: "v"
            case .array(let element, _): "a" + element
            case .dict: "a{sv}"
            case .structure(let fields): "(" + fields.map(\.signature).joined() + ")"
            }
        }
    }

    static func append(_ values: [Value], to message: OpaquePointer) {
        var it = DBusMessageIter()
        dbus_message_iter_init_append(message, &it)
        for value in values { append(value, &it) }
    }

    private static func append(_ value: Value, _ it: inout DBusMessageIter) {
        func code(_ c: Character) -> Int32 { Int32(c.asciiValue!) }
        func container(_ type: Character, _ signature: String?, _ body: (inout DBusMessageIter) -> Void) {
            var inner = DBusMessageIter()
            dbus_message_iter_open_container(&it, code(type), signature, &inner)
            body(&inner)
            dbus_message_iter_close_container(&it, &inner)
        }
        switch value {
        case .string(let text), .object(let text):
            text.withCString { pointer in
                var pointer: UnsafePointer<CChar>? = pointer
                dbus_message_iter_append_basic(&it, code(Character(value.signature)), &pointer)
            }
        case .bool(let flag):
            var flag: dbus_bool_t = flag ? 1 : 0
            dbus_message_iter_append_basic(&it, code("b"), &flag)
        case .int(let number):
            var number = number
            dbus_message_iter_append_basic(&it, code("i"), &number)
        case .uint(let number):
            var number = number
            dbus_message_iter_append_basic(&it, code("u"), &number)
        case .int64(let number):
            var number = number
            dbus_message_iter_append_basic(&it, code("x"), &number)
        case .double(let number):
            var number = number
            dbus_message_iter_append_basic(&it, code("d"), &number)
        case .bytes(let bytes):
            container("a", "y") { inner in
                bytes.withUnsafeBufferPointer { buffer in
                    var base = buffer.baseAddress
                    dbus_message_iter_append_fixed_array(&inner, code("y"), &base, Int32(buffer.count))
                }
            }
        case .variant(let inner):
            container("v", inner.signature) { append(inner, &$0) }
        case .array(let element, let values):
            container("a", element) { inner in values.forEach { append($0, &inner) } }
        case .dict(let entries):
            container("a", "{sv}") { inner in
                for (key, entry) in entries {
                    var pair = DBusMessageIter()
                    dbus_message_iter_open_container(&inner, code("e"), nil, &pair)
                    append(.string(key), &pair)
                    append(.variant(entry), &pair)
                    dbus_message_iter_close_container(&inner, &pair)
                }
            }
        case .structure(let fields):
            container("r", nil) { inner in fields.forEach { append($0, &inner) } }
        }
    }

    private static func failure(_ error: inout DBusError) -> Error {
        defer { dbus_error_free(&error) }
        return GalaxyError.rejected("D-Bus di sessione: " + (error.message.map { String(cString: $0) } ?? "errore"))
    }

    private static let introspection = """
    <node><interface name="org.kde.StatusNotifierItem">
    <property name="Category" type="s" access="read"/><property name="Id" type="s" access="read"/>
    <property name="Title" type="s" access="read"/><property name="Status" type="s" access="read"/>
    <property name="WindowId" type="i" access="read"/><property name="IconName" type="s" access="read"/>
    <property name="IconPixmap" type="a(iiay)" access="read"/><property name="ItemIsMenu" type="b" access="read"/>
    <property name="ToolTip" type="(sa(iiay)ss)" access="read"/>
    <method name="Activate"><arg type="i" direction="in"/><arg type="i" direction="in"/></method>
    <method name="SecondaryActivate"><arg type="i" direction="in"/><arg type="i" direction="in"/></method>
    <method name="ContextMenu"><arg type="i" direction="in"/><arg type="i" direction="in"/></method>
    <method name="Scroll"><arg type="i" direction="in"/><arg type="s" direction="in"/></method>
    <signal name="NewIcon"/><signal name="NewToolTip"/></interface></node>
    """
}
