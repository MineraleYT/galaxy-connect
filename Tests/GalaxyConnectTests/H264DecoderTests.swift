import CoreMedia
import Foundation
import GalaxyCore
import Testing
@testable import GalaxyConnect

/// Two 160x96 frames, one dark grey (40) and one lighter (120), already encoded: the test needs no video encoder.
@Suite struct H264DecoderTests {
    private let sps = Data(base64Encoded: "J0IAC6tBhvCOgA==")!
    private let pps = Data(base64Encoded: "KM48gA==")!
    private let units = [
        "JbggH///h6KAAIB/vvvvvvvvvuDIUDfUGddddddddddQZV1BnXXXXXXXXXUGVdQZ1111111111BlXUGddddddddddQZV1BnXXXXXXXXXUGVe",
        "IeEEF+AFCOI3iPEeI8R4jxHiPEeIgz/ngyefz+fz+fz+fz+fzwZ5/PBln8/n8/n8/n8/n88GefzwZZ/P5/P5/P5/P5/PBnn88GWfz+fz+fz+fz+fzwZ5/PBln8/n8/n8/n8/n88Gefw=",
    ].enumerated().map { index, nal in
        H264Depacketizer.AccessUnit(timestamp: UInt32(90_000 + index * 3000), nalUnits: [Data(base64Encoded: nal)!], complete: true)
    }

    /// Decodes on the decoder's queue, as the stream does, and waits for every frame.
    private func decode(_ body: @escaping (H264Decoder) -> Void) -> [CMSampleBuffer] {
        let queue = DispatchQueue(label: "test.decode")
        let frames = Frames()
        let decoder = H264Decoder(queue: queue) { frame in frames.add(frame) }
        queue.sync {
            body(decoder)
            decoder.invalidate()
        }
        return frames.all
    }

    private func middlePixel(_ image: CVImageBuffer) -> Int {
        CVPixelBufferLockBaseAddress(image, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(image, .readOnly) }
        return Int(CVPixelBufferGetBaseAddress(image)!.load(fromByteOffset: 48 * CVPixelBufferGetBytesPerRow(image) + 80 * 4, as: UInt8.self))
    }

    @Test func framesKeepSizeAndTimeAndShowAtOnce() throws {
        let frames = decode { [sps, pps, units] decoder in
            for unit in units { decoder.decode(unit, sps: sps, pps: pps) }
        }.sorted { $0.presentationTimeStamp < $1.presentationTimeStamp }
        #expect(frames.map(\.presentationTimeStamp) == units.map { CMTime(value: CMTimeValue($0.timestamp), timescale: 90_000) })
        for (frame, grey) in zip(frames, [40, 120]) {
            let format = try #require(frame.formatDescription)
            #expect(abs(middlePixel(try #require(frame.imageBuffer)) - grey) <= 4)
            #expect(CMVideoFormatDescriptionGetDimensions(format).width == 160)
            #expect(CMVideoFormatDescriptionGetDimensions(format).height == 96)
            #expect(CMFormatDescriptionGetMediaSubType(format) == kCVPixelFormatType_32BGRA)
            #expect(!frame.duration.isValid)
            let attachments = CMSampleBufferGetSampleAttachmentsArray(frame, createIfNecessary: false) as? [[CFString: Any]]
            #expect(attachments?.count == 1)
            #expect(attachments?.first?[kCMSampleAttachmentKey_DisplayImmediately] as? Bool == true)
        }
    }

    @Test func badParameterSetsWaitForTheNextKeyframe() {
        let frames = decode { [sps, pps, units] decoder in
            decoder.decode(units[0], sps: Data([0x67, 1, 2]), pps: Data([0x68, 2]))
            decoder.decode(units[1], sps: sps, pps: pps)
            #expect(decoder.stats.skipped == 1)
            // Sets from the session description, when the stream has none.
            decoder.fallbackParameterSets = [sps, pps]
            decoder.decode(units[0], sps: nil, pps: nil)
        }
        #expect(frames.count == 1)
    }
}

private final class Frames: @unchecked Sendable {
    private let lock = NSLock()
    private var frames: [CMSampleBuffer] = []

    func add(_ frame: CMSampleBuffer) { lock.withLock { frames.append(frame) } }
    var all: [CMSampleBuffer] { lock.withLock { frames } }
}
