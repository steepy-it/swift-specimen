import Foundation
import Testing
@testable import Specimen

/// Files and requests written to harm: each case once crashed the process or ran for minutes.
@Suite struct SecurityTests {
    static let head = """
    openapi: 3.1.0
    info: {title: T, version: "1"}
    paths: {}

    """

    /// `Int(Double.nan)` trapped in `sample`.
    @Test func taggedNumbersThatArentJSON() throws {
        let yaml = Self.head + """
        components:
          schemas:
            N: {type: integer, minimum: !!float nan, maximum: !!float inf}
            Hex: {type: integer, maximum: !!int 0x10, example: !!float -inf}
        """
        let document = try OpenAPIDocument.read(Data(yaml.utf8))
        #expect(document.root.value(at: "/components/schemas/N/minimum") == .string("nan"))
        #expect(document.root.value(at: "/components/schemas/Hex/maximum") == .string("0x10"))
        #expect(document.sample(schema("#/components/schemas/N")) == .number("0"))
        var generator = SeededGenerator(seed: 1)
        #expect(document.randomSample(schema("#/components/schemas/N"), using: &generator).double != nil)
    }

    /// Freeing Yams' 400,000-level tree overflowed the stack.
    @Test func aChainOfAliasesIsRefused() throws {
        var yaml = Self.head + "x-chain:\n  - &a0 x\n"
        for index in 1..<400_000 { yaml += "  - &a\(index) [*a\(index - 1)]\n" }
        #expect(throws: OpenAPIError.self) { try OpenAPIDocument.read(Data(yaml.utf8)) }
    }

    /// Yams hashed each key with aliases expanded: 10^8 values from 564 bytes.
    @Test func anchorsAsKeysAreRefused() throws {
        var text = "x-bomb:\n  ? &l0 [x, x, x, x, x, x, x, x, x, x]\n  : 0\n"
        for level in 1..<12 {
            text += "  ? &l\(level) [" + Array(repeating: "*l\(level - 1)", count: 10).joined(separator: ", ") + "]\n  : \(level)\n"
        }
        let start = ContinuousClock.now
        #expect(throws: OpenAPIError.self) { try OpenAPIDocument.read(Data((Self.head + text).utf8)) }
        #expect(ContinuousClock.now - start < .seconds(1))
    }

    @Test func keysDontCountTowardTheLimit() throws {
        // About 4 million values, and as many keys.
        let keys = (0..<1000).map { "k\($0): 0" }.joined(separator: ", ")
        let yaml = "a: &m {\(keys)}\nb: &n [" + Array(repeating: "*m", count: 1000).joined(separator: ", ") + "]\nc: [*n, *n, *n]\n"
        try YAMLReader.precheck(yaml)
    }

    /// `^(a+)+$` on 40 characters takes hours.
    @Test func aSlowPatternStopsAndPasses() throws {
        let json = #"{"openapi": "3.1.0", "info": {"title": "T", "version": "1"}, "paths": {}, "components": {"schemas": {"S": {"type": "string", "pattern": "^(a+)+$"}}}}"#
        let document = try OpenAPIDocument.read(Data(json.utf8))
        let start = ContinuousClock.now
        let found = document.validate(.string(String(repeating: "a", count: 40) + "!"), against: schema("#/components/schemas/S"))
        #expect(ContinuousClock.now - start < .seconds(1))
        #expect(found.isEmpty)
        // A pattern that runs fast still fails a value that doesn't match.
        #expect(document.validate(.string("b"), against: schema("#/components/schemas/S")).map(\.kind) == [.schema(keyword: "pattern")])
    }

    /// Only matching uses up the patterns' time: a pattern after a long body is still checked.
    @Test func otherWorkDoesntUseThePatternsTime() throws {
        let json = #"{"openapi": "3.1.0", "info": {"title": "T", "version": "1"}, "paths": {}, "components": {"schemas": {"S": {"type": "object", "properties": {"name": {"type": "string", "pattern": "^[a-z]+$"}, "numbers": {"type": "array", "items": {"type": "integer", "minimum": 0}}, "code": {"type": "string", "pattern": "^[a-z]+$"}}}}}}"#
        let document = try OpenAPIDocument.read(Data(json.utf8))
        let body = OpenAPIValue.object(OrderedObject([
            .init(key: "name", value: .string("abc")),
            .init(key: "numbers", value: .array(Array(repeating: .number("1"), count: 150_000))),
            .init(key: "code", value: .string("A")),
        ]))
        #expect(document.validate(body, against: schema("#/components/schemas/S")).map(\.at) == ["body.code"])
    }

    /// 45 s in a Release build before the budget.
    @Test func templatesWithManyVariablesDontBacktrackForever() throws {
        let json = #"{"openapi": "3.1.0", "info": {"title": "T", "version": "1"}, "paths": {"/x/{a}{b}{c}{d}z": {"get": {"responses": {}}}, "/r/{a}.{b}.json": {"get": {"responses": {}}}}}"#
        let router = OpenAPIRouter(try OpenAPIDocument.read(Data(json.utf8)))
        let start = ContinuousClock.now
        guard case .notFound = router.route(method: "GET", path: "/x/" + String(repeating: "a", count: 400)) else { Issue.record("found"); return }
        guard case .notFound = router.route(method: "GET", path: "/r/" + String(repeating: "a.", count: 4000)) else { Issue.record("found"); return }
        #expect(ContinuousClock.now - start < .seconds(1))
        guard case .found(let route) = router.route(method: "GET", path: "/r/" + String(repeating: "a.", count: 4000) + "json") else { Issue.record("not found"); return }
        #expect(route.pathParameters["a"] == "a")
    }

    /// The budget was shared by the whole request: a costly template used it up and a route after it answered 404.
    @Test func aCostlyTemplateLeavesTheRoutesAfterIt() throws {
        let json = #"{"openapi": "3.1.0", "info": {"title": "T", "version": "1"}, "paths": {"/x/{a}{b}{c}{d}z": {"get": {"responses": {}}}, "/x/{a}{b}{c}y": {"get": {"responses": {}}}, "/x/{rest}": {"get": {"responses": {}}}}}"#
        let router = OpenAPIRouter(try OpenAPIDocument.read(Data(json.utf8)))
        let start = ContinuousClock.now
        guard case .found(let route) = router.route(method: "GET", path: "/x/" + String(repeating: "a", count: 400)) else { Issue.record("not found"); return }
        #expect(ContinuousClock.now - start < .seconds(1))
        #expect(route.operation.path == "/x/{rest}")
    }

    /// With a budget per path, many costly paths add up: the request has a budget of its own,
    /// and past it a path still gets steps in line with the request's length, enough for one variable.
    @Test func manyCostlyTemplatesShareOneBudget() throws {
        let costly = (0..<30).map { #""/x/{a}{b}{c}{d}z\#($0)": {"get": {"responses": {}}}"# }.joined(separator: ", ")
        let json = #"{"openapi": "3.1.0", "info": {"title": "T", "version": "1"}, "servers": [{"url": "/v1"}], "paths": {"# + costly + #", "/x/{name}.json": {"get": {"responses": {}}}}}"#
        let router = OpenAPIRouter(try OpenAPIDocument.read(Data(json.utf8)))
        let start = ContinuousClock.now
        guard case .notFound = router.route(method: "GET", path: "/x/" + String(repeating: "a", count: 400)) else { Issue.record("found"); return }
        #expect(ContinuousClock.now - start < .seconds(1))
        guard case .found(let route) = router.route(method: "GET", path: "/x/" + String(repeating: "a", count: 400) + ".json") else { Issue.record("not found"); return }
        #expect(route.pathParameters["name"] == String(repeating: "a", count: 400))
    }

    /// 32 s per check in a Release build, from a 2 KB file.
    @Test func aQueryObjectThatContainsItself() throws {
        let properties = (0..<40).map { ##""p\##($0)": {"$ref": "#/components/schemas/Node"}"## }.joined(separator: ",")
        let json = ##"{"openapi": "3.1.0", "info": {"title": "T", "version": "1"}, "paths": {"/a": {"get": {"parameters": [{"name": "filter", "in": "query", "schema": {"$ref": "#/components/schemas/Node"}}], "responses": {}}}}, "components": {"schemas": {"Node": {"type": "object", "properties": {"## + properties + "}}}}}"
        let document = try OpenAPIDocument.read(Data(json.utf8))
        let start = ContinuousClock.now
        #expect(document.check(OpenAPIRequest(query: [.init("p0", "1")]), for: document.operations[0]).map(\.description)
            == [#"query.filter.p0 must be an object, got the string "1""#])
        #expect(ContinuousClock.now - start < .seconds(1))
    }

    /// The combining mark joins the `;` in one Character, and `removeFirst` trapped.
    @Test func aNameThatJoinsTheSemicolon() throws {
        let json = #"{"openapi": "3.1.0", "info": {"title": "T", "version": "1"}, "paths": {"/a/{id}": {"get": {"parameters": [{"name": "\u0301x", "in": "path", "style": "matrix", "schema": {"type": "string"}}], "responses": {}}}}}"#
        let document = try OpenAPIDocument.read(Data(json.utf8))
        #expect(document.check(OpenAPIRequest(pathParameters: ["\u{301}x": ";\u{301}x="]), for: document.operations[0]).isEmpty)
    }

    @Test func aBigReferencedFileIsntRead() throws {
        let manager = FileManager.default
        let folder = manager.temporaryDirectory.appendingPathComponent("specimen-big-" + UUID().uuidString)
        try manager.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: folder) }
        // Not UTF-8: read, it would only be an issue, and the document would read.
        try Data(repeating: 0xFF, count: 2 << 20).write(to: folder.appendingPathComponent("big.yaml"))
        let spec = "openapi: 3.1.0\ninfo: {title: T, version: '1'}\npaths: {}\ncomponents: {schemas: {A: {$ref: big.yaml}}}\n"
        try Data(spec.utf8).write(to: folder.appendingPathComponent("main.yaml"))
        let error = #expect(throws: OpenAPIError.self) {
            try OpenAPIDocument.read(contentsOf: folder.appendingPathComponent("main.yaml"), options: OpenAPIReadOptions(maxBytes: 1 << 20))
        }
        #expect(error?.kind == .tooLarge)
    }

    /// Patterns written to nest deep, overflow a count or build a million characters: sample data falls back quickly.
    @Test func hostilePatternsFallBackQuickly() throws {
        let patterns = [
            String(repeating: "(", count: 33) + "a" + String(repeating: ")", count: 33),
            String(repeating: "(", count: 5_000) + "a" + String(repeating: ")", count: 5_000),
            "^a{99999999999999999999}$",
            "^a{2,99999999999999999999}$",
            "^(a{1000}){1000}$",
            "^a{2}{2}{2}{2}{2}{2}{2}{2}{2}{2}$",
            // Repetitions of what can be empty write nothing, but checking them takes hours.
            "^((((a?){1000}){1000}){1000}){1000}b$",
            "^(((?:){1000}){1000}){1000}$",
            // 100 KB.
            String(repeating: "[a-z]", count: 20_000),
        ]
        for pattern in patterns {
            let document = try patternDocument(pattern)
            let start = ContinuousClock.now
            #expect(document.sample(schema("#/components/schemas/S")) == .string("string"), "\(pattern.prefix(40))")
            var generator = SeededGenerator(seed: 1)
            let random = document.randomSample(schema("#/components/schemas/S"), using: &generator)
            #expect(document.validate(random, against: schema("#/components/schemas/S")) == [] || random.string?.hasPrefix("text-") == true)
            #expect(ContinuousClock.now - start < .seconds(1), "\(pattern.prefix(40))")
        }
    }

    /// `(a+)+b` backtracks for hours on forty `a`s from the other alternative: one check that runs out of time stops the rest.
    @Test func aSlowPatternStopsSampleChecks() throws {
        let yaml = Self.head + #"""
        components:
          schemas:
            Codes: {type: array, minItems: 300, items: {type: string, pattern: '^(?:(a+)+b|a{40})$'}}
        """#
        let document = try OpenAPIDocument.read(Data(yaml.utf8))
        let codes = schema("#/components/schemas/Codes")
        let start = ContinuousClock.now
        var generator = SeededGenerator(seed: 3)
        let items = document.randomSample(codes, using: &generator).array ?? []
        #expect(ContinuousClock.now - start < .seconds(1))
        #expect(items.count == 300)
        // What was made before the stop is `a…ab`; then the usual value.
        #expect(items.allSatisfy { $0.string.map { $0.hasSuffix("ab") || $0.hasPrefix("text-") } == true })
        #expect(items.contains { $0.string?.hasPrefix("text-") == true })
    }

    /// The usual value is checked against the file's pattern too: a name of thirty `x`s against `^(x+)+y$` backtracks for hours.
    @Test func aSlowPatternOnTheUsualValueStops() throws {
        let name = String(repeating: "x", count: 30)
        let yaml = Self.head + """
        components:
          schemas:
            Slow: {type: object, properties: {\(name): {type: string, pattern: '^(x+)+y$'}, code: {type: string, pattern: '^[A-Z]{2}$'}}}
        """
        let document = try OpenAPIDocument.read(Data(yaml.utf8))
        let slow = schema("#/components/schemas/Slow")
        let start = ContinuousClock.now
        #expect(document.sample(slow).object?[name] == .string(name))
        var generator = SeededGenerator(seed: 1)
        #expect(document.randomSample(slow, using: &generator).object?.count == 2)
        #expect(ContinuousClock.now - start < .seconds(1))
    }

    /// A `minProperties` near Int's limit stops at `maxValues`, also when keys come from a pattern.
    @Test func aHugeMinPropertiesStops() throws {
        let yaml = Self.head + """
        components:
          schemas:
            Extra: {type: object, minProperties: 9223372036854775807, additionalProperties: {type: string}}
            Keys: {type: object, minProperties: 9223372036854775807, patternProperties: {'^[a-z]+$': {type: string}}, additionalProperties: false}
            Few: {type: object, minProperties: 9223372036854775807, patternProperties: {'^x-$': {type: string}}, additionalProperties: false}
        """
        let document = try OpenAPIDocument.read(Data(yaml.utf8))
        for name in ["Extra", "Keys", "Few"] {
            let start = ContinuousClock.now
            let fixed = document.sample(schema("#/components/schemas/\(name)")).object?.count ?? 0
            var generator = SeededGenerator(seed: 2)
            let random = document.randomSample(schema("#/components/schemas/\(name)"), using: &generator).object?.count ?? 0
            #expect(fixed <= 10_000 && random <= 10_000, "\(name)")
            #expect(name != "Few" || (fixed == 1 && random == 1))
            #expect(ContinuousClock.now - start < .seconds(1), "\(name)")
        }
    }
}

/// One file can have thousands of samples, each with its second of checks: they share a time (review 1.0.2 of SteepyAscent, #12).
@Suite struct SharedTimeTests {
    static let yaml = SecurityTests.head + """
    components:
      schemas:
        Slow: {type: object, properties: {code: {type: string, pattern: '^[A-Z]{2}$'}, \(String(repeating: "x", count: 30)): {type: string, pattern: '^(x+)+y$'}}}
    """

    @Test func manySlowSamplesStopAtTheSharedTime() throws {
        let document = try OpenAPIDocument.read(Data(Self.yaml.utf8))
        let slow = schema("#/components/schemas/Slow")
        let time = OpenAPISampleTime(.milliseconds(500))
        let options = OpenAPISampleOptions(sharedTime: time)
        let start = ContinuousClock.now
        let samples = (0..<100).map { _ in document.sample(slow, options: options) }
        #expect(ContinuousClock.now - start < .milliseconds(1500))
        #expect(time.ranOut)
        // The first follow the pattern; the last have the usual value.
        #expect(samples.first?.object?["code"] == .string("AA"))
        #expect(samples.last?.object?["code"] == .string("code"))
        var generator = SeededGenerator(seed: 1)
        #expect(document.randomSample(slow, options: options, using: &generator).object?.count == 2)
    }

    @Test func endStopsTheChecks() throws {
        let document = try OpenAPIDocument.read(Data(Self.yaml.utf8))
        let time = OpenAPISampleTime(.seconds(60))
        #expect(!time.ranOut)
        time.end()
        let start = ContinuousClock.now
        let sample = document.sample(schema("#/components/schemas/Slow"), options: OpenAPISampleOptions(sharedTime: time))
        #expect(ContinuousClock.now - start < .milliseconds(50))
        #expect(sample.object?["code"] == .string("code"))
        #expect(time.ranOut)
    }

    @Test func withTimeLeftNothingRunsOut() throws {
        let time = OpenAPISampleTime(.seconds(60))
        let fast = try OpenAPIDocument.read(Data((SecurityTests.head + """
        components:
          schemas:
            Fast: {type: object, properties: {code: {type: string, pattern: '^[A-Z]{2}$'}}}
        """).utf8))
        #expect(fast.sample(schema("#/components/schemas/Fast"), options: OpenAPISampleOptions(sharedTime: time)).object?["code"] == .string("AA"))
        #expect(!time.ranOut)
    }
}
