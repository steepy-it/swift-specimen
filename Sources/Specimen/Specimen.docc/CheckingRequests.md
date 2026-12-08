# Checking requests

Check that a request matches its operation, and read what doesn't.

## Build the request

``OpenAPIRequest`` holds a request as it came: path parameters, query items, headers and body.

- Path parameters come from ``OpenAPIRouter/Route/pathParameters``, already percent-decoded.
- Query items must be decoded, with `+` as a space. `URLComponents.queryItems` leaves `+` as it is, so decode the query yourself:

```swift
/// `page=2&q=red+shoes` → page: "2", q: "red shoes", in order.
func queryFields(_ query: String) -> [OpenAPIRequest.Field] {
    func decoded(_ text: Substring) -> String {
        let spaced = text.replacingOccurrences(of: "+", with: " ")
        return spaced.removingPercentEncoding ?? spaced
    }
    return query.split(separator: "&").map { pair in
        let halves = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
        return OpenAPIRequest.Field(decoded(halves[0]), halves.count > 1 ? decoded(halves[1]) : "")
    }
}
```

- Headers are matched in any case. Cookies are read from the `Cookie` header.

```swift
let url = URL(string: "https://api.example.com/v1/orders/42?expand=items")!
let components = URLComponents(url: url, resolvingAgainstBaseURL: false)!
guard case .found(let route) = router.route(method: "PUT", path: components.percentEncodedPath) else { return }

let request = OpenAPIRequest(
    pathParameters: route.pathParameters,
    query: queryFields(components.percentEncodedQuery ?? ""),
    headers: [.init("Content-Type", "application/json")],
    body: Data(#"{"quantity": 0}"#.utf8))
let violations = document.check(request, for: route.operation)
```

## Read the violations

Each ``OpenAPIViolation`` says where and what, in English:

```swift
for violation in violations {
    print(violation)
    // body.quantity must be at least 1, got 0
}
```

- ``OpenAPIViolation/location`` is the part of the request: path, query, header, cookie or body.
- ``OpenAPIViolation/at`` is the place inside it: `body.items[0].quantity`, `query.page`, `header.X-Version`.
- ``OpenAPIViolation/kind`` tells a missing value (``OpenAPIViolation/Kind/missing``), a `Content-Type` the operation doesn't take (``OpenAPIViolation/Kind/mediaType``), a body that isn't valid JSON (``OpenAPIViolation/Kind/syntax``), and a broken schema keyword (``OpenAPIViolation/Kind/schema(keyword:)``).

What is wrong comes first, then what is missing. At most 50 violations come back; pass `limit` to change it.

## What is checked

- Parameters in the path, query, headers and cookies, read by their `style` and `explode` (`?ids=1,2`, `?ids=1&ids=2`, `filter[status]=open`), turned into their types (`"42"` into `42`) and checked. Header parameters named `Accept`, `Content-Type` and `Authorization` are left out, as OpenAPI says.
- The body: missing when it is required, a `Content-Type` the operation doesn't take, and JSON, form and text bodies against their schema. Multipart bodies are only checked for being there.
- Query items and headers the operation doesn't name pass.
- In 3.1 and 3.2 files, `propertyNames`, `dependentSchemas` and the values of `patternProperties`. 3.0 doesn't define them.

Where a file is unclear, the request passes: a request turned away by mistake stops whoever is testing. So `oneOf` passes when at least one alternative fits, `additionalProperties: false` lets through the properties of schemas joined to it by `allOf`, `readOnly` properties are never required in a request, and a `patternProperties` pattern that doesn't compile lets its names through. What lies more than 20 schemas deep, one inside the other, passes too, and so do the values left when the patterns of one check have used their 100 ms.

The check reads the whole body, and a JSON body takes up to about 30 times its size in memory: cap the size of request bodies in your server.

## Check a single value

``OpenAPIDocument/validate(_:against:direction:location:at:limit:)`` checks any ``OpenAPIValue`` against a schema. For example, check that the file's own examples fit their schemas:

```swift
for operation in document.operations {
    for response in operation.responses {
        for media in response.content {
            guard let schema = media.schema, let example = media.example else { continue }
            for violation in document.validate(example, against: schema, direction: .response) {
                print(operation.method, operation.path, response.status + ":", violation)
                // GET /orders/{id} 200: body.quantity must be an integer, got the string "one"
            }
        }
    }
}
```

With `direction: .response`, `writeOnly` properties are the ones never required.

## Check credentials

``OpenAPIDocument/unmetSecurity(_:for:)`` says whether a request carries the credentials its operation asks for. It returns the operation's requirements when the request meets none of them, and nothing when it meets one:

```swift
if !document.unmetSecurity(request, for: operation).isEmpty {
    // Answer 401.
}
```

- A bearer token, a Basic or other `http` scheme, an API key in a header, query or cookie, and OAuth 2 and OpenID Connect as a bearer token.
- Only that the credential is there and not empty: any value passes.
- An operation's `security` replaces the document's, `security: []` asks for nothing, and an empty requirement (`- {}`) makes credentials optional.
- What a request can't show passes: `mutualTLS`, and schemes the file doesn't describe.

## Not checked

- `if`/`then`/`else`, `unevaluatedProperties`, the fields of a multipart body, and 3.2's `in: querystring` parameters.
- Formats other than `date-time`, `date`, `time`, `email`, `uuid`, `uri`, `ipv4`, `ipv6`, `byte`, `int32` and `int64`: they pass.
- `pattern` uses `NSRegularExpression`. OpenAPI writes patterns as JavaScript regular expressions; the two agree on the common cases.
- Numbers with tens of thousands of digits skip `minimum`, `maximum` and `multipleOf`.
