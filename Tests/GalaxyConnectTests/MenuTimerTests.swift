import AppKit
import Testing
@testable import GalaxyConnect

/// While a menu is open or a window is dragged, AppKit runs the main run loop in event tracking mode.
/// The keep-alives (phone, Wi-Fi links, second screen) must go on in that mode.
@Suite(.serialized) @MainActor struct MenuTimerTests {
    @Test func keepsFiringInMenus() {
        // AppKit makes event tracking one of the common modes only once the application object exists.
        _ = NSApplication.shared
        var fired = 0, scheduledFired = 0
        let timer = Timer.repeatingInMenus(every: 0.02) { fired += 1 }
        let scheduled = Timer.scheduledTimer(withTimeInterval: 0.02, repeats: true) { _ in
            MainActor.assumeIsolated { scheduledFired += 1 }
        }
        defer {
            timer.invalidate()
            scheduled.invalidate()
        }
        let deadline = Date(timeIntervalSinceNow: 5)
        while fired < 3, Date() < deadline {
            RunLoop.main.run(mode: .eventTracking, before: Date(timeIntervalSinceNow: 0.05))
        }
        #expect(fired >= 3)
        // Why `scheduledTimer` is not enough.
        #expect(scheduledFired == 0)
    }
}
