#if canImport(CallingMediaC) && canImport(Darwin)
import Foundation

public struct CallMediaStats: Equatable, Sendable {
    public var sent = 0, received = 0, rejected = 0, decodeErrors = 0
    public var lost = 0, late = 0, duplicates = 0
    /// Times the remote restarted its stream (new SSRC or sequence) and playback followed it.
    public var resyncs = 0
    public var encoded = 0, encodeFailures = 0, protectFailures = 0, sendFailures = 0
    public var latchedToSource = false
}

/// UDP + AMR-WB + SRTP for one call. All state lives on `queue`; timers fire every 20 ms and the RTP
/// timestamp advances by 320 per frame. SRTCP is not implemented: no RTCP is sent and inbound RTCP
/// fails authentication and is counted as rejected.
public final class CallMediaSession: @unchecked Sendable {
    private var plan: CallMediaPlan
    private let socket: UDPSocket
    private let audio: CallAudioIO
    private let codec: AMRWBCodec
    private var srtp: SRTPSession
    public let queue: DispatchQueue
    private var sendTimer: DispatchSourceTimer?
    private var playTimer: DispatchSourceTimer?
    private var sequence = UInt16.random(in: 0...UInt16.max)
    private var timestamp = UInt32.random(in: 0...UInt32.max)
    private var ssrc = UInt32.random(in: 1...UInt32.max)
    private var first = true
    private var jitter = JitterBuffer()
    private var remoteIP: String
    private var remotePort: UInt16
    private var sourceLatched = false
    private var muted = false
    private var sendEnabled = false
    private var earlyKeepalive = false
    public private(set) var stats = CallMediaStats()

    /// Receives short state lines for the diagnostics log. Never contains keys or audio.
    public var onLog: (@Sendable (String) -> Void)?
    public var localPort: UInt16 { socket.port }

    public init(plan: CallMediaPlan, socket: UDPSocket, audio: CallAudioIO, queue: DispatchQueue) throws {
        guard let port = UInt16(exactly: plan.remotePort) else { throw GalaxyError.malformed("Invalid call media port.") }
        self.plan = plan
        self.socket = socket
        self.audio = audio
        self.queue = queue
        codec = try AMRWBCodec()
        srtp = try SRTPSession(outboundKey: plan.outboundKey, inboundKey: plan.inboundKey, ssrc: ssrc, tagBytes: plan.tagBytes)
        remoteIP = plan.remoteIP
        remotePort = port
    }

    public func setMuted(_ value: Bool) { queue.async { self.muted = value } }

    /// Applies a plan the network renegotiated mid-call (UPDATE) to the running audio.
    ///
    /// With the same keys, suite and tag length the SRTP session is kept, with our SSRC and sequence: the remote
    /// keeps its crypto context too (RFC 4568), and its rollover counter may already be past 0, so a new inbound
    /// context, which assumes 0, would reject every packet for the rest of the call. Only the destination, payload
    /// type, framing and direction change. New keys start new SRTP streams on both sides, so the session is
    /// rebuilt then, with a new SSRC and sequence for ours.
    public func update(_ new: CallMediaPlan) throws {
        guard let port = UInt16(exactly: new.remotePort) else { throw GalaxyError.malformed("Invalid call media port.") }
        try queue.sync {
            let rekeyed = new.inboundKey != plan.inboundKey || new.outboundKey != plan.outboundKey
                || new.suite != plan.suite || new.tagBytes != plan.tagBytes
            if rekeyed {
                let ssrc = UInt32.random(in: 1...UInt32.max)
                srtp = try SRTPSession(outboundKey: new.outboundKey, inboundKey: new.inboundKey, ssrc: ssrc, tagBytes: new.tagBytes)
                self.ssrc = ssrc
                sequence = UInt16.random(in: 0...UInt16.max)
                first = true
                jitter = JitterBuffer()
            }
            // A moved address is followed, and latched again to whatever source then proves it has the key. An
            // unchanged one keeps the latch: the SDP address may not be where the packets really come from.
            if new.remoteIP != plan.remoteIP || new.remotePort != plan.remotePort {
                remoteIP = new.remoteIP
                remotePort = port
                sourceLatched = false
            }
            plan = new
            onLog?("media update remote=\(new.remoteIP):\(new.remotePort) pt=\(new.payloadType) mode=\(new.encoderMode) octet=\(new.octetAligned) suite=\(new.suite) dir=\(new.direction) rekeyed=\(rekeyed)")
        }
    }

    /// Tests start the sequence where they need it, for example just before it wraps.
    func setSequence(_ value: UInt16) { queue.sync { sequence = value } }

    /// Until the call is answered the microphone is not sent. Whether audio flows once answered is the plan's
    /// direction, which `setDirection` and `update` change.
    public func setSendEnabled(_ value: Bool) { queue.async { self.sendEnabled = value } }

    /// Hold or resume from a re-INVITE. Only the direction changes: same keys, SSRC, sequence and destination.
    /// A call answered `sendonly` or `inactive` starts sending and playing once it is resumed to `sendrecv`.
    public func setDirection(_ direction: String) {
        queue.async {
            guard direction != self.plan.direction else { return }
            self.plan.direction = direction
            self.onLog?("media direction dir=\(direction)")
        }
    }

    /// During early media the network needs a return path through NAT: send encrypted silence only,
    /// never microphone samples, until the INVITE is answered.
    public func setEarlyKeepalive(_ value: Bool) { queue.async { self.earlyKeepalive = value } }

    public func start() throws {
        try audio.start()
        socket.startReceiving { [weak self] data, ip, port in self?.receive(data, from: ip, port: port) }
        sendTimer = makeTimer { [weak self] in self?.sendTick() }
        playTimer = makeTimer { [weak self] in self?.playTick() }
        onLog?("media start remote=\(plan.remoteIP):\(plan.remotePort) local=\(socket.port) pt=\(plan.payloadType) mode=\(plan.encoderMode) octet=\(plan.octetAligned) suite=\(plan.suite) tagBytes=\(plan.tagBytes) dir=\(plan.direction)")
    }

    private func makeTimer(_ tick: @escaping @Sendable () -> Void) -> DispatchSourceTimer {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + .milliseconds(20), repeating: .milliseconds(20), leeway: .milliseconds(1))
        timer.setEventHandler(handler: tick)
        timer.resume()
        return timer
    }

    public func stop(closeSocket: Bool = true) {
        queue.sync {
            sendTimer?.cancel()
            playTimer?.cancel()
            sendTimer = nil
            playTimer = nil
            onLog?("media stop sent=\(stats.sent) received=\(stats.received) rejected=\(stats.rejected) resyncs=\(stats.resyncs)")
        }
        audio.stop()
        if closeSocket { socket.close() } else { socket.stopReceiving() }
    }

    private func sendTick() {
        guard plan.sendsAudio, sendEnabled || earlyKeepalive else { audio.capture.clear(); return }
        var pcm = [Int16](repeating: 0, count: AMRWBCodec.samplesPerFrame)
        if sendEnabled && !muted {
            _ = pcm.withUnsafeMutableBufferPointer { audio.capture.read(into: $0) } // a short read leaves silence
        } else {
            audio.capture.clear()
        }
        guard let payload = try? codec.encode(pcm, mode: plan.encoderMode, octetAligned: plan.octetAligned) else {
            stats.encodeFailures += 1
            return
        }
        stats.encoded += 1
        transmit(RTPPacket(payloadType: UInt8(plan.payloadType), marker: first, sequence: sequence,
                           timestamp: timestamp, ssrc: ssrc, payload: payload))
        first = false
        sequence &+= 1
        timestamp &+= 320
    }

    private func transmit(_ packet: RTPPacket) {
        guard let protected = try? srtp.protect(packet.encoded()) else { stats.protectFailures += 1; return }
        if socket.send(protected, to: remoteIP, port: remotePort) { stats.sent += 1 } else { stats.sendFailures += 1 }
    }

    /// RFC 4733 telephone-event: three updates plus three end packets, timestamp fixed at the event start.
    public func sendDTMF(_ digit: Character) {
        let alphabet = Array("0123456789*#ABCD")
        guard let pt = plan.dtmfPayloadType, let event = alphabet.firstIndex(of: digit) else { return }
        queue.async {
            let start = self.timestamp
            for step in 1...6 {
                let end = step > 3
                let duration = UInt16(min(step, 3) * 320)
                let payload = Data([UInt8(event), (end ? 0x80 : 0) | 10, UInt8(duration >> 8), UInt8(duration & 0xFF)])
                self.transmit(RTPPacket(payloadType: UInt8(pt), marker: step == 1, sequence: self.sequence,
                                        timestamp: start, ssrc: self.ssrc, payload: payload))
                self.sequence &+= 1
            }
        }
    }

    func receive(_ data: Data, from ip: String, port: UInt16) {
        queue.async { [self] in
            guard let clear = try? srtp.unprotect(data), let packet = try? RTPPacket(packet: clear) else {
                stats.rejected += 1
                return
            }
            // Authenticated: latch the return path to the real source (symmetric RTP behind NAT).
            if !sourceLatched, ip != remoteIP || port != remotePort {
                remoteIP = ip
                remotePort = port
                stats.latchedToSource = true
            }
            sourceLatched = true
            guard Int(packet.payloadType) == plan.payloadType, plan.receivesAudio else { return }
            guard let samples = try? codec.decode(packet.payload, octetAligned: plan.octetAligned),
                  samples.count == AMRWBCodec.samplesPerFrame else {
                stats.decodeErrors += 1
                return
            }
            stats.received += 1
            jitter.push(sequence: packet.sequence, frame: samples, ssrc: packet.ssrc)
            stats.lost = jitter.lost
            stats.late = jitter.late
            stats.duplicates = jitter.duplicates
            stats.resyncs = jitter.resyncs
        }
    }

    private func playTick() {
        let result = jitter.pop()
        if let frame = result.frame {
            audio.playback.write(frame)
        } else if result.concealing {
            audio.playback.write([Int16](repeating: 0, count: AMRWBCodec.samplesPerFrame))
        }
    }

    /// Snapshot of the counters, safe from any thread.
    public func snapshot() -> CallMediaStats { queue.sync { stats } }
}
#endif
