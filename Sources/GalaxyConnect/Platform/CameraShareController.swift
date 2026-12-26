import AppKit
import CoreMedia
import Network
import os
import VideoToolbox
import GalaxyCore

/// Camera Share: the phone's camera streamed to this Mac (SDK app 6, then
/// RTSP + H.264 over RTP/UDP). Decoded frames go to `onFrame` (preview window
/// and, when installed, the system camera extension).
@MainActor
final class CameraShareController {
    enum State: Equatable {
        case off
        case connecting
        /// Session up, camera idle.
        case ready
        case starting
        case streaming
        case failed(String)
    }

    var onState: ((State) -> Void)?
    private(set) var state: State = .off { didSet { if state != oldValue { onState?(state) } } }
    /// Decoded frames, delivered on the main queue.
    var onFrame: ((CMSampleBuffer) -> Void)?
    var video = CameraShare.VideoConfig()

    private var connection: FeatureConnection?
    private var wantsStream = false
    private var stream: CameraStream?
    private var rtsp: RTSPClient?
    /// Bumped by every `connect` and `disconnect`: a start that the phone
    /// answers after the camera was turned off here is dropped.
    private var attempt = 0
    /// Bumped whenever a stream is torn down: the frames it was still decoding
    /// come out later, and must not pass for the next stream's.
    private var streamAttempt = 0

    func connect(using phone: PhoneConnection) {
        connect { try await phone.startFeature(appID: CameraShare.appID) }
    }

    /// `startFeature` asks the phone for its endpoint; the tests give their own.
    func connect(startFeature: @escaping () async throws -> (ip: String, port: UInt16, keys: [Data])) {
        guard connection == nil else { return }
        state = .connecting
        attempt += 1
        let current = attempt
        Task { [self] in
            do {
                let (ip, port, keys) = try await startFeature()
                guard attempt == current else {
                    Log.camera.info("Camera share: start answered after it was cancelled, dropped")
                    return
                }
                let connection = FeatureConnection(ip: ip, port: port, keys: keys)
                connection.onReady = { [weak self, weak connection] in
                    guard let self, self.owns(connection) else { return }
                    Log.camera.info("Camera share session ready")
                    self.state = .ready
                    if self.wantsStream { self.requestStream() }
                }
                connection.onData = { [weak self, weak connection] data in
                    guard let self, self.owns(connection) else { return }
                    self.receive(data)
                }
                connection.onStreamCommand = { [weak self, weak connection] data in
                    guard let self, self.owns(connection) else { return }
                    self.receiveStreamCommand(data, from: ip)
                }
                connection.onClose = { [weak self, weak connection] reason in
                    guard let self, self.owns(connection) else { return }
                    Log.camera.info("Camera share session closed: \(reason, privacy: .public)")
                    self.teardownStream()
                    self.connection = nil
                    self.state = self.state == .off ? .off : .failed(reason)
                }
                self.connection = connection
                connection.start()
            } catch {
                guard attempt == current else { return }
                state = .failed(String(describing: error))
            }
        }
    }

    /// Whether `connection` is still the controller's, not one replaced or closed since.
    private func owns(_ connection: FeatureConnection?) -> Bool {
        connection != nil && connection === self.connection
    }

    /// Ask the phone to start its camera (an app opened the webcam, or the preview).
    func startStreaming() {
        wantsStream = true
        if state == .ready || state.isFailedWithSession(connection) { requestStream() }
    }

    func stopStreaming() {
        wantsStream = false
        guard stream != nil || state == .starting || state == .streaming else { return }
        connection?.send(CameraShare.stopStreaming)
        teardownStream()
        if connection != nil { state = .ready }
    }

    func disconnect() {
        attempt += 1
        wantsStream = false
        if stream != nil { connection?.send(CameraShare.stopStreaming) }
        teardownStream()
        state = .off
        connection?.close()
        connection = nil
    }

    var isConnected: Bool { connection != nil }

    private func requestStream() {
        guard let connection else { return }
        state = .starting
        Log.camera.info("Camera share: MediaConfig \(self.video.resolution, privacy: .public) \(self.video.lens.rawValue, privacy: .public)")
        connection.send(CameraShare.mediaConfig(video))
    }

    private func receive(_ data: Data) {
        guard let message = CameraShare.message(data) else {
            Log.camera.info("Camera share RX: unreadable \(data.count, privacy: .public) bytes")
            return
        }
        if case .battery = message {} else { Log.camera.info("Camera share RX: \(String(describing: message), privacy: .public)") }
        switch message {
        case .mediaConfig(let error):
            guard state == .starting else { return }
            guard error == 0 else { state = .failed(String(localized: "Il telefono ha rifiutato la configurazione video.")); return }
            connection?.send(CameraShare.startStreaming(name: MacName.current, lens: video.lens))
        case .disconnect:
            teardownStream()
            state = .ready
            wantsStream = false // the phone gave its camera to something else; ask again later
        case .unable(let reason):
            teardownStream()
            state = .failed(reason == "Flip_Closed" ? String(localized: "Apri il telefono per usarne la fotocamera.")
                                                    : String(localized: "La fotocamera del telefono non è disponibile."))
        default:
            break
        }
    }

    private func receiveStreamCommand(_ data: Data, from phoneIP: String) {
        let text = String(decoding: data.prefix(400), as: UTF8.self)
        Log.camera.info("Camera share stream command: \(text, privacy: .public)")
        switch CameraShare.streamCommand(data) {
        case .streamInfo(let info):
            guard wantsStream else { return }
            guard info.secure == 0 else {
                state = .failed(String(localized: "Il telefono chiede un flusso cifrato (SRTP), non ancora supportato."))
                return
            }
            play(host: phoneIP, port: info.port)
        case .clientInfoRequest:
            connection?.send(CameraShare.clientInfo(), type: FeatureProtocol.streamCommandType)
        case .serverStopped:
            teardownStream()
            if connection != nil { state = .ready }
        default:
            break
        }
    }

    private func play(host: String, port: UInt16) {
        teardownStream()
        let current = streamAttempt
        do {
            let stream = try CameraStream(phoneIP: host) { [weak self] sample in
                // Handed straight to the main queue and never touched again here.
                nonisolated(unsafe) let sample = sample
                DispatchQueue.main.async {
                    guard let self, self.streamAttempt == current else { return }
                    if self.state == .starting { self.state = .streaming }
                    self.onFrame?(sample)
                }
            }
            self.stream = stream
            let client = RTSPClient(host: host, port: port)
            rtsp = client
            Task {
                // stopStreaming, disconnect or a newer play may have torn this
                // client down meanwhile (teardownStream already closed it and
                // its stream): then the state and the current stream are not ours.
                do {
                    let sdp = try await client.describe()
                    guard self.rtsp === client else { return }
                    stream.configure(sdp: sdp)
                    let rtcp = try await client.setup(rtpPort: stream.rtpPort, rtcpPort: stream.rtcpPort)
                    guard self.rtsp === client else { return }
                    if let rtcp, rtcp > 0 { stream.sendReports(to: host, port: rtcp) }
                    try await client.play()
                    guard self.rtsp === client else { return }
                    Log.camera.info("Camera share: RTSP playing")
                } catch {
                    guard self.rtsp === client else {
                        Log.camera.info("Camera share RTSP: stale attempt ended (\(LoggableError.describe(error), privacy: .public))")
                        return
                    }
                    Log.camera.error("Camera share RTSP: \(LoggableError.describe(error), privacy: .public)")
                    self.teardownStream()
                    self.state = .failed(String(describing: error))
                }
            }
        } catch {
            state = .failed(String(describing: error))
        }
    }

    private func teardownStream() {
        streamAttempt += 1
        rtsp?.close()
        rtsp = nil
        stream?.close()
        stream = nil
    }
}

private extension CameraShareController.State {
    func isFailedWithSession(_ connection: FeatureConnection?) -> Bool {
        if case .failed = self { return connection != nil }
        return false
    }
}

extension Log {
    static let camera = Logger(subsystem: "io.github.mineraleyt.galaxyconnect", category: "camera")
}

// MARK: - RTSP client

/// Sequential RTSP over TCP to the phone's "MCF RTSP SERVER".
@MainActor
final class RTSPClient {
    private let connection: NWConnection
    private let base: String
    private var cseq = 1
    private var session: String?
    private var buffer = Data()
    private var waiter: CheckedContinuation<RTSPResponse, Error>?
    private var ready: CheckedContinuation<Void, Error>?

    init(host: String, port: UInt16) {
        connection = NWConnection(host: NWEndpoint.Host(host), port: NWEndpoint.Port(rawValue: port)!, using: .tcp)
        base = "rtsp://\(host):\(port)/"
    }

    func describe() async throws -> H264SDP {
        try await open()
        _ = try await send("OPTIONS", base)
        let response = try await send("DESCRIBE", base, [("Accept", "application/sdp")])
        guard let sdp = H264SDP(response.body) else { throw GalaxyError.malformed(String(localized: "Il telefono non ha descritto il video.")) }
        if sdp.secure { throw GalaxyError.rejected(String(localized: "Flusso cifrato (SRTP) non supportato.")) }
        return sdp
    }

    /// Returns the phone's RTCP port, where it reads our receiver reports.
    func setup(rtpPort: UInt16, rtcpPort: UInt16) async throws -> UInt16? {
        let response = try await send("SETUP", base + "trackID=1", [("Transport", "RTP/AVP;unicast;client_port=\(rtpPort)-\(rtcpPort)")])
        session = response.session
        return response.serverPorts?.rtcp
    }

    func play() async throws {
        _ = try await send("PLAY", base, session.map { [("Session", $0)] } ?? [])
    }

    func close() {
        if let session {
            let request = RTSPMessage.request("TEARDOWN", base, cseq: cseq, headers: [("Session", session)])
            connection.send(content: request.encoded, completion: .contentProcessed { [connection] _ in connection.cancel() })
        } else {
            connection.cancel()
        }
        fail(GalaxyError.rejected(String(localized: "RTSP chiuso.")))
    }

    private func open() async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            ready = continuation
            connection.stateUpdateHandler = { [weak self] state in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    switch state {
                    case .ready:
                        self.ready?.resume()
                        self.ready = nil
                        self.receive()
                    case .failed(let error), .waiting(let error):
                        self.fail(GalaxyError.rejected("RTSP: \(error)"))
                    default: break
                    }
                }
            }
            connection.start(queue: .main)
        }
    }

    private func send(_ method: String, _ url: String, _ headers: [(String, String)] = []) async throws -> RTSPResponse {
        let request = RTSPMessage.request(method, url, cseq: cseq, headers: headers)
        cseq += 1
        // Times out this request only: cancelled as soon as it is answered,
        // so it cannot fail a later request still waiting for its reply.
        let timeout = Task.after(.seconds(10)) { [weak self] in
            self?.fail(GalaxyError.rejected(String(localized: "Il telefono non risponde a \(method).")))
        }
        defer { timeout.cancel() }
        let response = try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<RTSPResponse, Error>) in
            waiter = continuation
            connection.send(content: request.encoded, completion: .contentProcessed { _ in })
        }
        Log.camera.info("RTSP \(method, privacy: .public): \(response.status, privacy: .public)")
        guard response.status == 200 else { throw GalaxyError.rejected("RTSP \(method): \(response.status)") }
        return response
    }

    private func receive() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, done, error in
            MainActor.assumeIsolated {
                guard let self else { return }
                if let data { self.buffer += data }
                do {
                    while let response = try RTSPResponse.take(from: &self.buffer) {
                        self.waiter?.resume(returning: response)
                        self.waiter = nil
                    }
                } catch {
                    self.fail(error)
                    return
                }
                if done || error != nil { self.fail(GalaxyError.rejected(String(localized: "Il telefono ha chiuso RTSP."))) } else { self.receive() }
            }
        }
    }

    private func fail(_ error: Error) {
        ready?.resume(throwing: error)
        ready = nil
        waiter?.resume(throwing: error)
        waiter = nil
    }
}

// MARK: - RTP receive and decode

/// UDP ports for RTP/RTCP, H.264 reassembly and VideoToolbox decoding, all on one queue.
final class CameraStream: @unchecked Sendable {
    let rtpPort: UInt16
    let rtcpPort: UInt16
    private let queue = DispatchQueue(label: "io.github.mineraleyt.galaxyconnect.camera", qos: .userInteractive)
    /// Decoding runs apart from the socket so keyframe bursts are not dropped meanwhile.
    private let decodeQueue = DispatchQueue(label: "io.github.mineraleyt.galaxyconnect.camera.decode", qos: .userInteractive)
    private let rtp: UDPSocket
    private let rtcp: UDPSocket
    /// The only address RTP is taken from: the client port travels in clear in
    /// the RTSP SETUP, so anyone on the network could otherwise feed the decoder.
    private let phoneIP: String
    private var foreignPackets = 0
    private let decoder: H264Decoder
    private var reorder = RTPReorderBuffer()
    private var depacketizer = H264Depacketizer()
    private var payloadType: UInt8 = 96
    private var packets = 0
    private var units = 0, incomplete = 0, keyframes = 0
    private var lastStats = Date()
    private var loss = RTPLossCounter()
    private var reportTimer: DispatchSourceTimer?
    private let ssrc = UInt32.random(in: 1...UInt32.max)
    private let clock = ContinuousClock()
    private let start: ContinuousClock.Instant
    /// Where the phone reads RTCP (receiver reports, keyframe requests).
    private var feedback: (host: String, port: UInt16)?
    private var keyframeWanted: ContinuousClock.Instant?
    private var lastKeyframeRequest: ContinuousClock.Instant?
    private var firSequence: UInt8 = 0
    private var keyframeRequests = 0
    private var recoveries: [Duration] = []

    init(phoneIP: String, onFrame: @escaping @Sendable (CMSampleBuffer) -> Void) throws {
        self.phoneIP = phoneIP
        rtp = try UDPSocket(queue: queue)
        rtcp = try UDPSocket(queue: queue)
        let granted = rtp.setReceiveBuffer(6 << 20)
        Log.camera.info("Camera share: UDP receive buffer \(granted, privacy: .public) bytes")
        rtpPort = rtp.port
        rtcpPort = rtcp.port
        start = clock.now
        decoder = H264Decoder(queue: decodeQueue, onFrame: onFrame)
        decoder.onKeyframeNeeded = { [weak self] in
            guard let self else { return }
            self.queue.async { self.requestKeyframe() }
        }
        rtp.startReceiving { [weak self] data, ip, _ in self?.receive(data, from: ip) }
        rtcp.startReceiving { _, _, _ in }
    }

    func configure(sdp: H264SDP) {
        queue.async { [self] in
            payloadType = sdp.payloadType
            let sets = sdp.parameterSets, decoder = decoder
            decodeQueue.async { decoder.fallbackParameterSets = sets }
        }
    }

    private func receive(_ data: Data, from ip: String) {
        guard ip == phoneIP else {
            foreignPackets += 1
            if foreignPackets == 1 { Log.camera.info("Camera share: dropped RTP from another address") }
            return
        }
        guard let packet = try? RTPPacket(packet: data), packet.payloadType == payloadType else { return }
        packets += 1
        if packets == 1 { Log.camera.info("Camera share: first RTP packet") }
        loss.record(sequence: packet.sequence, ssrc: packet.ssrc)
        let now = (clock.now - start) / .seconds(1)
        for ordered in reorder.push(packet, now: now) {
            for unit in depacketizer.push(ordered) {
                units += 1
                if !unit.complete { incomplete += 1 }
                if unit.isKeyframe {
                    keyframes += 1
                    if let wanted = keyframeWanted, unit.complete {
                        recoveries.append(clock.now - wanted)
                        keyframeWanted = nil
                    }
                }
                let sps = depacketizer.sps, pps = depacketizer.pps, decoder = decoder
                decodeQueue.async { decoder.decode(unit, sps: sps, pps: pps) }
            }
        }
        if Date().timeIntervalSince(lastStats) > 30 {
            lastStats = Date()
            let recovery = recoveries.isEmpty ? "-" : recoveries.map { "\(Int($0 / .milliseconds(1)))" }.joined(separator: ",")
            recoveries = []
            let stats = decoder.stats
            Log.camera.info("Camera share RX stats: \(self.packets, privacy: .public) packets, \(self.units, privacy: .public) frames, \(self.incomplete, privacy: .public) incomplete, \(self.keyframes, privacy: .public) keyframes, \(stats.decoded, privacy: .public) decoded, \(stats.skipped, privacy: .public) held back, \(stats.freezes, privacy: .public) freezes, \(self.keyframeRequests, privacy: .public) keyframe requests, recovery ms [\(recovery, privacy: .public)], \(self.reorder.reordered, privacy: .public) reordered, \(self.reorder.tooLate, privacy: .public) too late, \(self.foreignPackets, privacy: .public) from other addresses; last drop: \(self.depacketizer.lastDamage ?? "-", privacy: .public)")
        }
    }

    /// The decoder lost its reference picture: ask the phone for a keyframe
    /// (PLI and FIR, at most every 250 ms) instead of waiting for the next one.
    /// The Galaxy S26 Ultra ignores both (and answers 400 to RTSP
    /// wfd_idr_request), so there the wait ends at its next keyframe (~1 s);
    /// kept for firmware that honours them. `recovery ms` in the stats shows which.
    private func requestKeyframe() {
        let now = clock.now
        if keyframeWanted == nil { keyframeWanted = now }
        if let last = lastKeyframeRequest, now - last < .milliseconds(250) { return }
        guard let feedback, let source = loss.sourceSSRC else { return }
        lastKeyframeRequest = now
        keyframeRequests += 1
        firSequence &+= 1
        rtcp.send(RTCPReport.pictureLossIndication(ssrc: ssrc, source: source), to: feedback.host, port: feedback.port)
        rtcp.send(RTCPReport.fullIntraRequest(ssrc: ssrc, source: source, sequence: firSequence), to: feedback.host, port: feedback.port)
    }

    /// Receiver reports once a second, so the phone adapts its bitrate to our losses.
    func sendReports(to host: String, port: UInt16) {
        queue.async { [self] in
            feedback = (host, port)
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.schedule(deadline: .now() + 1, repeating: 1)
            timer.setEventHandler { [weak self] in
                guard let self, let source = self.loss.sourceSSRC else { return }
                let interval = self.loss.interval()
                self.rtcp.send(RTCPReport.receiver(ssrc: self.ssrc, source: source, fraction: interval.fraction,
                                                   cumulative: interval.cumulative, highest: interval.highest), to: host, port: port)
                if interval.fraction > 0 { Log.camera.info("Camera share: reported \(Int(interval.fraction) * 100 / 256, privacy: .public)% loss") }
            }
            timer.resume()
            reportTimer = timer
        }
    }

    func close() {
        queue.async { [self] in
            reportTimer?.cancel()
            reportTimer = nil
            rtp.close()
            rtcp.close()
            decodeQueue.async { [decoder] in decoder.invalidate() }
        }
    }
}

/// Runs on `queue` (the stream's decode queue), as do its callbacks into itself.
final class H264Decoder {
    var fallbackParameterSets: [Data] = []
    /// Called on the decode queue while the picture is held for a keyframe.
    var onKeyframeNeeded: (() -> Void)?
    private let queue: DispatchQueue
    private let onFrame: @Sendable (CMSampleBuffer) -> Void
    private var format: CMVideoFormatDescription?
    private var session: VTDecompressionSession?
    private var parameterSets: [Data] = []
    private var gate = H264DecodeGate()
    private var counters = (decoded: 0, skipped: 0, freezes: 0)
    private let lock = NSLock()

    /// Readable from any queue (diagnostics).
    var stats: (decoded: Int, skipped: Int, freezes: Int) { lock.withLock { counters } }

    init(queue: DispatchQueue, onFrame: @escaping @Sendable (CMSampleBuffer) -> Void) {
        self.queue = queue
        self.onFrame = onFrame
    }

    func decode(_ unit: H264Depacketizer.AccessUnit, sps: Data?, pps: Data?) {
        switch gate.admit(unit) {
        case .decode:
            break
        case .drop:
            lock.withLock { counters.skipped += 1 }
            return
        case .freeze:
            lock.withLock { counters.skipped += 1; counters.freezes += 1 }
            onKeyframeNeeded?()
            return
        case .wait:
            lock.withLock { counters.skipped += 1 }
            // Before the first picture the phone is about to send a keyframe anyway.
            if session != nil { onKeyframeNeeded?() }
            return
        }
        let sets = (sps.flatMap { s in pps.map { [s, $0] } }) ?? fallbackParameterSets
        guard sets.count == 2 else { gate.referenceLost(); return }
        if sets != parameterSets || session == nil {
            guard makeSession(sets), unit.isKeyframe else { gate.referenceLost(); return }
        }
        let sample = H264Depacketizer.avcc(unit.nalUnits)
        guard !sample.isEmpty, let format, let session else { return }
        var block: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: sample.count, blockAllocator: nil,
                                                 customBlockSource: nil, offsetToData: 0, dataLength: sample.count, flags: 0,
                                                 blockBufferOut: &block) == noErr, let block else { return }
        sample.withUnsafeBytes { _ = CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: block, offsetIntoDestination: 0, dataLength: sample.count) }
        var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: CMTime(value: CMTimeValue(unit.timestamp), timescale: 90_000),
                                        decodeTimeStamp: .invalid)
        var size = sample.count
        var buffer: CMSampleBuffer?
        guard CMSampleBufferCreateReady(allocator: nil, dataBuffer: block, formatDescription: format, sampleCount: 1,
                                        sampleTimingEntryCount: 1, sampleTimingArray: &timing, sampleSizeEntryCount: 1,
                                        sampleSizeArray: &size, sampleBufferOut: &buffer) == noErr, let buffer else { return }
        let status = VTDecompressionSessionDecodeFrame(session, sampleBuffer: buffer, flags: [._EnableAsynchronousDecompression], infoFlagsOut: nil) { [weak self] status, _, image, pts, _ in
            guard let self else { return }
            if status != noErr {
                Log.camera.error("Camera share: frame decode failed \(status, privacy: .public)")
                // The decoder's references may be broken: wait for a keyframe.
                self.queue.async { self.lostReference() }
                return
            }
            guard let image else { return }
            self.deliver(image, pts: pts)
        }
        if status != noErr {
            Log.camera.error("Camera share decode error \(status, privacy: .public)")
            lostReference()
        }
    }

    private func lostReference() {
        guard !gate.waitingForKeyframe else { return }
        gate.referenceLost()
        lock.withLock { counters.freezes += 1 }
        onKeyframeNeeded?()
    }

    private func makeSession(_ sets: [Data]) -> Bool {
        invalidate()
        var description: CMVideoFormatDescription?
        let status = sets[0].withUnsafeBytes { spsBytes in
            sets[1].withUnsafeBytes { ppsBytes in
                let pointers = [spsBytes.bindMemory(to: UInt8.self).baseAddress!, ppsBytes.bindMemory(to: UInt8.self).baseAddress!]
                let sizes = [sets[0].count, sets[1].count]
                return CMVideoFormatDescriptionCreateFromH264ParameterSets(allocator: nil, parameterSetCount: 2, parameterSetPointers: pointers,
                                                                           parameterSetSizes: sizes, nalUnitHeaderLength: 4, formatDescriptionOut: &description)
            }
        }
        guard status == noErr, let description else {
            Log.camera.error("Camera share: bad parameter sets (\(status, privacy: .public))")
            return false
        }
        let attributes: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA,
            kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
        ]
        var created: VTDecompressionSession?
        let made = VTDecompressionSessionCreate(allocator: nil, formatDescription: description, decoderSpecification: nil,
                                                imageBufferAttributes: attributes as CFDictionary, outputCallback: nil,
                                                decompressionSessionOut: &created)
        guard made == noErr, let created else { return false }
        let dimensions = CMVideoFormatDescriptionGetDimensions(description)
        Log.camera.info("Camera share: decoding \(dimensions.width, privacy: .public)x\(dimensions.height, privacy: .public)")
        VTSessionSetProperty(created, key: kVTDecompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        format = description
        session = created
        parameterSets = sets
        return true
    }

    private func deliver(_ image: CVImageBuffer, pts: CMTime) {
        var description: CMVideoFormatDescription?
        guard CMVideoFormatDescriptionCreateForImageBuffer(allocator: nil, imageBuffer: image, formatDescriptionOut: &description) == noErr,
              let description else { return }
        var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: pts, decodeTimeStamp: .invalid)
        var sample: CMSampleBuffer?
        guard CMSampleBufferCreateReadyWithImageBuffer(allocator: nil, imageBuffer: image, formatDescription: description,
                                                       sampleTiming: &timing, sampleBufferOut: &sample) == noErr, let sample else { return }
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true), CFArrayGetCount(attachments) > 0 {
            let dictionary = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
            CFDictionarySetValue(dictionary, Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                                 Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
        }
        let decoded = lock.withLock { counters.decoded += 1; return counters.decoded }
        if decoded == 1 { Log.camera.info("Camera share: first frame decoded") }
        onFrame(sample)
    }

    func invalidate() {
        if let session {
            VTDecompressionSessionWaitForAsynchronousFrames(session)
            VTDecompressionSessionInvalidate(session)
        }
        session = nil
        format = nil
        parameterSets = []
    }
}
