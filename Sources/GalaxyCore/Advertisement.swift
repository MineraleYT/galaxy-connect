import Foundation
import Crypto

/// Decodes Samsung "MCF" BLE manufacturer data.
///
/// Layout (after the company id `75 00`): `02 18 <check> <flags> ...`.
/// Personal fields are length-type-value items (high nibble = length,
/// low nibble = type) XOR-obfuscated with SHA-256(account fingerprint).
/// A match only means "probably a device on this account"; the handshake
/// is what authenticates it.
///
/// Algorithm documented by galaxy-continuity-mac (MIT), see NOTICE.md.
public enum Advertisement {
    public static let samsungCompanyID: [UInt8] = [0x75, 0x00]
    static let header: [UInt8] = [0x02, 0x18]
    /// Checksums rotate every 12 hours; the current and previous windows are accepted.
    static let rotationMillis: Int64 = 43_200_000

    enum FieldType: UInt8 {
        case cocPSM = 1
        case additionalInfo = 4
    }

    /// A decoded, de-obfuscated advertisement.
    public struct Context: Equatable, Sendable {
        /// Normalized frame. Bytes 14/15 give start and length of the LTV area.
        public let raw: [UInt8]

        var fields: [(type: UInt8, value: ArraySlice<UInt8>)] {
            var out: [(UInt8, ArraySlice<UInt8>)] = []
            var cursor = Int(raw[14])
            let end = cursor + Int(raw[15])
            while cursor < end {
                let count = Int(raw[cursor] >> 4), type = raw[cursor] & 0x0F
                cursor += 1
                guard count > 0, cursor + count <= end else { break }
                out.append((type, raw[cursor..<cursor + count]))
                cursor += count
            }
            return out
        }

        /// L2CAP channel the phone listens on (big-endian), if advertised.
        public var cocPSM: UInt16? {
            guard let value = fields.first(where: { $0.type == FieldType.cocPSM.rawValue })?.value, value.count >= 5 else { return nil }
            let psm = UInt16(value[value.startIndex]) << 8 | UInt16(value[value.startIndex + 1])
            return psm == 0 ? nil : psm
        }

        /// Whether the frame says which device it is from (see `matches`).
        public var hasAddressHint: Bool { fields.contains { $0.type == FieldType.additionalInfo.rawValue } }

        /// The address hint carries the last 2 (phones) or 3 (PCs) bytes of the
        /// Bluetooth address, after one leading byte.
        public func matches(_ address: BluetoothAddress) -> Bool {
            guard let value = fields.first(where: { $0.type == FieldType.additionalInfo.rawValue })?.value,
                  value.count == 3 || value.count == 4 else { return false }
            let hint = Array(value.dropFirst())
            return hint == Array(address.bytes[3..<(3 + hint.count)])
        }
    }

    /// Returns the de-obfuscated context if `manufacturer` belongs to the account.
    public static func decode(_ manufacturer: Data, fingerprint: Data, target: BluetoothAddress? = nil, now: Date = Date()) -> Context? {
        let bytes = [UInt8](manufacturer)
        guard bytes.count <= 512, Array(bytes.prefix(2)) == samsungCompanyID, (2...128).contains(fingerprint.count) else { return nil }
        let packet = Array(bytes.dropFirst(2))
        guard packet.count >= 14 else { return nil }

        // macOS may glue the legacy advertisement and its extended scan response
        // under one company id. Try each frame that starts with the header.
        let starts = [0] + (2..<(packet.count - 1)).filter { packet[$0] == header[0] && packet[$0 + 1] == header[1] }
        guard starts.count <= 4 else { return nil }
        let table = [UInt8](SHA256.hash(data: fingerprint))
        let rotation = Int(Int64(now.timeIntervalSince1970 * 1000) / rotationMillis)

        for (i, start) in starts.enumerated().reversed() {
            let end = i + 1 < starts.count ? starts[i + 1] : packet.count
            for limit in Set([end, packet.count]).sorted(by: >) {
                guard let context = decodeFrame(Array(packet[start..<limit]), table: table, fingerprint: [UInt8](fingerprint), rotation: rotation) else { continue }
                if let target, !context.matches(target) { continue }
                return context
            }
        }
        return nil
    }

    static func decodeFrame(_ frame: [UInt8], table: [UInt8], fingerprint: [UInt8], rotation: Int) -> Context? {
        guard frame.count >= 14, frame[0] == header[0], frame[1] == header[1] else { return nil }
        var raw = frame

        if raw[3] & 0x80 != 0 {
            // Legacy frame: account membership is a 40-bit Bloom filter.
            let length = Int(raw[3] >> 4)
            guard raw[3] & 0x0F == 1, length >= 10, legacyAccountMatches(raw, fingerprint: fingerprint, rotation: rotation) else { return nil }
            let seed = Int(raw[4..<9].reduce(0, ^)) % 32
            for i in 9..<raw.count { raw[i] ^= table[(seed + i) % 32] }
            let firstEnd = 4 + length
            guard firstEnd <= raw.count else { return nil }
            // Drop the five Bloom bytes from the CoC field and rebuild the
            // envelope used by extended frames, so callers see one format.
            let fields = [UInt8((length - 5) << 4 | 1)] + Array(raw[9..<firstEnd]) + Array(raw[firstEnd...])
            guard fields.count <= 255 else { return nil }
            raw = [0x02, 0x18, 0, 0, raw[2]] + [UInt8](repeating: 0, count: 8) + [0x21, 16, UInt8(fields.count)] + fields
        } else {
            // Extended frame: one-byte checksum over the rotating table.
            guard raw.count >= 16, raw[3] & 0x40 == 0, raw[13] & 0x0F == 1 else { return nil }
            let checks: [UInt8] = [rotation, rotation - 1].map { r in
                var check: UInt8 = 0
                for i in 0..<10 { check ^= table[((i - r) % 32 + 32) % 32] }
                return check
            }
            guard checks.contains(raw[2]) else { return nil }
            let start = Int(raw[14]), length = Int(raw[15])
            guard start >= 16, start <= raw.count, length <= raw.count - start else { return nil }
            let seed = Int(raw[5..<13].reduce(0, ^)) % 32
            for i in start..<(start + length) { raw[i] ^= table[(seed + i) % 32] }
            raw = Array(raw.prefix(start + length))
        }

        // Every LTV item must fit inside the declared area.
        var cursor = Int(raw[14])
        let end = cursor + Int(raw[15])
        guard end <= raw.count else { return nil }
        while cursor < end {
            let count = Int(raw[cursor] >> 4)
            cursor += 1
            guard count > 0, cursor + count <= end else { return nil }
            cursor += count
        }
        return Context(raw: raw)
    }

    static func legacyAccountMatches(_ raw: [UInt8], fingerprint: [UInt8], rotation: Int) -> Bool {
        let n = fingerprint.count
        var flip = [UInt8](repeating: 0, count: 5)
        var remaining = 20
        for bit in 0..<40 where Int(fingerprint[bit % n]) % (40 - bit) < remaining {
            flip[4 - bit / 8] |= UInt8(1 << (bit % 8))
            remaining -= 1
        }
        for r in [rotation, rotation - 1] {
            var account = [UInt8](repeating: 0, count: n)
            for i in 0..<n { account[((i + r) % n + n) % n] = fingerprint[i] }
            var mask = [UInt8](repeating: 0, count: 5)
            var total = 0
            for _ in 0..<9 {
                let digest: [UInt8] = Array(SHA256.hash(data: Data(account)))
                for byte in digest { total += Int(Int8(bitPattern: byte)) }
                let bit: Int = abs(total) % 40
                mask[4 - bit / 8] |= UInt8(1 << (bit % 8))
                account[0] &+= 1
            }
            var matches = true
            for i in 0..<5 {
                let observed: UInt8 = raw[4 + i] ^ flip[i]
                if observed & mask[i] != mask[i] { matches = false }
            }
            if matches { return true }
        }
        return false
    }
}
