import Foundation
import Testing
import Specimen

/// Runs the README's example, and checks that the README shows it as written here.
@Suite struct ReadmeTests {
    @Test func theExampleRuns() throws {
        var printed: [String] = []
        func print(_ text: Any) { printed.append("\(text)") }

        // README example: begin
        let yaml = """
        openapi: 3.1.0
        info: {title: Shop, version: "1.0"}
        servers: [{url: "https://api.example.com/v1"}]
        paths:
          /orders/{id}:
            parameters:
              - {name: id, in: path, required: true, schema: {type: integer}}
            get:
              responses:
                "200":
                  description: One order
                  content:
                    application/json:
                      schema: {$ref: "#/components/schemas/Order"}
            put:
              requestBody:
                required: true
                content:
                  application/json:
                    schema: {$ref: "#/components/schemas/Order"}
              responses:
                "204": {description: Saved}
        components:
          schemas:
            Order:
              type: object
              required: [quantity]
              properties:
                id: {type: integer, readOnly: true}
                quantity: {type: integer, minimum: 1}
                email: {type: string, format: email}
        """

        // Read: a file with read(contentsOf:), or text as here.
        let document = try OpenAPIDocument.read(Data(yaml.utf8))

        // Route: which operation is GET /v1/orders/42?
        let router = OpenAPIRouter(document)
        guard case .found(let get) = router.route(method: "GET", path: "/v1/orders/42") else { fatalError() }

        // Sample: a response body built from the schema.
        let schema = get.operation.responses[0].content[0].schema!
        let body = document.sample(schema, options: OpenAPISampleOptions(pathParameters: get.pathParameters))
        print(body.jsonText())
        // {"id":42,"quantity":1,"email":"user@example.com"}

        // Check: does a request match the file?
        guard case .found(let put) = router.route(method: "PUT", path: "/v1/orders/42") else { fatalError() }
        let request = OpenAPIRequest(
            pathParameters: put.pathParameters,
            headers: [.init("Content-Type", "application/json")],
            body: Data(#"{"quantity": "three"}"#.utf8))
        for violation in document.check(request, for: put.operation) {
            print(violation)
            // body.quantity must be an integer, got the string "three"
        }
        // README example: end

        #expect(document.issues.isEmpty)
        #expect(get.pathParameters == ["id": "42"])
        #expect(printed == [#"{"id":42,"quantity":1,"email":"user@example.com"}"#,
                            #"body.quantity must be an integer, got the string "three""#])
    }

    @Test func theReadmeShowsTheExample() throws {
        let here = URL(fileURLWithPath: #filePath)
        let package = here.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let readme = try String(contentsOf: package.appendingPathComponent("README.md"), encoding: .utf8)
        let source = try String(contentsOf: here, encoding: .utf8)

        let lines = source.components(separatedBy: "\n")
        let begin = try #require(lines.firstIndex { $0.hasSuffix("// README example: begin") })
        let end = try #require(lines.firstIndex { $0.hasSuffix("// README example: end") })
        let indent = String(repeating: " ", count: 8)
        let example = lines[(begin + 1)..<end].map { $0.hasPrefix(indent) ? String($0.dropFirst(indent.count)) : $0 }

        let block = "```swift\nimport Foundation\nimport Specimen\n\n" + example.joined(separator: "\n") + "\n```"
        #expect(readme.contains(block))
    }
}
