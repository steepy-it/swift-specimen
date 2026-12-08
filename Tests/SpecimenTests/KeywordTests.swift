import Foundation
import Testing
@testable import Specimen

/// `patternProperties` values, `dependentSchemas` and `propertyNames`: JSON Schema 2020-12, so 3.1 and 3.2 only.
@Suite struct KeywordTests {
    static let shapes = ##"""
    "Patterned":{"type":"object","patternProperties":{"^x-":{"type":"string"},"[0-9]":{"type":"integer"}}},
    "Closed":{"type":"object","properties":{"id":{"type":"integer"}},"patternProperties":{"^x-":{"type":"string"}},"additionalProperties":false},
    "Counts":{"type":"object","patternProperties":{"^x-":{"type":"string"}},"additionalProperties":{"type":"integer"}},
    "Both":{"type":"object","properties":{"x-id":{"type":"string","minLength":2},"x-ro":{"readOnly":true}},"patternProperties":{"^x-":{"type":"string","maxLength":3}}},
    "Slow":{"type":"object","patternProperties":{"^(a+)+$":{"type":"string"}},"additionalProperties":false},
    "Broken":{"type":"object","patternProperties":{"^(?<x>[a-z]+$":{"type":"string"}},"additionalProperties":false},
    "Payment":{"type":"object","properties":{"card":{"type":"string"},"billing":{"type":"string"}},
               "dependentSchemas":{"card":{"required":["billing"],"properties":{"billing":{"minLength":5}}}}},
    "Strict":{"type":"object","properties":{"a":{},"b":{}},"dependentSchemas":{"a":{"properties":{"c":{}},"additionalProperties":false}}},
    "Post":{"type":"object","properties":{"tags":{"type":"object","propertyNames":{"maxLength":1}},
            "labels":{"type":"object","propertyNames":{"pattern":"^[a-z]+$"}},
            "langs":{"type":"object","propertyNames":{"$ref":"#/components/schemas/Language"}}}},
    "Language":{"enum":["it","en"]},
    "Empty":{"type":"object","propertyNames":false}
    """##

    /// Values the new keywords refuse in 3.1, with what 3.0 says about them.
    static let refused: [(name: String, value: String, in30: [String])] = [
        ("Patterned", #"{"x-a":1,"b1":"two","x-1":"three"}"#, []),
        ("Closed", #"{"id":1,"x-trace":5,"other":5}"#, ["body.other isn't allowed: the file allows id"]),
        ("Counts", #"{"x-a":2,"n":"s"}"#, [#"body.n must be an integer, got the string "s""#]),
        ("Both", #"{"x-id":"abcd"}"#, []),
        ("Payment", #"{"card":"1234"}"#, []),
        ("Strict", #"{"a":1,"d":4}"#, []),
        ("Post", #"{"tags":{"a":1,"AB":2},"labels":{"ok":1,"Not ok":2},"langs":{"fr":1}}"#, []),
        ("Empty", #"{"a":1}"#, []),
    ]

    let document: OpenAPIDocument
    let document30: OpenAPIDocument

    init() throws {
        document = try Self.document(Self.shapes, version: "3.1.0")
        document30 = try Self.document(Self.shapes, version: "3.0.3")
    }

    static func document(_ schemas: String, version: String) throws -> OpenAPIDocument {
        let file = #"{"openapi":""# + version + #"","info":{"title":"T","version":"1"},"paths":{},"components":{"schemas":{"# + schemas + "}}}"
        return try OpenAPIDocument.read(Data(file.utf8))
    }

    func check(_ text: String, _ name: String, in document: OpenAPIDocument? = nil) throws -> [String] {
        lines((document ?? self.document).validate(try json(text), against: schema("#/components/schemas/" + name)))
    }

    // MARK: patternProperties

    @Test func patternPropertiesCheckTheValuesOfTheNamesTheyMatch() throws {
        #expect(try check(#"{"x-a":"ok","b1":2,"other":true}"#, "Patterned") == [])
        // Not anchored: `[0-9]` matches `b1`. `x-1` matches both patterns.
        #expect(try check(#"{"x-a":1,"b1":"two","x-1":"three"}"#, "Patterned") == [
            "body.x-a must be a string, got the number 1",
            #"body.b1 must be an integer, got the string "two""#,
            #"body.x-1 must be an integer, got the string "three""#,
        ])
    }

    @Test func aPatternedValueInsideAdditionalPropertiesFalse() throws {
        #expect(try check(#"{"id":1,"x-trace":"abc"}"#, "Closed") == [])
        #expect(try check(#"{"id":1,"x-trace":5,"other":5}"#, "Closed") == [
            "body.x-trace must be a string, got the number 5",
            "body.other isn't allowed: the file allows id",
        ])
    }

    @Test func anAdditionalPropertiesSchemaSkipsPatternedNames() throws {
        #expect(try check(#"{"x-a":"s","n":1}"#, "Counts") == [])
        #expect(try check(#"{"x-a":2,"n":"s"}"#, "Counts") == [
            "body.x-a must be a string, got the number 2",
            #"body.n must be an integer, got the string "s""#,
        ])
    }

    @Test func aDeclaredPropertyAlsoFitsTheMatchingPattern() throws {
        #expect(try check(#"{"x-id":"abc","x-ro":"toolong"}"#, "Both") == [])
        #expect(try check(#"{"x-id":"abcd"}"#, "Both") == ["body.x-id must be at most 3 characters, got 4"])
        #expect(try check(#"{"x-id":"a"}"#, "Both") == ["body.x-id must be at least 2 characters, got 1"])
    }

    @Test func aSlowPatternCountsAsAMatchAndItsValuePasses() throws {
        let start = ContinuousClock.now
        #expect(try check(#"{""# + String(repeating: "a", count: 40) + #"!":1}"#, "Slow") == [])
        #expect(ContinuousClock.now - start < .seconds(1))
        #expect(try check(#"{"aaa":1}"#, "Slow") == ["body.aaa must be a string, got the number 1"])
        #expect(try check(#"{"b":1}"#, "Slow") == ["body.b isn't allowed: the file allows none"])
    }

    @Test func aPatternThatDoesntCompileCountsAsAMatch() throws {
        #expect(try check(#"{"any":1}"#, "Broken") == [])
        #expect(try check(#"{"any":1}"#, "Broken", in: document30) == [])
    }

    // MARK: dependentSchemas

    @Test func dependentSchemasApplyWhenTheirPropertyIsThere() throws {
        #expect(try check(#"{"billing":"x"}"#, "Payment") == [])
        #expect(try check(#"{"card":"1234","billing":"Via Roma 1"}"#, "Payment") == [])
        #expect(try check(#"{"card":"1234"}"#, "Payment") == ["body.billing is required"])
        #expect(try check(#"{"card":"1234","billing":"x"}"#, "Payment") == ["body.billing must be at least 5 characters, got 1"])
    }

    @Test func theParentsPropertiesArentAdditionalInADependentSchema() throws {
        #expect(try check(#"{"a":1,"b":2,"c":3}"#, "Strict") == [])
        #expect(try check(#"{"b":2,"d":4}"#, "Strict") == [])
        #expect(try check(#"{"a":1,"d":4}"#, "Strict") == ["body.d isn't allowed: the file allows c"])
    }

    // MARK: propertyNames

    @Test func propertyNamesCheckEachName() throws {
        #expect(try check(#"{"tags":{"a":1},"labels":{"ok":1},"langs":{"it":1}}"#, "Post") == [])
        let wrong = #"{"tags":{"a":1,"AB":2},"labels":{"ok":1,"Not ok":2},"langs":{"fr":1}}"#
        #expect(try check(wrong, "Post") == [
            #"body.tags has a property name "AB" that must be at most 1 character, got 2"#,
            #"body.labels has a property name "Not ok" that must match the pattern ^[a-z]+$, got "Not ok""#,
            #"body.langs has a property name "fr" that must be one of "it", "en", got "fr""#,
        ])
        let kinds = document.validate(try json(wrong), against: schema("#/components/schemas/Post")).map(\.kind)
        #expect(kinds == Array(repeating: .schema(keyword: "propertyNames"), count: 3))
        #expect(try check("{}", "Empty") == [])
        #expect(try check(#"{"a":1}"#, "Empty") == [#"body has a property name "a" that isn't allowed here"#])
    }

    // MARK: Older files

    @Test func openAPI30FilesDontKnowTheseKeywords() throws {
        for (name, value, in30) in Self.refused {
            #expect(try check(value, name, in: document30) == in30, "\(name)")
            #expect(try check(value, name) != in30, "\(name)")
        }
    }

    @Test func openAPI32FilesCheckThemAs31() throws {
        let document32 = try Self.document(Self.shapes, version: "3.2.0")
        for (name, value, in30) in Self.refused {
            let found = try check(value, name, in: document32)
            #expect(found == (try check(value, name)) && found != in30, "\(name)")
        }
    }

    @Test func swagger2FilesDontKnowTheseKeywords() throws {
        let definitions = Self.shapes.replacingOccurrences(of: "#/components/schemas/", with: "#/definitions/")
        let file = #"{"swagger":"2.0","info":{"title":"T","version":"1"},"paths":{},"definitions":{"# + definitions + "}}"
        let document = try OpenAPIDocument.read(Data(file.utf8))
        for (name, value, in30) in Self.refused {
            #expect(lines(document.validate(try json(value), against: schema("#/definitions/" + name))) == in30, "\(name)")
        }
    }

    // MARK: Deep schemas

    /// `S0` to `S<count>`: each one, when `a` is there, applies the next; the last is `last`.
    func chain(_ count: Int, last: String) -> String {
        (0..<count).map { ##""S\##($0)":{"dependentSchemas":{"a":{"$ref":"#/components/schemas/S\##($0 + 1)"}}},"## }.joined() + #""S\#(count)":"# + last
    }

    /// On a Task's thread, whose stack is small.
    func checkInATask(_ text: String, _ name: String, in document: OpenAPIDocument) async throws -> [String] {
        let value = try json(text)
        let target = schema("#/components/schemas/" + name)
        return await Task.detached { lines(document.validate(value, against: target)) }.value
    }

    @Test func aLongChainThroughDependentSchemasEndsAndTheRestPasses() async throws {
        let short = try Self.document(chain(3, last: #"{"type":"string"}"#), version: "3.1.0")
        #expect(try await checkInATask(#"{"a":1}"#, "S0", in: short) == ["body must be a string, got an object"])
        let long = try Self.document(chain(5_000, last: #"{"type":"string"}"#), version: "3.1.0")
        #expect(try await checkInATask(#"{"a":1}"#, "S0", in: long) == [])
        let loop = try Self.document(##""D":{"dependentSchemas":{"a":{"$ref":"#/components/schemas/D"}}}"##, version: "3.1.0")
        #expect(try await checkInATask(#"{"a":1}"#, "D", in: loop) == [])
    }
}
