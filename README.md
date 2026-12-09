# Specimen

A Swift library for OpenAPI files. It reads OpenAPI 3.0, 3.1 and 3.2 files and Swagger 2.0 ones, finds the operation a request is for, builds sample data from the schemas, and checks requests against the file. It is made for mock servers, test tools and API clients.

It needs only Foundation and [Yams](https://github.com/jpsim/Yams), and runs on macOS, iOS and Linux.

## Add it

In `Package.swift`:

```swift
.package(url: "https://github.com/steepy-it/swift-specimen.git", from: "0.2.0"),
```

and `.product(name: "Specimen", package: "swift-specimen")` in your target's dependencies.

## Documentation

- [Getting started](Sources/Specimen/Specimen.docc/GettingStarted.md): read a file and answer requests as a mock server does.
- [Reading documents](Sources/Specimen/Specimen.docc/ReadingDocuments.md): references across files, Swagger 2.0, errors and issues, files you didn't write.
- [Sample data](Sources/Specimen/Specimen.docc/SampleData.md): fixed or random, with a seed.
- [Checking requests](Sources/Specimen/Specimen.docc/CheckingRequests.md): build a request, read the violations, check the file's own examples.

In Xcode, choose Product › Build Documentation to read them with the API reference.

## What it does

**Reads the file.**
- JSON and YAML. YAML values follow JSON's rules: `NO`, `on` and `2026-01-15` stay text.
- Objects keep the order of their keys, and numbers keep their text. So the first example is the first in the file, and so are the operations.
- References are followed, also across files (`$ref: ./schemas/user.yaml`) and in schemas that contain themselves. A loop of references becomes an issue and doesn't stop the reading.
- Swagger 2.0 comes out in OpenAPI 3.0 form: `host` and `basePath` become servers, `body` and `formData` the request body, `collectionFormat` becomes `style` and `explode`. Errors and issues still point into the file as it is written.
- A file that can't be read throws `OpenAPIError`, with file, line and column. Smaller problems go in `document.issues`, and the rest still reads.
- Speed: GitHub's description (14 MB of JSON, about 1,300 operations) reads in about 0.2 s, in a release build on an Apple Silicon Mac.

**Finds the operation** (`OpenAPIRouter`).
- Each operation answers under the path of its servers (`/v1/orders`), and also without it (`/orders`).
- Fixed segments win over variables: `/users/me` before `/users/{id}`.
- A variable can be part of a segment, as in `/files/{name}.{ext}`.
- A known path with another method is `methodNotAllowed`, with the methods it has.

**Builds sample data** (`sample` and `randomSample`).
- `sample` gives the same value on every call: the schema's examples and defaults first, then a value from its type and format. A path parameter fills the property with its name, so `GET /orders/42` gives an order with `id: 42`.
- `randomSample` gives new values on every call, from a generator you pass: pass a seeded one in tests. An object that looks like a person gets a matching name and email.
- A string with a `pattern` that its usual value doesn't fit is built from the pattern: `^[A-Z]{2}[0-9]{4}$` gives `AA0000`. `minProperties` is met with keys made from `patternProperties`.
- `allOf` is merged, `oneOf` and `anyOf` take an alternative, and a discriminator gets its value. A response leaves out `writeOnly` properties, a request body `readOnly` ones.

**Checks requests** (`check` and `validate`).
- Parameters in path, query, headers and cookies are read by their `style` and `explode`, turned into their types (`"42"` into `42`) and checked.
- In 3.1 and 3.2 files, `propertyNames`, `dependentSchemas` and the values of `patternProperties` are checked too. 3.0 doesn't define them.
- JSON, form and text bodies are checked against their schema. A `Content-Type` the operation doesn't take is its own kind of error.
- Credentials are checked separately, with `unmetSecurity`: a bearer token, a key in a header, query or cookie. Only that they are there: any value passes.
- Each problem says where and what: `body.items[0].quantity must be an integer, got the string "three"`.
- Where a file is unclear, the request passes. A request turned away by mistake stops whoever is testing. So `oneOf` passes when at least one alternative fits, `additionalProperties: false` lets through the properties of the schemas joined to it by `allOf`, and `readOnly` properties are never required in a request.

## Example

```swift
import Foundation
import Specimen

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
```

The tests run this example, so it stays true.

## Safe with files you didn't write

A mock server often reads a file from someone else's repository, and anything on the same computer may call it. So:
- References load only local files, inside the document's folder or a folder you choose (`OpenAPIReadOptions.allowedFolder`). A `$ref` to `../../.ssh/id_ed25519`, or a symbolic link that leads out of the folder, is refused. Addresses on the network are never fetched.
- At most 2,000 files and 256 MB in all, and 128 levels of nesting.
- A YAML file whose anchors repeat into more than 5 million values, or nest deeper than 128 levels, is refused. So is a YAML key that isn't text.
- YAML is read on a thread of its own with a large stack, so a deeply nested file gives an error, not a crash.
- A check goes at most 20 schemas deep, one inside the other: about 10 levels of objects through `$ref`. What lies deeper passes. So a long chain of schemas, or a deep body, can't use up the stack of a Task's thread, even in a Debug build.
- The patterns of one check share 100 ms of matching time; past it, the remaining values pass. So a `pattern` that backtracks for hours can't hold up a request.
- Sample data stops following patterns after one that runs out of time: a hostile `pattern` costs a sample about 200 ms, and the remaining strings keep their usual value. A file with thousands of such samples can share one time among them all: `OpenAPISampleOptions(sharedTime: OpenAPISampleTime(.seconds(20)))`.
- Matching a path against a template with several variables in one segment stops after a fixed number of steps. Each template has its own steps, so a costly one doesn't hide the paths after it, and the templates of one request share a larger number: past it, a template still gets enough steps for one variable in each segment.
- Request bodies have no size limit here: cap them in your server. A JSON body takes up to about 30 times its size in memory while it is checked, and one with more than 5 million values is refused, as are JSON files.

## Not yet

- Sample data doesn't follow `propertyNames` or `dependentSchemas`, nor patterns with lookarounds, backreferences, `\b`, `\p{…}` or flags.
- Not checked: `if`/`then`/`else`, `unevaluatedProperties`, the fields of a multipart body, and 3.2's `in: querystring` parameters.
- Formats checked: `date-time`, `date`, `time`, `email`, `uuid`, `uri`, `ipv4`, `ipv6`, `byte`, `int32`, `int64`. Others pass.
- `pattern` uses `NSRegularExpression`. OpenAPI writes patterns as JavaScript regular expressions; the two agree on the common cases.
- 3.1's `$id` and `$anchor` aren't followed. `externalValue` is never fetched.
- Webhooks and callbacks aren't read as operations.
- Issues give a JSON Pointer to the problem, not its line.
- Numbers with tens of thousands of digits skip `minimum`, `maximum` and `multipleOf`.

## Requirements

Swift 6.2 or later. macOS 13, iOS 16, or Linux (tested with Swift 6.2.4 on Linux and 6.4.2 on macOS).

## Tests

`swift test`

## License

MIT. See [LICENSE](LICENSE).
