import Foundation
import CLinuxBT
import GalaxyCore

/// What the phone plays as an MPRIS player (`org.mpris.MediaPlayer2.galaxyconnect`), on the tray's
/// session bus connection: the desktop's media controls and lock screen show it. The name is owned
/// only while there is a track. Read-only: One UI ignores AVRCP play, pause and track keys from this
/// computer (PhoneMedia.swift), so every Can* is false and the methods do nothing.
extension Tray {
    static let playerPath = "/org/mpris/MediaPlayer2"
    private static let playerBusName = "org.mpris.MediaPlayer2.galaxyconnect"
    private static let playerInterface = "org.mpris.MediaPlayer2.Player"

    func playerChanged(from old: NowPlaying?) {
        guard player != old else { return }
        switch (old, player) {
        case (nil, _?): bus("RequestName", [.string(Self.playerBusName), .uint(UInt32(DBUS_NAME_FLAG_DO_NOT_QUEUE))])
        case (_?, nil): bus("ReleaseName", [.string(Self.playerBusName)])
        default: signal(Self.playerPath, "org.freedesktop.DBus.Properties", "PropertiesChanged",
                        [.string(Self.playerInterface), .dict(playerProperties), .array("s", [])])
        }
    }

    /// Without waiting for the answer: the D-Bus thread drops replies.
    private func bus(_ member: String, _ arguments: [Value]) {
        guard let message = dbus_message_new_method_call("org.freedesktop.DBus", "/org/freedesktop/DBus", "org.freedesktop.DBus", member) else { return }
        defer { dbus_message_unref(message) }
        Self.append(arguments, to: message)
        dbus_connection_send(connection, message, nil)
    }

    /// Main queue.
    func playerAnswer(_ interface: String, _ member: String, _ arguments: [Any]) -> [Value]? {
        let properties = { (name: String?) -> [(String, Value)]? in
            switch name {
            case "org.mpris.MediaPlayer2": self.rootProperties
            case Self.playerInterface: self.playerProperties
            default: nil
            }
        }
        switch (interface, member) {
        case ("org.freedesktop.DBus.Introspectable", "Introspect"):
            return [.string(Self.playerIntrospection)]
        case ("org.freedesktop.DBus.Properties", "GetAll"):
            return properties(arguments.first as? String).map { [.dict($0)] }
        case ("org.freedesktop.DBus.Properties", "Get"):
            guard let name = arguments.last as? String,
                  let value = properties(arguments.first as? String)?.first(where: { $0.0 == name })?.1 else { return nil }
            return [.variant(value)]
        case ("org.mpris.MediaPlayer2", _), (Self.playerInterface, _):
            return []
        default:
            return nil
        }
    }

    private var rootProperties: [(String, Value)] {
        [("CanQuit", .bool(false)), ("CanRaise", .bool(false)), ("HasTrackList", .bool(false)),
         ("Identity", .string(playerName)), ("SupportedUriSchemes", .array("s", [])), ("SupportedMimeTypes", .array("s", []))]
    }

    private var playerProperties: [(String, Value)] {
        let value = player ?? NowPlaying()
        let status = switch value.status {
        case .playing, .seekingForward, .seekingBackward: "Playing"
        case .paused: "Paused"
        default: "Stopped"
        }
        var metadata: [(String, Value)] = [("mpris:trackid", .object("/io/github/mineraleyt/galaxyconnect/track")),
                                           ("xesam:title", .string(value.title))]
        if !value.artist.isEmpty { metadata.append(("xesam:artist", .array("s", [.string(value.artist)]))) }
        if !value.album.isEmpty { metadata.append(("xesam:album", .string(value.album))) }
        if let duration = value.duration { metadata.append(("mpris:length", .int64(Int64(duration * 1_000_000)))) }
        let microseconds = Int64((value.position(at: Date()) ?? 0) * 1_000_000)
        return [("PlaybackStatus", .string(status)), ("Metadata", .dict(metadata)), ("Position", .int64(microseconds)),
                ("Rate", .double(1)), ("MinimumRate", .double(1)), ("MaximumRate", .double(1)),
                ("CanGoNext", .bool(false)), ("CanGoPrevious", .bool(false)), ("CanPlay", .bool(false)),
                ("CanPause", .bool(false)), ("CanSeek", .bool(false)), ("CanControl", .bool(false))]
    }

    private static let playerIntrospection = """
    <node><interface name="org.mpris.MediaPlayer2">
    <method name="Raise"/><method name="Quit"/>
    <property name="CanQuit" type="b" access="read"/><property name="CanRaise" type="b" access="read"/>
    <property name="HasTrackList" type="b" access="read"/><property name="Identity" type="s" access="read"/>
    <property name="SupportedUriSchemes" type="as" access="read"/><property name="SupportedMimeTypes" type="as" access="read"/>
    </interface><interface name="org.mpris.MediaPlayer2.Player">
    <method name="Next"/><method name="Previous"/><method name="Pause"/><method name="PlayPause"/><method name="Stop"/><method name="Play"/>
    <method name="Seek"><arg type="x" direction="in"/></method>
    <method name="SetPosition"><arg type="o" direction="in"/><arg type="x" direction="in"/></method>
    <method name="OpenUri"><arg type="s" direction="in"/></method>
    <property name="PlaybackStatus" type="s" access="read"/><property name="Metadata" type="a{sv}" access="read"/>
    <property name="Position" type="x" access="read"/><property name="Rate" type="d" access="read"/>
    <property name="MinimumRate" type="d" access="read"/><property name="MaximumRate" type="d" access="read"/>
    <property name="CanGoNext" type="b" access="read"/><property name="CanGoPrevious" type="b" access="read"/>
    <property name="CanPlay" type="b" access="read"/><property name="CanPause" type="b" access="read"/>
    <property name="CanSeek" type="b" access="read"/><property name="CanControl" type="b" access="read"/>
    <signal name="Seeked"><arg type="x"/></signal></interface></node>
    """
}
