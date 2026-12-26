import AppKit
import CoreMediaIO
import VideoToolbox
import Foundation
import SystemExtensions
import os

/// The system camera Galaxy Connect feeds with the phone's frames: our own
/// "Galaxy Camera" extension when installed (team-signed builds), else
/// OBS's "OBS Virtual Camera" (OBS installed, virtual camera started once).
///
/// Frames go into the extension's sink stream (CoreMediaIO direction 0).
/// Ours reports through the custom 'srun' property whether a video app uses
/// the camera. OBS has no such signal (our sink counts as "running" for
/// CoreMediaIO), so with OBS the phone's camera streams while Camera share is on.
/// No SIP changes, no code injection: only public CoreMediaIO calls.
@MainActor
final class VirtualCamera: NSObject {
    static let extensionID = "io.github.mineraleyt.galaxyconnect.camera"
    /// Both extensions take 1920x1080 BGRA.
    static let width = 1920, height = 1080

    /// In the order they are tried: ours first.
    enum Target: CaseIterable {
        case galaxy
        case obs

        var name: String { self == .galaxy ? "Galaxy Camera" : "OBS Virtual Camera" }

        var deviceUID: String {
            switch self {
            case .galaxy: "6A1C3E52-7B2F-4D8E-9C41-0D5B2E7F9A13" // same as CameraConfig.deviceID in the extension
            case .obs: "7626645E-4425-469E-9D8B-97E0FA59AC75" // OBS Studio's camera extension (plugins/mac-virtualcam)
            }
        }
    }

    /// The camera being fed, its sink started.
    private struct Feed {
        let target: Target
        let device: CMIOObjectID
        let sink: CMIOStreamID
        let queue: CMSimpleQueue
    }

    enum Install: Equatable {
        case unknown
        case installing
        case needsApproval
        case installed
        case failed(String)
    }

    var onInstall: ((Install) -> Void)?
    private(set) var install: Install = .unknown { didSet { onInstall?(install) } }
    /// Whether video apps use the camera; only our extension can tell.
    private(set) var inUse = false
    /// Called after `inUse` changed.
    var onInUse: (() -> Void)?

    private var feed: Feed?
    private var poll: Timer?
    private let fitter = FrameFitter(width: VirtualCamera.width, height: VirtualCamera.height)
    /// The last frame sent, repeated while the decoder holds the picture for a
    /// keyframe, so the camera shows a still instead of stalling or going black.
    private var lastImage: CVPixelBuffer?
    private var lastFresh = Date.distantPast
    private var lastSent = Date.distantPast
    private var repeater: Timer?

    /// Whether this build carries our extension (only team-signed builds do).
    /// Checked once: the running app's bundle does not change.
    static let isBundled: Bool = FileManager.default.fileExists(atPath: Bundle.main.bundleURL
        .appendingPathComponent("Contents/Library/SystemExtensions/\(extensionID).systemextension").path)

    /// A Launch Services lookup: views keep the answer in state rather than ask on every redraw.
    static var obsInstalled: Bool {
        NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.obsproject.obs-studio") != nil
    }

    /// The camera we would feed, if any is present on this Mac.
    var available: Target? { Target.allCases.first { findDevice(uid: $0.deviceUID) != nil } }

    func activate() {
        guard Bundle.main.bundleURL.pathExtension == "app" else { install = .failed(String(localized: "Avvia Galaxy Connect come app.")); return }
        install = .installing
        let request = OSSystemExtensionRequest.activationRequest(forExtensionWithIdentifier: Self.extensionID, queue: .main)
        request.delegate = self
        OSSystemExtensionManager.shared.submitRequest(request)
    }

    /// Picks the camera, starts feeding it and watches whether apps use it.
    /// Nil when there is none or its sink did not start; the next call tries again.
    func connect() -> Target? {
        if let feed { return feed.target }
        for target in Target.allCases where feed == nil { feed = startFeed(target) }
        guard let target = feed?.target else { return nil }
        repeater = Timer.scheduledTimer(withTimeInterval: 1.0 / 30, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.repeatLastFrame() }
        }
        // Ours excludes the sink from 'srun'. With OBS our own sink makes the camera "running"
        // for CoreMediaIO, which gives no usable signal: it streams as long as Camera share is on.
        guard target == .galaxy else { return target }
        poll = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.checkInUse() }
        }
        checkInUse()
        return target
    }

    func disconnect() {
        poll?.invalidate()
        poll = nil
        repeater?.invalidate()
        repeater = nil
        lastImage = nil
        if let feed { CMIODeviceStopStream(feed.device, feed.sink) }
        feed = nil
        if inUse { inUse = false; onInUse?() }
    }

    /// Hands a decoded frame to the camera (scaled to 1920x1080 if needed); dropped when the queue is full.
    func send(_ sample: CMSampleBuffer) {
        guard feed != nil, let fitted = fitter.fit(sample) else { return }
        lastImage = CMSampleBufferGetImageBuffer(fitted)
        lastFresh = Date()
        enqueue(fitted)
    }

    private func enqueue(_ sample: CMSampleBuffer) {
        guard let queue = feed?.queue, CMSimpleQueueGetCount(queue) < CMSimpleQueueGetCapacity(queue) else { return }
        let element = Unmanaged.passRetained(sample).toOpaque()
        if CMSimpleQueueEnqueue(queue, element: element) != noErr {
            Unmanaged<CMSampleBuffer>.fromOpaque(element).release()
            return
        }
        lastSent = Date()
    }

    /// Repeats the last frame at 30 fps for up to 2 s without new ones.
    private func repeatLastFrame() {
        let now = Date()
        guard let lastImage, now.timeIntervalSince(lastSent) > 0.06 else { return }
        guard now.timeIntervalSince(lastFresh) < 2 else { self.lastImage = nil; return }
        if let sample = fitter.restamp(lastImage) { enqueue(sample) }
    }

    /// Opens the camera's sink queue and starts its stream; nil when it is not there or did not start.
    private func startFeed(_ target: Target) -> Feed? {
        guard let device = findDevice(uid: target.deviceUID), let sink = sinkStream(of: device) else { return nil }
        Log.camera.info("Virtual camera: \(target.name, privacy: .public)")
        var unmanaged: Unmanaged<CMSimpleQueue>?
        let status = CMIOStreamCopyBufferQueue(sink, { _, _, _ in }, nil, &unmanaged)
        guard status == noErr, let queue = unmanaged?.takeRetainedValue() else {
            Log.camera.error("Virtual camera: no sink queue (\(status, privacy: .public))")
            return nil
        }
        let started = CMIODeviceStartStream(device, sink)
        guard started == noErr else {
            Log.camera.error("Virtual camera: sink did not start (\(started, privacy: .public))")
            return nil
        }
        return Feed(target: target, device: device, sink: sink, queue: queue)
    }

    private func checkInUse() {
        let now = readRunning()
        guard now != inUse else { return }
        inUse = now
        Log.camera.info("Virtual camera in use: \(now, privacy: .public)")
        onInUse?()
    }

    // MARK: CoreMediaIO lookups

    private func findDevice(uid wanted: String) -> CMIOObjectID? {
        objects(kCMIOHardwarePropertyDevices, of: CMIOObjectID(kCMIOObjectSystemObject))
            .first { string(kCMIODevicePropertyDeviceUID, of: $0) == wanted }
    }

    /// The extension's sink: CoreMediaIO reports it with direction 0 (the source has 1).
    private func sinkStream(of device: CMIOObjectID) -> CMIOStreamID? {
        objects(kCMIODevicePropertyStreams, of: device).first { stream in
            var address = CMIOObjectPropertyAddress(global: kCMIOStreamPropertyDirection)
            var direction: UInt32 = 0
            var got: UInt32 = 0
            return CMIOObjectGetPropertyData(stream, &address, 0, nil, 4, &got, &direction) == noErr && direction == 0
        }
    }

    /// The extension's 'srun' property: "1" while a video app reads the camera.
    private func readRunning() -> Bool {
        let running = 0x7372_756E // 'srun'
        var address = CMIOObjectPropertyAddress(global: running)
        guard let device = feed?.device, CMIOObjectHasProperty(device, &address) else { return false }
        return string(running, of: device) == "1"
    }

    /// A property that lists objects (devices, streams); empty when it cannot be read.
    private func objects(_ selector: Int, of object: CMIOObjectID) -> [CMIOObjectID] {
        var address = CMIOObjectPropertyAddress(global: selector)
        var size: UInt32 = 0
        guard CMIOObjectGetPropertyDataSize(object, &address, 0, nil, &size) == noErr, size > 0 else { return [] }
        var list = [CMIOObjectID](repeating: 0, count: Int(size) / MemoryLayout<CMIOObjectID>.size)
        var used: UInt32 = 0
        return CMIOObjectGetPropertyData(object, &address, 0, nil, size, &used, &list) == noErr ? list : []
    }

    private func string(_ selector: Int, of object: CMIOObjectID) -> String? {
        var address = CMIOObjectPropertyAddress(global: selector)
        var value: Unmanaged<CFString>?
        var used: UInt32 = 0
        let status = withUnsafeMutablePointer(to: &value) {
            CMIOObjectGetPropertyData(object, &address, 0, nil, UInt32(MemoryLayout<Unmanaged<CFString>?>.size), &used, $0)
        }
        guard status == noErr, let value else { return nil }
        return value.takeRetainedValue() as String
    }
}

private extension CMIOObjectPropertyAddress {
    init(global selector: Int) {
        self.init(mSelector: CMIOObjectPropertySelector(selector), mScope: CMIOObjectPropertyScope(kCMIOObjectPropertyScopeGlobal),
                  mElement: CMIOObjectPropertyElement(kCMIOObjectPropertyElementMain))
    }
}

extension VirtualCamera: OSSystemExtensionRequestDelegate {
    nonisolated func request(_ request: OSSystemExtensionRequest, actionForReplacingExtension existing: OSSystemExtensionProperties,
                             withExtension ext: OSSystemExtensionProperties) -> OSSystemExtensionRequest.ReplacementAction {
        .replace
    }

    nonisolated func requestNeedsUserApproval(_ request: OSSystemExtensionRequest) {
        MainActor.assumeIsolated { install = .needsApproval }
    }

    nonisolated func request(_ request: OSSystemExtensionRequest, didFinishWithResult result: OSSystemExtensionRequest.Result) {
        MainActor.assumeIsolated { install = .installed }
    }

    nonisolated func request(_ request: OSSystemExtensionRequest, didFailWithError error: Error) {
        MainActor.assumeIsolated {
            Log.camera.error("Camera extension: \(error.localizedDescription, privacy: .public)")
            let code = (error as NSError).code
            let unsigned = [OSSystemExtensionError.Code.extensionNotFound.rawValue, OSSystemExtensionError.Code.missingEntitlement.rawValue,
                            OSSystemExtensionError.Code.codeSignatureInvalid.rawValue].contains(code)
            install = .failed(unsigned
                ? String(localized: "Questa build non include la webcam di sistema: serve una firma Apple Developer. Intanto usa l'anteprima.")
                : code == OSSystemExtensionError.Code.unsupportedParentBundleLocation.rawValue
                ? String(localized: "Sposta Galaxy Connect in Applicazioni per installare la fotocamera.")
                : error.localizedDescription)
        }
    }
}

/// Scales decoded frames to what the camera extensions take (1920x1080 BGRA).
final class FrameFitter {
    private let width: Int, height: Int
    private var transfer: VTPixelTransferSession?
    private var pool: CVPixelBufferPool?
    private var format: CMVideoFormatDescription?

    init(width: Int, height: Int) {
        self.width = width
        self.height = height
    }

    func fit(_ sample: CMSampleBuffer) -> CMSampleBuffer? {
        guard let image = CMSampleBufferGetImageBuffer(sample) else { return nil }
        // Camera extensions forward the presentation time as host time: stamp frames with the host clock.
        let now = CMClockGetTime(CMClockGetHostTimeClock())
        if CVPixelBufferGetWidth(image) == width, CVPixelBufferGetHeight(image) == height,
           CVPixelBufferGetPixelFormatType(image) == kCVPixelFormatType_32BGRA {
            return stamped(image, at: now)
        }
        if transfer == nil {
            VTPixelTransferSessionCreate(allocator: nil, pixelTransferSessionOut: &transfer)
            if let transfer {
                VTSessionSetProperty(transfer, key: kVTPixelTransferPropertyKey_ScalingMode, value: kVTScalingMode_Letterbox)
            }
            let attributes: [CFString: Any] = [kCVPixelBufferWidthKey: width, kCVPixelBufferHeightKey: height,
                                               kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA,
                                               kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary]
            CVPixelBufferPoolCreate(nil, nil, attributes as CFDictionary, &pool)
        }
        var output: CVPixelBuffer?
        guard let transfer, let pool, CVPixelBufferPoolCreatePixelBuffer(nil, pool, &output) == kCVReturnSuccess, let output,
              VTPixelTransferSessionTransferImage(transfer, from: image, to: output) == noErr else { return nil }
        return stamped(output, at: now)
    }

    /// The same picture again, stamped now.
    func restamp(_ image: CVPixelBuffer) -> CMSampleBuffer? {
        stamped(image, at: CMClockGetTime(CMClockGetHostTimeClock()))
    }

    private func stamped(_ image: CVPixelBuffer, at time: CMTime) -> CMSampleBuffer? {
        if format == nil || !CMVideoFormatDescriptionMatchesImageBuffer(format!, imageBuffer: image) {
            format = nil
            CMVideoFormatDescriptionCreateForImageBuffer(allocator: nil, imageBuffer: image, formatDescriptionOut: &format)
        }
        guard let format else { return nil }
        var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: 30), presentationTimeStamp: time, decodeTimeStamp: .invalid)
        var sample: CMSampleBuffer?
        CMSampleBufferCreateReadyWithImageBuffer(allocator: nil, imageBuffer: image, formatDescription: format, sampleTiming: &timing, sampleBufferOut: &sample)
        return sample
    }
}
