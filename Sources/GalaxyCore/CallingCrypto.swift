import Foundation

#if canImport(CallingMediaC)
import CallingMediaC

/// AMR-WB codec. Each frame is 20 ms of mono 16 kHz PCM (320 samples). Use from one thread at a time.
public final class AMRWBCodec: @unchecked Sendable {
    public static let samplesPerFrame = 320
    private let codec: cmc_codec_ref

    public init() throws {
        guard let value = cmc_codec_create() else { throw GalaxyError.crypto("Could not initialize call audio.") }
        codec = value
    }

    deinit { cmc_codec_destroy(codec) }

    /// Encodes one frame into an RTP payload.
    public func encode(_ samples: [Int16], mode: Int = 2, octetAligned: Bool = false) throws -> Data {
        guard samples.count == Self.samplesPerFrame, (0...8).contains(mode) else {
            throw GalaxyError.malformed("Invalid call audio frame.")
        }
        var frame = [UInt8](repeating: 0, count: 64)
        let count = cmc_amrwb_encode(codec, samples, &frame, frame.count, Int32(mode))
        guard count > 0, count <= frame.count else { throw GalaxyError.crypto("Call audio encoding failed.") }
        return try AMRWBPayload.pack(Data(frame.prefix(Int(count))), octetAligned: octetAligned)
    }

    /// Decodes an RTP payload into PCM (one or more 20 ms frames).
    public func decode(_ payload: Data, octetAligned: Bool = false) throws -> [Int16] {
        try AMRWBPayload.unpack(payload, octetAligned: octetAligned).flatMap { try decodeFrame($0) }
    }

    private func decodeFrame(_ frame: Data) throws -> [Int16] {
        var result = [Int16](repeating: 0, count: Self.samplesPerFrame)
        guard cmc_amrwb_decode(codec, [UInt8](frame), frame.count, &result) == Self.samplesPerFrame else {
            throw GalaxyError.malformed("Invalid AMR-WB audio payload.")
        }
        return result
    }
}

/// SRTP for one call: owns its keys, replay window and counters. Never log this object.
public final class SRTPSession: @unchecked Sendable {
    private let session: cmc_srtp_ref

    /// Keys are 16-byte master key + 14-byte salt, as carried in SDES.
    public init(outboundKey: Data, inboundKey: Data, ssrc: UInt32, tagBytes: Int) throws {
        guard outboundKey.count == 30, inboundKey.count == 30, [4, 10].contains(tagBytes) else {
            throw GalaxyError.crypto("Unsupported call encryption parameters.")
        }
        let value = outboundKey.withUnsafeBytes { out in
            inboundKey.withUnsafeBytes { input in
                cmc_srtp_create(out.bindMemory(to: UInt8.self).baseAddress,
                                input.bindMemory(to: UInt8.self).baseAddress, ssrc, Int32(tagBytes))
            }
        }
        guard let value else { throw GalaxyError.crypto("Could not initialize encrypted call audio.") }
        session = value
    }

    deinit { cmc_srtp_destroy(session) }

    public func protect(_ rtp: Data) throws -> Data {
        guard (12...4096).contains(rtp.count) else { throw GalaxyError.malformed("Invalid call packet length.") }
        var bytes = [UInt8](rtp) + [UInt8](repeating: 0, count: Int(cmc_srtp_trailer_size()))
        var count = Int32(rtp.count)
        guard cmc_srtp_protect(session, &bytes, &count) == 0 else { throw GalaxyError.crypto("Call packet encryption failed.") }
        return Data(bytes.prefix(Int(count)))
    }

    public func unprotect(_ srtp: Data) throws -> Data {
        guard (16...4096).contains(srtp.count) else { throw GalaxyError.malformed("Invalid encrypted call packet length.") }
        var bytes = [UInt8](srtp)
        var count = Int32(bytes.count)
        guard cmc_srtp_unprotect(session, &bytes, &count) == 0 else {
            throw GalaxyError.crypto("Rejected an unauthenticated or replayed call packet.")
        }
        return Data(bytes.prefix(Int(count)))
    }
}
#endif
