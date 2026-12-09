import Foundation
import Testing
@testable import Specimen

/// SplitMix64: the same numbers for the same seed, on every platform.
struct SeededGenerator: RandomNumberGenerator {
    var state: UInt64

    init(seed: UInt64) { state = seed }

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

func schema(_ reference: String) -> OpenAPISchema {
    OpenAPISchema(value: .object(OrderedObject([.init(key: "$ref", value: .string(reference))])), place: OpenAPIPlace(file: 0, pointer: ""))
}

@Suite struct SampleTests {
    // MARK: Fixed

    @Test func fixedDataFromTheSchemas() throws {
        let document = try read("samples.yaml")
        let customer = document.sample(schema("#/components/schemas/Customer"), options: OpenAPISampleOptions(pathParameters: ["id": "42"]))
        #expect(customer.jsonText() == #"{"id":42,"nome":"nome","email":"user@example.com","creato_il":"2026-01-15T09:30:00Z","attivo":true,"versione":0}"#)
        let order = document.sample(schema("#/components/schemas/Order"), options: OpenAPISampleOptions(pathParameters: ["id": "O-9"]))
        #expect(order.jsonText() == #"{"id":"O-9","stato":"aperto","cliente_id":"cliente_id","totale":0,"righe":[]}"#)
        // The same on every call.
        #expect(document.sample(schema("#/components/schemas/Order")) == document.sample(schema("#/components/schemas/Order")))
    }

    @Test func requestsLeaveOutReadOnlyAndResponsesWriteOnly() throws {
        let document = try read("samples.yaml")
        let request = document.sample(schema("#/components/schemas/Customer"), options: OpenAPISampleOptions(direction: .request))
        #expect(request.object?.keys == ["id", "nome", "email", "creato_il", "attivo", "password"])
    }

    @Test func pathParametersFillTheTopLevelOnly() throws {
        let document = try read("samples.yaml")
        let customer = schema("#/components/schemas/Customer")
        // `customerId` fills `id`, as `petId` does in Petstore.
        #expect(document.sample(customer, options: OpenAPISampleOptions(pathParameters: ["customerId": "7"]))["id"] == .number("7"))
        // Two candidates: neither.
        #expect(document.sample(customer, options: OpenAPISampleOptions(pathParameters: ["customerId": "7", "orderId": "9"]))["id"] == .number("0"))
        // Not a number for an integer: built as usual.
        #expect(document.sample(customer, options: OpenAPISampleOptions(pathParameters: ["id": "abc"]))["id"] == .number("0"))
        // The lines of an order are not the order itself.
        let order = document.sample(schema("#/components/schemas/Order"), options: OpenAPISampleOptions(pathParameters: ["id": "O-9"]))
        #expect(order["id"] == .string("O-9"))
    }

    @Test func aSchemaThatContainsItselfStops() throws {
        let document = try read("samples.yaml")
        let category = document.sample(schema("#/components/schemas/Category"))
        // A required property gets `{}`; an optional one is left out.
        #expect(category.jsonText() == #"{"name":"name","parent":{},"children":[{"name":"name","parent":{}}]}"#)
        let orders = try read("orders.yaml")
        #expect(orders.sample(schema("#/components/schemas/Order"))["righe"] == .array([]))
    }

    @Test func oneOfTakesTheFirstWithItsDiscriminator() throws {
        let document = try read("samples.yaml")
        #expect(document.sample(schema("#/components/schemas/Pet")).jsonText() == #"{"petType":"gatto","name":"name","indoor":true}"#)
        // A subtype on its own doesn't know the discriminator.
        #expect(document.sample(schema("#/components/schemas/Dog")).jsonText() == #"{"petType":"petType","name":"name","barks":true}"#)
    }

    @Test func boundsFormatsAndKeywords() throws {
        let document = try read("samples.yaml")
        let value = document.sample(schema("#/components/schemas/Bounds"))
        #expect(value.jsonText() == """
        {"age":18,"open":1,"step":5,"price":-2,"code":"codexx","tags":["string","string"],"nothing":[],"maybe":"2026-01-15",\
        "onlyNull":null,"constant":"fisso","withExample":"Mario Rossi","withDefault":7,"map":{"property1":0},"free":{},\
        "uuid":"3fa85f64-5717-4562-b3fc-2c963f66afa6"}
        """)
    }

    @Test func keywordsBesideAReferenceCountIn31Only() throws {
        let document = try read("samples.yaml")
        #expect(document.sample(schema("#/components/schemas/Wrapped")).jsonText() == #"{"customer":{"id":1,"nome":"Beside"}}"#)
        let old = try read("samples30.yaml")
        #expect(old.sample(schema("#/components/schemas/Numbers")).jsonText() == #"{"open":1,"below":9,"note":"note","customer":{"id":0}}"#)
    }

    @Test func swagger2SubtypesNameTheirDiscriminator() throws {
        let document = try read("swagger-pets.yaml")
        #expect(document.sample(schema("#/definitions/Cat")).jsonText()
            == #"{"petType":"Cat","name":"name","owner":{"firstName":"firstName","lastName":"lastName","email":"email","photo":"photo"},"huntingSkill":"clueless"}"#)
        #expect(document.sample(schema("#/definitions/Pet"))["petType"] == .string("Pet"))
        // An `enum` without the schema's name wins, as in Azure's files.
        #expect(document.sample(schema("#/definitions/Source")).jsonText() == #"{"kind":"DataShare"}"#)
        #expect(document.validate(document.sample(schema("#/definitions/Source")), against: schema("#/definitions/Source")) == [])
    }

    @Test func manyValuesStopAtTheLimit() throws {
        // Six levels of ten items: a million values without the limit.
        var level = #"{"type": "string"}"#
        for _ in 0..<6 { level = #"{"type": "array", "minItems": 10, "items": \#(level)}"# }
        let text = #"{"openapi": "3.1.0", "info": {"title": "t", "version": "1"}, "paths": {}, "components": {"schemas": {"Wide": \#(level)}}}"#
        let document = try OpenAPIDocument.read(Data(text.utf8))
        let value = document.sample(schema("#/components/schemas/Wide"), options: OpenAPISampleOptions(maxValues: 500))
        #expect(Self.count(value) <= 520)
        var generator = SeededGenerator(seed: 1)
        let random = document.randomSample(schema("#/components/schemas/Wide"), options: OpenAPISampleOptions(maxValues: 500), using: &generator)
        #expect(Self.count(random) <= 520)
        // Deep nesting comes out empty past the depth.
        let deep = document.sample(schema("#/components/schemas/Wide"), options: OpenAPISampleOptions(maxDepth: 2))
        #expect(deep.array?.first?.array?.first == .array([]))
    }

    static func count(_ value: OpenAPIValue) -> Int {
        switch value {
        case .array(let items): 1 + items.map(count).reduce(0, +)
        case .object(let object): 1 + object.entries.map { count($0.value) }.reduce(0, +)
        default: 1
        }
    }

    // MARK: Random

    @Test func randomDataChangesAndKeepsTheRules() throws {
        let document = try read("samples.yaml")
        let bounds = schema("#/components/schemas/Bounds")
        var generator = SeededGenerator(seed: 42)
        var seen: Set<OpenAPIValue> = []
        for _ in 0..<200 {
            let value = document.randomSample(bounds, using: &generator)
            seen.insert(value)
            let age = try #require(value["age"]?.int)
            #expect((18...99).contains(age))
            #expect(try #require(value["open"]?.int) >= 1)
            let step = try #require(value["step"]?.int)
            #expect(step >= 5 && step % 5 == 0)
            #expect(try #require(value["price"]?.double) < -1)
            #expect((6...8).contains(try #require(value["code"]?.string).count))
            #expect(try #require(value["tags"]?.array).count >= 2)
            #expect(value["nothing"] == .array([]))
            #expect(try #require(value["maybe"]?.string).count == 10)
            #expect(value["constant"] == .string("fisso"))
            #expect(value["withExample"] != .string("Mario Rossi"))
            #expect((1...3).contains(try #require(value["map"]?.object).count))
            let uuid = try #require(value["uuid"]?.string)
            #expect(UUID(uuidString: uuid) != nil && Array(uuid)[14] == "4")
        }
        #expect(seen.count == 200)
    }

    @Test func theSameSeedGivesTheSameData() throws {
        let document = try read("samples.yaml")
        var first = SeededGenerator(seed: 7)
        var second = SeededGenerator(seed: 7)
        let customer = schema("#/components/schemas/Customer")
        let a = document.randomSample(customer, using: &first)
        #expect(a == document.randomSample(customer, using: &second))
        #expect(a != document.randomSample(customer, using: &first))
    }

    /// The country of a first and last name: 0 Italian, then the foreign ones.
    static func country(_ first: String, _ last: String) -> Int? {
        let all = [SampleWords.italianNames] + SampleWords.foreignNames
        let ofFirst = all.firstIndex { $0.first.contains(first) }
        return ofFirst != nil && all[ofFirst!].last.contains(last) ? ofFirst : nil
    }

    @Test func aPersonsFieldsGoTogether() throws {
        let document = try read("samples.yaml")
        var generator = SeededGenerator(seed: 3)
        var countries: [Int: Int] = [:]
        for _ in 0..<200 {
            let customer = document.randomSample(schema("#/components/schemas/Customer"), options: OpenAPISampleOptions(pathParameters: ["id": "42"]),
                                                 using: &generator)
            #expect(customer["id"] == .number("42"))
            let name = try #require(customer["nome"]?.string)
            let parts = name.split(separator: " ")
            #expect(parts.count == 2)
            let country = try #require(Self.country(String(parts[0]), String(parts[1])), "\(name)")
            countries[country, default: 0] += 1
            #expect(try #require(customer["email"]?.string).contains(parts[1].lowercased() + "@") || customer["email"]?.string?.contains(parts[1].lowercased()) == true)
            #expect(try #require(customer["creato_il"]?.string).hasSuffix("Z"))
            // With a last-name field, `nome` is the first name.
            let contact = document.randomSample(schema("#/components/schemas/Contact"), using: &generator)
            let first = try #require(contact["nome"]?.string)
            let last = try #require(contact["cognome"]?.string)
            #expect(Self.country(first, last) != nil, "\(first) \(last)")
            #expect(try #require(contact["email"]?.string).contains(last.lowercased()))
            #expect(SampleWords.cities.contains(try #require(contact["citta"]?.string)))
            #expect(try #require(contact["note"]?.string).hasSuffix("."))
        }
        // Mostly Italian, and every other country too.
        #expect(countries.keys.sorted() == [0, 1, 2, 3, 4])
        #expect(countries[0]! > 80 && countries[0]! < 160)
        // An object that isn't a person keeps `name` plain.
        let pet = document.randomSample(schema("#/components/schemas/Dog"), using: &generator)
        #expect(try #require(pet["name"]?.string).hasPrefix("name-"))
    }

    @Test func oneOfPicksAnAlternativeAtRandom() throws {
        let document = try read("samples.yaml")
        var generator = SeededGenerator(seed: 11)
        var kinds: Set<String> = []
        for _ in 0..<40 {
            let pet = document.randomSample(schema("#/components/schemas/Pet"), using: &generator)
            kinds.insert(try #require(pet["petType"]?.string))
            #expect(pet != .null)
        }
        #expect(kinds == ["gatto", "Dog"])
    }

    @Test func civilDates() {
        #expect(SampleBuilder<SeededGenerator>.civil(daysSince1970: 0) == (1970, 1, 1))
        #expect(SampleBuilder<SeededGenerator>.civil(daysSince1970: 19_723) == (2024, 1, 1))
        #expect(SampleBuilder<SeededGenerator>.civil(daysSince1970: 19_782) == (2024, 2, 29))
        #expect(SampleBuilder<SeededGenerator>.civil(daysSince1970: 20_818) == (2026, 12, 31))
    }

    /// `multipleOf: 1e300` gave `inf`, which isn't JSON; `1e400` reads as infinity and gave `nan`.
    @Test func aStepTooBigOrTooSmallLeavesAFiniteNumber() throws {
        let json = """
        {"openapi": "3.1.0", "info": {"title": "T", "version": "1"}, "paths": {}, "components": {"schemas": {
          "Huge": {"type": "number", "minimum": 5, "multipleOf": 1e300},
          "Infinite": {"type": "number", "minimum": 5, "multipleOf": 1e400},
          "Tiny": {"type": "number", "minimum": 5, "multipleOf": 1e-320}
        }}}
        """
        let document = try OpenAPIDocument.read(Data(json.utf8))
        var generator = SeededGenerator(seed: 5)
        // The multiple itself when it's finite; otherwise the value stays.
        #expect(document.sample(schema("#/components/schemas/Huge")) == .number("1e+300"))
        #expect(document.sample(schema("#/components/schemas/Infinite")) == .number("5"))
        #expect(document.sample(schema("#/components/schemas/Tiny")) == .number("5"))
        for name in ["Huge", "Infinite", "Tiny"] {
            let text = document.randomSample(schema("#/components/schemas/" + name), using: &generator).jsonText()
            #expect((try? JSONReader.read(Data(text.utf8))) != nil, "\(name): \(text)")
        }
    }

    @Test func outsizedNumbersInAFileDontStopTheProcess() throws {
        let long = String(repeating: "a", count: 10_001)
        let json = """
        {"openapi": "3.1.0", "info": {"title": "T", "version": "1"}, "paths": {}, "components": {"schemas": {
          "Step": {"type": "integer", "minimum": 5, "multipleOf": 9223372036854775807},
          "StepBelow": {"type": "integer", "maximum": -5, "multipleOf": 9223372036854775807},
          "LongName": {"type": "object", "properties": {"\(long)": {"type": "string", "minLength": 20000}}},
          "ManyItems": {"type": "array", "items": {"type": "integer"}, "minItems": 9223372036854775807}
        }}}
        """
        let document = try OpenAPIDocument.read(Data(json.utf8))
        var generator = SeededGenerator(seed: 5)

        // The multiple of the step inside the bounds.
        #expect(document.sample(schema("#/components/schemas/Step")) == .number("9223372036854775807"))
        #expect(document.sample(schema("#/components/schemas/StepBelow")) == .number("-9223372036854775807"))
        #expect(document.randomSample(schema("#/components/schemas/Step"), using: &generator) == .number("9223372036854775807"))
        // The property's name is longer than the padding goes.
        #expect(document.sample(schema("#/components/schemas/LongName"))[long]?.string?.count == 10_001)
        // As many items as `maxValues` lets through.
        let items = document.randomSample(schema("#/components/schemas/ManyItems"), using: &generator).array
        #expect(items.map { !$0.isEmpty && $0.count <= 10_000 } == true)
    }
}
