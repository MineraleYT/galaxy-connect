import Foundation
import Testing
@testable import GalaxyConnect

/// Ejecting the phone's volume while some of its files are open.
@MainActor struct StorageShareTests {
    private let volume = URL(fileURLWithPath: "/Volumes/phone", isDirectory: true)

    /// Stands in for `unmount`: answers with `code` and counts the calls.
    @MainActor private final class Volume {
        var code: Int32
        private(set) var unmounts = 0
        init(_ code: Int32) { self.code = code }
        func unmount() -> Int32 { unmounts += 1; return code }
    }

    private func controller(_ mount: Volume) -> StorageShareController {
        StorageShareController(state: .mounted(volume), unmountVolume: { _ in MainActor.assumeIsolated { mount.unmount() } })
    }

    @Test func busyVolumeStaysKnownUntilItIsEjected() {
        let mount = Volume(EBUSY)
        let storage = controller(mount)
        storage.disconnect()
        #expect(storage.state == .mounted(volume, busy: true))
        // Still open: said again.
        storage.disconnect()
        #expect(storage.state == .mounted(volume, busy: true))
        mount.code = 0
        storage.disconnect()
        #expect(storage.state == .idle)
        #expect(mount.unmounts == 3)
    }

    /// The phone asks to unmount, then says its server is stopping: the volume is still there.
    @Test func phoneAsksToUnmountABusyVolume() {
        let mount = Volume(EBUSY)
        let storage = controller(mount)
        storage.perform([.unmountRequested])
        storage.perform([.status("Aspetto…")])
        #expect(storage.state == .mounted(volume, busy: true))
        mount.code = 0
        storage.perform([.unmountRequested])
        #expect(storage.state == .idle)
    }

    @Test func endAfterABusyEjectStillUnmounts() {
        let mount = Volume(EBUSY)
        let storage = controller(mount)
        storage.disconnect()
        #expect(!storage.end())
        #expect(mount.unmounts == 2)
        #expect(storage.state == .idle)

        let closed = Volume(EBUSY)
        let other = controller(closed)
        other.disconnect()
        closed.code = 0
        #expect(other.end())
        #expect(closed.unmounts == 2)
    }

    /// Ejected in Finder: nothing is left to unmount, so the session just ends.
    @Test(arguments: [EINVAL, ENOENT]) func volumeAlreadyEjected(code: Int32) {
        let storage = controller(Volume(code))
        storage.disconnect()
        #expect(storage.state == .idle)
        #expect(controller(Volume(code)).end())
    }
}
