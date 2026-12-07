import CoreMediaIO
import CoreVideo
import Foundation
import IOKit.audio
import os

// Galaxy Connect's camera extension: a system camera ("Fotocamera Galaxy")
// whose frames come from the Galaxy Connect app. The app finds the device,
// starts its sink stream and enqueues decoded phone frames; we pass them to
// the source stream that video apps read. Without frames we show black.
//
// The app learns whether any video app is using the camera by reading the
// custom device property 'srun' ("1"/"0"), and only then wakes the phone's camera.

let log = Logger(subsystem: "io.github.mineraleyt.galaxyconnect.camera", category: "extension")

enum CameraConfig {
    static let deviceID = UUID(uuidString: "6A1C3E52-7B2F-4D8E-9C41-0D5B2E7F9A13")!
    static let sourceID = UUID(uuidString: "6A1C3E52-7B2F-4D8E-9C41-0D5B2E7F9A14")!
    static let sinkID = UUID(uuidString: "6A1C3E52-7B2F-4D8E-9C41-0D5B2E7F9A15")!
    static let width: Int32 = 1920
    static let height: Int32 = 1080
    static let fps: Int32 = 30
    static let pixelFormat = kCVPixelFormatType_32BGRA
    /// Custom property: whether a video app is reading the camera.
    static let runningProperty = CMIOExtensionProperty(rawValue: "4cc_srun_glob_0000")
}

final class GalaxyCameraStream: NSObject, CMIOExtensionStreamSource {
    private(set) var stream: CMIOExtensionStream!
    private weak var device: GalaxyCameraDevice?
    private let format: CMIOExtensionStreamFormat

    init(localizedName: String, streamID: UUID, direction: CMIOExtensionStream.Direction, format: CMIOExtensionStreamFormat, device: GalaxyCameraDevice) {
        self.format = format
        self.device = device
        super.init()
        stream = CMIOExtensionStream(localizedName: localizedName, streamID: streamID, direction: direction,
                                     clockType: .hostTime, source: self)
    }

    var formats: [CMIOExtensionStreamFormat] { [format] }

    var activeFormatIndex: Int = 0

    var availableProperties: Set<CMIOExtensionProperty> {
        [.streamActiveFormatIndex, .streamFrameDuration, .streamSinkBufferQueueSize, .streamSinkBuffersRequiredForStartup,
         .streamSinkBufferUnderrunCount, .streamSinkEndOfData]
    }

    func streamProperties(forProperties properties: Set<CMIOExtensionProperty>) throws -> CMIOExtensionStreamProperties {
        let state = CMIOExtensionStreamProperties(dictionary: [:])
        if properties.contains(.streamActiveFormatIndex) { state.activeFormatIndex = 0 }
        if properties.contains(.streamFrameDuration) { state.frameDuration = CMTime(value: 1, timescale: CameraConfig.fps) }
        if properties.contains(.streamSinkBufferQueueSize) { state.sinkBufferQueueSize = 4 }
        if properties.contains(.streamSinkBuffersRequiredForStartup) { state.sinkBuffersRequiredForStartup = 1 }
        return state
    }

    func setStreamProperties(_ streamProperties: CMIOExtensionStreamProperties) throws {
        if let index = streamProperties.activeFormatIndex { activeFormatIndex = index }
    }

    func authorizedToStartStream(for client: CMIOExtensionClient) -> Bool {
        // Only the sink needs a check: anyone may watch, but frames must come from Galaxy Connect.
        stream.direction == .source || client.signingID == "io.github.mineraleyt.galaxyconnect"
    }

    func startStream() throws {
        guard let device else { return }
        stream.direction == .source ? device.sourceStarted() : device.sinkStarted(self)
    }

    func stopStream() throws {
        guard let device else { return }
        stream.direction == .source ? device.sourceStopped() : device.sinkStopped()
    }
}

final class GalaxyCameraDevice: NSObject, CMIOExtensionDeviceSource {
    private(set) var device: CMIOExtensionDevice!
    private var source: GalaxyCameraStream!
    private var sink: GalaxyCameraStream!
    private let queue = DispatchQueue(label: "io.github.mineraleyt.galaxyconnect.camera.frames", qos: .userInteractive)
    private var sourceClients = 0
    private var sinkClient: CMIOExtensionClient?
    private var timer: DispatchSourceTimer?
    private var lastFrame = Date.distantPast
    private var blank: CVPixelBuffer?
    private var format: CMFormatDescription!

    init(localizedName: String) {
        super.init()
        device = CMIOExtensionDevice(localizedName: localizedName, deviceID: CameraConfig.deviceID, legacyDeviceID: nil, source: self)
        var description: CMFormatDescription?
        CMVideoFormatDescriptionCreate(allocator: kCFAllocatorDefault, codecType: CameraConfig.pixelFormat,
                                       width: CameraConfig.width, height: CameraConfig.height, extensions: nil, formatDescriptionOut: &description)
        format = description!
        let streamFormat = CMIOExtensionStreamFormat(formatDescription: format, maxFrameDuration: CMTime(value: 1, timescale: CameraConfig.fps),
                                                     minFrameDuration: CMTime(value: 1, timescale: CameraConfig.fps), validFrameDurations: nil)
        source = GalaxyCameraStream(localizedName: "Galaxy Camera", streamID: CameraConfig.sourceID, direction: .source, format: streamFormat, device: self)
        sink = GalaxyCameraStream(localizedName: "Galaxy Camera Input", streamID: CameraConfig.sinkID, direction: .sink, format: streamFormat, device: self)
        do {
            try device.addStream(source.stream)
            try device.addStream(sink.stream)
        } catch {
            log.error("Could not add streams: \(error.localizedDescription, privacy: .public)")
        }
        blank = Self.blackBuffer()
    }

    var availableProperties: Set<CMIOExtensionProperty> { [.deviceTransportType, .deviceModel, CameraConfig.runningProperty] }

    func deviceProperties(forProperties properties: Set<CMIOExtensionProperty>) throws -> CMIOExtensionDeviceProperties {
        let state = CMIOExtensionDeviceProperties(dictionary: [:])
        if properties.contains(.deviceTransportType) { state.transportType = kIOAudioDeviceTransportTypeWireless }
        if properties.contains(.deviceModel) { state.model = "Galaxy Connect" }
        if properties.contains(CameraConfig.runningProperty) {
            let running = queue.sync { sourceClients > 0 }
            state.setPropertyState(CMIOExtensionPropertyState<AnyObject>(value: (running ? "1" : "0") as NSString), forProperty: CameraConfig.runningProperty)
        }
        return state
    }

    func setDeviceProperties(_ deviceProperties: CMIOExtensionDeviceProperties) throws {}

    // MARK: Source (video apps)

    func sourceStarted() {
        queue.async { [self] in
            sourceClients += 1
            notifyRunning()
            guard timer == nil else { return }
            // Black frames until the phone's arrive, and if they stop.
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.schedule(deadline: .now(), repeating: 1.0 / Double(CameraConfig.fps))
            timer.setEventHandler { [weak self] in self?.tick() }
            timer.resume()
            self.timer = timer
        }
    }

    func sourceStopped() {
        queue.async { [self] in
            sourceClients = max(0, sourceClients - 1)
            notifyRunning()
            if sourceClients == 0 {
                timer?.cancel()
                timer = nil
            }
        }
    }

    private func notifyRunning() {
        let state = CMIOExtensionPropertyState<AnyObject>(value: (sourceClients > 0 ? "1" : "0") as NSString)
        device.notifyPropertiesChanged([CameraConfig.runningProperty: state])
    }

    private func tick() {
        guard Date().timeIntervalSince(lastFrame) > 0.5, let blank else { return }
        send(blank)
    }

    private func send(_ image: CVPixelBuffer) {
        var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: CameraConfig.fps),
                                        presentationTimeStamp: CMClockGetTime(CMClockGetHostTimeClock()), decodeTimeStamp: .invalid)
        var sample: CMSampleBuffer?
        guard CMSampleBufferCreateReadyWithImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: image, formatDescription: format,
                                                       sampleTiming: &timing, sampleBufferOut: &sample) == noErr, let sample else { return }
        source.stream.send(sample, discontinuity: [], hostTimeInNanoseconds: UInt64(timing.presentationTimeStamp.seconds * Double(NSEC_PER_SEC)))
    }

    // MARK: Sink (Galaxy Connect)

    func sinkStarted(_ stream: GalaxyCameraStream) {
        queue.async { [self] in
            guard let client = stream.stream.streamingClients.first else { return }
            sinkClient = client
            consume(from: client)
        }
    }

    func sinkStopped() {
        queue.async { [self] in sinkClient = nil }
    }

    private func consume(from client: CMIOExtensionClient) {
        sink.stream.consumeSampleBuffer(from: client) { [weak self] buffer, sequence, _, _, error in
            guard let self else { return }
            self.queue.async {
                guard self.sinkClient != nil else { return }
                if let buffer, let image = CMSampleBufferGetImageBuffer(buffer) {
                    self.lastFrame = Date()
                    if self.sourceClients > 0, CVPixelBufferGetWidth(image) == Int(CameraConfig.width),
                       CVPixelBufferGetHeight(image) == Int(CameraConfig.height) {
                        self.send(image)
                    }
                    let output = CMIOExtensionScheduledOutput(sequenceNumber: sequence,
                                                              hostTimeInNanoseconds: UInt64(CMClockGetTime(CMClockGetHostTimeClock()).seconds * Double(NSEC_PER_SEC)))
                    self.sink.stream.notifyScheduledOutputChanged(output)
                } else if error != nil {
                    // No buffer yet: try again shortly.
                    self.queue.asyncAfter(deadline: .now() + 0.01) { self.consume(from: client) }
                    return
                }
                self.consume(from: client)
            }
        }
    }

    private static func blackBuffer() -> CVPixelBuffer? {
        var buffer: CVPixelBuffer?
        let attributes: [CFString: Any] = [kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary]
        guard CVPixelBufferCreate(kCFAllocatorDefault, Int(CameraConfig.width), Int(CameraConfig.height), CameraConfig.pixelFormat,
                                  attributes as CFDictionary, &buffer) == kCVReturnSuccess, let buffer else { return nil }
        CVPixelBufferLockBaseAddress(buffer, [])
        // Opaque black (B, G, R = 0, alpha 255).
        if let base = CVPixelBufferGetBaseAddress(buffer) {
            let bytes = CVPixelBufferGetBytesPerRow(buffer) * Int(CameraConfig.height)
            memset(base, 0, bytes)
            let pixels = base.assumingMemoryBound(to: UInt32.self)
            for i in 0..<(bytes / 4) { pixels[i] = UInt32(0xFF00_0000).littleEndian }
        }
        CVPixelBufferUnlockBaseAddress(buffer, [])
        return buffer
    }
}

final class GalaxyCameraProvider: NSObject, CMIOExtensionProviderSource {
    private(set) var provider: CMIOExtensionProvider!
    private var device: GalaxyCameraDevice!

    init(clientQueue: DispatchQueue?) {
        super.init()
        provider = CMIOExtensionProvider(source: self, clientQueue: clientQueue)
        device = GalaxyCameraDevice(localizedName: "Fotocamera Galaxy")
        do {
            try provider.addDevice(device.device)
        } catch {
            log.error("Could not add the camera: \(error.localizedDescription, privacy: .public)")
        }
    }

    func connect(to client: CMIOExtensionClient) throws {}
    func disconnect(from client: CMIOExtensionClient) {}

    var availableProperties: Set<CMIOExtensionProperty> { [.providerManufacturer] }

    func providerProperties(forProperties properties: Set<CMIOExtensionProperty>) throws -> CMIOExtensionProviderProperties {
        let state = CMIOExtensionProviderProperties(dictionary: [:])
        if properties.contains(.providerManufacturer) { state.manufacturer = "Galaxy Connect" }
        return state
    }

    func setProviderProperties(_ providerProperties: CMIOExtensionProviderProperties) throws {}
}

let providerSource = GalaxyCameraProvider(clientQueue: nil)
CMIOExtensionProvider.startService(provider: providerSource.provider)
CFRunLoopRun()
