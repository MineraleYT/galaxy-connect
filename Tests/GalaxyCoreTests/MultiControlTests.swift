import Foundation
#if canImport(CoreGraphics)
import CoreGraphics
#endif
import Testing
@testable import GalaxyCore

@Suite struct MultiControlTests {
    let mac = try! BluetoothAddress("02:00:00:00:00:01")

    @Test func deviceIDIsJavaHashCode() throws {
        // "02:00:00:00:00:01".hashCode() in Java.
        var h: Int32 = 0
        for c in "02:00:00:00:00:01".utf16 { h = h &* 31 &+ Int32(c) }
        #expect(MultiControlWire.deviceID(mac) == String(h))
    }

    @Test func binaryPackets() {
        #expect(MultiControlWire.key(scanCode: 0xE04B, down: true) == Data([0x4B, 0, 0xE0, 0x4B]))
        #expect(MultiControlWire.click(button: 2, down: false) == Data([0x43, 1, 2]))
        #expect(MultiControlWire.motion(dx: -1, dy: 300, elapsed: 7) == Data([0x4D, 0xFF, 0xFF, 0x01, 0x2C, 7]))
        #expect(MultiControlWire.motion(dx: 0, dy: -3, wheel: true)[0] == 0x57)
        #expect(MultiControlWire.moves(dx: -100, dy: -100).count == 2)
        #expect(MultiControlWire.moves(dx: -100, dy: -99).count == 1)
    }

    @Test func sessionFlow() throws {
        var session = MultiControlSession(local: mac, hostWidth: 1440, hostHeight: 900)
        #expect(try session.opening().count == 2)
        let info = #"{"MSG":"DEVICE_INFORMATION","PARAM":{"DEVICE_LIST":[{"DEVICE_ID":"phone1","DEVICE_TYPE":1,"LEFT":0,"TOP":0,"RIGHT":1080,"BOTTOM":2340}]}}"# + "\n"
        let out = try session.receive(Data(info.utf8))
        #expect(out.contains(.phoneReady(width: 1080, height: 2340)))
        #expect(session.phoneID == "phone1")
        // Alive check, split across reads.
        let alive = Data((#"{"MSG":"MSG_ALIVE_CHECK"}"# + "\n").utf8)
        #expect(try session.receive(alive.prefix(5)).isEmpty)
        guard case .send(let ack) = try session.receive(alive.dropFirst(5)).first else { Issue.record("no ack"); return }
        #expect(String(decoding: ack, as: UTF8.self).contains("MSG_ACK_ALIVE_CHECK"))
        // Focus.
        guard case .send(let focus) = try session.takeControl().first else { Issue.record("no focus"); return }
        let text = String(decoding: focus, as: UTF8.self)
        #expect(text.contains("\"TARGET\":\"phone1\""))
        // Shared layout: the phone starts at the Mac's right edge (x = 1440).
        #expect(text.contains("\"X\":1442"))
        #expect(text.contains("\"Y\":1169"))
        let back = #"{"MSG":"FOCUS_DEVICE_CHANGED","PARAM":{"TARGET":"\#(session.ownID)","SEQ":2}}"# + "\n"
        #expect(try session.receive(Data(back.utf8)) == [.focusReturned])
        #expect(!session.controlling)
        // The next hand-over continues after the phone's sequence.
        guard case .send(let again) = try session.takeControl().first else { Issue.record("no focus"); return }
        #expect(String(decoding: again, as: UTF8.self).contains("\"SEQ\":3"))
    }

    /// `pressMedia` takes the focus for a moment and gives it back with `release()`.
    /// If the phone then echoes the focus change, that is not a hand-back from the
    /// user (no `.focusReturned`, so no blue edge bar on the Mac).
    @Test func releasedFocusEchoIsNotAHandBack() throws {
        var session = MultiControlSession(local: mac, hostWidth: 1440, hostHeight: 900)
        let info = #"{"MSG":"DEVICE_INFORMATION","PARAM":{"DEVICE_LIST":[{"DEVICE_ID":"phone1","DEVICE_TYPE":1,"LEFT":0,"TOP":0,"RIGHT":1080,"BOTTOM":2340}]}}"# + "\n"
        _ = try session.receive(Data(info.utf8))
        _ = try session.takeControl(entry: 0.5)
        #expect(try session.release().count == 2)
        #expect(!session.controlling)
        let echo = #"{"MSG":"FOCUS_DEVICE_CHANGED","PARAM":{"TARGET":"\#(session.ownID)","SEQ":3}}"# + "\n"
        #expect(try session.receive(Data(echo.utf8)).isEmpty)
        #expect(try session.release().isEmpty)
    }

    private func phoneInformation(_ edges: String) -> Data {
        Data((#"{"MSG":"DEVICE_INFORMATION","PARAM":{"DEVICE_LIST":[{"DEVICE_ID":"phone1","DEVICE_TYPE":1,"# + edges + "}]}}\n").utf8)
    }

    /// Hostile or broken geometry is clamped instead of trapping on overflow.
    @Test(arguments: [
        (#""LEFT":0,"TOP":0,"RIGHT":9223372036854775807,"BOTTOM":2340"#, 16384, 2340),
        (#""LEFT":-1,"TOP":0,"RIGHT":9223372036854775807,"BOTTOM":2340"#, 16384, 2340),
        (#""LEFT":-9223372036854775808,"TOP":0,"RIGHT":1080,"BOTTOM":2340"#, 16384, 2340),
        (#""LEFT":0,"TOP":9223372036854775807,"RIGHT":1080,"BOTTOM":-9223372036854775808"#, 1080, 1),
        (#""LEFT":0,"TOP":0,"RIGHT":1e300,"BOTTOM":9223372036854775807"#, 1080, 16384),
    ])
    func hostileGeometryIsClamped(edges: String, width: Int, height: Int) throws {
        var session = MultiControlSession(local: mac, hostWidth: 1440, hostHeight: 900)
        let out = try session.receive(phoneInformation(edges))
        #expect(out.contains(.phoneReady(width: width, height: height)))
        for entry in [0, 0.5, 1, -.infinity, .infinity, .nan] {
            guard case .send(let focus) = try session.takeControl(entry: entry).first else { Issue.record("no focus"); return }
            #expect(String(decoding: focus, as: UTF8.self).contains("\"TARGET\":\"phone1\""))
        }
        #expect(try session.release().count == 2)
    }

    /// A huge SEQ from the phone is held to the Int32 range, so the next focus
    /// changes still count on from it without trapping.
    @Test func hugeSequenceDoesNotOverflow() throws {
        var session = MultiControlSession(local: mac, hostWidth: 1440, hostHeight: 900)
        _ = try session.receive(phoneInformation(#""LEFT":0,"TOP":0,"RIGHT":1080,"BOTTOM":2340"#))
        let focus = #"{"MSG":"FOCUS_DEVICE_CHANGED","PARAM":{"TARGET":"phone1","SEQ":9223372036854775807}}"# + "\n"
        _ = try session.receive(Data(focus.utf8))
        guard case .send(let take) = try session.takeControl().first else { Issue.record("no focus"); return }
        #expect(String(decoding: take, as: UTF8.self).contains("\"SEQ\":\(Int(Int32.max) + 1)"))
        #expect(try session.release().count == 2)
    }

    /// A laptop on the left and, to its right, a taller external monitor that
    /// sits higher, so the laptop's lower right edge is uncovered.
    let laptop = CGRect(x: 0, y: 0, width: 1440, height: 900)
    let external = CGRect(x: 1440, y: -600, width: 2560, height: 1440)

    @Test func edgeIsTheUncoveredRightEdgeOfAnyScreen() {
        let screens = [laptop, external]
        // Below the external monitor: the laptop's edge.
        #expect(MultiControlEdge.edgeScreen(at: CGPoint(x: 1439, y: 870), among: screens) == 0)
        // Beside the external monitor: it continues there, no phone.
        #expect(MultiControlEdge.edgeScreen(at: CGPoint(x: 1439, y: 500), among: screens) == nil)
        // The external monitor's own right edge.
        #expect(MultiControlEdge.edgeScreen(at: CGPoint(x: 3999, y: -100), among: screens) == 1)
        // Away from any right edge.
        #expect(MultiControlEdge.edgeScreen(at: CGPoint(x: 2000, y: 0), among: screens) == nil)
        #expect(MultiControlEdge.edgeScreen(at: CGPoint(x: -5, y: 0), among: screens) == nil)
    }

    /// Control taken from the laptop comes back to the laptop, not to the
    /// rightmost screen.
    @Test func pointerReturnsToTheScreenItLeftFrom() {
        #expect(MultiControlEdge.returnPoint(leftAt: CGPoint(x: 1439, y: 870), on: laptop) == CGPoint(x: 1420, y: 870))
        #expect(MultiControlEdge.returnPoint(leftAt: CGPoint(x: 3999, y: -100), on: external) == CGPoint(x: 3980, y: -100))
        // The screen moved or shrank meanwhile: the pointer stays on it.
        #expect(MultiControlEdge.returnPoint(leftAt: CGPoint(x: 1439, y: 1200), on: laptop) == CGPoint(x: 1420, y: 899))
        #expect(MultiControlEdge.returnPoint(leftAt: CGPoint(x: 1439, y: -50), on: laptop) == CGPoint(x: 1420, y: 0))
        #expect(MultiControlEdge.returnPoint(leftAt: .zero, on: CGRect(x: 10, y: 10, width: 8, height: 1)) == CGPoint(x: 10, y: 10))
    }

    /// A key or button already down on the Mac when control moved to the phone
    /// comes back up on the Mac; the phone only sees what went down on it.
    @Test func heldBeforeCrossingIsReleasedOnTheMac() {
        var held = MultiControlHeldInput()
        let shift: UInt16 = 0x38, a: UInt16 = 0x00
        // Shift and A were held on the Mac while crossing.
        #expect(held.key(a, down: true, autorepeat: true) == .drop)
        #expect(held.key(a, down: false) == .mac)
        #expect(held.key(shift, down: false) == .mac)
        // The left button went down on the Mac (a drag that reached the edge).
        #expect(held.button(1, down: false) == .mac)
        #expect(held.keys.isEmpty && held.buttons.isEmpty)
    }

    @Test func pressedOnThePhoneIsReleasedOnThePhone() {
        var held = MultiControlHeldInput()
        #expect(held.key(0x00, down: true) == .phone)
        #expect(held.key(0x00, down: true, autorepeat: true) == .phone)
        #expect(held.key(0x00, down: false) == .phone)
        #expect(held.button(2, down: true) == .phone)
        #expect(held.button(2, down: false) == .phone)
        // Still down when control comes back: the caller releases them on the phone.
        _ = held.key(0x38, down: true)
        _ = held.button(1, down: true)
        let left = held.releaseAll()
        #expect(left.keys == [0x38] && left.buttons == [1])
        #expect(held.keys.isEmpty && held.buttons.isEmpty)
        #expect(held.key(0x38, down: false) == .mac)
    }

    @Test func scanCodes() {
        #expect(ScanCodes.scanCode(forKeyCode: 0x00) == 0x1E)   // A
        #expect(ScanCodes.scanCode(forKeyCode: 0x24) == 0x1C)   // Return
        #expect(ScanCodes.scanCode(forKeyCode: 0x7E) == 0xE048) // Up
    }

    /// The state of a modifier comes from the event's flags, not from what was
    /// sent before: a key held while crossing to the phone is released as such.
    @Test func modifierChanges() {
        let leftShift: UInt16 = 0x38, rightShift: UInt16 = 0x3C, rightCommand: UInt16 = 0x36
        let shift: UInt64 = 0x2_0000, command: UInt64 = 0x10_0000
        #expect(ScanCodes.modifierChange(keyCode: leftShift, flags: shift | 0x2) == .pressed)
        #expect(ScanCodes.modifierChange(keyCode: leftShift, flags: 0) == .released)
        // Left Shift released while right Shift is still held: the shared bit stays set.
        #expect(ScanCodes.modifierChange(keyCode: leftShift, flags: shift | 0x4) == .released)
        #expect(ScanCodes.modifierChange(keyCode: rightShift, flags: shift | 0x2 | 0x4) == .pressed)
        #expect(ScanCodes.modifierChange(keyCode: rightCommand, flags: command | 0x10) == .pressed)
        // A Command bit says nothing about Shift.
        #expect(ScanCodes.modifierChange(keyCode: leftShift, flags: command | 0x8) == .released)
        // Without per-key bits, the shared bit decides.
        #expect(ScanCodes.modifierChange(keyCode: leftShift, flags: shift) == .pressed)
        #expect(ScanCodes.modifierChange(keyCode: 0x39, flags: 0) == .tapped)
        #expect(ScanCodes.modifierChange(keyCode: 0x39, flags: 0x1_0000) == .tapped)
        #expect(ScanCodes.modifierChange(keyCode: 0x00, flags: shift) == nil)
    }
}
