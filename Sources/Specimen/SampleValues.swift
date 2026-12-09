import Foundation

/// The person an object's fields share, so that `email` goes with `name`.
struct PersonFrame {
    let looksLikePerson: Bool
    /// The object has a last-name field, so `name` is the first name.
    var hasLastName = false
    var person: Person?

    init(looksLikePerson: Bool) {
        self.looksLikePerson = looksLikePerson
    }
}

struct Person {
    let first: String
    let last: String
    let email: String
    let username: String

    var full: String { first + " " + last }

    /// Six times in ten Italian; first and last name always from the same country.
    static func random(using generator: inout some RandomNumberGenerator) -> Person {
        let names = Int.random(in: 0..<10, using: &generator) < 6
            ? SampleWords.italianNames : SampleWords.foreignNames.randomElement(using: &generator)!
        let first = names.first.randomElement(using: &generator)!
        let last = names.last.randomElement(using: &generator)!
        let a = first.lowercased()
        let b = last.lowercased()
        let local = switch Int.random(in: 0..<3, using: &generator) {
        case 0: a + "." + b
        case 1: String(a.prefix(1)) + "." + b
        default: a + b + String(Int.random(in: 10...99, using: &generator))
        }
        let domain = SampleWords.domains.randomElement(using: &generator)!
        return Person(first: first, last: last, email: local + "@" + domain, username: local)
    }
}

extension SampleBuilder {
    // MARK: Strings

    mutating func string(_ shape: Shape, name: String?, schemas: [OpenAPISchema]) -> String {
        let format = shape["format"]?.string
        let text: String
        if random {
            text = randomString(format: format, name: name)
        } else if let format, let fixed = Self.fixedText(format: format) {
            text = fixed
        } else {
            text = name ?? "string"
        }
        let plain = Self.fit(text, minimum: shape.integer("minLength"), maximum: shape.integer("maxLength"))
        // The usual value stays when it already fits the pattern: `user@example.com` reads better than `A@A.AA`.
        guard shape["pattern"] != nil, !accepts(plain, schemas) else { return plain }
        return patternText(shape, schemas: schemas) ?? plain
    }

    /// Text made from `pattern` within the length bounds, kept only if the whole schema accepts it.
    private mutating func patternText(_ shape: Shape, schemas: [OpenAPISchema]) -> String? {
        guard let pattern = shape["pattern"]?.string, let parsed = parsedPattern(pattern),
              let text = parsed.sample.text(minLength: shape.integer("minLength") ?? 0, maxLength: shape.integer("maxLength"),
                                            random: random, using: &generator)
        else { return nil }
        return accepts(text, schemas) ? text : nil
    }

    /// Pads with `x` up to `minLength`, at most 10,000 characters, and cuts at `maxLength`.
    static func fit(_ text: String, minimum: Int?, maximum: Int?) -> String {
        var text = text
        if let minimum, text.count < minimum { text += String(repeating: "x", count: max(min(minimum, 10_000) - text.count, 0)) }
        if let maximum, maximum >= 0, text.count > maximum { text = String(text.prefix(maximum)) }
        return text
    }

    static func fixedText(format: String) -> String? {
        switch format {
        case "date-time": "2026-01-15T09:30:00Z"
        case "date": "2026-01-15"
        case "time": "09:30:00Z"
        case "email", "idn-email": "user@example.com"
        case "uuid": "3fa85f64-5717-4562-b3fc-2c963f66afa6"
        case "uri", "url", "iri", "uri-reference", "iri-reference": "https://example.com"
        case "uri-template": "https://example.com/{id}"
        case "hostname", "idn-hostname": "example.com"
        case "ipv4": "192.0.2.1"
        case "ipv6": "2001:db8::1"
        case "byte": "U3RlZXB5"
        case "password": "password"
        case "duration": "P1D"
        case "regex": "^.*$"
        case "int32", "int64", "integer", "number", "decimal", "double", "float": "0"
        default: nil
        }
    }

    private mutating func randomString(format: String?, name: String?) -> String {
        switch format {
        case "date-time": return randomDate() + "T" + randomTime()
        case "date": return randomDate()
        case "time": return randomTime()
        case "email", "idn-email": return person().email
        case "uuid": return randomUUID()
        case "uri", "url", "iri", "uri-reference", "iri-reference":
            return "https://example.com/" + word() + "/" + String(Int.random(in: 1...999, using: &generator))
        case "hostname", "idn-hostname": return word() + ".example.com"
        case "ipv4":
            let network = ["192.0.2", "198.51.100", "203.0.113"].randomElement(using: &generator)!
            return network + "." + String(Int.random(in: 1...254, using: &generator))
        case "ipv6": return "2001:db8::" + String(Int.random(in: 1...0xFFFF, using: &generator), radix: 16)
        case "byte": return Data(word().utf8).base64EncodedString()
        case "duration": return "P" + String(Int.random(in: 1...30, using: &generator)) + "D"
        case "int32", "int64", "integer": return String(Int.random(in: 1...100_000, using: &generator))
        case "number", "decimal", "double", "float": return Self.text(of: Double(Int.random(in: 100...100_000, using: &generator)) / 100)
        default: break
        }
        if let name, let hinted = hinted(name) { return hinted }
        return (name ?? "text") + "-" + String(Int.random(in: 1...9999, using: &generator))
    }

    /// Field names are matched in English and Italian.
    private mutating func hinted(_ name: String) -> String? {
        let key = Self.normalized(name)
        let frame = people.last
        switch key {
        case "firstname", "givenname", "forename":
            return person().first
        case "lastname", "surname", "familyname", "cognome":
            return person().last
        case "fullname", "displayname", "nomecompleto", "nominativo", "contactname":
            return person().full
        case "name", "nome":
            if frame?.hasLastName == true { return person().first }
            return frame?.looksLikePerson == true ? person().full : nil
        case "email", "mail", "emailaddress", "posta", "postaelettronica":
            return person().email
        case "username", "login", "handle", "nickname":
            return person().username
        case "phone", "phonenumber", "telephone", "tel", "telefono", "cellulare", "cell", "mobile", "mobilephone":
            return "+39 3" + String(Int.random(in: 20...99, using: &generator)) + " " + String(Int.random(in: 100...999, using: &generator))
                + " " + String(Int.random(in: 1000...9999, using: &generator))
        case "city", "town", "citta", "comune", "locality":
            return SampleWords.cities.randomElement(using: &generator)!
        case "country", "countryname", "paese", "nazione":
            return SampleWords.countries.randomElement(using: &generator)!.name
        case "countrycode":
            return SampleWords.countries.randomElement(using: &generator)!.code
        case "street", "streetaddress", "address", "addressline", "addressline1", "indirizzo", "via":
            return SampleWords.streets.randomElement(using: &generator)! + " " + String(Int.random(in: 1...180, using: &generator))
        case "zip", "zipcode", "postalcode", "postcode", "cap":
            return String(Int.random(in: 10_000...98_168, using: &generator))
        case "company", "companyname", "azienda", "ragionesociale", "organization", "organisation", "employer":
            return SampleWords.companyNames.randomElement(using: &generator)! + " " + SampleWords.companyKinds.randomElement(using: &generator)!
                + " " + SampleWords.companyForms.randomElement(using: &generator)!
        case "website", "homepage", "url", "sito", "sitoweb":
            return "https://www." + word() + ".example"
        case "avatar", "avatarurl", "image", "imageurl", "photo", "photourl", "picture", "immagine", "foto":
            return "https://example.com/images/" + String(Int.random(in: 1...999, using: &generator)) + ".jpg"
        case "title", "titolo", "subject", "oggetto", "headline":
            return sentence(words: Int.random(in: 2...5, using: &generator), period: false)
        case "description", "descrizione", "summary", "note", "notes", "comment", "commento", "bio", "message", "messaggio", "text", "testo", "body":
            return sentence(words: Int.random(in: 6...14, using: &generator), period: true)
        case "color", "colour", "colore":
            return "#" + Self.hex(UInt64.random(in: 0...0xFFFFFF, using: &generator), digits: 6)
        case "currency", "valuta":
            return ["EUR", "USD", "GBP", "CHF"].randomElement(using: &generator)!
        case "language", "lang", "lingua", "locale":
            return ["it", "en", "de", "fr", "es"].randomElement(using: &generator)!
        default:
            return nil
        }
    }

    static func normalized(_ name: String) -> String {
        var bytes: [UInt8] = []
        bytes.reserveCapacity(name.utf8.count)
        for byte in name.utf8 {
            switch byte {
            case UInt8(ascii: "A")...UInt8(ascii: "Z"): bytes.append(byte + 32)
            case UInt8(ascii: "a")...UInt8(ascii: "z"), UInt8(ascii: "0")...UInt8(ascii: "9"): bytes.append(byte)
            default: break
            }
        }
        return String(decoding: bytes, as: UTF8.self)
    }

    func personFrame(_ shape: Shape) -> PersonFrame {
        let fields = Set(shape.properties.map { Self.normalized($0.name) })
        var looksLikePerson = !fields.isDisjoint(with: SampleWords.personFields)
        if !looksLikePerson, let named = shape.named, let name = Self.name(of: named)?.lowercased() {
            looksLikePerson = SampleWords.personSchemas.contains { name.contains($0) }
        }
        var frame = PersonFrame(looksLikePerson: looksLikePerson)
        frame.hasLastName = !fields.isDisjoint(with: ["lastname", "surname", "familyname", "cognome"])
        return frame
    }

    mutating func person() -> Person {
        guard let index = people.indices.last else { return Person.random(using: &generator) }
        if let person = people[index].person { return person }
        let person = Person.random(using: &generator)
        people[index].person = person
        return person
    }

    private mutating func word() -> String {
        SampleWords.lorem.randomElement(using: &generator)!
    }

    private mutating func sentence(words: Int, period: Bool) -> String {
        var text = (0..<words).map { _ in word() }.joined(separator: " ")
        text = text.prefix(1).uppercased() + text.dropFirst()
        return period ? text + "." : text
    }

    // MARK: Dates

    private mutating func randomDate() -> String {
        // 2024-01-01 to 2026-12-31, in days since 1970-01-01.
        let (year, month, day) = Self.civil(daysSince1970: Int.random(in: 19_723..<20_819, using: &generator))
        return String(year) + "-" + Self.padded(month) + "-" + Self.padded(day)
    }

    private mutating func randomTime() -> String {
        let seconds = Int.random(in: 0..<86_400, using: &generator)
        return Self.padded(seconds / 3600) + ":" + Self.padded(seconds / 60 % 60) + ":" + Self.padded(seconds % 60) + "Z"
    }

    /// Year, month and day (Howard Hinnant's `civil_from_days`).
    static func civil(daysSince1970 days: Int) -> (Int, Int, Int) {
        let z = days + 719_468
        let era = (z >= 0 ? z : z - 146_096) / 146_097
        let dayOfEra = z - era * 146_097
        let yearOfEra = (dayOfEra - dayOfEra / 1460 + dayOfEra / 36_524 - dayOfEra / 146_096) / 365
        let dayOfYear = dayOfEra - (365 * yearOfEra + yearOfEra / 4 - yearOfEra / 100)
        let shifted = (5 * dayOfYear + 2) / 153
        let day = dayOfYear - (153 * shifted + 2) / 5 + 1
        let month = shifted < 10 ? shifted + 3 : shifted - 9
        return (yearOfEra + era * 400 + (month <= 2 ? 1 : 0), month, day)
    }

    static func padded(_ number: Int) -> String {
        number < 10 ? "0" + String(number) : String(number)
    }

    // MARK: Identifiers

    private mutating func randomUUID() -> String {
        var high = UInt64.random(in: 0...UInt64.max, using: &generator)
        var low = UInt64.random(in: 0...UInt64.max, using: &generator)
        high = (high & 0xFFFF_FFFF_FFFF_0FFF) | 0x0000_0000_0000_4000
        low = (low & 0x3FFF_FFFF_FFFF_FFFF) | 0x8000_0000_0000_0000
        let text = Self.hex(high, digits: 16) + Self.hex(low, digits: 16)
        let parts = [0..<8, 8..<12, 12..<16, 16..<20, 20..<32].map { range in
            String(text.dropFirst(range.lowerBound).prefix(range.count))
        }
        return parts.joined(separator: "-")
    }

    static func hex(_ value: UInt64, digits: Int) -> String {
        let text = String(value, radix: 16)
        return String(repeating: "0", count: max(digits - text.count, 0)) + text
    }

    // MARK: Numbers

    struct Bounds {
        var lower: Double?
        var lowerOpen = false
        var upper: Double?
        var upperOpen = false
    }

    /// Exclusive bounds as 3.0 writes them (`true`) or as JSON Schema 2020-12 does (a number).
    /// Kept within ±10^15, so that converting them to `Int` can't trap.
    static func bounds(of shape: Shape) -> Bounds {
        let limit = 1e15
        var bounds = Bounds(lower: shape.number("minimum"), upper: shape.number("maximum"))
        switch shape["exclusiveMinimum"] {
        case .bool(true): bounds.lowerOpen = bounds.lower != nil
        case .number(let text):
            if let value = Double(text), value >= (bounds.lower ?? -.infinity) { bounds.lower = value; bounds.lowerOpen = true }
        default: break
        }
        switch shape["exclusiveMaximum"] {
        case .bool(true): bounds.upperOpen = bounds.upper != nil
        case .number(let text):
            if let value = Double(text), value <= (bounds.upper ?? .infinity) { bounds.upper = value; bounds.upperOpen = true }
        default: break
        }
        // `min` and `max` let NaN through, and `Int(.nan)` traps.
        bounds.lower = bounds.lower.flatMap { $0.isNaN ? nil : min(max($0, -limit), limit) }
        bounds.upper = bounds.upper.flatMap { $0.isNaN ? nil : min(max($0, -limit), limit) }
        return bounds
    }

    mutating func integer(_ shape: Shape) -> String {
        let bounds = Self.bounds(of: shape)
        let lower = bounds.lower.map { bounds.lowerOpen ? Int($0.rounded(.down)) + 1 : Int($0.rounded(.up)) }
        let upper = bounds.upper.map { bounds.upperOpen ? Int($0.rounded(.up)) - 1 : Int($0.rounded(.down)) }
        var value: Int
        if random {
            let from = lower ?? min(1, upper ?? 1)
            let to = max(upper ?? from + 999, from)
            value = Int.random(in: from...to, using: &generator)
        } else {
            value = 0
            if let lower, value < lower { value = lower }
            if let upper, value > upper { value = upper }
        }
        // The next multiple of the step, or the one before past `upper`.
        // A step near Int's limit would overflow: then the value stays.
        if let step = shape.integer("multipleOf"), step > 1 {
            var remainder = value % step
            if remainder < 0 { remainder += step }
            if remainder != 0 {
                let (next, overflow) = value.addingReportingOverflow(step - remainder)
                if !overflow { value = next }
            }
            if let upper, value > upper {
                let (previous, overflow) = value.subtractingReportingOverflow(step)
                if !overflow { value = previous }
            }
        }
        return String(value)
    }

    mutating func number(_ shape: Shape) -> String {
        let bounds = Self.bounds(of: shape)
        var value: Double
        if random {
            let from = bounds.lower ?? min(0, (bounds.upper ?? 1000) - 1000)
            let to = max(bounds.upper ?? from + 1000, from)
            value = ((from + (to - from) * Double.random(in: 0...1, using: &generator)) * 100).rounded() / 100
        } else {
            value = 0
        }
        if let lower = bounds.lower, value < lower || (bounds.lowerOpen && value <= lower) {
            value = bounds.lowerOpen ? lower + min(1, ((bounds.upper ?? lower + 2) - lower) / 2) : lower
        }
        if let upper = bounds.upper, value > upper || (bounds.upperOpen && value >= upper) {
            value = bounds.upperOpen ? upper - min(1, (upper - (bounds.lower ?? upper - 2)) / 2) : upper
        }
        // The tidy-up of decimals overflows past 1e298, and a step that is
        // infinite or tiny gives `inf` or `nan`, which aren't JSON: then the
        // multiple as it comes, or the value.
        if let step = shape.number("multipleOf"), step > 0 {
            let raw = (value / step).rounded(.up) * step
            let tidy = (raw * 1e10).rounded() / 1e10
            var multiple = tidy.isFinite ? tidy : raw
            if let upper = bounds.upper, multiple > upper { multiple -= step }
            if multiple.isFinite { value = multiple }
        }
        return Self.text(of: value)
    }

    static func text(of value: Double) -> String {
        if value.rounded() == value, abs(value) < 1e15 { return String(Int(value)) }
        return value.description
    }
}

/// Names have no accents, so that emails made from them are plain.
/// The domains are reserved for examples (RFC 2606).
enum SampleWords {
    typealias Names = (first: [String], last: [String])

    static var italianNames: Names { (firstNames, lastNames) }

    static let foreignNames: [Names] = [
        (["Emma", "Oliver", "Olivia", "James", "Amelia", "Jack", "Sophie", "Harry", "Grace", "Thomas"],
         ["Smith", "Johnson", "Brown", "Taylor", "Wilson", "Davies", "Evans", "Walker", "Clarke", "Wright"]),
        (["Camille", "Louis", "Chloe", "Hugo", "Manon", "Jules", "Lea", "Arthur", "Ines", "Lucas"],
         ["Martin", "Bernard", "Dubois", "Durand", "Moreau", "Laurent", "Simon", "Michel", "Lefebvre", "Leroy"]),
        (["Lukas", "Hannah", "Leon", "Mia", "Felix", "Lena", "Paul", "Emilia", "Jonas", "Clara"],
         ["Schmidt", "Fischer", "Weber", "Wagner", "Becker", "Hoffmann", "Koch", "Richter", "Wolf", "Neumann"]),
        (["Lucia", "Pablo", "Sofia", "Alejandro", "Carmen", "Diego", "Paula", "Javier", "Marina", "Sergio"],
         ["Garcia", "Lopez", "Martinez", "Sanchez", "Perez", "Gomez", "Fernandez", "Ruiz", "Diaz", "Moreno"]),
    ]

    static let firstNames = [
        "Giulia", "Marco", "Sara", "Luca", "Francesca", "Alessandro", "Chiara", "Matteo", "Elena", "Davide",
        "Martina", "Andrea", "Valentina", "Simone", "Federica", "Paolo", "Laura", "Stefano", "Anna", "Giorgio",
        "Silvia", "Riccardo", "Elisa", "Lorenzo", "Marta", "Tommaso", "Irene", "Fabio", "Beatrice", "Nicola",
    ]
    static let lastNames = [
        "Ferri", "Riva", "Colombo", "Rossi", "Bianchi", "Romano", "Ricci", "Marino", "Greco", "Bruno",
        "Gallo", "Conti", "Costa", "Fontana", "Moretti", "Barbieri", "Lombardi", "Esposito", "Rinaldi", "Caruso",
        "Ferrara", "Galli", "Martini", "Leone", "Longo", "Gentile", "Villa", "Serra", "Testa", "Pellegrini",
    ]
    static let domains = ["example.com", "example.net", "example.org"]
    static let cities = [
        "Milano", "Roma", "Torino", "Napoli", "Bologna", "Firenze", "Verona", "Genova", "Bari", "Padova",
        "Bergamo", "Brescia", "Trento", "Parma", "Varese", "Como", "Novara", "Pavia", "Lecco", "Monza",
    ]
    static let streets = [
        "Via Roma", "Via Garibaldi", "Corso Italia", "Via Mazzini", "Via Dante", "Viale Europa", "Via Verdi",
        "Piazza della Repubblica", "Via Manzoni", "Via Cavour",
    ]
    static let countries: [(name: String, code: String)] = [
        ("Italia", "IT"), ("Francia", "FR"), ("Germania", "DE"), ("Spagna", "ES"), ("Svizzera", "CH"),
        ("Austria", "AT"), ("Portogallo", "PT"), ("Paesi Bassi", "NL"), ("Belgio", "BE"), ("Grecia", "GR"),
    ]
    static let companyNames = ["Lariana", "Brera", "Verbano", "Ticino", "Meridiana", "Adda", "Sempione", "Navigli", "Euganea", "Ponente"]
    static let companyKinds = ["Tessuti", "Logistica", "Software", "Meccanica", "Alimentari", "Edilizia", "Consulenze", "Trasporti"]
    static let companyForms = ["S.r.l.", "S.p.A.", "S.n.c."]
    static let lorem = [
        "lorem", "ipsum", "dolor", "sit", "amet", "consectetur", "adipiscing", "elit", "sed", "do", "eiusmod",
        "tempor", "incididunt", "ut", "labore", "et", "dolore", "magna", "aliqua", "enim", "ad", "minim", "veniam",
        "quis", "nostrud", "exercitation", "ullamco", "laboris", "nisi", "aliquip", "ex", "ea", "commodo",
        "consequat", "duis", "aute", "irure", "in", "reprehenderit", "voluptate", "velit", "esse", "cillum",
        "fugiat", "nulla", "pariatur", "excepteur", "sint", "occaecat", "cupidatat", "non", "proident",
    ]
    /// In the form `normalized(_:)` gives.
    static let personFields: Set<String> = [
        "firstname", "givenname", "lastname", "surname", "familyname", "cognome", "email", "mail", "emailaddress",
        "phone", "phonenumber", "telefono", "cellulare", "username", "birthdate", "dateofbirth", "birthday", "datadinascita",
    ]
    static let personSchemas = [
        "user", "customer", "person", "people", "cliente", "utente", "persona", "author", "autore", "owner", "member",
        "contact", "contatto", "employee", "dipendente", "account", "profile", "profilo", "staff", "patient", "paziente",
        "student", "studente",
    ]
}
