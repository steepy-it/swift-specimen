import Foundation
import Testing
@testable import Specimen

@Suite struct SwaggerTests {
    func operation(_ document: OpenAPIDocument, _ name: String) throws -> OpenAPIOperation {
        try #require(document.operations.first { "\($0.method) \($0.path)" == name })
    }

    func schema(_ document: OpenAPIDocument, _ schema: OpenAPISchema?, _ keys: String...) throws -> OpenAPISchema {
        let start = try #require(schema)
        var current = try #require(document.resolved(start))
        for key in keys {
            let value = try #require(current.value[key] ?? current.value["properties"]?[key])
            let place = current.value[key] != nil ? current.place.appending(key) : current.place.appending("properties", key)
            current = try #require(document.resolved(OpenAPISchema(value: value, place: place)))
        }
        return current
    }

    @Test func documentOperationsAndServers() throws {
        let document = try read("swagger.yaml")
        #expect(document.version == "2.0" && document.schemaDialect == .openAPI30)
        #expect(document.title == "Negozio API" && document.apiVersion == "2.1")
        #expect(document.operations.map { "\($0.method) \($0.path)" } == [
            "GET /orders", "POST /orders", "GET /orders/{id}", "DELETE /orders/{id}", "POST /orders/{id}/files", "POST /login",
        ])
        #expect(document.servers.map(\.url) == ["https://shop.example.com:8443/api/v2", "http://shop.example.com:8443/api/v2"])
        #expect(document.servers.map(\.basePath) == ["/api/v2", "/api/v2"])
        // The operation's own schemes.
        #expect(try operation(document, "DELETE /orders/{id}").servers.map(\.url) == ["https://shop.example.com:8443/api/v2"])
        #expect(try operation(document, "GET /orders").servers.count == 2)
        let listOrders = try operation(document, "GET /orders")
        #expect(listOrders.operationID == "listOrders" && listOrders.tags == ["Orders"])
    }

    @Test func serversFromHostBasePathAndSchemes() {
        let servers = DocumentBuilder.swaggerServers
        #expect(servers("api.example.com", "/v1/", []).map(\.url) == ["//api.example.com/v1"])
        #expect(servers("api.example.com", "", ["https"]).map(\.url) == ["https://api.example.com"])
        #expect(servers(nil, "/v1", ["https"]).map(\.url) == ["/v1"])
        #expect(servers(nil, "v1", []).map(\.basePath) == ["/v1"])
        #expect(servers(nil, "/", []).isEmpty)
        #expect(servers(nil, "", []).isEmpty)
    }

    @Test func aSchemeInTheHostIsTakenOff() throws {
        let document = try OpenAPIDocument.read(Data("swagger: '2.0'\ninfo: {title: t, version: '1'}\nhost: https://api.example.com/\nbasePath: /v1\npaths: {}".utf8))
        #expect(document.servers.map(\.url) == ["//api.example.com/v1"])
        #expect(document.issues.map(\.pointer) == ["/host"])
    }

    /// Arrays default to `csv`, which is `a=1,2`: not 3.0's default.
    @Test func parametersWithStyleAndSchema() throws {
        let document = try read("swagger.yaml")
        let parameters = try operation(document, "GET /orders").parameters
        #expect(parameters.map { "\($0.location):\($0.name):\($0.style ?? "-"):\($0.explode.map(String.init) ?? "-")" } == [
            "query:limit:-:-", "query:status:form:false", "query:ids:form:true", "query:tags:pipeDelimited:false",
            "query:words:spaceDelimited:false", "query:cols:tabDelimited:false", "header:X-Trace:simple:false", "query:since:-:-",
        ])
        // A parameter from the document's `parameters`, its schema built from its fields.
        let limit = parameters[0]
        #expect(limit.place.pointer == "/parameters/limit" && limit.required == false)
        #expect(limit.schema?.value.jsonText() == #"{"type":"integer","format":"int32","minimum":1,"maximum":100,"default":20}"#)
        #expect(parameters[1].schema?.value.jsonText() == #"{"type":"array","items":{"type":"string","enum":["open","closed"]}}"#)
        // Items of items lose their `collectionFormat`.
        #expect(parameters[5].schema?.value.jsonText() == #"{"type":"array","items":{"type":"array","items":{"type":"string"}}}"#)
        // Extensions aren't part of the schema.
        #expect(parameters[7].schema?.value.jsonText() == #"{"type":"string","format":"date-time"}"#)
    }

    @Test func pathParametersMergeAndAreRequired() throws {
        let document = try read("swagger.yaml")
        let get = try operation(document, "GET /orders/{id}")
        #expect(get.parameters.map { "\($0.location):\($0.name):\($0.required)" } == ["path:id:true", "header:X-Trace:false"])
        let delete = try operation(document, "DELETE /orders/{id}")
        #expect(delete.parameters.map { "\($0.location):\($0.name):\($0.required)" } == ["path:id:true", "header:X-Trace:true"])
    }

    @Test func bodyParameterBecomesTheRequestBody() throws {
        let document = try read("swagger.yaml")
        let create = try operation(document, "POST /orders")
        #expect(create.parameters.isEmpty)
        let body = try #require(create.requestBody)
        #expect(body.required && body.description == "The new order")
        #expect(body.content.map(\.type) == ["application/json", "application/vnd.shop+json"])
        let newOrder = try schema(document, body.content[0].schema)
        #expect(newOrder.place.pointer == "/definitions/NewOrder")
        // A second body is left out, and said.
        #expect(document.issues.contains { $0.pointer == "/paths/~1orders/post/parameters/1" && $0.message.contains("one body parameter") })
        #expect(create.security.isEmpty)
    }

    @Test func formDataBecomesAFormBody() throws {
        let document = try read("swagger.yaml")
        let upload = try operation(document, "POST /orders/{id}/files")
        // The form fields aren't parameters.
        #expect(upload.parameters.isEmpty)
        let body = try #require(upload.requestBody)
        // A file and no form type in `consumes`: multipart.
        #expect(body.required && body.content.map(\.type) == ["multipart/form-data"])
        #expect(body.content[0].schema?.value.jsonText() == #"{"type":"object","properties":{"file":{"type":"string","format":"binary"},"# +
            #""note":{"type":"string","description":"A note"},"labels":{"type":"array","items":{"type":"string"}},"# +
            #""sizes":{"type":"array","items":{"type":"integer"}}},"required":["file"]}"#)
        #expect(body.content[0].encoding.map { "\($0.property):\($0.style ?? "-"):\($0.explode.map(String.init) ?? "-")" } == ["labels:form:true", "sizes:form:false"])

        let login = try operation(document, "POST /login")
        let form = try #require(login.requestBody)
        // Only the form types of `consumes`; the body after the form fields is left out.
        #expect(form.content.map(\.type) == ["application/x-www-form-urlencoded"])
        #expect(form.content[0].schema?.value["required"] == .array([.string("user"), .string("password")]))
        #expect(document.issues.contains { $0.pointer == "/paths/~1login/post/parameters/2" && $0.message.contains("can't be used together") })
        #expect(!document.operations.contains { $0.parameters.contains { $0.location == "body" || $0.location == "formData" } })
    }

    @Test func responsesGetContentFromProduces() throws {
        let document = try read("swagger.yaml")
        let list = try operation(document, "GET /orders").responses[0]
        // The document's `produces`, then a type only the examples name.
        #expect(list.content.map(\.type) == ["application/json", "application/xml", "text/csv"])
        #expect(list.content[0].example?.array?.count == 1)
        #expect(list.content[1].example == nil && list.content[1].schema != nil)
        #expect(list.content[2].example == .string("id,status\n1,open"))
        #expect(list.headers.map(\.name) == ["X-Total"])
        #expect(list.headers[0].schema?.value.jsonText() == #"{"type":"integer"}"#)

        // `produces: []` clears the document's: any type.
        let get = try operation(document, "GET /orders/{id}")
        #expect(get.responses[0].content.map(\.type) == ["*/*"])
        // A response from the document's `responses`, with its example.
        let notFound = get.responses[1]
        #expect(notFound.place.pointer == "/responses/NotFound" && notFound.code == 404)
        #expect(notFound.content.map(\.type) == ["application/json"])
        #expect(notFound.content[0].example?["code"] == .number("404"))
        // No schema, no content.
        #expect(try operation(document, "DELETE /orders/{id}").responses[0].content.isEmpty)
        #expect(try operation(document, "POST /orders").responses.map(\.status) == ["201", "default"])
    }

    @Test func securityInOpenAPI3Terms() throws {
        let document = try read("swagger.yaml")
        #expect(document.securitySchemes.map { "\($0.name):\($0.type):\($0.scheme ?? $0.location ?? "-"):\($0.parameterName ?? "-")" } == [
            "basicAuth:http:basic:-", "apiKey:apiKey:header:X-API-Key", "oauth:oauth2:-:-",
        ])
        #expect(try operation(document, "GET /orders").security.map { $0.entries.map(\.scheme) } == [["apiKey"]])
        #expect(try operation(document, "DELETE /orders/{id}").security.map { $0.entries.map { "\($0.scheme)\($0.scopes)" } } == [["basicAuth[]"], ["oauth[\"read\"]"]])
    }

    @Test func schemasIn30Form() throws {
        let document = try read("swagger.yaml")
        let response = try operation(document, "POST /orders").responses[0].content[0].schema
        let order = try schema(document, response)
        #expect(order.place.pointer == "/definitions/Order")
        #expect(order.value["discriminator"]?.jsonText() == #"{"propertyName":"kind"}"#)
        #expect(try schema(document, response, "note").value.jsonText() == #"{"type":"string","nullable":true}"#)
        #expect(try schema(document, response, "receipt").value.jsonText() == #"{"type":"string","format":"binary"}"#)
        // `x-nullable` beside a `$ref` wins over the target's.
        let customer = try schema(document, response, "customer")
        #expect(customer.place.pointer == "/definitions/Customer" && customer.value["nullable"] == .bool(true))
        #expect(customer.value["x-nullable"] == nil)
        // The file itself stays as written.
        #expect(document.root["definitions"]?["Order"]?["discriminator"] == .string("kind"))
    }

    @Test func examplesAndExtensionsAreNotFollowed() throws {
        let document = try read("swagger.yaml")
        #expect(document.files.count == 1)
        // Only the two left-out bodies.
        #expect(document.issues.count == 2, "\(document.issues)")
    }

    @Test func referencesAcrossFiles() throws {
        let document = try read("swagger-split/swagger.yaml")
        #expect(document.issues.isEmpty, "\(document.issues)")
        #expect(document.files.compactMap(\.url?.lastPathComponent).sorted() == ["definitions.yaml", "swagger.yaml", "types.yaml"])
        let get = try operation(document, "GET /pets/{id}")
        let version = try #require(get.parameters.first)
        #expect(version.name == "api-version" && version.required && document.files[version.place.file].url?.lastPathComponent == "types.yaml")
        #expect(version.schema?.value.jsonText() == #"{"type":"string","enum":["2026-01-01"]}"#)
        let pet = try schema(document, get.responses[0].content[0].schema)
        #expect(document.files[pet.place.file].url?.lastPathComponent == "definitions.yaml")
        // A reference from definitions.yaml to common/types.yaml, nullable here.
        let owner = try schema(document, get.responses[0].content[0].schema, "owner")
        #expect(owner.place.pointer == "/definitions/Owner" && owner.value["nullable"] == .bool(true))
        // A response from another file, whose `#/…` points into that file.
        let error = try schema(document, get.responses[1].content[0].schema)
        #expect(document.files[error.place.file].url?.lastPathComponent == "types.yaml" && error.place.pointer == "/definitions/Error")
        // A body parameter from another file, pointing back with `../`.
        let put = try operation(document, "PUT /pets/{id}")
        #expect(put.parameters.map(\.name) == ["api-version", "id"])
        let body = try schema(document, put.requestBody?.content[0].schema)
        #expect(body.place == pet.place && put.requestBody?.content.map(\.type) == ["application/json"])
    }

    @Test func routedUnderTheBasePath() throws {
        let router = OpenAPIRouter(try read("swagger.yaml"))
        guard case .found(let route) = router.route(method: "GET", path: "/api/v2/orders/42") else {
            Issue.record("not found")
            return
        }
        #expect(route.operation.path == "/orders/{id}" && route.pathParameters == ["id": "42"] && route.basePath == "/api/v2")
        guard case .methodNotAllowed(let allowed) = router.route(method: "TRACE", path: "/orders/42") else {
            Issue.record("trace isn't a 2.0 method")
            return
        }
        #expect(allowed == ["GET", "DELETE"])
    }

    @Test func versionsReadAndNot() throws {
        func error(_ text: String) -> OpenAPIError? {
            do { _ = try OpenAPIDocument.read(Data(text.utf8)); return nil } catch { return error }
        }
        #expect(error("swagger: '2.0'\ninfo: {title: t, version: '1'}\npaths: {}") == nil)
        // Unquoted in YAML, 2.0 is a number.
        #expect(error("swagger: 2.0\ninfo: {title: t, version: '1'}\npaths: {}") == nil)
        let old = try #require(error("swagger: '1.2'\npaths: {}"))
        #expect(old.kind == .unsupportedVersion && old.message.contains("Swagger 2.0 and OpenAPI 3.0"))
    }

    @Test func encodingIn30Files() throws {
        let text = """
            openapi: 3.0.3
            info: {title: t, version: "1"}
            paths:
              /a:
                post:
                  requestBody:
                    content:
                      application/x-www-form-urlencoded:
                        schema: {type: object, properties: {tags: {type: array, items: {type: string}}}}
                        encoding:
                          tags: {style: pipeDelimited, explode: false}
                          photo: {contentType: image/png}
                  responses: {"204": {description: ok}, x-note: {description: not a response}}
              x-generated-by: a tool
            """
        let document = try OpenAPIDocument.read(Data(text.utf8))
        #expect(document.schemaDialect == .openAPI30)
        // Extensions among the paths and the responses are neither.
        #expect(document.issues.isEmpty && document.operations.count == 1 && document.operations[0].responses.map(\.status) == ["204"])
        let encoding = try #require(document.operations.first?.requestBody?.content.first?.encoding)
        #expect(encoding.map { "\($0.property):\($0.style ?? "-"):\($0.explode.map(String.init) ?? "-"):\($0.contentType ?? "-")" } == [
            "tags:pipeDelimited:false:-", "photo:-:-:image/png",
        ])
    }
}
