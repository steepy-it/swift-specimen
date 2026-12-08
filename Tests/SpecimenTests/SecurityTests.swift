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
}
