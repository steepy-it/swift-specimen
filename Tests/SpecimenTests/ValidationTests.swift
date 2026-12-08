import Foundation
import Testing
@testable import Specimen

func json(_ text: String) throws -> OpenAPIValue {
    try JSONReader.read(Data(text.utf8))
}

func lines(_ violations: [OpenAPIViolation]) -> [String] {
    violations.map(\.description)
}

@Suite struct ValidationTests {
    let document: OpenAPIDocument
    let document30: OpenAPIDocument

    init() throws {
        document = try read("checks.yaml")
        document30 = try read("checks30.yaml")
    }

    func check(_ text: String, _ name: String, in document: OpenAPIDocument? = nil) throws -> [String] {
        lines((document ?? self.document).validate(try json(text), against: schema("#/components/schemas/" + name)))
    }

    @Test func aWrongOrderSaysWhatToFix() throws {
        let order = #"{"cliente_id": "C-0412", "righe": [{"prodotto": "P-1", "quantita": "tre"}]}"#
        #expect(try check(order, "NewOrder") == [
            #"body.righe[0].quantita must be an integer, got the string "tre""#,
            #"body.consegna is required"#,
        ])
        let fixed = #"{"cliente_id": "C-0412", "righe": [{"prodotto": "P-1", "quantita": 3}], "consegna": "2026-12-24"}"#
        #expect(try check(fixed, "NewOrder") == [])
    }

    @Test func readOnlyIsNeverRequiredNorChecked() throws {
        // `id` is required and read only; `creato_il` read only through its `$ref`.
        let order = #"{"id": 5, "creato_il": "ieri", "cliente_id": "C-0001", "righe": [{"prodotto": "x", "quantita": 1}], "consegna": "2026-01-15"}"#
        #expect(try check(order, "NewOrder") == [])
        let response = document.validate(try json(#"{"cliente_id": "C-0001", "righe": [], "consegna": "2026-01-15"}"#),
                                         against: schema("#/components/schemas/NewOrder"), direction: .response)
        #expect(lines(response) == ["body.righe must have at least 1 item, got 0", "body.id is required"])
    }

    @Test func numbersStringsAndFormats() throws {
        let wrong = """
        {"age": 17, "open": 0, "step": 7, "small": 3000000000, "code": "ABCD", "stato": "sospeso", "fixed": "altro",
         "maybe": "15/01/2026", "when": "2026-01-15T09:30:00", "uuid": "123", "site": "/relativo", "ip": "256.1.1.1",
         "ip6": "2001:db8:::1", "odd": "anything"}
        """
        #expect(try check(wrong, "Values") == [
            "body.age must be at least 18, got 17",
            "body.open must be more than 0, got 0",
            "body.step must be a multiple of 5, got 7",
            "body.small must fit in 32 bits (int32), got 3000000000",
            "body.code must be at most 3 characters, got 4",
            #"body.stato must be one of "aperto", "chiuso", got "sospeso""#,
            #"body.fixed must be "fisso", got "altro""#,
            #"body.maybe must be a date like 2026-01-15, got "15/01/2026""#,
            #"body.when must be a date-time like 2026-01-15T09:30:00Z, got "2026-01-15T09:30:00""#,
            #"body.uuid must be a UUID like 3fa85f64-5717-4562-b3fc-2c963f66afa6, got "123""#,
            #"body.site must be an absolute URI like https://example.com/a, got "/relativo""#,
            #"body.ip must be an IPv4 address like 192.168.1.10, got "256.1.1.1""#,
            #"body.ip6 must be an IPv6 address like 2001:db8::1, got "2001:db8:::1""#,
        ])
        let right = """
        {"age": 18.0, "open": 0.5, "step": 10, "small": -2147483648, "code": "AB", "stato": "chiuso", "fixed": "fisso",
         "maybe": null, "when": "2026-01-15 09:30:00.5+01:00", "uuid": "3FA85F64-5717-4562-B3FC-2C963F66AFA6",
         "site": "mailto:a@b.it", "ip": "10.0.0.1", "ip6": "::ffff:10.0.0.1"}
        """
        #expect(try check(right, "Values") == [])
        #expect(try check(#"{"age": 1e400}"#, "Values").count == 1)
        #expect(try check(#"{"age": 20.5}"#, "Values") == ["body.age must be an integer, got the number 20.5"])
        #expect(try check(#"{"maybe": 3}"#, "Values") == ["body.maybe must be a string or null, got the number 3"])
    }

    @Test func arraysAndObjects() throws {
        let wrong = #"{"tags": [1, 1.0], "pair": ["a", 1, true], "nothing": 1, "map": {"a": 1, "b": "x", "c": 3}, "notText": "t"}"#
        #expect(try check(wrong, "Values") == [
            "body.tags must not repeat items: [0] and [1] are the same",
            "body.pair[2] isn't allowed here",
            "body.nothing isn't allowed here",
            "body.map must have at most 2 properties, got 3",
            #"body.map.b must be an integer, got the string "x""#,
            "body.notText must not match the schema in «not»",
        ])
        #expect(try check(#"{"tags": []}"#, "Values") == ["body.tags must have at least 1 item, got 0"])
        #expect(try check(#"{"tags": ["a", {"b": 1}, {"b": 1.0}]}"#, "Values") == ["body.tags must not repeat items: [1] and [2] are the same"])
        #expect(try check(#"[1]"#, "Values") == ["body must be an object, got an array"])
        // Keywords beside a `$ref` count in 3.1.
        #expect(try check(#"{"both": "2026-01-15T09:30:00Z"}"#, "Values") == [#"body.both must be a date like 2026-01-15, got "2026-01-15T09:30:00Z""#])
    }

    @Test func allOfSiblingsAreNotExtraProperties() throws {
        #expect(try check(#"{"petType": "Cat", "name": "Micio", "indoor": true}"#, "Cat") == [])
        #expect(try check(#"{"petType": "Cat", "indoor": "yes", "extra": 1}"#, "Cat") == [
            "body.extra isn't allowed: the file allows petType, name",
            #"body.indoor must be a boolean, got the string "yes""#,
        ])
    }

    @Test func oneOfPicksByTheDiscriminator() throws {
        #expect(try check(#"{"petType": "gatto", "indoor": true}"#, "Pet") == [])
        #expect(try check(#"{"petType": "Dog", "barks": 1}"#, "Pet") == ["body.barks must be a boolean, got the number 1"])
        #expect(try check(#"{"petType": "Fish"}"#, "Pet") == [#"body.petType must be one of "gatto", "Cat", "Dog", got "Fish""#])
    }

    @Test func oneOfPassesWhenAnyAlternativeFits() throws {
        // Both alternatives fit: strict JSON Schema would refuse it.
        #expect(try check(#"{"a": "x", "b": "y"}"#, "Overlap") == [])
        #expect(try check(#"{"codice": "X"}"#, "Either") == [])
        #expect(try check(#"{"prodotto": "P", "quantita": 0}"#, "Either") == [
            "body matches none of the 2 alternatives in anyOf; the closest is Riga",
            "body.quantita must be at least 1, got 0",
        ])
    }

    @Test func aSchemaThatContainsItselfEnds() throws {
        #expect(try check(#"{"next": {"next": {"next": 3}}}"#, "Loop") == ["body.next.next.next must be an object, got the number 3"])
    }

    @Test func theLimitCuts() throws {
        let many = "[" + Array(repeating: #"{"prodotto": 1, "quantita": "x"}"#, count: 40).joined(separator: ",") + "]"
        let found = document.validate(try json(#"{"righe": "# + many + "}"), against: schema("#/components/schemas/NewOrder"), limit: 5)
        #expect(found.count == 5)
    }

    @Test func openAPI30Rules() throws {
        #expect(try check(#"{"maybe": null, "linked": null, "open": 0.1, "whole": 9}"#, "Values", in: document30) == [])
        #expect(try check(#"{"never": null, "open": 0, "whole": 10}"#, "Values", in: document30) == [
            "body.never must be a string, got null",
            "body.open must be more than 0, got 0",
            "body.whole must be less than 10, got 10",
        ])
        // 3.0 leaves out keywords beside a `$ref`, except `nullable`.
        #expect(try check(#"{"strict": "abc", "linked": "a"}"#, "Values", in: document30) == ["body.linked must be at least 2 characters, got 1"])
    }

    @Test func swagger2Schemas() throws {
        let document = try read("swagger.yaml")
        let pet = try #require(document.operations.first { $0.requestBody != nil }?.requestBody?.content.first?.schema)
        // Every valid sample passes.
        #expect(document.validate(document.sample(pet, options: OpenAPISampleOptions(direction: .request)), against: pet) == [])
    }

    @Test func anExampleValueCanBeAnotherExample() throws {
        let media = try #require(document30.operations.first?.responses.first?.content.first)
        let values = Dictionary(uniqueKeysWithValues: media.examples.map { ($0.name, $0.value?.jsonText() ?? "nil") })
        let issue = #"{"id":1,"title":"Found a bug"}"#
        #expect(values["direct"] == issue)
        #expect(values["alias"] == issue)
        #expect(values["inline"] == issue)
        #expect(values["loop"] == ##"{"$ref":"#/components/examples/loop"}"##)
        #expect(values["other"] == ##"{"$ref":"#/components/schemas/Name"}"##)
        #expect(document30.issues.map(\.message) == ["the example's value #/components/examples/loop can't be followed"])
    }

    // MARK: Deep schemas and values

    func schemas(_ text: String, version: String = "3.0.3") throws -> OpenAPIDocument {
        let file = #"{"openapi":""# + version + #"","info":{"title":"T","version":"1"},"paths":{},"components":{"schemas":{"# + text + "}}}"
        return try OpenAPIDocument.read(Data(file.utf8))
    }

    /// `S0` to `S<count>`: each one is `allOf` the next, the last is `last`.
    func chain(_ count: Int, last: String) -> String {
        (0..<count).map { ##""S\##($0)":{"allOf":[{"$ref":"#/components/schemas/S\##($0 + 1)"}]},"## }.joined() + #""S\#(count)":"# + last
    }

    /// On a Task's thread, whose stack is small.
    func checkInATask(_ text: String, _ name: String, in document: OpenAPIDocument) async throws -> [String] {
        let value = try json(text)
        let target = schema("#/components/schemas/" + name)
        return await Task.detached { lines(document.validate(value, against: target)) }.value
    }

    @Test func aLongChainOfSchemasEndsAndTheRestPasses() async throws {
        let document = try schemas(chain(5_000, last: #"{"type":"string"}"#))
        #expect(try await checkInATask("{}", "S0", in: document) == [])
    }

    @Test func aDeepValueIsCheckedNearTheTopAndPassesFurtherDown() async throws {
        // The common "any JSON value" schema.
        let document = try schemas(#""Value":{"oneOf":[{"type":"string"},{"type":"number"},{"type":"boolean"},"#
            + ##"{"type":"array","items":{"$ref":"#/components/schemas/Value"}},{"type":"object","additionalProperties":{"$ref":"#/components/schemas/Value"}}]}"##)
        #expect(try await checkInATask(#"{"a":{"b":{"c":null}}}"#, "Value", in: document).contains { $0.hasPrefix("body.a.b.c ") })
        let deep = String(repeating: #"{"a":"#, count: 126) + "null" + String(repeating: "}", count: 126)
        #expect(try await checkInATask(deep, "Value", in: document) == [])
    }

    @Test func aSchemaThatNegatesItselfEnds() async throws {
        let document = try schemas(##""A":{"not":{"$ref":"#/components/schemas/A"}}"##)
        #expect(try await checkInATask("1", "A", in: document) == [])
    }

    @Test func aNotOrContainsCutShortAddsNothing() async throws {
        // Both reach `type: string` only past the limit.
        let document = try schemas(##""N":{"not":{"$ref":"#/components/schemas/S0"}},"##
            + ##""C":{"type":"array","contains":{"$ref":"#/components/schemas/S0"},"maxContains":0},"##
            + chain(100, last: #"{"type":"string"}"#), version: "3.1.0")
        #expect(try await checkInATask("1", "N", in: document) == [])
        #expect(try await checkInATask("[1]", "C", in: document) == [])
    }
}
