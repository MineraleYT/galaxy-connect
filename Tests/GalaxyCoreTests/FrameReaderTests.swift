import Foundation
import Testing
@testable import GalaxyCore

@Suite struct FrameReaderTests {
    /// Frames come out the same however the bytes are split.
    @Test func splitsDoNotMatter() throws {
        var random = SystemRandomNumberGenerator()
        for _ in 0..<200 {
            let frames = (0..<Int.random(in: 1...12, using: &random)).map { _ in
                Data((0..<Int.random(in: 0...400, using: &random)).map { _ in UInt8.random(in: 0...255, using: &random) })
            }
            var stream = frames.reduce(Data()) { $0 + FrameReader.frame($1) }
            var reader = FrameReader(), out: [Data] = []
            while !stream.isEmpty {
                let count = min(stream.count, Int.random(in: 1...300, using: &random))
                reader.append(Data(stream.prefix(count)))
                stream = Data(stream.dropFirst(count))
                while let frame = try reader.next() { out.append(frame) }
            }
            #expect(out == frames)
        }
    }

    @Test func limitStillHoldsAfterEarlierFrames() throws {
        var reader = FrameReader(maximumFrame: 10)
        reader.append(FrameReader.frame(Data([1, 2])) + FrameReader.frame(Data(count: 11)))
        #expect(try reader.next() == Data([1, 2]))
        #expect(throws: GalaxyError.self) { try reader.next() }
    }

    /// Took about half a second when each frame shifted the whole buffer (release build).
    @Test func burstOfEmptyFramesIsQuick() throws {
        var reader = FrameReader(), count = 0
        reader.append(Data(count: 256 * 1024))
        let clock = ContinuousClock.now
        while try reader.next() != nil { count += 1 }
        #expect(count == 262_144)
        #expect(clock.duration(to: .now) < .seconds(5))
    }
}
