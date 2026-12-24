#if DEBUG
import AppKit
import GalaxyCore

/// Development hooks: distributed notifications that drive the app from the
/// command line (debug builds only; any process on the Mac can post these).
/// Name `io.github.mineraleyt.galaxyconnect.debug.<hook>`, optional string object.
/// See Research/README.md for a small poster.
extension AppModel {
    func installDebugHooks() {
        observe("secondScreen") { model, _ in model.requestSecondScreen() }
        observe("secondScreenStop") { model, _ in model.stopSecondScreen() }
        // Object "tablet" picks the tablet, else the preferred device.
        observe("camera") { model, object in
            let kind = object.flatMap(Device.Kind.init(rawValue:))
            model.startCameraShare(on: kind.flatMap { kind in model.devices.first { $0.kind == kind } })
        }
        observe("cameraStop") { model, _ in model.stopCameraShare() }
        // Object "phone" or "tablet" picks the device, else the preferred one.
        observe("storage") { model, object in model.connectStorage(on: model.debugDevice(object)) }
        observe("storageStop") { model, _ in model.disconnectStorage() }
        observe("multiControl") { model, object in model.connectMultiControl(on: model.debugDevice(object)) }
        observe("multiControlStop") { model, _ in model.disconnectMultiControl() }
        // Continue apps: like clicking the first suggestion in the menu (object "phone" or "tablet" picks the device).
        observe("continueApp") { model, object in
            let kind = object.flatMap(Device.Kind.init(rawValue:))
            guard let suggestion = model.continueSuggestions.first(where: { kind == nil || $0.deviceKind == kind }) else {
                Log.link.info("Continue apps: no suggestion")
                return
            }
            // The hook works with the menu closed too, when nothing has asked for a new page yet.
            Task {
                await model.loadPage(for: suggestion)
                if let current = model.continueSuggestions.first(where: { $0.id == suggestion.id }) { model.continueApp(current) }
            }
        }
        observe("hotspot") { model, _ in
            if let phone = model.devices.first(where: { $0.kind == .phone && $0.connected }) { model.connectToHotspot(on: phone) }
        }
        observe("hotspotStop") { model, _ in model.disconnectHotspot() }
        // Object "<name>|<number>|<picture's path>" (each may be empty): the incoming call pop-up, without a call.
        observe("callPopup") { model, object in
            let parts = (object ?? "Mario Rossi|+39 333 123 4567").split(separator: "|", omittingEmptySubsequences: false).map(String.init)
            model.callsController.previewPopup(name: parts[0], number: parts.count > 1 ? parts[1] : "",
                                               photo: parts.count > 2 ? parts[2] : nil)
        }
        // Object "<name>|<number>": the incoming call notification, without a call (its buttons only open the window).
        observe("callNotification") { _, object in
            let parts = (object ?? "Mario Rossi|+39 333 123 4567").split(separator: "|", omittingEmptySubsequences: false).map(String.init)
            Notifier.requestPermission { _ in
                Notifier.postIncomingCall(id: "preview", name: parts[0], number: parts.count > 1 ? parts[1] : "")
            }
        }
        // Object "<kind>:on" or "<kind>:off": the device panel's Media control switch.
        observe("phoneMedia") { model, object in
            let parts = (object ?? "phone:on").split(separator: ":").map(String.init)
            guard let device = model.debugDevice(parts.first) else { return }
            model.setPhoneMedia(parts.last != "off", for: device)
        }
        // Object "phone" or "tablet": opens that device's panel in the main window.
        observe("showDevice") { model, object in
            guard let device = model.debugDevice(object ?? "phone") else { return }
            model.page = .devices
            model.presentedDeviceID = device.id
            NotificationCenter.default.post(name: .showMainWindow, object: nil)
            NSApp.activate()
        }
        // Prints what the phone media switch shows, to stdout (start the app from Terminal).
        observe("nowPlaying") { model, _ in
            for device in model.devices where model.phoneMediaOn(device) {
                let value = model.nowPlaying[device.id] ?? NowPlaying()
                let position = value.position(at: .now).map { String(format: "%.0f", $0) } ?? "-"
                let duration = value.duration.map { String(format: "%.0f", $0) } ?? "-"
                print("nowPlaying \(device.kind.rawValue): state \(String(describing: model.phoneMediaState[device.id])) status \(value.status) "
                      + "title \"\(value.title)\" artist \"\(value.artist)\" album \"\(value.album)\" \(position)/\(duration) s "
                      + "keys error \(model.mediaKeysError ?? "none")")
                fflush(stdout)
            }
        }
        // Object "<kind>:<key>": playPause, next, previous, volumeUp, volumeDown (e.g. "phone:next").
        observe("mediaKey") { model, object in
            let parts = (object ?? "phone:playPause").split(separator: ":").map(String.init)
            let key: MultiControlWire.MediaKey? = switch parts.last {
            case "playPause": .playPause
            case "next": .next
            case "previous": .previous
            case "volumeUp": .volumeUp
            case "volumeDown": .volumeDown
            default: nil
            }
            guard let key, let device = model.debugDevice(parts.first) else { return }
            model.pressMedia(key, on: device)
        }
        // Saves every device's resource tree under ~/Library/Logs/GalaxyConnect.
        observe("dumpResources") { model, _ in model.researchConnections.forEach { $0.requestResources() } }
        // Object "<kind>:<type>": "phone:1" photo, "phone:4" document scan, "phone:0" cancel.
        observe("remoteMedia") { model, object in
            let parts = (object ?? "phone:1").split(separator: ":")
            let kind = Device.Kind(rawValue: String(parts.first ?? "phone")) ?? .phone
            let type = parts.count > 1 ? Int(parts[1]) ?? 1 : 1
            guard let device = model.devices.first(where: { $0.kind == kind }) else { return }
            if let media = RemoteMedia.Kind(rawValue: type) { model.takeRemoteMedia(media, on: device) } else { model.cancelRemoteMedia() }
        }
        // Object "<kind>:<handler>:<command>:<kind 1|2|3>:<hex payload>", e.g. "phone:3:1:1:02"
        // (Handoff GET_DATA for Samsung Notes). Sent commands land in research-<kind>.log, and so do
        // replies on handlers the app does not implement (`ResearchRecorder.unimplementedHandlers`).
        observe("rawCommand") { model, object in
            let parts = (object ?? "").split(separator: ":", omittingEmptySubsequences: false).map(String.init)
            guard parts.count == 5, let device = Device.Kind(rawValue: parts[0]), let handler = UInt64(parts[1]),
                  let command = UInt64(parts[2]), let kind = UInt64(parts[3]).flatMap(Command.Kind.init(rawValue:)) else { return }
            let hex = Array(parts[4].filter(\.isHexDigit))
            let payload = Data(stride(from: 0, to: hex.count - 1, by: 2).compactMap { UInt8(String(hex[$0...$0 + 1]), radix: 16) })
            model.researchConnection(kind: device)?.sendRaw(handler: handler, command: command, kind: kind, payload: payload)
        }
    }

    private func debugDevice(_ object: String?) -> Device? {
        object.flatMap(Device.Kind.init(rawValue:)).flatMap { kind in devices.first { $0.kind == kind } }
    }

    private func observe(_ hook: String, _ action: @escaping @MainActor (AppModel, String?) -> Void) {
        DistributedNotificationCenter.default().addObserver(forName: .init("io.github.mineraleyt.galaxyconnect.debug.\(hook)"),
                                                            object: nil, queue: .main) { [weak self] note in
            let object = note.object as? String
            MainActor.assumeIsolated {
                guard let self else { return }
                action(self, object)
            }
        }
    }
}
#endif
