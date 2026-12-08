import Foundation
import Testing
@testable import Specimen

@Suite struct RouterTests {
    func route(_ method: String, _ path: String, in file: String = "orders.yaml") throws -> OpenAPIRouter.Result {
        OpenAPIRouter(try read(file)).route(method: method, path: path)
    }

    func found(_ result: OpenAPIRouter.Result) -> (String, [String: String], String)? {
        guard case .found(let route) = result else { return nil }
        return ("\(route.operation.method) \(route.operation.path)", route.pathParameters, route.basePath)
    }

    @Test func underTheServersPath() throws {
        #expect(found(try route("GET", "/api/v1/orders"))?.0 == "GET /orders")
        #expect(found(try route("GET", "/api/v1/orders"))?.2 == "/api/v1")
        #expect(found(try route("GET", "/api/v1/orders/O-1"))?.1 == ["id": "O-1"])
        // The operation's own server.
        #expect(found(try route("GET", "/me-api/customers/me"))?.0 == "GET /customers/me")
    }

    @Test func withoutTheServersPathToo() throws {
        #expect(found(try route("GET", "/orders"))?.0 == "GET /orders")
        #expect(found(try route("GET", "/orders"))?.2 == "")
    }

    @Test func fixedSegmentsBeforeVariables() throws {
        // `/customers/{id}` comes first in the file; `me` is fixed.
        #expect(found(try route("GET", "/customers/me"))?.0 == "GET /customers/me")
        #expect(found(try route("GET", "/api/v1/customers/42"))?.1 == ["id": "42"])
    }

    @Test func partOfASegment() throws {
        #expect(found(try route("GET", "/api/v1/files/report.final.pdf"))?.1 == ["name": "report", "ext": "final.pdf"])
        #expect(found(try route("GET", "/api/v1/files/noextension")) == nil)
    }

    @Test func decodedValuesTrailingSlashAndCase() throws {
        #expect(found(try route("GET", "/api/v1/orders/O%201"))?.1 == ["id": "O 1"])
        #expect(found(try route("GET", "/api/v1/orders/"))?.0 == "GET /orders")
        #expect(found(try route("GET", "/api/v1/Orders")) == nil)
        // A variable is one segment, never a `/`.
        #expect(found(try route("GET", "/api/v1/orders/a/b")) == nil)
    }

    @Test func otherMethodsAndNothing() throws {
        guard case .methodNotAllowed(let allowed) = try route("PUT", "/api/v1/orders") else { Issue.record("expected 405"); return }
        #expect(allowed == ["GET", "POST"])
        guard case .notFound = try route("GET", "/api/v1/ordini") else { Issue.record("expected 404"); return }
    }

    @Test func version32Methods() throws {
        #expect(found(try route("QUERY", "/search", in: "new.yaml"))?.0 == "QUERY /search")
        #expect(found(try route("LINK", "/search", in: "new.yaml"))?.0 == "LINK /search")
    }

    @Test func noServersMeansRoot() throws {
        #expect(found(try route("GET", "/users/7", in: "split/openapi.yaml"))?.1 == ["id": "7"])
    }
}
