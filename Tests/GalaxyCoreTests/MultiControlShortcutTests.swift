import Foundation
#if canImport(CoreGraphics)
import CoreGraphics
#endif
import Testing
@testable import GalaxyCore

@Suite struct MultiControlShortcutTests {
    let m: UInt16 = 0x2E, c: UInt16 = 0x08
    let leftControl: UInt16 = 0x3B, leftOption: UInt16 = 0x3A, leftCommand: UInt16 = 0x37, leftShift: UInt16 = 0x38
    let hyper = MultiControlShortcut.control | MultiControlShortcut.option | MultiControlShortcut.command

    private func filter() -> MultiControlShortcutFilter {
        var filter = MultiControlShortcutFilter()
        filter.shortcut = MultiControlShortcut(keyCode: m, flags: hyper)
        return filter
    }

    @Test func needsTwoModifiersWithControlOrCommand() {
        #expect(MultiControlShortcut(keyCode: m, flags: 0) == nil)
        #expect(MultiControlShortcut(keyCode: c, flags: MultiControlShortcut.command) == nil)
        #expect(MultiControlShortcut(keyCode: m, flags: MultiControlShortcut.option | MultiControlShortcut.shift) == nil)
        #expect(MultiControlShortcut(keyCode: leftShift, flags: hyper) == nil)
        // Bits that are not modifiers (per-key ones, fn, the keypad) don't count.
        #expect(MultiControlShortcut(keyCode: m, flags: hyper | 0xA0_0029) == MultiControlShortcut(keyCode: m, flags: hyper))
    }

    @Test func savedAndReadBack() {
        let shortcut = MultiControlShortcut(keyCode: m, flags: hyper)
        #expect(shortcut != nil && shortcut.flatMap { MultiControlShortcut(saved: $0.saved) } == shortcut)
        for bad in ["", "46", "46:0", "x:y", "99999:1835008", "46:1835008:1"] { #expect(MultiControlShortcut(saved: bad) == nil) }
    }

    /// None of the shortcut's keys is left for the phone, and it acts once, when
    /// the key comes up.
    @Test func theShortcutNeverReachesThePhone() {
        var filter = filter()
        for code in [leftControl, leftOption, leftCommand] { #expect(filter.modifierDown(code) == .swallow) }
        #expect(filter.key(m, down: true, autorepeat: false, flags: hyper) == .swallow)
        #expect(filter.takeHeldBack().isEmpty)
        #expect(filter.key(m, down: true, autorepeat: true, flags: hyper) == .swallow)
        // A modifier may come up before the key.
        #expect(!filter.isHeldBack(leftControl))
        #expect(filter.key(m, down: false, autorepeat: false, flags: 0) == .trigger)
        #expect(filter.key(m, down: false, autorepeat: false, flags: 0) == .pass)
    }

    /// The shortcut that gave the phone the input is still held: its repeats and its
    /// release must not send the input straight back.
    @Test func stillHeldFromTheMacDoesNothing() {
        var filter = filter()
        #expect(filter.key(m, down: true, autorepeat: true, flags: hyper) == .pass)
        #expect(filter.key(m, down: false, autorepeat: false, flags: hyper) == .pass)
        // Pressed again without letting the modifiers go.
        #expect(filter.key(m, down: true, autorepeat: false, flags: hyper) == .swallow)
        #expect(filter.key(m, down: false, autorepeat: false, flags: hyper) == .trigger)
    }

    /// Other shortcuts get their modifiers, in order, right before the key.
    @Test func heldBackModifiersGoToThePhoneWhenNeeded() {
        var filter = filter()
        #expect(filter.modifierDown(leftControl) == .swallow)
        #expect(filter.modifierDown(leftOption) == .swallow)
        #expect(filter.modifierDown(leftShift) == .pass)
        #expect(filter.key(c, down: true, autorepeat: false, flags: MultiControlShortcut.control | MultiControlShortcut.option) == .pass)
        #expect(filter.takeHeldBack() == [leftControl, leftOption])
        #expect(filter.takeHeldBack().isEmpty)
        // The key with other modifiers is not the shortcut.
        #expect(filter.key(m, down: true, autorepeat: false, flags: hyper | MultiControlShortcut.shift) == .pass)
        // A modifier pressed alone.
        #expect(filter.modifierDown(leftCommand) == .swallow)
        #expect(filter.isHeldBack(leftCommand))
        filter.reset()
        #expect(!filter.isHeldBack(leftCommand))
    }

    @Test func withoutAShortcutNothingIsHeldBack() {
        var filter = MultiControlShortcutFilter()
        #expect(filter.modifierDown(leftControl) == .pass)
        #expect(filter.key(m, down: true, autorepeat: false, flags: hyper) == .pass)
    }

    /// The shortcut enters the phone in the middle, on either side of the Mac.
    @Test(arguments: [(MultiControlSide.right, 1440 + 540), (.left, -1080 + 540)])
    func entersInTheMiddle(side: MultiControlSide, x: Int) throws {
        let mac = try BluetoothAddress("02:00:00:00:00:01")
        var session = MultiControlSession(local: mac, hostWidth: 1440, hostHeight: 900, side: side)
        #expect(throws: (any Error).self) { try session.takeControlAtCenter() }
        #expect(!session.controlling)
        _ = try session.receive(Data((#"{"MSG":"DEVICE_INFORMATION","PARAM":{"DEVICE_LIST":[{"DEVICE_ID":"p","DEVICE_TYPE":1,"LEFT":0,"TOP":0,"RIGHT":1080,"BOTTOM":2340}]}}"# + "\n").utf8))
        guard case .send(let data) = try session.takeControlAtCenter().first else { Issue.record("no focus"); return }
        let text = String(decoding: data, as: UTF8.self)
        #expect(text.contains("\"X\":\(x),") && text.contains("\"Y\":1170"))
        #expect(session.controlling)
    }

    @Test func theEdgeForAPointerAnywhere() {
        let laptop = CGRect(x: 0, y: 0, width: 1440, height: 900), external = CGRect(x: 1440, y: -600, width: 2560, height: 1440)
        let screens = [laptop, external]
        // The laptop's right edge is covered by the external monitor, except at the bottom.
        #expect(MultiControlEdge.nearestEdgeScreen(to: CGPoint(x: 700, y: 400), side: .right, among: screens) == 1)
        #expect(MultiControlEdge.nearestEdgeScreen(to: CGPoint(x: 700, y: 870), side: .right, among: screens) == 0)
        #expect(MultiControlEdge.nearestEdgeScreen(to: CGPoint(x: 700, y: 400), side: .left, among: screens) == 0)
        // Above the laptop the external monitor's left edge is uncovered.
        #expect(MultiControlEdge.nearestEdgeScreen(to: CGPoint(x: 2000, y: -300), side: .left, among: screens) == 1)
        #expect(MultiControlEdge.nearestEdgeScreen(to: .zero, side: .left, among: []) == nil)
    }
}
