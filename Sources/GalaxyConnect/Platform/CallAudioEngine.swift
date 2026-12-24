import AVFoundation
import GalaxyCore

/// Converts the microphone signal to 16 kHz mono Int16. Channel 0 is taken explicitly before
/// resampling: AVAudioConverter's own multichannel-to-mono path fails silently for some layouts
/// (VoiceProcessingIO exposes extra raw microphone and reference channels).
final class CaptureConverter {
    private let target = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16_000, channels: 1, interleaved: true)!
    private var converter: AVAudioConverter?
    private var rate: Double = 0

    func convert(_ input: AVAudioPCMBuffer) throws -> AVAudioPCMBuffer {
        let frames = Int(input.frameLength), inputRate = input.format.sampleRate
        guard frames > 0, frames <= 65_536, (8_000...192_000).contains(inputRate),
              (1...32).contains(input.format.channelCount) else {
            throw GalaxyError.malformed(String(localized: "Formato di acquisizione del microfono non valido."))
        }
        guard let mono = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: inputRate, channels: 1, interleaved: false),
              let source = AVAudioPCMBuffer(pcmFormat: mono, frameCapacity: input.frameLength),
              let destination = source.floatChannelData?[0] else {
            throw GalaxyError.malformed(String(localized: "Impossibile preparare il buffer di conversione del microfono."))
        }
        if converter == nil || rate != inputRate {
            converter = AVAudioConverter(from: mono, to: target)
            rate = inputRate
        }
        guard let converter else { throw GalaxyError.malformed(String(localized: "Impossibile avviare la conversione del microfono.")) }
        let stride = input.stride
        if let samples = input.floatChannelData {
            for i in 0..<frames { destination[i] = samples[0][i * stride] }
        } else if let samples = input.int16ChannelData {
            for i in 0..<frames { destination[i] = Float(samples[0][i * stride]) / 32_768 }
        } else if let samples = input.int32ChannelData {
            for i in 0..<frames { destination[i] = Float(samples[0][i * stride]) / 2_147_483_648 }
        } else {
            throw GalaxyError.malformed(String(localized: "Formato dei campioni del microfono non supportato."))
        }
        source.frameLength = input.frameLength
        let capacity = AVAudioFrameCount(Double(frames) * 16_000 / inputRate) + 64
        guard let output = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: capacity) else {
            throw GalaxyError.malformed(String(localized: "Impossibile preparare il buffer del microfono convertito."))
        }
        var fed = false
        var error: NSError?
        let status = converter.convert(to: output, error: &error) { _, state in
            if fed { state.pointee = .noDataNow; return nil }
            fed = true
            state.pointee = .haveData
            return source
        }
        if let error { throw error }
        guard status != .error else { throw GalaxyError.malformed(String(localized: "Conversione del microfono non riuscita.")) }
        return output
    }
}

/// Microphone and speaker through AVAudioEngine, as 16 kHz mono Int16 rings for the media session.
/// - Microphone permission is requested only by `requestMicrophone()`, which the call controller
///   calls when a call starts, never at launch.
/// - Capture converts the tapped PCM in memory; playback is an AVAudioSourceNode that only copies
///   from a preallocated ring with a try-lock, so the audio thread never allocates or waits.
/// - Route and configuration changes rebuild the engine.
final class CallAudioEngine: CallAudioIO, @unchecked Sendable {
    let capture = PCMRing(capacity: 8_000)   // 0.5 s
    let playback = PCMRing(capacity: 8_000)
    private var engine = AVAudioEngine()
    private var source: AVAudioSourceNode?
    private var observer: NSObjectProtocol?
    private var running = false
    /// Whether echo cancellation is active for the current call.
    private(set) var voiceProcessing = false
    private let scratch = UnsafeMutablePointer<Int16>.allocate(capacity: 8_192)
    private let counterLock = NSLock()
    private var tapCalls = 0, framesOut = 0, convertErrors = 0
    private var inputDescription = "none"

    deinit { scratch.deallocate() }

    static func requestMicrophone() async -> Bool {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: return true
        case .notDetermined: return await AVCaptureDevice.requestAccess(for: .audio)
        default: return false
        }
    }

    var diagnostics: String {
        counterLock.lock(); defer { counterLock.unlock() }
        return "audio[vp=\(voiceProcessing) in=\(inputDescription) tapCalls=\(tapCalls) out16k=\(framesOut) convErr=\(convertErrors) capOverflow=\(capture.overflowed) playBusy=\(playback.contended)]"
    }

    func start() throws {
        guard !running else { return }
        guard AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else {
            throw GalaxyError.rejected(String(localized: "Galaxy Connect non ha il permesso di usare il microfono."))
        }
        try startFreshEngine()
        running = true
    }

    /// Builds the graph on the current, unused engine. Voice processing gives echo cancellation, but
    /// its I/O unit fails to initialize (-10875) on some device combinations, such as a separate
    /// Bluetooth output. Then the audio continues on another fresh engine without it.
    private func startFreshEngine() throws {
        do {
            try startEngine(voiceProcessing: true)
        } catch {
            Log.calls.info("Call audio continues without voice processing: \(LoggableError.describe(error), privacy: .public)")
            teardown()
            engine = AVAudioEngine()
            try startEngine(voiceProcessing: false)
        }
        observeConfigurationChanges()
    }

    /// The notification is tied to one engine instance, so this runs again whenever the engine is
    /// replaced.
    private func observeConfigurationChanges() {
        if let observer { NotificationCenter.default.removeObserver(observer) }
        observer = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main) { [weak self] _ in
            self?.routeChanged()
        }
    }

    private func startEngine(voiceProcessing: Bool) throws {
        if voiceProcessing { try engine.inputNode.setVoiceProcessingEnabled(true) }
        self.voiceProcessing = voiceProcessing
        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)!
        let ring = playback, scratch = self.scratch
        let node = AVAudioSourceNode(format: format) { _, _, frames, list in
            let buffers = UnsafeMutableAudioBufferListPointer(list)
            guard let out = buffers.first?.mData?.assumingMemoryBound(to: Float.self) else { return noErr }
            let count = min(Int(frames), 8_192)
            // Never wait on the render thread: a busy ring (media queue writing, stop, diagnostics) plays
            // silence for this buffer, and the samples stay for the next one.
            let got = ring.tryRead(into: UnsafeMutableBufferPointer(start: scratch, count: count)) ?? 0
            for i in 0..<got { out[i] = Float(scratch[i]) / 32_768 }
            for i in got..<Int(frames) { out[i] = 0 }
            return noErr
        }
        source = node
        engine.attach(node)
        engine.connect(node, to: engine.mainMixerNode, format: format)
        // VoiceProcessingIO exposes extra raw channels. Ask only for its processed mono stream and
        // use the same client format on the output side.
        if voiceProcessing { engine.connect(engine.mainMixerNode, to: engine.outputNode, format: captureFormat) }
        installTap()
        engine.prepare()
        try engine.start()
    }

    private var captureFormat: AVAudioFormat {
        if voiceProcessing {
            let rate = engine.outputNode.outputFormat(forBus: 0).sampleRate
            if rate > 0, let mono = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate, channels: 1, interleaved: false) {
                return mono
            }
        }
        return engine.inputNode.outputFormat(forBus: 0)
    }

    private func installTap() {
        let input = engine.inputNode
        input.removeTap(onBus: 0)
        let format = captureFormat
        counterLock.lock()
        inputDescription = "\(Int(format.sampleRate))Hz/\(format.channelCount)ch"
        counterLock.unlock()
        guard format.sampleRate > 0, format.channelCount > 0 else { return }
        // Each tap owns its converter: the tap block runs on the audio thread, so it must not read
        // state that the main thread replaces on a route change.
        let converter = CaptureConverter(), ring = capture
        input.installTap(onBus: 0, bufferSize: 1_024, format: format) { [weak self] buffer, _ in
            guard let self, buffer.frameLength > 0 else { return }
            self.counterLock.lock(); self.tapCalls += 1; self.counterLock.unlock()
            guard let out = try? converter.convert(buffer) else {
                self.counterLock.lock(); self.convertErrors += 1; self.counterLock.unlock()
                return
            }
            if let data = out.int16ChannelData?[0], out.frameLength > 0 {
                ring.write(UnsafeBufferPointer(start: data, count: Int(out.frameLength)))
                self.counterLock.lock(); self.framesOut += Int(out.frameLength); self.counterLock.unlock()
            }
        }
    }

    /// A device change rebuilds the engine rather than restarting it. The old engine keeps stale
    /// formats: a tap reinstalled at the previous device's rate (16 kHz from a Bluetooth headset)
    /// gets no buffers from the new 48 kHz microphone. The fresh engine runs without voice
    /// processing for the rest of the call: the new device combination may reject it (-10875), and
    /// when it accepts it, enabling it reconfigures the device and posts another configuration
    /// change, so the engine would be rebuilt in a loop.
    private func routeChanged() {
        guard running else { return }
        teardown()
        engine = AVAudioEngine()
        observeConfigurationChanges()
        do {
            try startEngine(voiceProcessing: false)
            // Nothing played during the rebuild while the call went on: without this, what piled up
            // would keep the other person that much behind until the end of the call.
            playback.clear()
            Log.calls.info("Call audio rebuilt without voice processing after a route change")
        } catch {
            Log.calls.error("Call audio restart after a route change failed, the call has no audio: \(LoggableError.describe(error), privacy: .public)")
        }
    }

    private func teardown() {
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        if let source { engine.detach(source) }
        source = nil
    }

    func stop() {
        guard running else { return }
        running = false
        if let observer { NotificationCenter.default.removeObserver(observer) }
        observer = nil
        teardown()
        capture.clear()
        playback.clear()
    }
}
