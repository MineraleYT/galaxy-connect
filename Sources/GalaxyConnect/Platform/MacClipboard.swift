import AppKit
import GalaxyCore

/// Watches the Mac pasteboard once for everybody (each device connection and the history):
/// macOS has no change notification, so every watcher of its own would be one more poll, and
/// one more conversion of the same image. Images are converted off the main thread.
@MainActor
final class MacClipboard {
    enum Content {
        case text(String, html: String?)
        /// PNG or JPEG bytes, ready to send.
        case image(Data, name: String)
    }

    static let shared = MacClipboard(.general)
    /// 100 ms on average from a copy to its announcement, for 5 light wakeups a second.
    static let period: TimeInterval = 0.2

    /// Whether to read a change at all: false for what a device sent us, or with the clipboard off.
    var accepts: (_ changeCount: Int) -> Bool = { _ in true }

    private let pasteboard: NSPasteboard
    private var seen = 0
    private var timer: Timer?
    private var observers: [ObjectIdentifier: (Content, Int) -> Void] = [:]

    init(_ pasteboard: NSPasteboard) { self.pasteboard = pasteboard }

    /// Calls `onCopy` with every copy made from now on, and the change count it had.
    func add(_ owner: AnyObject, onCopy: @escaping (Content, Int) -> Void) {
        observers[ObjectIdentifier(owner)] = onCopy
        guard timer == nil else { return }
        seen = pasteboard.changeCount
        timer = .repeatingInMenus(every: Self.period, tolerance: 0.02) { [weak self] in self?.check() }
    }

    func remove(_ owner: AnyObject) {
        observers[ObjectIdentifier(owner)] = nil
        guard observers.isEmpty else { return }
        timer?.invalidate()
        timer = nil
    }

    private func check() {
        let count = pasteboard.changeCount
        guard count != seen else { return }
        seen = count
        guard accepts(count) else { return }
        let types = pasteboard.types ?? []
        // Skip concealed or transient items (password managers mark them).
        guard !types.contains(NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType")),
              !types.contains(NSPasteboard.PasteboardType("org.nspasteboard.TransientType")) else { return }
        if let text = pasteboard.string(forType: .string), !text.isEmpty {
            deliver(.text(text, html: pasteboard.string(forType: .html)), count)
            return
        }
        // The bytes are read here, while they are certainly this copy's; the slow part runs elsewhere.
        for type in [NSPasteboard.PasteboardType("public.jpeg"), .png, .tiff] {
            // One too large to send may still have a smaller sibling. A TIFF is compressed first.
            guard let data = pasteboard.data(forType: type), type == .tiff || data.count <= ClipboardData.imageLimit else { continue }
            Task { [weak self] in
                let image = await Task.detached(priority: .userInitiated) { Self.image(data, type) }.value
                // Something newer was copied meanwhile: announcing this now would replace it.
                guard let self, let image, self.pasteboard.changeCount == count else { return }
                self.deliver(.image(image.0, name: image.1), count)
            }
            return
        }
    }

    private func deliver(_ content: Content, _ count: Int) {
        observers.values.forEach { $0(content, count) }
    }

    /// PNG or JPEG bytes of the copied image (TIFF screenshots become PNG), within 40 megapixels.
    nonisolated static func image(_ data: Data, _ type: NSPasteboard.PasteboardType) -> (Data, String)? {
        autoreleasepool {
            if type.rawValue == "public.jpeg" { return (data, "image.jpg") }
            guard let rep = NSBitmapImageRep(data: data), rep.pixelsWide > 0, rep.pixelsHigh > 0,
                  rep.pixelsWide <= 16_384, rep.pixelsHigh <= 16_384, rep.pixelsWide * rep.pixelsHigh <= 40_000_000 else { return nil }
            if type == .png { return (data, "image.png") }
            guard let png = rep.representation(using: .png, properties: [:]), png.count <= ClipboardData.imageLimit else { return nil }
            return (png, "image.png")
        }
    }
}

extension Timer {
    /// A main-thread timer that keeps firing while a menu is open or the user drags something.
    /// `scheduledTimer` stops then, and with it the keep-alives the phone waits for.
    @MainActor
    static func repeatingInMenus(every interval: TimeInterval, tolerance: TimeInterval = 0, _ block: @escaping @MainActor () -> Void) -> Timer {
        let timer = Timer(timeInterval: interval, repeats: true) { _ in MainActor.assumeIsolated { block() } }
        timer.tolerance = tolerance
        RunLoop.main.add(timer, forMode: .common)
        return timer
    }
}

extension Task where Success == Void, Failure == Never {
    /// Runs `body` on the main actor after `delay`, unless the task is cancelled before.
    @MainActor
    static func after(_ delay: Duration, _ body: @escaping @MainActor () -> Void) -> Task {
        Task {
            try? await Task<Never, Never>.sleep(for: delay)
            if !Task<Never, Never>.isCancelled { body() }
        }
    }
}
