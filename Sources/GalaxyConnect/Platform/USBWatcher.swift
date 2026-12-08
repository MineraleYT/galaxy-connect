import Foundation
import IOKit
import IOKit.usb

/// Watches the USB bus for Samsung devices (vendor 0x04E8), so features that need
/// a cable (Second screen) are offered only while one is really plugged in.
/// A tablet re-enumerates when it switches USB mode; it stays a Samsung device.
@MainActor
final class USBWatcher {
    static let samsungVendorID = 0x04E8

    var onChange: ((Bool) -> Void)?
    private(set) var attached = false

    private var port: IONotificationPortRef?
    private var addedIterator: io_iterator_t = 0
    private var removedIterator: io_iterator_t = 0

    func start() {
        guard port == nil, let port = IONotificationPortCreate(kIOMainPortDefault) else { return }
        self.port = port
        IONotificationPortSetDispatchQueue(port, .main)
        let context = Unmanaged.passUnretained(self).toOpaque()
        let callback: IOServiceMatchingCallback = { context, iterator in
            guard let context else { return }
            drain(iterator)
            let watcher = Unmanaged<USBWatcher>.fromOpaque(context).takeUnretainedValue()
            MainActor.assumeIsolated { watcher.refresh() }
        }
        IOServiceAddMatchingNotification(port, kIOFirstMatchNotification, Self.matching(), callback, context, &addedIterator)
        drain(addedIterator)
        IOServiceAddMatchingNotification(port, kIOTerminatedNotification, Self.matching(), callback, context, &removedIterator)
        drain(removedIterator)
        refresh()
    }

    deinit {
        if addedIterator != 0 { IOObjectRelease(addedIterator) }
        if removedIterator != 0 { IOObjectRelease(removedIterator) }
        if let port { IONotificationPortDestroy(port) }
    }

    private func refresh() {
        var iterator: io_iterator_t = 0
        var count = 0
        if IOServiceGetMatchingServices(kIOMainPortDefault, Self.matching(), &iterator) == KERN_SUCCESS {
            while case let service = IOIteratorNext(iterator), service != 0 {
                count += 1
                IOObjectRelease(service)
            }
            IOObjectRelease(iterator)
        }
        let now = count > 0
        guard now != attached else { return }
        attached = now
        Log.link.info("Samsung USB device \(now ? "attached" : "detached", privacy: .public)")
        onChange?(now)
    }

    /// USB matching ignores a vendor id given without a product id (the USB
    /// family's own matching rules), so the vendor goes in `IOPropertyMatch`.
    private static func matching() -> CFDictionary {
        let dictionary = IOServiceMatching("IOUSBHostDevice") as NSMutableDictionary
        dictionary[kIOPropertyMatchKey] = [kUSBVendorID: samsungVendorID]
        return dictionary
    }
}

/// Notifications are re-armed only once their iterator has been emptied.
private func drain(_ iterator: io_iterator_t) {
    while case let service = IOIteratorNext(iterator), service != 0 { IOObjectRelease(service) }
}
