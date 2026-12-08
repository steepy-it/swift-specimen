# Getting started

Add Specimen to a package, read a file, and answer requests the way a mock server does.

## Add the package

In `Package.swift`:

```swift
dependencies: [
    .package(url: "https://github.com/steepy-it/swift-specimen.git", from: "0.2.0"),
],
targets: [
    .target(name: "MyMock", dependencies: [
        .product(name: "Specimen", package: "swift-specimen"),
    ]),
]
```

Specimen needs Swift 6.2 or later, and macOS 13, iOS 16 or Linux.

## Read the file

Read the file once, when your program starts. References to other files are followed as they are read.

```swift
import Foundation
import Specimen

let document = try OpenAPIDocument.read(contentsOf: URL(fileURLWithPath: "openapi.yaml"))
for issue in document.issues {
    print(issue)  // What was left out, such as a reference that leads nowhere.
}
let router = OpenAPIRouter(document)
```

A file that can't be read at all throws ``OpenAPIError``, with the file, line and column. Smaller problems don't stop the reading: they go in ``OpenAPIDocument/issues``. See <doc:ReadingDocuments>.

``OpenAPIDocument`` and ``OpenAPIRouter`` are `Sendable` and don't change after they are made, so one of each can serve every request, from any thread.

## Answer a request

This function takes a request as plain values, so it fits any server framework. It routes the request, checks its credentials and the rest of it, and answers with the file's example or with sample data.

```swift
struct MockAnswer {
    var status: Int
    var contentType: String?
    var headers: [String: String] = [:]
    var body: Data
}

func answer(method: String, path: String, query: [OpenAPIRequest.Field],
            headers: [OpenAPIRequest.Field], body: Data,
            document: OpenAPIDocument, router: OpenAPIRouter) -> MockAnswer {
    // `path` is the request's path as sent, percent-encoded, without the query.
    let route: OpenAPIRouter.Route
    switch router.route(method: method, path: path) {
    case .found(let found):
        route = found
    case .methodNotAllowed(let allowed):
        return MockAnswer(status: 405, headers: ["Allow": allowed.joined(separator: ", ")], body: Data())
    case .notFound:
        return MockAnswer(status: 404, body: Data())
    }

    // Credentials first: without them a real server would answer 401.
    let request = OpenAPIRequest(pathParameters: route.pathParameters, query: query, headers: headers, body: body)
    if !document.unmetSecurity(request, for: route.operation).isEmpty {
        return MockAnswer(status: 401, body: Data())
    }

    // Does the request match the file?
    let violations = document.check(request, for: route.operation)
    if !violations.isEmpty {
        let messages = OpenAPIValue.array(violations.map { .string($0.description) })
        return MockAnswer(status: 400, contentType: "application/json", body: Data(messages.jsonText().utf8))
    }

    // The first 2XX response the file has, and its first media type.
    guard let response = route.operation.responses.first(where: { $0.status.hasPrefix("2") }) else {
        return MockAnswer(status: 204, body: Data())
    }
    let status = response.code ?? 200
    guard let media = response.content.first else {
        return MockAnswer(status: status, body: Data())
    }

    // The file's own example first, else data built from the schema.
    let options = OpenAPISampleOptions(pathParameters: route.pathParameters)
    let value = media.example
        ?? media.examples.first?.value
        ?? media.schema.map { document.sample($0, options: options) }
        ?? .null
    return MockAnswer(status: status, contentType: media.type, body: Data(value.jsonText(pretty: true).utf8))
}
```

With `GET /orders/42`, ``OpenAPIRouter/Route/pathParameters`` is `["id": "42"]`, and the sample order gets `id: 42`.

## Next steps

- <doc:CheckingRequests>: build an ``OpenAPIRequest`` from a real request, and read the violations.
- <doc:SampleData>: fixed data for snapshots, random data for demos, and how to seed it.
- <doc:ReadingDocuments>: files that refer to other files, Swagger 2.0, and files you didn't write.
