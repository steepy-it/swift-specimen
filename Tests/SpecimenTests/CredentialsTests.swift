import Foundation
import Testing
import Specimen

@Suite struct CredentialsTests {
    let document: OpenAPIDocument

    init() throws {
        let json = """
        {"openapi": "3.1.0", "info": {"title": "T", "version": "1"}, "security": [{"bearer": []}],
         "components": {"securitySchemes": {
           "bearer": {"type": "http", "scheme": "bearer"},
           "basicAuth": {"type": "http", "scheme": "basic"},
           "apiKey": {"type": "apiKey", "in": "header", "name": "X-API-Key"},
           "session": {"type": "apiKey", "in": "cookie", "name": "sid"},
           "query": {"type": "apiKey", "in": "query", "name": "api_key"},
           "oauth": {"type": "oauth2", "flows": {}},
           "oidc": {"type": "openIdConnect", "openIdConnectUrl": "https://example.com/.well-known/openid-configuration"},
           "mtls": {"type": "mutualTLS"}}},
         "paths": {
           "/orders": {"get": {"responses": {}}},
           "/public": {"get": {"security": [], "responses": {}}},
           "/optional": {"get": {"security": [{}, {"bearer": []}], "responses": {}}},
           "/me": {"get": {"security": [{"apiKey": []}, {"session": []}, {"basicAuth": [], "oauth": []}], "responses": {}}},
           "/query": {"get": {"security": [{"query": []}], "responses": {}}},
           "/oidc": {"get": {"security": [{"oidc": ["read"]}], "responses": {}}},
           "/tls": {"get": {"security": [{"mtls": []}], "responses": {}}},
           "/unknown": {"get": {"security": [{"nope": []}], "responses": {}}}}}
        """
        document = try OpenAPIDocument.read(Data(json.utf8))
    }

    func met(_ path: String, headers: [(String, String)] = [], query: [(String, String)] = []) throws -> Bool {
        let operation = try #require(document.operations.first { $0.path == path })
        let request = OpenAPIRequest(query: query.map { .init($0, $1) }, headers: headers.map { .init($0, $1) })
        return document.unmetSecurity(request, for: operation).isEmpty
    }

    @Test func aTokenIsCheckedOnlyForBeingThere() throws {
        #expect(try !met("/orders"))
        #expect(try met("/orders", headers: [("authorization", "bearer x")]))
        #expect(try !met("/orders", headers: [("Authorization", "Bearer ")]))
        #expect(try !met("/orders", headers: [("Authorization", "Basic abc")]))
        #expect(try met("/oidc", headers: [("Authorization", "Bearer x")]))
    }

    @Test func noneOrOptionalSecurityPasses() throws {
        #expect(try met("/public"))
        #expect(try met("/optional"))
        let operation = try #require(document.operations.first { $0.path == "/orders" })
        #expect(document.unmetSecurity(OpenAPIRequest(), for: operation) == operation.security)
    }

    @Test func eachKindOfCredential() throws {
        #expect(try !met("/me"))
        #expect(try met("/me", headers: [("x-api-key", "k")]))
        #expect(try !met("/me", headers: [("X-API-Key", "")]))
        #expect(try met("/me", headers: [("Cookie", "a=1; sid=xyz")]))
        #expect(try !met("/me", headers: [("Cookie", "sidebar=1; sid=")]))
        // Both entries of an alternative are needed, and one Authorization can't be both.
        #expect(try !met("/me", headers: [("Authorization", "Basic x")]))
        #expect(try met("/query", query: [("api_key", "x")]))
        #expect(try !met("/query", query: [("api_key", "")]))
    }

    @Test func whatCantBeSeenPasses() throws {
        #expect(try met("/tls"))
        #expect(try met("/unknown"))
    }

    @Test func swagger2Schemes() throws {
        let yaml = """
        swagger: "2.0"
        info: {title: T, version: "1"}
        securityDefinitions:
          basic: {type: basic}
          key: {type: apiKey, in: header, name: X-Key}
        security: [{basic: []}, {key: []}]
        paths:
          /a: {get: {responses: {"200": {description: ok}}}}
          /public: {get: {security: [], responses: {"200": {description: ok}}}}
        """
        let document = try OpenAPIDocument.read(Data(yaml.utf8))
        let operation = try #require(document.operations.first { $0.path == "/a" })
        let open = try #require(document.operations.first { $0.path == "/public" })
        #expect(document.unmetSecurity(OpenAPIRequest(), for: open).isEmpty)
        #expect(document.unmetSecurity(OpenAPIRequest(), for: operation).count == 2)
        #expect(document.unmetSecurity(OpenAPIRequest(headers: [.init("Authorization", "Basic dTpw")]), for: operation).isEmpty)
        #expect(document.unmetSecurity(OpenAPIRequest(headers: [.init("X-Key", "k")]), for: operation).isEmpty)
    }
}
