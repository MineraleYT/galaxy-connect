import AppKit
import AVFoundation

/// A window showing the phone's camera. Closing it stops the stream.
@MainActor
final class CameraPreviewWindow: NSObject, NSWindowDelegate {
    /// Called when the user closes the window, not by `close()`.
    var onClose: (() -> Void)?
    var isOpen: Bool { window != nil }
    private var window: NSWindow?
    private let display = AVSampleBufferDisplayLayer()
    private var sized = false

    func show(title: String) {
        if let window {
            window.makeKeyAndOrderFront(nil)
            return
        }
        let view = NSView(frame: NSRect(x: 0, y: 0, width: 640, height: 480))
        view.wantsLayer = true
        view.layer?.backgroundColor = NSColor.black.cgColor
        display.videoGravity = .resizeAspect
        display.frame = view.bounds
        display.autoresizingMask = [.layerWidthSizable, .layerHeightSizable]
        view.layer?.addSublayer(display)
        let window = NSWindow(contentRect: view.frame, styleMask: [.titled, .closable, .resizable, .miniaturizable], backing: .buffered, defer: false)
        window.title = title
        window.contentView = view
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.center()
        window.makeKeyAndOrderFront(nil)
        NSApp.activate()
        self.window = window
        sized = false
    }

    func close() {
        window?.delegate = nil
        window?.close()
        window = nil
        display.sampleBufferRenderer.flush(removingDisplayedImage: true, completionHandler: nil)
    }

    func enqueue(_ sample: CMSampleBuffer) {
        guard let window else { return }
        if !sized, let format = CMSampleBufferGetFormatDescription(sample) {
            sized = true
            let size = CMVideoFormatDescriptionGetDimensions(format)
            if size.width > 0, size.height > 0 {
                let width = window.frame.width
                window.setContentSize(NSSize(width: width, height: (width * CGFloat(size.height) / CGFloat(size.width)).rounded()))
                window.contentAspectRatio = NSSize(width: Int(size.width), height: Int(size.height))
            }
        }
        if display.sampleBufferRenderer.status == .failed { display.sampleBufferRenderer.flush() }
        display.sampleBufferRenderer.enqueue(sample)
    }

    func windowWillClose(_ notification: Notification) {
        window = nil
        onClose?()
    }
}
