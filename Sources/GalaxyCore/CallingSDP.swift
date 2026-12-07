import Foundation

/// SDP offer/answer for the Samsung CMC network leg: AMR-WB/16000 over RTP/SAVP with SDES keys.
/// Only IPv4 audio is supported; anything else is rejected rather than guessed.
public struct SDPCodec: Equatable, Sendable {
    public var payloadType: Int
    public var name: String
    public var rate: Int
    public var channels: Int
    public var fmtp: String

    public func parameter(_ key: String) -> String? {
        for item in fmtp.split(separator: ";") {
            let pair = item.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            if pair.count == 2, pair[0].lowercased() == key { return pair[1] }
        }
        return nil
    }

    /// AMR-WB modes 0...8 allowed by `mode-set` (all of them when absent).
    public var modeSet: [Int] {
        guard let raw = parameter("mode-set") else { return Array(0...8) }
        return raw.split(separator: ",").compactMap { Int($0.trimmingCharacters(in: .whitespaces)) }.filter { (0...8).contains($0) }
    }

    /// RFC 4867: without `octet-align=1` the framing is bandwidth-efficient.
    public var octetAligned: Bool { parameter("octet-align") == "1" }
}

public struct SDPCrypto: Equatable, Sendable {
    public static let suites: [String: Int] = ["AES_CM_128_HMAC_SHA1_32": 4, "AES_CM_128_HMAC_SHA1_80": 10]

    public var tag: Int
    public var suite: String
    /// 16-byte master key followed by a 14-byte master salt.
    public var key: Data

    public init(tag: Int, suite: String, key: Data) {
        self.tag = tag
        self.suite = suite
        self.key = key
    }

    public var tagBytes: Int { Self.suites[suite] ?? 0 }
    public var line: String { "a=crypto:\(tag) \(suite) inline:\(key.base64EncodedString())" }

    /// Returns nil for an unsupported suite or key method (the offer is ignored) and throws for
    /// MKI, short lifetimes or bad key material. A `2^N` lifetime with N >= 31 is harmless for a call.
    public static func parse(_ value: String) throws -> SDPCrypto? {
        let parts = value.split(separator: " ", omittingEmptySubsequences: true).map(String.init)
        guard parts.count >= 3, let tag = Int(parts[0]), tag > 0, tag < 1_000_000_000 else {
            throw GalaxyError.malformed("Invalid SDP crypto line.")
        }
        guard suites[parts[1]] != nil, parts[2].hasPrefix("inline:") else { return nil }
        guard parts.count == 3 else { return nil } // KDR, FEC_ORDER, ... are not implemented
        let pieces = parts[2].dropFirst(7).split(separator: "|", omittingEmptySubsequences: false).map(String.init)
        guard let encoded = pieces.first, let key = Data(base64Encoded: encoded), key.count == 30 else {
            throw GalaxyError.malformed("Unsupported SDP key material.")
        }
        for extra in pieces.dropFirst() {
            if extra.hasPrefix("2^"), let exponent = Int(extra.dropFirst(2)), exponent >= 31 { continue }
            throw GalaxyError.malformed("Unsupported SDP key lifetime or MKI.")
        }
        return SDPCrypto(tag: tag, suite: parts[1], key: key)
    }
}

public struct SDPMedia: Equatable, Sendable {
    public var ip = ""
    public var port = 0
    public var proto = ""
    public var payloads: [Int] = []
    public var codecs: [SDPCodec] = []
    public var ptime = 20
    public var maxptime = 240
    public var direction = "sendrecv"
    public var cryptos: [SDPCrypto] = []
    public var sessionID = "0"
    public var sessionVersion = 0
    public var rejected: Bool { port == 0 }
}

/// The result of a completed offer/answer exchange: everything the media session needs.
public struct CallMediaPlan: Equatable, Sendable {
    public var remoteIP: String
    public var remotePort: Int
    public var payloadType: Int
    public var dtmfPayloadType: Int?
    public var modeSet: [Int]
    public var encoderMode: Int
    public var octetAligned: Bool
    public var suite: String
    public var tagBytes: Int
    public var outboundKey: Data
    public var inboundKey: Data
    public var direction: String
    public var cryptoTag = 1

    public var sendsAudio: Bool { direction == "sendrecv" || direction == "sendonly" }
    public var receivesAudio: Bool { direction == "sendrecv" || direction == "recvonly" }
}

public enum SDP {
    public static func isIPv4(_ text: String) -> Bool {
        let parts = text.split(separator: ".", omittingEmptySubsequences: false)
        return parts.count == 4 && parts.allSatisfy {
            !$0.isEmpty && $0.count <= 3 && $0.allSatisfy { $0.isASCII && $0.isNumber } && Int($0)! <= 255
        }
    }

    public static func parse(_ sdp: String) throws -> SDPMedia {
        guard sdp.utf8.count <= 16_384 else { throw GalaxyError.malformed("SDP is too large.") }
        var media = SDPMedia()
        var sessionIP: String?, mediaIP: String?
        var sawOrigin = false, inAudio = false, haveAudio = false
        var maps: [Int: SDPCodec] = [:], fmtps: [Int: String] = [:]
        // Split on Characters that are newlines: "\r\n" is a single Character, so a "\n" separator
        // does not match it on Linux Foundation.
        for raw in sdp.split(whereSeparator: \.isNewline) {
            let line = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard line.count >= 2, line.dropFirst().first == "=" else { continue }
            let kind = line.first!, value = String(line.dropFirst(2))
            switch kind {
            case "o":
                let parts = value.split(separator: " ").map(String.init)
                if !sawOrigin, parts.count >= 3 {
                    sawOrigin = true
                    media.sessionID = parts[1]
                    media.sessionVersion = Int(parts[2]) ?? 0
                }
            case "c":
                let parts = value.split(separator: " ").map(String.init)
                guard parts.count >= 3 else { throw GalaxyError.malformed("Invalid SDP connection line.") }
                let address = parts[2].components(separatedBy: "/")[0]
                guard parts[0] == "IN", parts[1] == "IP4", isIPv4(address) else {
                    throw GalaxyError.malformed("Only IPv4 call media is supported.")
                }
                if inAudio { mediaIP = address } else if !haveAudio { sessionIP = address }
            case "m":
                let parts = value.split(separator: " ").map(String.init)
                if haveAudio { inAudio = false; continue }
                if parts.first == "audio" {
                    guard parts.count >= 4, let port = Int(parts[1]), (0...65535).contains(port) else {
                        throw GalaxyError.malformed("Invalid SDP media line.")
                    }
                    media.port = port
                    media.proto = parts[2]
                    media.payloads = parts[3...].compactMap { Int($0) }.filter { (0...127).contains($0) }
                    inAudio = true
                    haveAudio = true
                }
            case "a" where inAudio:
                if value.hasPrefix("rtpmap:") {
                    let parts = value.dropFirst(7).split(separator: " ", maxSplits: 1).map(String.init)
                    guard parts.count == 2, let pt = Int(parts[0]) else { continue }
                    let enc = parts[1].split(separator: "/").map(String.init)
                    guard enc.count >= 2, let rate = Int(enc[1]) else { continue }
                    maps[pt] = SDPCodec(payloadType: pt, name: enc[0], rate: rate,
                                        channels: enc.count > 2 ? Int(enc[2]) ?? 1 : 1, fmtp: "")
                } else if value.hasPrefix("fmtp:") {
                    let parts = value.dropFirst(5).split(separator: " ", maxSplits: 1).map(String.init)
                    if parts.count == 2, let pt = Int(parts[0]) { fmtps[pt] = parts[1] }
                } else if value.hasPrefix("ptime:"), let v = Int(value.dropFirst(6)), (10...200).contains(v) {
                    media.ptime = v
                } else if value.hasPrefix("maxptime:"), let v = Int(value.dropFirst(9)), (10...1000).contains(v) {
                    media.maxptime = v
                } else if ["sendrecv", "sendonly", "recvonly", "inactive"].contains(value) {
                    media.direction = value
                } else if value.hasPrefix("crypto:"), let crypto = try SDPCrypto.parse(String(value.dropFirst(7))) {
                    media.cryptos.append(crypto)
                }
            default: break
            }
        }
        guard haveAudio else { throw GalaxyError.malformed("SDP has no audio media.") }
        guard let ip = mediaIP ?? sessionIP else { throw GalaxyError.malformed("SDP has no media address.") }
        media.ip = ip
        for pt in media.payloads {
            if var codec = maps[pt] {
                codec.fmtp = fmtps[pt] ?? ""
                media.codecs.append(codec)
            }
        }
        return media
    }

    /// 30 random bytes (16 key + 14 salt) from the system CSPRNG.
    public static func randomKey() -> Data {
        var generator = SystemRandomNumberGenerator()
        return Data((0..<30).map { _ in UInt8.random(in: 0...255, using: &generator) })
    }

    /// Fresh independent keys per offered suite. Tag 1 is the stronger 80-bit tag.
    public static func makeLocalCryptos() -> [SDPCrypto] {
        [SDPCrypto(tag: 1, suite: "AES_CM_128_HMAC_SHA1_80", key: randomKey()),
         SDPCrypto(tag: 2, suite: "AES_CM_128_HMAC_SHA1_32", key: randomKey())]
    }

    public static func sessionID() -> String { String(UInt32.random(in: 1...UInt32.max)) }

    private static func body(ip: String, port: Int, id: String, version: Int, codecPT: Int, dtmfPT: Int?,
                             fmtp: String?, cryptos: [SDPCrypto], direction: String) -> String {
        var lines = ["v=0", "o=- \(id) \(version) IN IP4 \(ip)", "s=SS VOIP", "c=IN IP4 \(ip)", "t=0 0"]
        lines.append("m=audio \(port) RTP/SAVP \(codecPT)" + (dtmfPT.map { " \($0)" } ?? ""))
        lines.append("a=rtpmap:\(codecPT) AMR-WB/16000/1")
        if let fmtp { lines.append("a=fmtp:\(codecPT) \(fmtp)") }
        if let dtmfPT {
            lines.append("a=rtpmap:\(dtmfPT) telephone-event/16000")
            lines.append("a=fmtp:\(dtmfPT) 0-15")
        }
        lines += cryptos.map(\.line)
        lines += ["a=\(direction)", "a=ptime:20", "a=maxptime:240"]
        return lines.joined(separator: "\r\n") + "\r\n"
    }

    private static func fmtp(modes: [Int]?, octetAligned: Bool) -> String {
        (modes.map { "mode-set=" + $0.map(String.init).joined(separator: ",") + "; " } ?? "")
            + (octetAligned ? "octet-align=1; " : "") + "mode-change-capability=2; max-red=0"
    }

    private static func mirrored(_ direction: String, keepInactive: Bool) -> String {
        switch direction {
        case "sendonly": return "recvonly"
        case "recvonly": return "sendonly"
        case "inactive": return keepInactive ? "inactive" : "sendrecv"
        default: return direction
        }
    }

    /// Outgoing offer, narrowed to AMR-WB (the only codec this client decodes).
    public static func makeOffer(localIP: String, port: Int, cryptos: [SDPCrypto], id: String = sessionID()) -> String {
        body(ip: localIP, port: port, id: id, version: 2, codecPT: 116, dtmfPT: 120, fmtp: nil,
             cryptos: cryptos, direction: "sendrecv")
    }

    /// Evaluates the network's answer to our offer.
    public static func plan(offered: [SDPCrypto], answer sdp: String) throws -> CallMediaPlan {
        let answer = try parse(sdp)
        guard !answer.rejected else { throw GalaxyError.rejected("The call network rejected audio.") }
        guard answer.proto == "RTP/SAVP" else { throw GalaxyError.rejected("The call network did not use encrypted audio.") }
        guard let remote = answer.cryptos.first(where: { c in offered.contains { $0.tag == c.tag && $0.suite == c.suite } }),
              let local = offered.first(where: { $0.tag == remote.tag }) else {
            throw GalaxyError.rejected("The call network chose no offered encryption suite.")
        }
        guard let codec = answer.codecs.first(where: { $0.name.uppercased() == "AMR-WB" && $0.rate == 16000 }) else {
            throw GalaxyError.rejected("The call network chose an unsupported audio codec.")
        }
        let dtmf = answer.codecs.first { $0.name.lowercased() == "telephone-event" && $0.rate == 16000 }?.payloadType
        var plan = try finish(media: answer, codec: codec, dtmf: dtmf, outbound: local.key, inbound: remote.key,
                              suite: remote.suite, direction: mirrored(answer.direction, keepInactive: true))
        plan.cryptoTag = remote.tag
        return plan
    }

    /// Chooses codec, mode and crypto from an incoming offer and writes our answer.
    public static func answer(offer sdp: String, localIP: String, port: Int, id: String = sessionID()) throws -> (sdp: String, plan: CallMediaPlan) {
        let offer = try parse(sdp)
        guard !offer.rejected, offer.proto == "RTP/SAVP" else {
            throw GalaxyError.rejected("The incoming call offered unencrypted or no audio.")
        }
        guard let codec = offer.codecs.first(where: { $0.name.uppercased() == "AMR-WB" && $0.rate == 16000 }) else {
            throw GalaxyError.rejected("The incoming call offered no AMR-WB audio.")
        }
        guard let remote = offer.cryptos.first else {
            throw GalaxyError.rejected("The incoming call offered no supported encryption.")
        }
        let dtmf = offer.codecs.first { $0.name.lowercased() == "telephone-event" && $0.rate == 16000 }?.payloadType
        let direction = mirrored(offer.direction, keepInactive: true)
        let ours = SDPCrypto(tag: remote.tag, suite: remote.suite, key: randomKey())
        var plan = try finish(media: offer, codec: codec, dtmf: dtmf, outbound: ours.key, inbound: remote.key,
                              suite: remote.suite, direction: direction)
        plan.cryptoTag = remote.tag
        let modes = codec.parameter("mode-set") != nil ? codec.modeSet : nil
        let text = body(ip: localIP, port: port, id: id, version: 1, codecPT: codec.payloadType, dtmfPT: dtmf,
                        fmtp: fmtp(modes: modes, octetAligned: codec.octetAligned), cryptos: [ours], direction: direction)
        return (text, plan)
    }

    /// UPDATE is a new offer/answer exchange, including in an early dialog. Keeps the local send key
    /// already advertised and validates the new remote endpoint, codec and receive key.
    public static func updateAnswer(offer sdp: String, plan: CallMediaPlan, localIP: String, port: Int,
                                    version: Int, id: String = "1") throws -> (sdp: String, plan: CallMediaPlan) {
        let offer = try parse(sdp)
        guard !offer.rejected, offer.proto == "RTP/SAVP",
              let codec = offer.codecs.first(where: { $0.name.uppercased() == "AMR-WB" && $0.rate == 16000 && $0.channels == 1 }),
              let remote = offer.cryptos.first(where: { $0.suite == plan.suite }) else {
            throw GalaxyError.rejected("The network UPDATE offered unsupported call audio.")
        }
        let direction = mirrored(offer.direction, keepInactive: true)
        let dtmf = offer.codecs.first { $0.name.lowercased() == "telephone-event" && $0.rate == 16000 }?.payloadType
        var updated = try finish(media: offer, codec: codec, dtmf: dtmf, outbound: plan.outboundKey,
                                 inbound: remote.key, suite: remote.suite, direction: direction)
        updated.cryptoTag = remote.tag
        let local = SDPCrypto(tag: remote.tag, suite: remote.suite, key: plan.outboundKey)
        let reply = body(ip: localIP, port: port, id: id, version: version, codecPT: codec.payloadType, dtmfPT: dtmf,
                         fmtp: fmtp(modes: updated.modeSet, octetAligned: codec.octetAligned), cryptos: [local], direction: direction)
        return (reply, updated)
    }

    /// Answer to a re-INVITE (hold, resume, refresh): same codec, address and keys as the established call,
    /// direction mirrored. A changed codec, suite or key is rejected, and a changed remote address is not followed.
    public static func reinviteAnswer(offer sdp: String, plan: CallMediaPlan, localIP: String, port: Int,
                                      version: Int, id: String = "1") throws -> (sdp: String, direction: String) {
        let offer = try parse(sdp)
        guard !offer.rejected, offer.proto == "RTP/SAVP",
              offer.codecs.contains(where: { $0.payloadType == plan.payloadType && $0.name.uppercased() == "AMR-WB" }) else {
            throw GalaxyError.rejected("The call network asked to change the audio codec.")
        }
        if !offer.cryptos.isEmpty,
           !offer.cryptos.contains(where: { $0.tag == plan.cryptoTag && $0.suite == plan.suite && $0.key == plan.inboundKey }) {
            throw GalaxyError.rejected("The call network asked to change the audio keys.")
        }
        let direction = mirrored(offer.direction, keepInactive: true)
        let ours = SDPCrypto(tag: plan.cryptoTag, suite: plan.suite, key: plan.outboundKey)
        return (body(ip: localIP, port: port, id: id, version: version, codecPT: plan.payloadType,
                     dtmfPT: plan.dtmfPayloadType, fmtp: fmtp(modes: plan.modeSet, octetAligned: plan.octetAligned),
                     cryptos: [ours], direction: direction), direction)
    }

    private static func finish(media: SDPMedia, codec: SDPCodec, dtmf: Int?, outbound: Data, inbound: Data,
                               suite: String, direction: String) throws -> CallMediaPlan {
        let modes = codec.modeSet
        guard !modes.isEmpty else { throw GalaxyError.rejected("The call network allowed no AMR-WB mode.") }
        guard media.ptime == 20 else { throw GalaxyError.rejected("Only 20 ms audio packets are supported.") }
        guard isIPv4(media.ip), media.port > 0 else { throw GalaxyError.malformed("Invalid call media address.") }
        return CallMediaPlan(remoteIP: media.ip, remotePort: media.port, payloadType: codec.payloadType,
                             dtmfPayloadType: dtmf, modeSet: modes, encoderMode: modes.contains(2) ? 2 : modes.min()!,
                             octetAligned: codec.octetAligned, suite: suite, tagBytes: SDPCrypto.suites[suite] ?? 0,
                             outboundKey: outbound, inboundKey: inbound, direction: direction)
    }
}
