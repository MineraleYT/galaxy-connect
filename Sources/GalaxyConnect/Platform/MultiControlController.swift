import AppKit
import ApplicationServices
import GalaxyCore

/// Multi Control: push the pointer past the left or right edge of the Mac screen
/// (the side the user says the device is on) and mouse and keyboard drive the
/// phone until the pointer comes back (the phone hands focus back) or you press
/// Esc three times. A global shortcut, if set, goes both ways (see `toggle()`).
///
/// Needs Accessibility permission (to capture and hold back input while the phone has it).
@MainActor
final class MultiControlController {
    enum State: Equatable {
        case off
        case connecting
        case ready          // waiting at the screen edge
        case controlling
        case failed(String)
    }

    var onState: ((State) -> Void)?
    private(set) var state: State = .off { didSet { onState?(state) } }

    private var connection: FeatureConnection?
    private var session: MultiControlSession?
    /// Bumped by every `connect` and `disconnect`: a start that the phone
    /// answers after the user stopped it, or picked another device, is dropped.
    private var attempt = 0
    private var edgeMonitor: Any?
    private var localEdgeMonitor: Any?
    /// The side of the Mac the phone sits on.
    private var side = MultiControlSide.right
    private var edgePush = MultiControlEdgePush()
    /// The blue line on the edge the phone sits behind.
    private let edgeBar = EdgeBar()
    private var tap: CFMachPort?
    private var tapSource: CFRunLoopSource?
    private var escapes: [Date] = []
    private var lastMove = Date()
    /// Where the Mac pointer is held while the phone has the input (global display coordinates).
    private var anchor: CGPoint?
    /// The screen whose edge control was last taken from: the pointer comes
    /// back there and the edge bar shows there.
    private var edgeDisplay: CGDirectDisplayID?
    /// macOS counts hides: each one needs its own show, or the pointer stays hidden.
    private var cursorHides = 0
    /// What went down on the phone, so releases of what went down on the Mac go back there.
    private var held = MultiControlHeldInput()
    private var sentMoves = 0
    private var armedAt = Date.distantPast
    /// Finds the shortcut among the captured keys: macOS doesn't see them, so
    /// `GlobalHotKey` can't while the phone has the input.
    private var shortcutFilter = MultiControlShortcutFilter()
    var shortcut: MultiControlShortcut? {
        get { shortcutFilter.shortcut }
        set { shortcutFilter.shortcut = newValue }
    }
    /// The phone got the input from the shortcut, not from a crossed edge.
    private var tookByShortcut = false
    /// Go to the phone as soon as it is ready, if that is before this time: the
    /// shortcut started the session. Later it would take the mouse by surprise.
    private var takeWhenReadyUntil = Date.distantPast
    private static let takeWhenReadyLimit: TimeInterval = 10
    private var hint: NSPanel?

    /// Message names inside a control payload, for the log (no other content).
    private static func names(_ data: Data) -> String {
        let text = String(decoding: data, as: UTF8.self)
        guard let regex = try? NSRegularExpression(pattern: #""MSG"\s*:\s*"([A-Z_]+)""#) else { return "?" }
        let found = regex.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap { Range($0.range(at: 1), in: text).map { String(text[$0]) } }
        return found.isEmpty ? "binary \(data.count) bytes" : found.joined(separator: ",")
    }

    static var hasAccessibility: Bool { AXIsProcessTrusted() }

    static func requestAccessibility() {
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(options)
    }

    /// A session opened only to send media keys (`pressMedia`): no input capture, no
    /// screen edge, closed after a while without keys. Needs no Accessibility permission.
    let keysOnly: Bool

    init(keysOnly: Bool = false) {
        self.keysOnly = keysOnly
    }

    // MARK: Media keys

    /// Keys asked for while the session was still opening.
    private var pendingMedia: [MultiControlWire.MediaKey] = []
    /// The phone has the focus only for media keys (the user is not controlling it).
    private var mediaFocus = false
    private var mediaFocusReady = Date.distantPast
    private var mediaRelease: DispatchWorkItem?
    private var idleClose: DispatchWorkItem?
    /// The phone takes keys only while it has the focus, and needs this long after
    /// FOCUS_DEVICE_CHANGED before its injector resumes.
    private static let focusSettle: TimeInterval = 0.4
    /// A keys-only session closes after this long without keys.
    private static let keysOnlyIdle: TimeInterval = 20

    /// Presses a media key on the phone. While the user controls the phone the key
    /// goes straight there; otherwise the phone gets the focus for a moment (its
    /// screen turns on) and gives it back.
    func pressMedia(_ key: MultiControlWire.MediaKey) {
        if keysOnly { scheduleIdleClose() }
        switch state {
        case .off, .failed, .connecting:
            pendingMedia.append(key)
        case .controlling where !mediaFocus:
            MultiControlWire.press(key).forEach { connection?.send($0) }
        case .ready, .controlling:
            focusForMedia()
            let delay = max(0, mediaFocusReady.timeIntervalSinceNow)
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                guard let self, self.mediaFocus else { return }
                MultiControlWire.press(key).forEach { self.connection?.send($0) }
            }
            mediaRelease?.cancel()
            let release = DispatchWorkItem { [weak self] in self?.endMediaFocus() }
            mediaRelease = release
            DispatchQueue.main.asyncAfter(deadline: .now() + delay + Self.focusSettle, execute: release)
        }
    }

    private func focusForMedia() {
        guard !mediaFocus, var session, let out = try? session.takeControl(entry: 0.5) else { return }
        self.session = session
        mediaFocus = true
        mediaFocusReady = Date().addingTimeInterval(Self.focusSettle)
        // The pointer at the screen edge must not take over meanwhile.
        armedAt = Date().addingTimeInterval(Self.focusSettle * 3)
        perform(out)
    }

    private func endMediaFocus() {
        guard mediaFocus else { return }
        mediaFocus = false
        releaseFocus()
    }

    /// Gives the input back to the Mac, telling the phone.
    private func releaseFocus() {
        guard var session, let out = try? session.release() else { return }
        self.session = session
        perform(out)
    }

    private func scheduleIdleClose() {
        idleClose?.cancel()
        let close = DispatchWorkItem { [weak self] in
            guard let self, !self.mediaFocus else { return }
            Log.link.info("Multi Control (media keys): closing after idle")
            self.disconnect()
        }
        idleClose = close
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.keysOnlyIdle, execute: close)
    }

    func connect(using phone: PhoneConnection, local: BluetoothAddress, kind: Device.Kind = .phone, side: MultiControlSide = .right) {
        guard connection == nil, state != .connecting else { return }
        if side != self.side { edgeDisplay = nil }  // that screen's edge on the new side may be covered
        self.side = side
        edgeBar.setEdge(side)
        edgeBar.setDevice(kind)
        guard Self.hasAccessibility || keysOnly else {
            Self.requestAccessibility()
            state = .failed(String(localized: "Consenti Galaxy Connect in Impostazioni di Sistema > Privacy e sicurezza > Accessibilità, poi riprova."))
            return
        }
        let screen = NSScreen.main?.frame.size ?? CGSize(width: 1440, height: 900)
        state = .connecting
        takeWhenReadyUntil = .distantPast
        attempt += 1
        let current = attempt
        Task { [self] in
            do {
                let (ip, port, keys) = try await phone.startFeature(appID: MultiControlWire.appID)
                guard attempt == current else {
                    Log.link.info("Multi Control: start answered after it was cancelled, dropped")
                    return
                }
                let connection = FeatureConnection(ip: ip, port: port, keys: keys)
                session = MultiControlSession(local: local, hostWidth: Int(screen.width), hostHeight: Int(screen.height), side: self.side)
                connection.onReady = { [weak self, weak connection] in
                    guard let self, self.owns(connection), let session = self.session else { return }
                    self.perform((try? session.opening()) ?? [])
                }
                connection.onData = { [weak self, weak connection] data in
                    guard let self, self.owns(connection) else { return }
                    // Control messages carry only screen geometry and device ids.
                    let text = String(decoding: data.prefix(600), as: UTF8.self)
                    Log.link.info("Multi Control RX: \(text.contains("MSG") ? text : Self.names(data), privacy: .public)")
                    guard var session = self.session else { return }
                    do {
                        let out = try session.receive(data)
                        self.session = session
                        self.perform(out)
                    } catch {
                        // The stream can't be trusted past a bad message: give the
                        // mouse and keyboard back and close, as a dropped link does.
                        Log.link.error("Multi Control: closing after a protocol error: \(String(describing: error), privacy: .public)")
                        self.fail(String(describing: error))
                    }
                }
                connection.onClose = { [weak self, weak connection] reason in
                    guard let self, self.owns(connection) else { return }
                    self.fail(reason)
                }
                self.connection = connection
                connection.start()
            } catch {
                guard attempt == current else { return }
                pendingMedia = []
                state = .failed(String(describing: error))
            }
        }
    }

    /// The user moved the device to the other side of the Mac.
    func setSide(_ new: MultiControlSide) {
        guard new != side else { return }
        // The phone hands the focus back at the edge it entered from: give it back first.
        if state == .controlling { takeBack() }
        side = new
        edgePush.reset()
        edgeBar.setEdge(new)
        edgeDisplay = nil       // that screen's edge on the new side may be covered
        guard var session, let out = try? session.move(to: new) else { return }
        self.session = session
        perform(out)
        if state == .ready { flashEdgeBar() }
    }

    /// Whether `connection` is still the session's, not one replaced or closed since.
    private func owns(_ connection: FeatureConnection?) -> Bool {
        connection != nil && connection === self.connection
    }

    /// Ends the session on an error: input capture and the edge go away and the
    /// connection is closed, so the Mac never keeps a hidden, frozen pointer.
    private func fail(_ reason: String) {
        stopCapture()
        removeEdgeMonitor()
        endMedia()
        connection?.onClose = nil
        connection?.close()
        connection = nil
        session = nil
        state = .failed(reason)
    }

    private func endMedia() {
        pendingMedia = []
        mediaFocus = false
        mediaRelease?.cancel()
        mediaRelease = nil
        idleClose?.cancel()
        idleClose = nil
    }

    func disconnect() {
        attempt += 1
        takeWhenReadyUntil = .distantPast
        // The phone ignores keys once it has given the focus back.
        releaseHeld()
        releaseFocus()
        endMedia()
        stopCapture()
        removeEdgeMonitor()
        // Closing on purpose is not a failure (close() reports through onClose).
        connection?.onClose = nil
        connection?.close()
        connection = nil
        session = nil
        state = .off
    }

    private func perform(_ outputs: [MultiControlSession.Output]) {
        for output in outputs {
            switch output {
            case .send(let data):
                let text = String(decoding: data.prefix(600), as: UTF8.self)
                Log.link.info("Multi Control TX: \(text.contains("MSG") ? text : Self.names(data), privacy: .public)")
                connection?.send(data)
            case .phoneReady(let width, let height):
                Log.link.info("Multi Control: phone screen \(width, privacy: .public)x\(height, privacy: .public)")
                state = .ready
                if !keysOnly {
                    installEdgeMonitor()
                    flashEdgeBar()
                }
                let keys = pendingMedia
                pendingMedia = []
                keys.forEach(pressMedia)
                if Date() < takeWhenReadyUntil { takeControlByShortcut() }
                takeWhenReadyUntil = .distantPast
            case .focusReturned:
                // The phone gave back a focus it had only for a media key: the
                // user never moved to it, so no blue bar.
                let forMedia = mediaFocus
                mediaFocus = false
                stopCapture(atEdge: true)
                // Don't grab focus again until the pointer has left the edge.
                armedAt = Date().addingTimeInterval(1.5)
                state = .ready
                if !forMedia { flashEdgeBar() }
            case .disconnected:
                disconnect()
            }
        }
    }

    // MARK: Shortcut

    /// The shortcut: to the phone, or back to the Mac. Does nothing without a session.
    func toggle() {
        switch state {
        case .ready: takeControlByShortcut()
        case .controlling: takeBack()
        case .connecting: takeWhenReady()
        case .off, .failed: break
        }
    }

    /// Go to the phone once the session being opened is ready.
    func takeWhenReady() {
        guard state == .connecting else { return }
        takeWhenReadyUntil = Date().addingTimeInterval(Self.takeWhenReadyLimit)
    }

    private func takeControlByShortcut() {
        // A button still down belongs to the Mac until it comes up, as at the edge.
        guard state == .ready, NSEvent.pressedMouseButtons == 0, let location = CGEvent(source: nil)?.location else { return }
        let displays = Self.displays()
        guard let index = MultiControlEdge.nearestEdgeScreen(to: location, side: side, among: displays.map(\.bounds)) else { return }
        takeControl(entry: nil, from: displays[index].id)
    }

    // MARK: Edge detection

    /// Only plain movement crosses: a drag (a window, a file, a selection) stays on
    /// the Mac, which would otherwise never see its button come up.
    private func installEdgeMonitor() {
        guard edgeMonitor == nil else { return }
        edgeMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.mouseMoved]) { [weak self] event in
            MainActor.assumeIsolated { self?.checkEdge(event) }
        }
        // Global monitors miss events sent to this app's own windows.
        localEdgeMonitor = NSEvent.addLocalMonitorForEvents(matching: [.mouseMoved]) { [weak self] event in
            MainActor.assumeIsolated { self?.checkEdge(event) }
            return event
        }
    }

    private func removeEdgeMonitor() {
        if let edgeMonitor { NSEvent.removeMonitor(edgeMonitor) }
        if let localEdgeMonitor { NSEvent.removeMonitor(localEdgeMonitor) }
        edgeMonitor = nil
        localEdgeMonitor = nil
        edgeBar.dismiss()
    }

    /// Shows where the phone is, as Samsung does when it connects and whenever
    /// the input moves between devices: on the phone's edge of the screen control
    /// was taken from, or of the outermost screen on that side before the first crossing.
    /// Only for Multi Control itself, never for media keys (a keys-only session
    /// or the brief focus `pressMedia` takes).
    private func flashEdgeBar() {
        guard !keysOnly, !mediaFocus else { return }
        guard let screen = edgeScreen ?? MultiControlEdge.outermostScreen(on: side, among: NSScreen.screens.map(\.frame)).map({ NSScreen.screens[$0] })
        else { return }
        edgeBar.flash(on: screen)
    }

    /// The screen control was last taken from, while it is still attached.
    private var edgeScreen: NSScreen? {
        guard let edgeDisplay else { return nil }
        return NSScreen.screens.first { Self.displayID(of: $0) == edgeDisplay }
    }

    private static func displayID(of screen: NSScreen) -> CGDirectDisplayID? {
        screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID
    }

    /// The active displays and their bounds, in global display coordinates.
    private static func displays() -> [(id: CGDirectDisplayID, bounds: CGRect)] {
        var count: UInt32 = 0
        guard CGGetActiveDisplayList(0, nil, &count) == .success, count > 0 else { return [] }
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        guard CGGetActiveDisplayList(count, &ids, &count) == .success else { return [] }
        return ids.prefix(Int(count)).map { ($0, CGDisplayBounds($0)) }
    }

    private func checkEdge(_ event: NSEvent) {
        let outward = side == .right ? event.deltaX : -event.deltaX
        guard state == .ready, Date() >= armedAt, outward > 0,
              let location = CGEvent(source: nil)?.location else { return }
        // A button still down (a drag the monitors didn't see, or a click held while
        // moving) belongs to the Mac until it comes up.
        guard NSEvent.pressedMouseButtons == 0 else { return }
        // The screen under the pointer, and nothing else beyond it at this height:
        // that edge is where the phone sits.
        let displays = Self.displays()
        guard let index = MultiControlEdge.edgeScreen(at: location, side: side, among: displays.map(\.bounds)) else {
            edgePush.reset()
            return
        }
        guard edgePush.push(outward, at: event.timestamp, dock: DockSide.current == side) else { return }
        let bounds = displays[index].bounds
        let entry = (location.y - bounds.minY) / bounds.height
        takeControl(entry: entry, from: displays[index].id)
    }

    /// `entry` is the height on the edge crossed (0...1); nil when the shortcut did it.
    private func takeControl(entry: Double?, from display: CGDirectDisplayID) {
        guard var session,
              let out = try? entry.map({ try session.takeControl(entry: $0) }) ?? session.takeControlAtCenter() else { return }
        self.session = session
        guard startCapture() else { return }
        edgeDisplay = display
        tookByShortcut = entry == nil
        // The phone may still hold the focus for a media key: it is the user's now,
        // so the pending release must not hand it back while the input is captured.
        mediaFocus = false
        mediaRelease?.cancel()
        mediaRelease = nil
        Log.link.info("Multi Control: taking control \(entry.map { "at \($0)" } ?? "with the shortcut", privacy: .public)")
        perform(out)
        state = .controlling
        flashEdgeBar()
        showHint()
    }

    // MARK: Capture

    private func startCapture() -> Bool {
        let mask: CGEventMask = [CGEventType.mouseMoved, .leftMouseDown, .leftMouseUp, .rightMouseDown, .rightMouseUp,
                                 .otherMouseDown, .otherMouseUp, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged,
                                 .scrollWheel, .keyDown, .keyUp, .flagsChanged]
            .reduce(CGEventMask(0)) { $0 | (1 << $1.rawValue) }
        let refcon = Unmanaged.passUnretained(self).toOpaque()
        guard let tap = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap,
                                          eventsOfInterest: mask, callback: { _, type, event, refcon in
            guard let refcon else { return Unmanaged.passUnretained(event) }
            let controller = Unmanaged<MultiControlController>.fromOpaque(refcon).takeUnretainedValue()
            let swallow = MainActor.assumeIsolated { controller.handle(type: type, event: event) }
            return swallow ? nil : Unmanaged.passUnretained(event)
        }, userInfo: refcon) else {
            // Close the connection too: left open, it would block the next `connect`.
            fail(String(localized: "macOS non ha permesso di catturare mouse e tastiera (Accessibilità)."))
            return false
        }
        let source = CFMachPortCreateRunLoopSource(nil, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        self.tap = tap
        tapSource = source
        // Control is taken at a screen edge while another app is in front; macOS only
        // hides the pointer for the frontmost app unless we ask to do it in background.
        CursorVisibility.allowHidingInBackground()
        // Putting the pointer back must not pause the mouse (macOS suppresses
        // local events for 0.25 s after a warp by default).
        CGEventSource(stateID: .combinedSessionState)?.localEventsSuppressionInterval = 0
        anchor = CGEvent(source: nil)?.location
        hideCursor()
        CGAssociateMouseAndMouseCursorPosition(0)   // the Mac pointer stays put
        lastMove = Date()
        escapes = []
        shortcutFilter.reset()
        return true
    }

    /// Releases on the phone anything still held there.
    private func releaseHeld() {
        let (keys, buttons) = held.releaseAll()
        for scan in keys.compactMap(ScanCodes.scanCode(forKeyCode:)) { connection?.send(MultiControlWire.key(scanCode: scan, down: false)) }
        for button in buttons { connection?.send(MultiControlWire.click(button: button, down: false)) }
    }

    /// The Mac pointer comes back at the phone's edge, or, if the shortcut took it
    /// away from the middle of the screen, where it was. `atEdge`: it came back
    /// across the edge anyway.
    private func stopCapture(atEdge: Bool = false) {
        flushTimer?.invalidate()
        flushTimer = nil
        pendingDX = 0
        pendingDY = 0
        hint?.orderOut(nil)
        hint = nil
        guard let tap else { return }
        releaseHeld()
        shortcutFilter.reset()
        CGEvent.tapEnable(tap: tap, enable: false)
        if let tapSource { CFRunLoopRemoveSource(CFRunLoopGetMain(), tapSource, .commonModes) }
        self.tap = nil
        tapSource = nil
        let leftAt = anchor
        anchor = nil
        CGAssociateMouseAndMouseCursorPosition(1)
        while cursorHides > 0 {
            CGDisplayShowCursor(CGMainDisplayID())
            cursorHides -= 1
        }
        guard atEdge || !tookByShortcut else { return }
        // Put the Mac pointer just inside the edge it left from. If that screen
        // is gone, the outermost one on the phone's side takes its place.
        let displays = Self.displays()
        if let leftAt,
           let screen = displays.first(where: { $0.id == edgeDisplay })
               ?? MultiControlEdge.outermostScreen(on: side, among: displays.map(\.bounds)).map({ displays[$0] }) {
            CGWarpMouseCursorPosition(MultiControlEdge.returnPoint(leftAt: leftAt, on: screen.bounds, side: side, inset: 20 + dockWidth(on: screen.id)))
        }
    }

    /// How much of the phone's side of a screen the Dock takes, so the pointer
    /// doesn't come back on top of it.
    private func dockWidth(on display: CGDirectDisplayID) -> CGFloat {
        guard let screen = NSScreen.screens.first(where: { Self.displayID(of: $0) == display }) else { return 0 }
        return max(0, side == .right ? screen.frame.maxX - screen.visibleFrame.maxX : screen.visibleFrame.minX - screen.frame.minX)
    }

    /// Samsung's PC client sends at most one movement every 6 ms, summing the
    /// deltas in between; the phone's pointer speed assumes that rate.
    private static let pace: TimeInterval = 0.006
    private var pendingDX = 0
    private var pendingDY = 0
    private var flushTimer: Timer?

    private func flushMoves() {
        flushTimer?.invalidate()
        flushTimer = nil
        guard pendingDX != 0 || pendingDY != 0, let connection else { return }
        let interval = Date().timeIntervalSince(lastMove) * 1000
        let elapsed: UInt8 = interval > 255 ? 0 : UInt8(max(0, interval))
        lastMove = Date()
        for packet in MultiControlWire.moves(dx: pendingDX, dy: pendingDY, elapsed: elapsed) { connection.send(packet) }
        pendingDX = 0
        pendingDY = 0
        sentMoves += 1
        if sentMoves % 200 == 1 { Log.link.info("Multi Control: \(self.sentMoves, privacy: .public) moves sent") }
    }

    /// Returns true when the event goes to the phone (and is held back from the Mac).
    private func handle(type: CGEventType, event: CGEvent) -> Bool {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let tap { CGEvent.tapEnable(tap: tap, enable: true) }
            return false
        }
        guard state == .controlling, let connection else {
            // Capture outlived control (a path that changed the state without
            // stopping it): let the input go rather than leave the pointer frozen.
            if tap != nil {
                Log.link.error("Multi Control: input still captured while not controlling, releasing it")
                stopCapture()
            }
            return false
        }
        if type != .mouseMoved && type != .leftMouseDragged && type != .rightMouseDragged && type != .otherMouseDragged {
            flushMoves()   // keep order: pending movement before clicks and keys
        }
        if handleShortcut(type: type, event: event) { return true }
        switch type {
        case .mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged:
            holdPointer(event)
            pendingDX += Int(event.getIntegerValueField(.mouseEventDeltaX))
            pendingDY += Int(event.getIntegerValueField(.mouseEventDeltaY))
            if Date().timeIntervalSince(lastMove) >= Self.pace {
                flushMoves()
            } else if flushTimer == nil {
                flushTimer = Timer.scheduledTimer(withTimeInterval: Self.pace, repeats: false) { [weak self] _ in
                    MainActor.assumeIsolated { self?.flushMoves() }
                }
            }
        case .leftMouseDown, .leftMouseUp, .rightMouseDown, .rightMouseUp, .otherMouseDown, .otherMouseUp:
            let button: UInt8 = switch type {
            case .leftMouseDown, .leftMouseUp: 1
            case .rightMouseDown, .rightMouseUp: 2
            default: 3
            }
            let down = type == .leftMouseDown || type == .rightMouseDown || type == .otherMouseDown
            switch held.button(button, down: down) {
            case .phone: connection.send(MultiControlWire.click(button: button, down: down))
            case .mac: return false     // it went down on the Mac: let the Mac finish its click
            case .drop: break
            }
        case .scrollWheel:
            let dy = Int(event.getIntegerValueField(.scrollWheelEventDeltaAxis1))
            let dx = Int(event.getIntegerValueField(.scrollWheelEventDeltaAxis2))
            connection.send(MultiControlWire.motion(dx: dx, dy: dy, wheel: true))
        case .keyDown, .keyUp:
            let code = UInt16(event.getIntegerValueField(.keyboardEventKeycode))
            let down = type == .keyDown
            let autorepeat = event.getIntegerValueField(.keyboardEventAutorepeat) != 0
            // Holding Esc is one press: its repeats must not add up to three.
            if code == 0x35, down, !autorepeat, escapeTriple() { return true }
            switch held.key(code, down: down, autorepeat: autorepeat) {
            case .phone:
                guard let scan = ScanCodes.scanCode(forKeyCode: code) else { return true }
                connection.send(MultiControlWire.key(scanCode: scan, down: down))
            case .mac: return false     // pressed on the Mac before crossing: released there
            case .drop: break           // repeats of that key, for neither side
            }
        case .flagsChanged:
            let code = UInt16(event.getIntegerValueField(.keyboardEventKeycode))
            guard let scan = ScanCodes.scanCode(forKeyCode: code),
                  let change = ScanCodes.modifierChange(keyCode: code, flags: event.flags.rawValue) else { return true }
            switch change {
            case .tapped:
                connection.send(MultiControlWire.key(scanCode: scan, down: true))
                connection.send(MultiControlWire.key(scanCode: scan, down: false))
            case .pressed:
                if !held.keys.contains(code), held.key(code, down: true) == .phone {
                    connection.send(MultiControlWire.key(scanCode: scan, down: true))
                }
            case .released:
                // A modifier already held when control moved to the phone was never
                // pressed there: the Mac saw it go down, so it sees it come up.
                guard held.key(code, down: false) == .phone else { return false }
                connection.send(MultiControlWire.key(scanCode: scan, down: false))
            }
        default:
            return false
        }
        return true
    }

    /// Returns true for an event that is part of the shortcut. Before anything else
    /// that the modifiers held back for it may apply to, presses them on the phone.
    private func handleShortcut(type: CGEventType, event: CGEvent) -> Bool {
        let code = UInt16(event.getIntegerValueField(.keyboardEventKeycode))
        switch type {
        case .keyDown, .keyUp:
            let down = type == .keyDown
            let autorepeat = event.getIntegerValueField(.keyboardEventAutorepeat) != 0
            switch shortcutFilter.key(code, down: down, autorepeat: autorepeat, flags: event.flags.rawValue) {
            case .swallow: return true
            case .trigger:
                takeBack()
                return true
            case .pass: if down { pressHeldBack() }
            }
        case .flagsChanged:
            switch ScanCodes.modifierChange(keyCode: code, flags: event.flags.rawValue) {
            case .pressed:
                if shortcutFilter.modifierDown(code) == .swallow { return true }
                pressHeldBack()
            case .released: if shortcutFilter.isHeldBack(code) { pressHeldBack() }   // pressed alone: the phone gets it now
            case .tapped, nil: break
            }
        case .leftMouseDown, .rightMouseDown, .otherMouseDown, .scrollWheel: pressHeldBack()
        default: break
        }
        return false
    }

    private func pressHeldBack() {
        for code in shortcutFilter.takeHeldBack() where !held.keys.contains(code) {
            guard held.key(code, down: true) == .phone, let scan = ScanCodes.scanCode(forKeyCode: code) else { continue }
            connection?.send(MultiControlWire.key(scanCode: scan, down: true))
        }
    }

    /// Keeps the Mac pointer frozen and hidden at the edge it left from. Other apps
    /// (and clicks) can re-associate the pointer with the mouse, so this is
    /// re-asserted on every movement and the pointer is put back if it drifted.
    private func holdPointer(_ event: CGEvent) {
        guard let anchor else { return }
        CGAssociateMouseAndMouseCursorPosition(0)
        let location = event.location
        if abs(location.x - anchor.x) > 1 || abs(location.y - anchor.y) > 1 {
            CGWarpMouseCursorPosition(anchor)
            hideCursor()
        }
    }

    private func hideCursor() {
        CGDisplayHideCursor(CGMainDisplayID())
        cursorHides += 1
    }

    /// A small banner so it is obvious where the keyboard and mouse are going,
    /// on the screen the pointer crossed from, where the user is looking.
    private func showHint() {
        let label = NSTextField(labelWithString: shortcut.map { String(localized: "Mouse e tastiera sul telefono · Esc 3 volte o \($0.label) per tornare") }
            ?? String(localized: "Mouse e tastiera sul telefono · Esc 3 volte per tornare"))
        label.font = .systemFont(ofSize: 13, weight: .medium)
        label.textColor = .white
        label.sizeToFit()
        let size = NSSize(width: label.frame.width + 32, height: 34)
        guard let screen = edgeScreen ?? NSScreen.main else { return }
        let panel = NSPanel(contentRect: NSRect(x: screen.frame.midX - size.width / 2, y: screen.frame.maxY - 80, width: size.width, height: size.height),
                            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.level = .statusBar
        panel.isOpaque = false
        panel.backgroundColor = NSColor.black.withAlphaComponent(0.82)
        panel.ignoresMouseEvents = true
        panel.contentView?.wantsLayer = true
        panel.contentView?.layer?.cornerRadius = 10
        label.frame.origin = NSPoint(x: 16, y: (size.height - label.frame.height) / 2)
        panel.contentView?.addSubview(label)
        panel.orderFrontRegardless()
        hint = panel
    }

    /// Esc pressed three times within a second takes control back.
    private func escapeTriple() -> Bool {
        let now = Date()
        escapes = escapes.filter { now.timeIntervalSince($0) < 1 } + [now]
        guard escapes.count >= 3 else { return false }
        escapes = []
        takeBack()
        return true
    }

    /// The user takes the input back to the Mac.
    private func takeBack() {
        // The phone ignores keys once it has given the focus back.
        releaseHeld()
        releaseFocus()
        stopCapture()
        state = .ready
        flashEdgeBar()
    }
}

/// The side of the screen the Dock is on, from its own settings; nil at the bottom.
/// Read there because an auto-hidden Dock leaves no trace in `NSScreen.visibleFrame`.
enum DockSide {
    static var current: MultiControlSide? {
        let dock = "com.apple.dock" as CFString
        CFPreferencesAppSynchronize(dock)
        return (CFPreferencesCopyAppValue("orientation" as CFString, dock) as? String).flatMap(MultiControlSide.init)
    }
}

/// Lets this app hide the pointer while another app is frontmost. Uses the window
/// server connection property that tools sharing mouse and keyboard (Barrier,
/// Synergy) set; looked up at run time, and skipped if it is not there.
enum CursorVisibility {
    private typealias DefaultConnection = @convention(c) () -> Int32
    private typealias SetProperty = @convention(c) (Int32, Int32, CFString, CFTypeRef) -> Int32
    private static var done = false

    @MainActor static func allowHidingInBackground() {
        guard !done else { return }
        done = true
        let handle = dlopen(nil, RTLD_NOW)
        guard let connectionSymbol = dlsym(handle, "_CGSDefaultConnection"),
              let setSymbol = dlsym(handle, "CGSSetConnectionProperty") else { return }
        let connection = unsafeBitCast(connectionSymbol, to: DefaultConnection.self)()
        let set = unsafeBitCast(setSymbol, to: SetProperty.self)
        _ = set(connection, connection, "SetsCursorInBackground" as CFString, kCFBooleanTrue)
    }
}
