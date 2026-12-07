import Foundation
import CZlib

/// Gzip (RFC 1952) for clipboard metadata. Output is bounded.
public enum Gzip {
    public static let limit = 1 << 20

    public static func compress(_ data: Data) throws -> Data {
        guard data.count <= limit else { throw GalaxyError.malformed("Clipboard content is too large.") }
        return try run(data, inflating: false)
    }

    public static func decompress(_ data: Data) throws -> Data {
        guard data.count <= limit else { throw GalaxyError.malformed("Compressed clipboard data is too large.") }
        return try run(data, inflating: true)
    }

    private static func run(_ input: Data, inflating: Bool) throws -> Data {
        var stream = z_stream()
        let size = Int32(MemoryLayout<z_stream>.size)
        // windowBits 15+16 writes gzip; 15+32 reads gzip or zlib.
        let initCode = inflating
            ? inflateInit2_(&stream, 15 + 32, ZLIB_VERSION, size)
            : deflateInit2_(&stream, Z_DEFAULT_COMPRESSION, Z_DEFLATED, 15 + 16, 8, Z_DEFAULT_STRATEGY, ZLIB_VERSION, size)
        guard initCode == Z_OK else { throw GalaxyError.malformed("Compression could not start.") }
        defer { _ = inflating ? inflateEnd(&stream) : deflateEnd(&stream) }

        var source = [UInt8](input)
        var output = [UInt8](repeating: 0, count: limit + 1)
        let code: Int32 = source.withUnsafeMutableBufferPointer { src in
            output.withUnsafeMutableBufferPointer { dst in
                stream.next_in = src.baseAddress
                stream.avail_in = uInt(src.count)
                stream.next_out = dst.baseAddress
                stream.avail_out = uInt(dst.count)
                return inflating ? inflate(&stream, Z_FINISH) : deflate(&stream, Z_FINISH)
            }
        }
        guard code == Z_STREAM_END, stream.avail_in == 0, Int(stream.total_out) <= limit else {
            throw GalaxyError.malformed("Invalid or oversized compressed data.")
        }
        return Data(output.prefix(Int(stream.total_out)))
    }
}
