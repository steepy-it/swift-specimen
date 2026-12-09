import Foundation
import Testing
@testable import Specimen

@Suite struct RequestCheckTests {
    let document: OpenAPIDocument
    let put: OpenAPIOperation

    init() throws {
        document = try read("checks.yaml")
        put = try #require(document.operations.first { $0.method == "PUT" })
    }

    /// A request that passes; each test spoils one part.
    func request(id: String = "42", query: [(String, String)] = [("page", "1")], headers: [(String, String)] = [("X-Version", "2"), ("Content-Type", "application/json")],
                 body: String = #"{"cliente_id": "C-0412", "righe": [{"prodotto": "P-1", "quantita": 3}], "consegna": "2026-12-24"}"#) -> OpenAPIRequest {
        OpenAPIRequest(pathParameters: ["id": id], query: query.map { .init($0.0, $0.1) }, headers: headers.map { .init($0.0, $0.1) }, body: Data(body.utf8))
    }

    func check(_ request: OpenAPIRequest, _ operation: OpenAPIOperation? = nil) -> [String] {
        lines(document.check(request, for: operation ?? put))
    }

    @Test func aRightRequestPasses() {
        #expect(check(request()) == [])
        // Query items and headers the operation doesn't name pass, and so
        // does `Authorization`, which OpenAPI says to leave out.
        #expect(check(request(query: [("page", "1"), ("__code", "404"), ("altro", "x")])) == [])
    }

    @Test func pathParametersAreTyped() {
        #expect(check(request(id: "abc")) == [#"path.id must be an integer, got the string "abc""#])
        #expect(check(request(id: "0")) == ["path.id must be at least 1, got 0"])
        #expect(check(request(id: "007")) == [])
        let labels = try! #require(document.operations.first { $0.path == "/labels/{ids}" })
        #expect(check(OpenAPIRequest(pathParameters: ["ids": ".1.2.x"]), labels) == [#"path.ids[2] must be an integer, got the string "x""#])
    }

    @Test func queryParametersByStyle() {
        #expect(check(request(query: [])) == ["query.page is required"])
        #expect(check(request(query: [("page", "1"), ("ids", "1,2,x")])) == [#"query.ids[2] must be an integer, got the string "x""#])
        #expect(check(request(query: [("page", "1"), ("tag", "a"), ("tag", "c")])) == [#"query.tag[1] must be one of "a", "b", got "c""#])
        #expect(check(request(query: [("page", "1"), ("filter[stato]", "sospeso"), ("filter[min]", "x")])) == [
            #"query.filter.stato must be one of "aperto", "chiuso", got "sospeso""#,
            #"query.filter.min must be a number, got the string "x""#,
        ])
        #expect(check(request(query: [("page", "1"), ("pipes", "1|2|tre")])) == [#"query.pipes[2] must be an integer, got the string "tre""#])
        #expect(check(request(query: [("page", "1"), ("where", #"{"campo": 1}"#)])) == ["query.where.campo must be a string, got the number 1"])
        #expect(check(request(query: [("page", "1"), ("where", "{campo")])).first?.hasPrefix("query.where isn't valid JSON") == true)
        #expect(check(request(query: [("page", "1.5")])) == [#"query.page must be an integer, got the string "1.5""#])
        // A list the file wants repeated, sent with commas: it passes.
        #expect(check(request(query: [("page", "1"), ("tag", "a,b")])) == [])
        #expect(check(request(query: [("page", "1"), ("tag", "a,c")])) == [#"query.tag[0] must be one of "a", "b", got "a,c""#])
        // A single value or a list: both readings count.
        #expect(check(request(query: [("page", "1"), ("has", "foo")])) == [])
        #expect(check(request(query: [("page", "1"), ("has", "patch"), ("has", "patch")])) == [])
        #expect(check(request(query: [("page", "1"), ("has", "foo"), ("has", "bar")])) == [
            "query.has matches none of the 2 alternatives in oneOf; the closest is number 2",
            #"query.has[0] must be one of "patch", got "foo""#,
            #"query.has[1] must be one of "patch", got "bar""#,
        ])
    }

    @Test func headersAndCookies() {
        #expect(check(request(headers: [("Content-Type", "application/json")])) == ["header.X-Version is required"])
        #expect(check(request(headers: [("x-version", "due"), ("Content-Type", "application/json")])) == [#"header.X-Version must be an integer, got the string "due""#])
        #expect(check(request(headers: [("X-Version", "2"), ("Content-Type", "application/json"), ("Cookie", "theme=dark; sid=ab")])) == [
            "cookie.sid must be at least 4 characters, got 2",
        ])
    }

    @Test func theBody() {
        #expect(check(request(body: "")) == ["body is required"])
        let wrongType = check(request(headers: [("X-Version", "2"), ("Content-Type", "application/xml")], body: "<order/>"))
        #expect(wrongType == ["header.Content-Type is application/xml; the operation takes application/json, application/x-www-form-urlencoded or text/plain"])
        #expect(check(request(body: "{\n  \"cliente_id\": C-1\n}")) == ["body isn't valid JSON: unexpected character (line 2, column 17)"])
        // With no `Content-Type`, JSON, the type the file likes best.
        #expect(check(request(headers: [("X-Version", "2")], body: #"{"righe": []}"#)) == [
            "body.righe must have at least 1 item, got 0", "body.cliente_id is required", "body.consegna is required",
        ])
        #expect(check(request(headers: [("X-Version", "2"), ("Content-Type", "application/json; charset=utf-8")])) == [])
    }

    @Test func formAndTextBodies() {
        let form = [("X-Version", "2"), ("Content-Type", "application/x-www-form-urlencoded")]
        #expect(check(request(headers: form, body: "quantita=3&codici=1,2&note=a+b")) == [])
        #expect(check(request(headers: form, body: "quantita=zero&codici=1,x")) == [
            #"body.quantita must be an integer, got the string "zero""#,
            #"body.codici[1] must be an integer, got the string "x""#,
        ])
        #expect(check(request(headers: form, body: "note=x")) == ["body.quantita is required"])
        let text = [("X-Version", "2"), ("Content-Type", "text/plain")]
        #expect(check(request(headers: text, body: "troppo lungo")) == ["body must be at most 5 characters, got 12"])
    }

    @Test func noBodyInTheFileNoCheck() {
        let plain = try! #require(document.operations.first { $0.path == "/plain" })
        #expect(check(OpenAPIRequest(headers: [.init("Content-Type", "text/csv")], body: Data("a;b".utf8)), plain) == [])
    }

    /// A body with more values than the reader takes is refused before it's checked, not read whole.
    @Test func aBodyWithTooManyValues() {
        let body = "[" + Array(repeating: "0", count: JSONReader.maxValues).joined(separator: ",") + "]"
        let lines = check(request(body: body))
        #expect(lines.count == 1)
        #expect(lines.first?.hasPrefix("body isn't valid JSON: more than \(JSONReader.maxValues) values (line 1, column ") == true)
    }

    @Test func theLimit() {
        let many = Array(repeating: #"{"prodotto": 1, "quantita": "x"}"#, count: 100).joined(separator: ",")
        #expect(document.check(request(body: #"{"righe": ["# + many + "]}"), for: put).count == 50)
        #expect(document.check(request(body: #"{"righe": ["# + many + "]}"), for: put, limit: 3).count == 3)
    }
}
