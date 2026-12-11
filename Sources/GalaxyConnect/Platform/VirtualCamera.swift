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
    /// Same as CameraConfig.deviceID in the extension.
    static let deviceUID = "6A1C3E52-7B2F-4D8E-9C41-0D5B2E7F9A13"
    /// OBS Studio's camera extension device (plugins/mac-virtualcam).
    static let obsDeviceUID = "7626645E-4425-469E-9D8B-97E0FA59AC75"
    /// Both extensions take 1920x1080 BGRA.
    static let width = 1920, height = 1080

    enum Target: Equatable {
        case galaxy
        case obs

        var name: String { self == .galaxy ? "Galaxy Camera" : "OBS Virtual Camera" }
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
    /// Called when video apps start (or, with our extension, stop) using the camera.
    var onInUse: ((Bool) -> Void)?

    private(set) var target: Target?
    private var device: CMIOObjectID = 0
    private var sink: CMIOStreamID = 0
    private var queue: CMSimpleQueue?
    private var poll: Timer?
    private var inUse = false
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
    var available: Target? {
        if findDevice(uid: Self.deviceUID) != nil { return .galaxy }
        if findDevice(uid: Self.obsDeviceUID) != nil { return .obs }
        return nil
    }

    func activate() {
        guard Bundle.main.bundleURL.pathExtension == "app" else { install = .failed(String(localized: "Avvia Galaxy Connect come app.")); return }
        install = .installing
        let request = OSSystemExtensionRequest.activationRequest(forExtensionWithIdentifier: Self.extensionID, queue: .main)
        request.delegate = self
        OSSystemExtensionManager.shared.submitRequest(request)
    }

    /// Picks the camera, starts feeding it and watches whether apps use it.
    /// False when there is none or its sink did not start; the next call tries again.
    func connect() -> Bool {
        if target != nil { return true }
        let candidates: [(Target, String)] = [(.galaxy, Self.deviceUID), (.obs, Self.obsDeviceUID)]
        // Ours excludes the sink from 'srun'; OBS streams as long as Camera share is on.
        guard let target = candidates.first(where: { candidate, uid in
            guard let device = findDevice(uid: uid), let sink = sinkStream(of: device) else { return false }
            Log.camera.info("Virtual camera: \(candidate.name, privacy: .public)")
            return startSink(sink, of: device)
        })?.0 else { return false }
        self.target = target
        poll = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.checkInUse() }
        }
        checkInUse()
        return true
    }

    func disconnect() {
        poll?.invalidate()
        poll = nil
        stopSink()
        target = nil
        if inUse { inUse = false; onInUse?(false) }
    }

    /// Hands a decoded frame to the camera (scaled to 1920x1080 if needed); dropped when the queue is full.
    func send(_ sample: CMSampleBuffer) {
        guard queue != nil, let fitted = fitter.fit(sample) else { return }
        lastImage = CMSampleBufferGetImageBuffer(fitted)
        lastFresh = Date()
        enqueue(fitted)
    }

    private func enqueue(_ sample: CMSampleBuffer) {
        guard let queue, CMSimpleQueueGetCount(queue) < CMSimpleQueueGetCapacity(queue) else { return }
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

    /// Opens the sink's buffer queue and starts the stream. On success the
    /// camera keeps `device` and `sink`; on failure nothing is kept.
    private func startSink(_ sink: CMIOStreamID, of device: CMIOObjectID) -> Bool {
        guard queue == nil else { return true }
        var unmanaged: Unmanaged<CMSimpleQueue>?
        let status = CMIOStreamCopyBufferQueue(sink, { _, _, _ in }, nil, &unmanaged)
        guard status == noErr, let queue = unmanaged?.takeRetainedValue() else {
            Log.camera.error("Virtual camera: no sink queue (\(status, privacy: .public))")
            return false
        }
        let started = CMIODeviceStartStream(device, sink)
        guard started == noErr else {
            Log.camera.error("Virtual camera: sink did not start (\(started, privacy: .public))")
            return false
        }
        self.device = device
        self.sink = sink
        self.queue = queue
        repeater = Timer.scheduledTimer(withTimeInterval: 1.0 / 30, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.repeatLastFrame() }
        }
        return true
    }

    private func stopSink() {
        guard queue != nil else { return }
        repeater?.invalidate()
        repeater = nil
        lastImage = nil
        CMIODeviceStopStream(device, sink)
        queue = nil
        device = 0
        sink = 0
    }

    private func checkInUse() {
        let now: Bool
        switch target {
        case .galaxy: now = readRunning()
        case .obs:
            // Our own sink makes the camera "running" for CoreMediaIO, so OBS gives no usable signal.
            return
        case nil: return
        }
        guard now != inUse else { return }
        inUse = now
        Log.camera.info("Virtual camera in use: \(now, privacy: .public)")
        onInUse?(now)
    }

    // MARK: CoreMediaIO lookups

    private func findDevice(uid wanted: String) -> CMIOObjectID? {
        var address = CMIOObjectPropertyAddress(mSelector: CMIOObjectPropertySelector(kCMIOHardwarePropertyDevices),
                                                mScope: CMIOObjectPropertyScope(kCMIOObjectPropertyScopeGlobal),
                                                mElement: CMIOObjectPropertyElement(kCMIOObjectPropertyElementMain))
        var size: UInt32 = 0
        guard CMIOObjectGetPropertyDataSize(CMIOObjectID(kCMIOObjectSystemObject), &address, 0, nil, &size) == noErr, size > 0 else { return nil }
        var devices = [CMIOObjectID](repeating: 0, count: Int(size) / MemoryLayout<CMIOObjectID>.size)
        var used: UInt32 = 0
        guard CMIOObjectGetPropertyData(CMIOObjectID(kCMIOObjectSystemObject), &address, 0, nil, size, &used, &devices) == noErr else { return nil }
        return devices.first { uid(of: $0) == wanted }
    }

    private func uid(of device: CMIOObjectID) -> String? {
        var address = CMIOObjectPropertyAddress(mSelector: CMIOObjectPropertySelector(kCMIODevicePropertyDeviceUID),
                                                mScope: CMIOObjectPropertyScope(kCMIOObjectPropertyScopeGlobal),
                                                mElement: CMIOObjectPropertyElement(kCMIOObjectPropertyElementMain))
        var value: Unmanaged<CFString>?
        var used: UInt32 = 0
        let status = withUnsafeMutablePointer(to: &value) {
            CMIOObjectGetPropertyData(device, &address, 0, nil, UInt32(MemoryLayout<Unmanaged<CFString>?>.size), &used, $0)
        }
        guard status == noErr, let value else { return nil }
        return value.takeRetainedValue() as String
    }

    /// The extension's sink: CoreMediaIO reports it with direction 0 (the source has 1).
    private func sinkStream(of device: CMIOObjectID) -> CMIOStreamID? {
        var address = CMIOObjectPropertyAddress(mSelector: CMIOObjectPropertySelector(kCMIODevicePropertyStreams),
                                                mScope: CMIOObjectPropertyScope(kCMIOObjectPropertyScopeGlobal),
                                                mElement: CMIOObjectPropertyElement(kCMIOObjectPropertyElementMain))
        var size: UInt32 = 0
        guard CMIOObjectGetPropertyDataSize(device, &address, 0, nil, &size) == noErr, size > 0 else { return nil }
        var streams = [CMIOStreamID](repeating: 0, count: Int(size) / MemoryLayout<CMIOStreamID>.size)
        var used: UInt32 = 0
        guard CMIOObjectGetPropertyData(device, &address, 0, nil, size, &used, &streams) == noErr else { return nil }
        let input = streams.first { stream in
            var direction: UInt32 = 0
            var directionAddress = CMIOObjectPropertyAddress(mSelector: CMIOObjectPropertySelector(kCMIOStreamPropertyDirection),
                                                             mScope: CMIOObjectPropertyScope(kCMIOObjectPropertyScopeGlobal),
                                                             mElement: CMIOObjectPropertyElement(kCMIOObjectPropertyElementMain))
            var got: UInt32 = 0
            return CMIOObjectGetPropertyData(stream, &directionAddress, 0, nil, 4, &got, &direction) == noErr && direction == 0
        }
        return input
    }

    /// The extension's 'srun' property: "1" while a video app reads the camera.
    private func readRunning() -> Bool {
        guard device != 0 else { return false }
        var address = CMIOObjectPropertyAddress(mSelector: CMIOObjectPropertySelector(0x7372_756E),  // 'srun'
                                                mScope: CMIOObjectPropertyScope(kCMIOObjectPropertyScopeGlobal),
                                                mElement: CMIOObjectPropertyElement(kCMIOObjectPropertyElementMain))
        guard CMIOObjectHasProperty(device, &address) else { return false }
        var value: Unmanaged<CFString>?
        var used: UInt32 = 0
        let status = withUnsafeMutablePointer(to: &value) {
            CMIOObjectGetPropertyData(device, &address, 0, nil, UInt32(MemoryLayout<Unmanaged<CFString>?>.size), &used, $0)
        }
        guard status == noErr, let value else { return false }
        return (value.takeRetainedValue() as String) == "1"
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
