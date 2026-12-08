import Foundation
import Testing
@testable import Specimen

/// A document whose schema `S` is a string with `pattern`; JSON escapes the pattern.
func patternDocument(_ pattern: String, _ extra: [String: Any] = [:]) throws -> OpenAPIDocument {
    let string = extra.merging(["type": "string", "pattern": pattern]) { $1 }
    let root: [String: Any] = ["openapi": "3.1.0", "info": ["title": "T", "version": "1"], "paths": [String: Any](),
                               "components": ["schemas": ["S": string]]]
    return try OpenAPIDocument.read(try JSONSerialization.data(withJSONObject: root, options: .sortedKeys))
}

@Suite struct PatternSampleTests {
    static let head = """
    openapi: 3.1.0
    info: {title: T, version: "1"}
    paths: {}

    """

    static let realistic = [
        #"^[0-9]{5}(-[0-9]{4})?$"#,
        #"^\+[1-9][0-9]{7,14}$"#,
        #"^#(?:[0-9a-fA-F]{3}){1,2}$"#,
        #"^(0|[1-9]\d*)\.(0|[1-9]\d*)\.(0|[1-9]\d*)(?:-((?:0|[1-9]\d*|\d*[a-zA-Z-][0-9a-zA-Z-]*)(?:\.(?:0|[1-9]\d*|\d*[a-zA-Z-][0-9a-zA-Z-]*))*))?(?:\+([0-9a-zA-Z-]+(?:\.[0-9a-zA-Z-]+)*))?$"#,
        #"^[a-z0-9]+(?:-[a-z0-9]+)*$"#,
        #"^\d{4}-(0[1-9]|1[0-2])-(0[1-9]|[12]\d|3[01])$"#,
        #"^[A-Z]{2}$"#,
        #"^[0-9a-f]{8}-[0-9a-f]{4}-[1-5][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$"#,
        #"^[A-Z]{2}\d{2}[A-Z0-9]{11,30}$"#,
        #"^[A-Z]{6}\d{2}[A-EHLMPRST]\d{2}[A-Z]\d{3}[A-Z]$"#,
        #"^[A-Z]{2}[0-9]{4}$"#,
        #"^(draft|published|archived)$"#,
        #"^(?:https?|ftp)://[^\s/$.?#][^\s]*$"#,
        #"^([01]\d|2[0-3]):[0-5]\d$"#,
        #"^ssh-(rsa|dss|ed25519) |^ecdsa-sha2-nistp(256|384|521) "#,
        #"^[^@\s]+@[^@\s]+\.[a-z]{2,}$"#,
        #"^\S+?\.json$"#,
        #"prefix_[\w.\-]{3,}"#,
    ]

    @Test(arguments: realistic) func valuesMatchTheirPattern(_ pattern: String) throws {
        let document = try patternDocument(pattern)
        let s = schema("#/components/schemas/S")
        var values = [document.sample(s)]
        for seed in 1...200 {
            var generator = SeededGenerator(seed: UInt64(seed))
            values.append(document.randomSample(s, using: &generator))
        }
        #expect(values.filter { !document.validate($0, against: s).isEmpty } == [])
    }

    @Test func fixedValuesAreTheSameEverywhere() throws {
        let expected = [
            #"^[A-Z]{2}[0-9]{4}$"#: "AA0000",
            #"^[0-9]{5}(-[0-9]{4})?$"#: "00000",
            #"^#(?:[0-9a-fA-F]{3}){1,2}$"#: "#000",
            #"^(draft|published|archived)$"#: "draft",
            #"^\d{4}-(0[1-9]|1[0-2])-(0[1-9]|[12]\d|3[01])$"#: "0000-01-01",
            #"^[a-z]+(-[a-z]+)*$"#: "string",
            #"^\+[1-9][0-9]{7,14}$"#: "+10000000",
        ]
        for (pattern, text) in expected {
            #expect(try patternDocument(pattern).sample(schema("#/components/schemas/S")) == .string(text), "\(pattern)")
        }
        // `minLength` takes more repetitions, and `maxLength` picks the alternative that fits.
        #expect(try patternDocument("^[x-z]+$", ["minLength": 5, "maxLength": 8]).sample(schema("#/components/schemas/S")) == .string("xxxxx"))
        #expect(try patternDocument("^(abcdef|ab)$", ["maxLength": 3]).sample(schema("#/components/schemas/S")) == .string("ab"))
    }

    @Test func examplesFirstThenTheUsualValueIfItFitsThenThePattern() throws {
        let yaml = Self.head + #"""
        components:
          schemas:
            Contact:
              type: object
              properties:
                code: {type: string, pattern: '^[A-Z]{2}[0-9]{4}$'}
                given: {type: string, pattern: '^[A-Z]{2}[0-9]{4}$', example: XY1234}
                listed: {type: string, pattern: '^[A-Z]$', enum: [B, C]}
                day: {type: string, format: date, pattern: '^\d{4}-\d{2}-\d{2}$'}
                phone: {type: string, pattern: '^\+[1-9][0-9]{7,14}$'}
                email: {type: string, pattern: '^[a-z]+@example\.org$'}
                mail: {type: string, format: email, pattern: '^[^@]+@[^@]+\.[a-z]{2,}$'}
                name: {type: string}
        """#
        let document = try OpenAPIDocument.read(Data(yaml.utf8))
        let contact = schema("#/components/schemas/Contact")
        // The format's values fit their patterns, so they stay.
        #expect(document.sample(contact).jsonText()
            == #"{"code":"AA0000","given":"XY1234","listed":"B","day":"2026-01-15","phone":"+10000000","email":"a@example.org","mail":"user@example.com","name":"name"}"#)
        #expect(document.validate(document.sample(contact), against: contact, direction: .response) == [])
        for seed in 1...50 {
            var generator = SeededGenerator(seed: UInt64(seed))
            let value = document.randomSample(contact, using: &generator)
            #expect(document.validate(value, against: contact, direction: .response) == [])
        }
    }

    @Test(arguments: [#"(?=x)x"#, #"^(a)\1$"#, #"^\p{L}+$"#, #"(?i)abc"#, #"\bword\b"#, #"^a++$"#, #"[[:alpha:]]"#])
    func unsupportedSyntaxKeepsTheUsualValue(_ pattern: String) throws {
        let yaml = Self.head + """
        components:
          schemas:
            With: {type: object, properties: {code: {type: string, pattern: '\(pattern)'}, other: {type: string}}}
            Without: {type: object, properties: {code: {type: string}, other: {type: string}}}
        """
        let document = try OpenAPIDocument.read(Data(yaml.utf8))
        #expect(document.sample(schema("#/components/schemas/With")) == document.sample(schema("#/components/schemas/Without")))
        var first = SeededGenerator(seed: 9)
        var second = SeededGenerator(seed: 9)
        #expect(document.randomSample(schema("#/components/schemas/With"), using: &first)
            == document.randomSample(schema("#/components/schemas/Without"), using: &second))
    }

    @Test func theParserNamesWhatItDoesntRead() throws {
        #expect(throws: PatternSample.Failure.unsupported("(?=")) { try PatternSample("(?=x)") }
        #expect(throws: PatternSample.Failure.unsupported(#"\1"#)) { try PatternSample(#"(a)\1"#) }
        #expect(throws: PatternSample.Failure.unsupported(#"\p"#)) { try PatternSample(#"\p{L}"#) }
        #expect(throws: PatternSample.Failure.unsupported("(?i")) { try PatternSample("(?i)abc") }
        #expect(throws: PatternSample.Failure.tooDeep) { try PatternSample(String(repeating: "(", count: 33) + "a" + String(repeating: ")", count: 33)) }
        #expect(throws: PatternSample.Failure.tooLong) { try PatternSample(String(repeating: "a", count: 1_001)) }
        // A negated class picks from printable ASCII outside it.
        var none = SeededGenerator(seed: 0)
        #expect(try PatternSample("^[^a-zA-Z]$").text(minLength: 0, maxLength: nil, random: false, using: &none) == "0")
        #expect(try PatternSample(#"^\W\D$"#).text(minLength: 0, maxLength: nil, random: false, using: &none) == " a")
    }

    // MARK: minProperties

    static let objects = head + #"""
    components:
      schemas:
        Extra: {type: object, properties: {id: {type: integer}}, additionalProperties: {type: string}, minProperties: 3}
        Open: {type: object, properties: {id: {type: integer}}, minProperties: 2}
        Patterned:
          type: object
          properties: {id: {type: integer}}
          patternProperties: {'^x-[a-z]+$': {type: integer, minimum: 1}}
          additionalProperties: false
          minProperties: 5
        Both: {type: object, patternProperties: {'^only$': {type: boolean}}, additionalProperties: {type: string}, minProperties: 3}
        Closed: {type: object, properties: {id: {type: integer}}, additionalProperties: false, minProperties: 3}
        Untyped: {patternProperties: {'^[A-Z]{2}$': {type: string}}, minProperties: 2}
    """#

    @Test func minPropertiesAddsProperties() throws {
        let document = try OpenAPIDocument.read(Data(Self.objects.utf8))
        #expect(document.sample(schema("#/components/schemas/Extra")).jsonText() == #"{"id":0,"property1":"string","property2":"string"}"#)
        #expect(document.sample(schema("#/components/schemas/Open")).jsonText() == #"{"id":0,"property1":{}}"#)
        // After the usual `property1`, the pattern's one key, then `additionalProperties` again.
        #expect(document.sample(schema("#/components/schemas/Both")).jsonText() == #"{"property1":"string","only":true,"property2":"string"}"#)
        // Without a type, `patternProperties` makes it an object.
        #expect(document.sample(schema("#/components/schemas/Untyped")).object?.count == 2)
        for name in ["Extra", "Open", "Patterned", "Both", "Untyped"] {
            let s = schema("#/components/schemas/\(name)")
            #expect(document.validate(document.sample(s), against: s, direction: .response) == [], "\(name)")
            for seed in 1...50 {
                var generator = SeededGenerator(seed: UInt64(seed))
                #expect(document.validate(document.randomSample(s, using: &generator), against: s, direction: .response) == [], "\(name) \(seed)")
            }
        }
    }

    @Test func patternKeysAreDifferentAndTheSameOnEveryCall() throws {
        let document = try OpenAPIDocument.read(Data(Self.objects.utf8))
        let patterned = document.sample(schema("#/components/schemas/Patterned"))
        let keys = patterned.object?.keys ?? []
        // After the first, fixed keys come from a generator seeded the same on every run and platform.
        #expect(keys == ["id", "x-a", "x-lltw", "x-kpln", "x-vrw"])
        #expect(document.sample(schema("#/components/schemas/Patterned")) == patterned)
        var generator = SeededGenerator(seed: 4)
        let random = document.randomSample(schema("#/components/schemas/Patterned"), using: &generator).object?.keys ?? []
        #expect(random.count == 5 && Set(random).count == 5)
    }

    @Test func noWayToAddPropertiesStops() throws {
        let document = try OpenAPIDocument.read(Data(Self.objects.utf8))
        #expect(document.sample(schema("#/components/schemas/Closed")).jsonText() == #"{"id":0}"#)
        // One key is all `^only$` can give.
        let yaml = Self.head + """
        components:
          schemas:
            Only: {type: object, patternProperties: {'^only$': {type: integer}}, additionalProperties: false, minProperties: 3}
        """
        let only = try OpenAPIDocument.read(Data(yaml.utf8))
        #expect(only.sample(schema("#/components/schemas/Only")).jsonText() == #"{"only":0}"#)
    }
}
