import Foundation
import Testing
@testable import GalaxyCore

/// Made-up names and numbers only.
@Suite struct CallerContactsTests {
    private func same(_ a: String, _ b: String, region: String? = "IT") -> Bool {
        let format = PhoneNumberFormat(region: region)
        return !Set(format.keys(for: a)).isDisjoint(with: format.keys(for: b))
    }

    private func directory(_ people: [(String, [String])], region: String? = "IT") -> ContactDirectory {
        ContactDirectory(people.enumerated().map { .init(id: "\($0.offset)", name: $0.element.0, numbers: $0.element.1) }, region: region)
    }

    @Test(arguments: ["+393330000001", "+39 333 000 0001", "0039 333 000 0001", "333 0000001", "333-000-0001", "(333) 000.0001",
                      "333/0000001", "393330000001", "\u{202A}+39 333 000 0001\u{202C}", "+39\u{00A0}333\u{2011}0000001",
                      "٣٣٣٠٠٠٠٠٠١", "3330000001,,12#"])
    func sameMobileHoweverWritten(_ written: String) {
        #expect(same("+393330000001", written))
        #expect(same("3330000001", written))
    }

    @Test func italianLandlinesKeepTheirZero() {
        #expect(same("+39 06 0000 0001", "06 00000001"))
        #expect(same("+39 (0)6 0000 0001", "0600000001"))
        #expect(!same("+39 6 0000 0001", "06 0000 0001"))
        // 011 is Turin here, not the prefix for calls abroad.
        #expect(same("011 0000 0001", "+39 011 0000 0001"))
    }

    @Test func domesticPrefixesOfOtherCountries() {
        #expect(same("+44 20 7946 0958", "020 7946 0958", region: "GB"))
        #expect(same("+44 (0)20 7946 0958", "0044 20 7946 0958", region: "IT"))
        #expect(same("+1 202 555 0143", "(202) 555-0143", region: "US"))
        #expect(same("+1 202 555 0143", "1-202-555-0143", region: "US"))
        #expect(same("011 39 333 000 0001", "+39 333 000 0001", region: "US"))
        #expect(same("+7 900 000 00 01", "8 900 000-00-01", region: "RU"))
        #expect(same("+36 1 000 0001", "06 1 000 0001", region: "HU"))
        #expect(same("+34 600 000 001", "600 000 001", region: "ES"))
    }

    @Test func similarNumbersAreDifferent() {
        #expect(!same("+39 333 000 0001", "+39 333 000 0002"))
        #expect(!same("+39 333 000 0001", "333 000 001")) // a digit missing
        #expect(!same("+39 333 000 0001", "000 0001")) // same ending only
        #expect(!same("+39 333 000 0001", "+1 333 000 0001")) // another country
        #expect(!same("+1 333 000 0001", "333 000 0001")) // written without a country: an Italian number
        #expect(!same("393 000 0001", "+39 300 00001")) // a mobile starting with 393, not a country code
    }

    @Test func shortNumbersMatchOnlyThemselves() {
        #expect(same("40404", "404 04"))
        #expect(!same("40404", "+39 40404"))
        #expect(!same("40404", "+39 333 0040404"))
        #expect(!same("112", "1120"))
        #expect(!same("*100#", "100"))
    }

    @Test func textIsNotANumber() {
        let format = PhoneNumberFormat(region: "IT")
        for text in ["", "+", "Anonymous", "1-800-EXAMPLE", "3330000001 x12", "+39+333"] { #expect(format.keys(for: text).isEmpty, "\(text)") }
    }

    @Test func unknownRegionStillMatchesWhatIsWrittenAlike() {
        #expect(same("+39 333 000 0001", "0039 3330000001", region: nil))
        #expect(same("333 000 0001", "333-0000001", region: nil))
        #expect(!same("+39 333 000 0001", "333 000 0001", region: nil))
    }

    @Test func contactsNameWinsOverTheNetworks() {
        let contacts = directory([("Anna Prova", ["333 000 0001", "06 0000 0001"])])
        #expect(ContactDirectory.identify(CallerID(number: "+393330000001", name: "A. PROVA"), in: contacts) == CallerID(number: "+393330000001", name: "Anna Prova"))
        #expect(ContactDirectory.identify(CallerID(number: "+390600000001", name: ""), in: contacts).label == "Anna Prova (+390600000001)")
        #expect(contacts.contactID(for: "+393330000001") == "0")
    }

    @Test func firstDirectoryWithTheNumberNamesIt() {
        let phone = directory([("Anna Telefono", ["+39 333 000 0001"])])
        let mac = directory([("Anna Mac", ["333 000 0001"]), ("Marco Mac", ["333 000 0002"])])
        func name(_ number: String) -> String { ContactDirectory.identify(CallerID(number: number, name: "Network"), in: phone, mac).name }
        #expect(name("+393330000001") == "Anna Telefono")
        #expect(name("+393330000002") == "Marco Mac")
        #expect(name("+393330000003") == "Network")
    }

    @Test func unknownAndHiddenCallersStayAsTheyCame() {
        let contacts = directory([("Anna Prova", ["333 000 0001", ""]), ("  ", ["333 000 0002"])])
        for caller in [CallerID(number: "+393330000002", name: "Network"), CallerID(number: "", name: "Anonymous"), CallerID(number: "", name: "")] {
            #expect(ContactDirectory.identify(caller, in: contacts) == caller)
            #expect(contacts.contactID(for: caller.number) == nil)
            #expect(ContactDirectory.identify(caller, in: ContactDirectory()) == caller)
        }
    }

    @Test func sharedNumbers() {
        let number = CallerID(number: "+390600000001", name: "")
        let couple = directory([("Marco Prova", ["0600000001"]), ("Anna Prova", ["+39 06 00000001", "06 0000 0001"])])
        #expect(ContactDirectory.identify(number, in: couple).name == "Anna Prova / Marco Prova")
        #expect(couple.contactID(for: number.number) == nil)
        let twice = directory([("Anna Prova", ["0600000001"]), ("Anna Prova", ["0600000001"])])
        #expect(ContactDirectory.identify(number, in: twice).name == "Anna Prova")
        let switchboard = directory([("A", ["0600000001"]), ("B", ["0600000001"]), ("C", ["0600000001"])])
        #expect(ContactDirectory.identify(number, in: switchboard) == number)
    }

    @Test func searchesByName() {
        let phone = directory([("Niccolò D'Amico", ["333 000 0001", "+39 333 000 0001", "06 0000 0001"]), ("Anna Prova", ["333 000 0002"]),
                               ("Annalisa Prova", [""])])
        let mac = directory([("Anna Mac", ["+39 333 000 0002"]), ("Bea Mac", ["+39 333 000 0003"])])
        func search(_ text: String, limit: Int = 9) -> [String] {
            ContactDirectory.search(text, in: phone, mac, limit: limit).map { "\($0.name): \($0.number)" }
        }
        let niccolo = ["Niccolò D'Amico: 333 000 0001", "Niccolò D'Amico: 06 0000 0001"]
        #expect(search("nicco") == niccolo)
        #expect(search(" AMICO  nic ") == niccolo)
        #expect(search("nic", limit: 1) == [niccolo[0]])
        // The phone's name wins for a number both have, and without a number there is nobody to write to.
        #expect(search("ann") == ["Anna Prova: 333 000 0002"])
        #expect(search("mac") == ["Anna Mac: +39 333 000 0002", "Bea Mac: +39 333 000 0003"])
        #expect(search("colò").isEmpty)
        #expect(search(" - ").isEmpty)
        #expect(!phone.isEmpty && directory([]).isEmpty)
    }
}
