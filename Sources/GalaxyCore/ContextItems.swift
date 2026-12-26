/// The LTV items of a context, the envelope shared by decoded advertisements and the extended context of
/// commands: bytes 14/15 give start and length of the area, and each item starts with a byte holding its
/// length (high nibble) and type (low nibble).
enum ContextItems {
    /// Nil when `raw` is not a context. The bytes come from other devices: `complete` is false when the area
    /// or an item runs past its end, and `items` then holds those before the damage. What else to refuse
    /// (empty items, an area inside the header) is up to the caller.
    static func read(_ raw: [UInt8]) -> (items: [(type: UInt8, value: [UInt8])], complete: Bool)? {
        guard raw.count >= 16, raw[13] & 0x0F == 1 else { return nil }
        var cursor = Int(raw[14])
        let end = cursor + Int(raw[15])
        guard end <= raw.count else { return ([], false) }
        var items: [(type: UInt8, value: [UInt8])] = []
        while cursor < end {
            let next = cursor + 1 + Int(raw[cursor] >> 4)
            guard next <= end else { return (items, false) }
            items.append((raw[cursor] & 0x0F, Array(raw[cursor + 1..<next])))
            cursor = next
        }
        return (items, true)
    }
}
