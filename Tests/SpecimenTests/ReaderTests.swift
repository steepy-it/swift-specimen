import Foundation
import Testing
@testable import Specimen

func fixture(_ path: String) throws -> URL {
    let folder = try #require(Bundle.module.url(forResource: "Fixtures", withExtension: nil))
    return folder.appendingPathComponent(path)
}

func read(_ path: String) throws -> OpenAPIDocument {
    try OpenAPIDocument.read(contentsOf: fixture(path))
}

@Suite struct ReaderTests {
    @Test func operationsInTheFilesOrderWithTheirParts() throws {
        let document = try read("orders.yaml")
        #expect(document.version == "3.1.0" && document.title == "Ordini API" && document.apiVersion == "1.0")
        #expect(document.issues.isEmpty, "\(document.issues)")
        #expect(document.operations.map { "\($0.method) \($0.path)" } == [
            "GET /orders", "POST /orders", "GET /orders/{id}", "DELETE /orders/{id}",
            "GET /customers/{id}", "GET /customers/me", "GET /files/{name}.{ext}",
        ])
        let list = document.operations[0]
        #expect(list.operationID == "listOrders" && list.summary == "Elenco ordini" && list.tags == ["Ordini"])
        #expect(list.responses.map(\.status) == ["200", "401"])
        let json = try #require(list.responses[0].content.first)
        #expect(json.type == "application/json")
        #expect(json.examples.map(\.name) == ["aperti", "vuoto"])
        #expect(json.examples[0].summary == "Two open orders")
        #expect(json.examples[0].value?.array?.count == 2)
        // A referenced response, with its content.
        #expect(list.responses[1].description == "no token" && list.responses[1].code == 401)
        #expect(document.operations[1].responses.map(\.status) == ["201", "default"])
        #expect(document.operations[1].requestBody?.required == true)
    }

    @Test func parametersOfThePathAndTheOperationMerge() throws {
        let document = try read("orders.yaml")
        let get = document.operations[2]
        #expect(get.parameters.map { "\($0.location):\($0.name):\($0.required)" } == ["path:id:true", "header:X-Trace:true"])
        let delete = document.operations[3]
        #expect(delete.parameters.map { "\($0.location):\($0.name):\($0.required)" } == ["path:id:true", "header:X-Trace:false"])
    }

    @Test func serversAndSecurityAtEachLevel() throws {
        let document = try read("orders.yaml")
        #expect(document.servers.first?.resolvedURL == "https://eu.example.com/api/v1/")
        #expect(document.servers.first?.basePath == "/api/v1")
        #expect(document.operations[0].servers.map(\.basePath) == ["/api/v1"])
        #expect(document.operations[5].servers.map(\.basePath) == ["/me-api"])
        #expect(document.operations[0].security.map { $0.entries.map(\.scheme) } == [["bearerAuth"]])
        #expect(document.operations[3].security.isEmpty)
        #expect(document.securitySchemes.map { "\($0.name):\($0.type):\($0.scheme ?? $0.location ?? "")" } == ["bearerAuth:http:bearer", "apiKey:apiKey:header"])
    }

    @Test func serverBasePaths() {
        #expect(DocumentBuilder.basePath(of: "https://api.github.com") == "")
        #expect(DocumentBuilder.basePath(of: "https://example.com/") == "")
        #expect(DocumentBuilder.basePath(of: "/api/v1") == "/api/v1")
        #expect(DocumentBuilder.basePath(of: "v2") == "/v2")
        #expect(DocumentBuilder.basePath(of: "//cdn.example.com/x/?a=1") == "/x")
        #expect(DocumentBuilder.basePath(of: "/") == "")
    }

    @Test func recursiveSchemasResolve() throws {
        let document = try read("orders.yaml")
        let schema = try #require(document.operations[1].requestBody?.content.first?.schema)
        let order = try #require(document.resolved(schema))
        #expect(order.place.pointer == "/components/schemas/Order")
        let items = try #require(order.value["properties"]?["righe"]?["items"])
        let again = try #require(document.resolved(OpenAPISchema(value: items, place: order.place.appending("properties", "righe", "items"))))
        #expect(again.place == order.place)
    }

    @Test func referencesAcrossFiles() throws {
        let document = try read("split/openapi.yaml")
        #expect(document.issues.isEmpty, "\(document.issues)")
        #expect(document.files.compactMap(\.url?.lastPathComponent).sorted() == ["address.yaml", "components.yaml", "openapi.yaml", "user.yaml", "users.yaml"])
        #expect(document.operations.map { "\($0.method) \($0.path)" } == ["GET /users", "GET /users/{id}", "GET /people/{id}", "GET /admins"])
        // A path item reached through a percent-encoded pointer.
        #expect(document.operations[2].place.pointer == "/paths/~1users~1{id}/get")
        // Another file and a fragment, then back into the document.
        let adminReference = try #require(document.operations[3].responses[0].content[0].schema)
        let admin = try #require(document.resolved(adminReference))
        #expect(document.files[admin.place.file].url?.lastPathComponent == "components.yaml" && admin.place.pointer == "/schemas/Admin")
        let owner = try #require(admin.value["properties"]?["owner"])
        let resolvedOwner = try #require(document.resolved(OpenAPISchema(value: owner, place: admin.place.appending("properties", "owner"))))
        #expect(resolvedOwner.place == OpenAPIPlace(file: 0, pointer: "/components/schemas/Owner"))
        let items = try #require(document.operations[0].responses[0].content[0].schema?.value["items"])
        let listPlace = document.operations[0].responses[0].content[0].schema!.place.appending("items")
        let user = try #require(document.resolved(OpenAPISchema(value: items, place: listPlace)))
        #expect(document.files[user.place.file].url?.lastPathComponent == "user.yaml")
        let address = try #require(user.value["properties"]?["address"])
        let resolvedAddress = try #require(document.resolved(OpenAPISchema(value: address, place: user.place.appending("properties", "address"))))
        #expect(resolvedAddress.value["properties"]?["city"]?["type"] == .string("string"))
        let zip = try #require(user.value["properties"]?["zip"])
        let resolvedZip = try #require(document.resolved(OpenAPISchema(value: zip, place: user.place.appending("properties", "zip"))))
        #expect(resolvedZip.place.file == user.place.file && resolvedZip.value["pattern"] == .string("^[0-9]{5}$"))
    }

    @Test func whatReferencesMayNotDo() throws {
        let document = try read("guard/openapi.yaml")
        #expect(document.files.count == 1)
        let messages = document.issues.map(\.message)
        #expect(messages.contains { $0.contains("outside the folder") })
        #expect(messages.contains { $0.contains("on the network") })
        #expect(messages.contains { $0.contains("loop") })
        #expect(document.operations.map(\.path) == ["/secret", "/remote", "/loop"])
        #expect(document.operations[2].responses.isEmpty)
        // A wider folder, given by the caller, lets the first one read.
        let wider = try OpenAPIDocument.read(contentsOf: fixture("guard/openapi.yaml"), options: OpenAPIReadOptions(allowedFolder: fixture("")))
        #expect(wider.files.count == 2)
    }

    @Test func aLinkOutOfTheFolderIsRefused() throws {
        let manager = FileManager.default
        let base = manager.temporaryDirectory.appendingPathComponent("openapi-reader-" + UUID().uuidString)
        defer { try? manager.removeItem(at: base) }
        let inside = base.appendingPathComponent("repo")
        let outside = base.appendingPathComponent("private")
        try manager.createDirectory(at: inside, withIntermediateDirectories: true)
        try manager.createDirectory(at: outside, withIntermediateDirectories: true)
        try Data("type: string\ndescription: private\n".utf8).write(to: outside.appendingPathComponent("secret.yaml"))
        try manager.createSymbolicLink(at: inside.appendingPathComponent("schema.yaml"), withDestinationURL: outside.appendingPathComponent("secret.yaml"))
        let spec = """
            openapi: 3.1.0
            info: {title: Link, version: "1"}
            paths:
              /a:
                get:
                  responses:
                    "200":
                      description: ok
                      content: {application/json: {schema: {$ref: schema.yaml}}}
            """
        try Data(spec.utf8).write(to: inside.appendingPathComponent("openapi.yaml"))
        let document = try OpenAPIDocument.read(contentsOf: inside.appendingPathComponent("openapi.yaml"))
        #expect(document.files.count == 1)
        #expect(document.issues.contains { $0.message.contains("outside the folder") })
    }

    @Test func version32Parts() throws {
        let document = try read("new.yaml")
        #expect(document.operations.map { "\($0.method) \($0.path)" } == ["QUERY /search", "LINK /search", "GET /events"])
        let example = try #require(document.operations[0].responses[0].content[0].examples.first)
        #expect(example.value == .array([.string("a"), .string("b")]))
        #expect(document.operations[2].responses[0].content[0].itemSchema != nil)
    }

    @Test func jsonKeepsOrderAndEscapes() throws {
        let document = try read("order.json")
        #expect(document.operations.map(\.path) == ["/z", "/a"])
        #expect(document.operations[1].responses[0].description == "a è 😀")
    }

    @Test func notReadAndWhy() throws {
        func error(_ text: String) -> OpenAPIError? {
            do { _ = try OpenAPIDocument.read(Data(text.utf8)); return nil } catch { return error }
        }
        #expect(error("swagger: '1.2'\ninfo: {title: t, version: '1'}\npaths: {}")?.kind == .unsupportedVersion)
        #expect(error("openapi: 4.0.0\npaths: {}")?.kind == .unsupportedVersion)
        #expect(error("title: not an API")?.kind == .notOpenAPI)
        #expect(error("- a list")?.kind == .notOpenAPI)
        let json = try #require(error("{\n  \"openapi\": \"3.1.0\",\n  \"paths\": {,}\n}"))
        #expect(json.kind == .syntax && json.line == 3)
        let yaml = try #require(error("openapi: 3.1.0\npaths:\n  /a: [\n"))
        #expect(yaml.kind == .syntax && yaml.line != nil)
    }
}

@Suite struct ValueTests {
    @Test func yamlTypesAsJSONHasThem() throws {
        let document = try read("types.yaml")
        let values = try #require(document.root["x-values"])
        #expect(values["flags"] == .array([.string("NO"), .string("on"), .string("yes"), .bool(true), .bool(false), .null, .null]))
        #expect(values["date"] == .string("2026-01-15"))
        #expect(values["float"] == .number("1.0"))
        #expect(values["dot"] == .number("0.5"))
        #expect(values["plus"] == .number("12"))
        #expect(values["zeros"] == .number("7"))
        #expect(values["big"] == .number("12345678901234567890"))
        #expect(values["hex"] == .string("0x1F"))
        #expect(values["quoted"] == .string("200"))
        #expect(values["200"] == .string("unquoted key"))
        #expect(values["merged"] == .object(OrderedObject([.init(key: "b", value: .number("3")), .init(key: "a", value: .number("1"))])))
        #expect(document.apiVersion == "1.10")
    }

    @Test func pointersAndJSONText() {
        let value = OpenAPIValue.object(OrderedObject([
            .init(key: "paths", value: .object(OrderedObject([.init(key: "/users/{id}", value: .array([.string("x"), .null]))]))),
            .init(key: "a~b", value: .bool(true)),
        ]))
        #expect(value.value(at: "/paths/~1users~1{id}/0") == .string("x"))
        #expect(value.value(at: "/a~0b") == .bool(true))
        #expect(value.value(at: "/missing") == nil)
        #expect(value.jsonText() == #"{"paths":{"/users/{id}":["x",null]},"a~b":true}"#)
        #expect(OpenAPIValue.string("a\"b\n\u{01}").jsonText() == #""a\"b\n\u0001""#)
        #expect(OpenAPIValue.array([.number("1")]).jsonText(pretty: true) == "[\n  1\n]")
    }

    @Test func jsonReaderRefusesWhatJSONRefuses() {
        for bad in ["{\"a\":1,}", "[01]", "{'a':1}", "[1 2]", "\"\\x\"", "[" + String(repeating: "[", count: 200) + String(repeating: "]", count: 201)] {
            #expect(throws: JSONReader.Failure.self) { try JSONReader.read(Data(bad.utf8)) }
        }
        #expect(throws: Never.self) { try JSONReader.read(Data("[-0.5e+3, true, null, \"\\u00e8\"]".utf8)) }
        #expect(throws: Never.self) { try JSONReader.read(Data((String(repeating: "[", count: 100) + String(repeating: "]", count: 100)).utf8)) }
    }

    /// The same cap as YAML: a mock body of 32 MB would otherwise build about 1 GB of values per call.
    @Test func jsonReaderRefusesMoreValuesThanYAML() {
        // The array counts as one value.
        func array(_ count: Int) -> Data { Data(("[" + Array(repeating: "0", count: count).joined(separator: ",") + "]").utf8) }
        // Results are checked by hand: printing millions of values would flood the test log.
        #expect((try? JSONReader.read(array(JSONReader.maxValues - 1))) != nil)
        var refusal: String?
        do { _ = try JSONReader.read(array(JSONReader.maxValues)) } catch { refusal = error.message }
        #expect(refusal == "more than \(JSONReader.maxValues) values")
    }

    @Test func yamlReaderRefusesDeepNesting() {
        #expect(throws: YAMLReader.Failure.self) { try YAMLReader.read("x: " + String(repeating: "[", count: 200) + String(repeating: "]", count: 200)) }
        #expect(throws: Never.self) { try YAMLReader.read("x: " + String(repeating: "[", count: 100) + String(repeating: "]", count: 100)) }
    }
}
