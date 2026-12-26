import CoreGraphics
import Testing
@testable import GalaxyConnect

/// Where devices go in the hub (the Dispositivi page and the introduction's pretend one).
@Suite struct HubGeometryTests {
    private let hub = HubGeometry(orbSize: 124, deviceSize: 50, gap: 26)

    private func place(at angle: Double) -> CGSize { CGSize(width: cos(angle) * 113, height: sin(angle) * 113) }
    private func apart(_ a: CGSize, _ b: CGSize) -> Double { abs(remainder(a.angle - b.angle, 2 * .pi)) }

    @Test(arguments: [0, 1, .pi * 0.75, 3.1, -3.1, -0.4]) func aFreeDirectionIsKept(wanted: Double) {
        let spot = hub.dock(near: wanted, clearOf: [place(at: wanted + 0.81), place(at: wanted - 0.81)])
        #expect(apart(spot, place(at: wanted)) < 1e-9)
        #expect(abs(hypot(spot.width, spot.height) - 113) < 1e-9)
    }

    /// ±3.1: the devices are on the two sides of the angle where a turn starts over.
    @Test(arguments: [0, .pi * 0.75, 3.1, -3.1]) func aTakenDirectionMakesRoom(wanted: Double) {
        let other = place(at: wanted)
        let spot = hub.dock(near: wanted, clearOf: [other])
        #expect(abs(apart(spot, other) - 1) < 1e-9)
        // Clockwise first, then the other way.
        #expect(apart(spot, place(at: wanted + 1)) < 1e-9)
        #expect(apart(hub.dock(near: wanted, clearOf: [other, spot]), place(at: wanted - 1)) < 1e-9)
    }

    @Test func withNoRoomLeftTheDirectionIsKept() {
        let others = (0..<8).map { place(at: Double($0) * .pi / 4) }
        #expect(apart(hub.dock(near: 0.3, clearOf: others), place(at: 0.3)) < 1e-9)
    }

    @Test func theBubblesEdgeIsOutside() {
        let radius = hub.bubbleSize / 2
        #expect(hub.isOverBubble(.zero))
        #expect(hub.isOverBubble(CGSize(width: 0, height: radius - 0.01)))
        #expect(!hub.isOverBubble(CGSize(width: 0, height: radius)))
        let sky = CGRect(x: 10, y: 20, width: 300, height: 200)
        #expect(HubGeometry.offset(of: CGPoint(x: 165, y: 110), in: sky) == CGSize(width: 5, height: -10))
    }
}

@Suite @MainActor struct HubMessageTests {
    @Test func aTimerClearsOnlyItsOwnMessage() async throws {
        let message = HubMessage()
        message.show("Collegato", for: 0.05)
        message.show("Collegato")
        try await Task.sleep(for: .seconds(0.3))
        #expect(message.text == "Collegato")
        message.show("Scollegato", for: 0.05)
        #expect(message.text == "Scollegato")
        for _ in 0..<100 where message.text != nil { try await Task.sleep(for: .seconds(0.05)) }
        #expect(message.text == nil)
    }
}
