import Foundation

/// Turns the ways a phone number can be written into one form, to tell whether two are the same number.
///
/// Numbers are compared whole, never by their last digits: a number written without its country code is
/// taken as one of `region`. A wrong name on a call is worse than none.
public struct PhoneNumberFormat: Sendable {
    /// Fewer digits than this is a service or extension number (112, 40404): it has no country code.
    static let shortest = 7

    /// Calling code of the home country; nil when the region is unknown.
    let homeCode: String?

    /// - region: ISO country code (`IT`) of the numbers written without a country code.
    public init(region: String?) {
        homeCode = region.flatMap { Self.codeByRegion[$0.uppercased()] }
    }

    /// Every number `raw` can stand for, the likeliest first. Two numbers are the same when they share one.
    /// Empty for text that isn't a phone number.
    func keys(for raw: String) -> [String] {
        // What follows a comma or semicolon is dialled after the call is answered.
        let written = raw.prefix { $0 != "," && $0 != ";" }
        var compact = ""
        for scalar in written.unicodeScalars {
            if scalar.properties.numericType == .decimal, let digit = Character(scalar).wholeNumberValue {
                compact += String(digit)
            } else if "+*#()".unicodeScalars.contains(scalar) {
                compact.unicodeScalars.append(scalar)
            } else if !Self.isSeparator(scalar) {
                return []
            }
        }
        // "+44 (0)20…": that zero is only dialled inside the country. Italian numbers keep it.
        if compact.hasPrefix("+") || compact.hasPrefix("00"), let zero = compact.range(of: "(0)") {
            let code = compact[..<zero.lowerBound].drop { $0 == "+" || $0 == "0" }
            if !Self.keepsZero.contains(String(code)) { compact.removeSubrange(zero) }
        }
        compact.removeAll { $0 == "(" || $0 == ")" }

        let hasPlus = compact.hasPrefix("+")
        let digits = String(compact.drop { $0 == "+" })
        guard !digits.isEmpty, !digits.contains("+") else { return [] }
        guard digits.count >= Self.shortest, digits.allSatisfy(\.isNumber) else { return ["=" + digits] }
        if hasPlus { return ["+" + digits] }
        if digits.hasPrefix("00") { return ["+" + digits.dropFirst(2)] }
        guard let homeCode else { return ["=" + digits] }
        if homeCode == "1", digits.hasPrefix("011"), digits.count > 11 { return ["+" + digits.dropFirst(3)] }

        var keys = ["+" + homeCode + digits]
        if let trunk = trunkPrefix(of: digits, code: homeCode) { keys.append("+" + homeCode + digits.dropFirst(trunk.count)) }
        // Networks and some address books leave out the plus.
        if digits.hasPrefix(homeCode), digits.count > 10 { keys.append("+" + digits) }
        return keys
    }

    /// The digits dialled before a number only inside its country ("0" in 020 7946 0958).
    private func trunkPrefix(of digits: String, code: String) -> String? {
        let trunk: String
        switch code {
        case "1": trunk = digits.count == 11 ? "1" : ""
        case "7": trunk = digits.count == 11 ? "8" : ""
        case "36": trunk = "06"
        default: trunk = Self.keepsZero.contains(code) ? "" : "0"
        }
        return !trunk.isEmpty && digits.hasPrefix(trunk) ? trunk : nil
    }

    /// Italy, San Marino, Ivory Coast and Congo: the leading zero is part of the number, also from abroad.
    private static let keepsZero: Set<String> = ["39", "378", "225", "242"]

    private static func isSeparator(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.properties.generalCategory {
        case .spaceSeparator, .dashPunctuation, .control, .format: true // Contacts wraps some numbers in direction marks
        default: scalar == "." || scalar == "/"
        }
    }

    private static let codeByRegion: [String: String] = {
        let regions: [(String, String)] = [
            ("1", "US CA AG AI AS BB BM BS DM DO GD GU JM KN KY LC MP MS PR SX TC TT VC VG VI"),
            ("7", "RU KZ"), ("20", "EG"), ("27", "ZA"), ("30", "GR"), ("31", "NL"), ("32", "BE"), ("33", "FR"), ("34", "ES"),
            ("36", "HU"), ("39", "IT VA"), ("40", "RO"), ("41", "CH"), ("43", "AT"), ("44", "GB GG IM JE"), ("45", "DK"),
            ("46", "SE"), ("47", "NO SJ"), ("48", "PL"), ("49", "DE"), ("51", "PE"), ("52", "MX"), ("53", "CU"), ("54", "AR"),
            ("55", "BR"), ("56", "CL"), ("57", "CO"), ("58", "VE"), ("60", "MY"), ("61", "AU CC CX"), ("62", "ID"), ("63", "PH"),
            ("64", "NZ"), ("65", "SG"), ("66", "TH"), ("81", "JP"), ("82", "KR"), ("84", "VN"), ("86", "CN"), ("90", "TR"),
            ("91", "IN"), ("92", "PK"), ("93", "AF"), ("94", "LK"), ("95", "MM"), ("98", "IR"), ("211", "SS"), ("212", "MA EH"),
            ("213", "DZ"), ("216", "TN"), ("218", "LY"), ("220", "GM"), ("221", "SN"), ("222", "MR"), ("223", "ML"), ("224", "GN"),
            ("225", "CI"), ("226", "BF"), ("227", "NE"), ("228", "TG"), ("229", "BJ"), ("230", "MU"), ("231", "LR"), ("232", "SL"),
            ("233", "GH"), ("234", "NG"), ("235", "TD"), ("236", "CF"), ("237", "CM"), ("238", "CV"), ("239", "ST"), ("240", "GQ"),
            ("241", "GA"), ("242", "CG"), ("243", "CD"), ("244", "AO"), ("245", "GW"), ("246", "IO"), ("248", "SC"), ("249", "SD"),
            ("250", "RW"), ("251", "ET"), ("252", "SO"), ("253", "DJ"), ("254", "KE"), ("255", "TZ"), ("256", "UG"), ("257", "BI"),
            ("258", "MZ"), ("260", "ZM"), ("261", "MG"), ("262", "RE YT"), ("263", "ZW"), ("264", "NA"), ("265", "MW"), ("266", "LS"),
            ("267", "BW"), ("268", "SZ"), ("269", "KM"), ("290", "SH"), ("291", "ER"), ("297", "AW"), ("298", "FO"), ("299", "GL"),
            ("350", "GI"), ("351", "PT"), ("352", "LU"), ("353", "IE"), ("354", "IS"), ("355", "AL"), ("356", "MT"), ("357", "CY"),
            ("358", "FI AX"), ("359", "BG"), ("370", "LT"), ("371", "LV"), ("372", "EE"), ("373", "MD"), ("374", "AM"), ("375", "BY"),
            ("376", "AD"), ("377", "MC"), ("378", "SM"), ("380", "UA"), ("381", "RS"), ("382", "ME"), ("383", "XK"), ("385", "HR"),
            ("386", "SI"), ("387", "BA"), ("389", "MK"), ("420", "CZ"), ("421", "SK"), ("423", "LI"), ("500", "FK"), ("501", "BZ"),
            ("502", "GT"), ("503", "SV"), ("504", "HN"), ("505", "NI"), ("506", "CR"), ("507", "PA"), ("508", "PM"), ("509", "HT"),
            ("590", "GP BL MF"), ("591", "BO"), ("592", "GY"), ("593", "EC"), ("594", "GF"), ("595", "PY"), ("596", "MQ"),
            ("597", "SR"), ("598", "UY"), ("599", "CW BQ"), ("670", "TL"), ("672", "NF"), ("673", "BN"), ("674", "NR"), ("675", "PG"),
            ("676", "TO"), ("677", "SB"), ("678", "VU"), ("679", "FJ"), ("680", "PW"), ("681", "WF"), ("682", "CK"), ("683", "NU"),
            ("685", "WS"), ("686", "KI"), ("687", "NC"), ("688", "TV"), ("689", "PF"), ("690", "TK"), ("691", "FM"), ("692", "MH"),
            ("850", "KP"), ("852", "HK"), ("853", "MO"), ("855", "KH"), ("856", "LA"), ("880", "BD"), ("886", "TW"), ("960", "MV"),
            ("961", "LB"), ("962", "JO"), ("963", "SY"), ("964", "IQ"), ("965", "KW"), ("966", "SA"), ("967", "YE"), ("968", "OM"),
            ("970", "PS"), ("971", "AE"), ("972", "IL"), ("973", "BH"), ("974", "QA"), ("975", "BT"), ("976", "MN"), ("977", "NP"),
            ("992", "TJ"), ("993", "TM"), ("994", "AZ"), ("995", "GE"), ("996", "KG"), ("998", "UZ"),
        ]
        var codes: [String: String] = [:]
        for (code, list) in regions { for region in list.split(separator: " ") { codes[String(region)] = code } }
        return codes
    }()
}

/// The names of the address book by phone number, ready in memory so that a ringing call never waits for them.
public struct ContactDirectory: Sendable {
    public struct Contact: Codable, Equatable, Sendable {
        /// The address book's own identifier.
        public var id: String
        public var name: String
        public var numbers: [String]

        public init(id: String, name: String, numbers: [String]) {
            self.id = id
            self.name = name
            self.numbers = numbers
        }
    }

    private struct Person: Sendable, Equatable {
        var id: String
        var name: String
    }

    /// A number found by its contact's name.
    public struct Match: Equatable, Sendable, Identifiable {
        public var name: String
        /// As the address book has it.
        public var number: String
        public var id: String { name + "\n" + number }

        public init(name: String, number: String) {
            self.name = name
            self.number = number
        }
    }

    private struct Entry: Sendable {
        var name: String
        /// The name's words, as `words(of:)` gives them.
        var words: [String]
        var numbers: [String]
    }

    private let format: PhoneNumberFormat
    private var people: [String: [Person]] = [:]
    /// Everyone with a name and a number, by name.
    private var entries: [Entry] = []

    public var isEmpty: Bool { entries.isEmpty }

    public init(_ contacts: [Contact] = [], region: String? = nil) {
        format = PhoneNumberFormat(region: region)
        for contact in contacts {
            let person = Person(id: contact.id, name: String(contact.name.trimmingCharacters(in: .whitespacesAndNewlines).prefix(64)))
            guard !person.name.isEmpty else { continue }
            for key in Set(contact.numbers.flatMap(format.keys(for:))) { people[key, default: []].append(person) }
            let numbers = contact.numbers.filter { !format.keys(for: $0).isEmpty }
            if !numbers.isEmpty { entries.append(Entry(name: person.name, words: Self.words(of: person.name), numbers: numbers)) }
        }
        entries.sort { ($0.words.joined(separator: " "), $0.name) < ($1.words.joined(separator: " "), $1.name) }
    }

    /// Lowercase and without accents, split at anything that isn't a letter or a digit.
    private static func words(of text: String) -> [String] {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
            .split { !$0.isLetter && !$0.isNumber }.map(String.init)
    }

    /// The numbers of the people whose name has, for every word of `text`, a word that starts with it. A number shows
    /// once, from the first of `directories` where it is found.
    public static func search(_ text: String, in directories: ContactDirectory..., limit: Int) -> [Match] {
        let wanted = words(of: text)
        guard !wanted.isEmpty else { return [] }
        var found: [Match] = []
        var seen: Set<String> = []
        for directory in directories {
            for entry in directory.entries where wanted.allSatisfy({ start in entry.words.contains { $0.hasPrefix(start) } }) {
                for number in entry.numbers {
                    let keys = directory.format.keys(for: number)
                    guard seen.isDisjoint(with: keys) else { continue }
                    seen.formUnion(keys)
                    found.append(Match(name: entry.name, number: number))
                    if found.count == limit { return found }
                }
            }
        }
        return found
    }

    /// The caller with the name the user gave them, from the first of `directories` that has one: it wins over
    /// the network's. Unchanged when the number is hidden or in none of them.
    public static func identify(_ caller: CallerID, in directories: ContactDirectory...) -> CallerID {
        guard let name = directories.lazy.compactMap({ $0.name(for: caller.number) }).first else { return caller }
        return CallerID(number: caller.number, name: name)
    }

    /// Who has this number; nil when it isn't in the address book.
    func name(for number: String) -> String? {
        // Two people can share a number (a home phone): both are named. More than two is a switchboard,
        // where any name would be a guess.
        let names = Set(matches(number).map(\.name)).sorted()
        return (1...2).contains(names.count) ? names.joined(separator: " / ") : nil
    }

    /// The one contact with this number; nil when there is none or several share it.
    public func contactID(for number: String) -> String? {
        let ids = Set(matches(number).map(\.id))
        return ids.count == 1 ? ids.first : nil
    }

    private func matches(_ number: String) -> [Person] {
        format.keys(for: number).lazy.compactMap { people[$0] }.first ?? []
    }
}
