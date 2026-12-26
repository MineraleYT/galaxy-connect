import Crypto
import Foundation
import Testing
@testable import GalaxyCore

/// Made-up names and numbers, and a phone played by the test.
@Suite struct PhoneBookTests {
    private let cards = """
    BEGIN:VCARD\r
    VERSION:3.0\r
    N:Prova;Anna;;;\r
    FN:Anna Prova\r
    TEL;TYPE=CELL:+39 333 000 0001\r
    TEL;TYPE=HOME:06-0000-0001\r
    END:VCARD\r

    """
    private let connected = PhoneBookSession.packet(0xA0, Data([0x10, 0, 0x20, 0, 0xCB, 0, 0, 0, 1]) + PhoneBookSession.header(0x4A, PhoneBookSession.target))

    private func body(_ code: UInt8, _ id: UInt8, _ text: some StringProtocol) -> Data {
        PhoneBookSession.packet(code, Data([0xCB, 0, 0, 0, 1]) + PhoneBookSession.header(id, Data(text.utf8)))
    }

    /// The answer of a Galaxy S26 Ultra.
    @Test func findsTheChannel() {
        let answer = Data([0x07, 0, 1, 0, 0x1E, 0, 0x1B, 0x35, 0x19, 0x36, 0, 0x16, 0x09, 0, 4, 0x35, 0x11, 0x35, 3, 0x19, 1, 0,
                           0x35, 5, 0x19, 0, 3, 0x08, 0x13, 0x35, 3, 0x19, 0, 8, 0])
        var search = PhoneBookSearch()
        #expect(search.receive(answer) == .channel(19))
        var split = PhoneBookSearch()
        #expect(split.receive(answer.prefix(20)) == nil)
        #expect(split.receive(answer.dropFirst(20)) == .channel(19))
        var empty = PhoneBookSearch()
        #expect(empty.receive(Data([0x07, 0, 1, 0, 5, 0, 2, 0x35, 0, 0])) == PhoneBookSearch.Answer.none)
        var error = PhoneBookSearch()
        #expect(error.receive(Data([0x01, 0, 1, 0, 2, 0, 3])) == PhoneBookSearch.Answer.none)
        #expect(PhoneBookSearch.request.count == 5 + Int(PhoneBookSearch.request[4]))
    }

    @Test func asksForNamesAndNumbersOnly() throws {
        var session = PhoneBookSession()
        #expect(session.start() == Data([0x80, 0, 26, 0x10, 0, 0x20, 0, 0x46, 0, 19]) + PhoneBookSession.target)
        guard case .send(let get)? = session.receive(connected).first else { Issue.record("no request"); return }
        #expect(get.prefix(8) == Data([0x83, 0, 83, 0xCB, 0, 0, 0, 1]))
        // The name (big-endian UTF-16) and the type.
        let name = Data([1, 0, 33] + "telecom/pb.vcf\0".utf8.flatMap { [0, $0] })
        #expect(get.dropFirst(8).prefix(51) == name + Data([0x42, 0, 18]) + Data("x-bt/phonebook\0".utf8))
        // Properties, vCard 3.0, everyone, from entry 1 (0 is the owner).
        #expect(get.suffix(24) == Data([0x4C, 0, 24, 6, 8, 0, 0, 0, 0, 0, 1, 0, 0x87, 7, 1, 1, 4, 2, 0xFF, 0xFF, 5, 2, 0, 1]))
    }

    @Test func lengthsOverOneByte() {
        let value = Data(repeating: 7, count: 300)
        #expect(PhoneBookSession.packet(0x83, PhoneBookSession.header(0x49, value)) == Data([0x83, 0x01, 0x32, 0x49, 0x01, 0x2F]) + value)
    }

    @Test(arguments: [1, 7, 4096]) func readsAnAnswerInParts(chunk: Int) {
        var session = PhoneBookSession()
        _ = session.start()
        _ = session.receive(connected)
        let half = cards.index(cards.startIndex, offsetBy: 40)
        #expect(session.receive(body(0x90, 0x48, cards[..<half])) == [.send(Data([0x83, 0, 8, 0xCB, 0, 0, 0, 1]))])
        let last = body(0xA0, 0x49, cards[half...])
        var outputs: [PhoneBookSession.Output] = []
        for start in stride(from: 0, to: last.count, by: chunk) { outputs += session.receive(last[start..<min(start + chunk, last.count)]) }
        #expect(outputs == [.finished(Data(cards.utf8))])
        #expect(session.receive(last).isEmpty) // over
    }

    @Test func tellsWhyThePhoneSaysNo() {
        var refused = PhoneBookSession()
        _ = refused.start()
        #expect(refused.receive(PhoneBookSession.packet(0xD3, Data([0x10, 0, 0x20, 0]))) == [.failed(.refused)])
        var locked = PhoneBookSession()
        _ = locked.start()
        _ = locked.receive(connected)
        #expect(locked.receive(PhoneBookSession.packet(0xD3, Data())) == [.failed(.locked)])
    }

    @Test(arguments: [Data([0xA0, 0, 2]), Data([0xA0, 0, 5, 0x10, 0]), Data([0xA0, 0, 10, 0x10, 0, 0x20, 0, 0x4A, 0, 9]),
                      Data([0xA0, 0, 10, 0x10, 0, 0x20, 0, 0x4A, 0, 1]), Data([0xA0, 0, 9, 0x10, 0, 0x20, 0, 0xCB, 0])])
    func malformedAnswersEndTheReading(_ answer: Data) {
        var session = PhoneBookSession()
        _ = session.start()
        #expect(session.receive(answer) == [.failed(.unexpected(0xA0))])
        #expect(session.receive(connected).isEmpty)
    }

    @Test func vCards() {
        let text = cards + "BEGIN:VCARD\r\nVERSION:3.0\r\nN:Rossi\\; e figli;Giulia;Maria;;\r\nFN:\r\nitem1.TEL:333\r\n  0000002\r\nEND:VCARD\r\n"
            + "BEGIN:VCARD\nORG:Prova\\, S.p.A.;Vendite\nTEL;TYPE=WORK:0200000001\nEND:VCARD\n"
            + "BEGIN:VCARD\r\nFN:Senza numero\r\nEND:VCARD\r\nBEGIN:VCARD\r\nTEL:0300000001\r\nEND:VCARD\r\nBEGIN:VCARD\r\nFN:Troncato"
        #expect(VCard.contacts(from: Data(text.utf8)) == [
            .init(id: "0", name: "Anna Prova", numbers: ["+39 333 000 0001", "06-0000-0001"]),
            .init(id: "1", name: "Giulia Maria Rossi; e figli", numbers: ["333 0000002"]),
            .init(id: "2", name: "Prova, S.p.A.", numbers: ["0200000001"]),
        ])
        #expect(VCard.contacts(from: Data([0xFF, 0x0A, 0x3A, 0x0A])).isEmpty)
    }

    @Test func fileIsUnreadableWithoutTheKey() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("phone-book")
        let file = PhoneBookFile(url: url)
        let key = SymmetricKey(size: .bits256)
        #expect(file.load(key: key) == nil)
        let contacts = VCard.contacts(from: Data(cards.utf8))
        try file.save(PhoneBookCopy(device: "phone", readAt: Date(timeIntervalSince1970: 0), contacts: contacts), key: key)
        #expect(file.load(key: key)?.contacts == contacts)
        #expect(file.load(key: SymmetricKey(size: .bits256)) == nil)
        var stored = try Data(contentsOf: url)
        #expect(stored.range(of: Data("Anna".utf8)) == nil)
        #expect(try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int == 0o600)
        stored[stored.count - 1] ^= 1
        try stored.write(to: url)
        #expect(file.load(key: key) == nil)
        file.delete()
        #expect(!FileManager.default.fileExists(atPath: url.path))
    }
}
