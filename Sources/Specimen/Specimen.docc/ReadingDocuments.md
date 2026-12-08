# Reading documents

Read a file, or text, with the files its references load. Learn what comes out for Swagger 2.0, and what Specimen does with files you didn't write.

## From a file or from text

``OpenAPIDocument/read(contentsOf:options:)`` reads a file and every local file its references load. ``OpenAPIDocument/read(_:url:options:)`` reads text you already have: give it the `url` it came from, so that references to other files can be found from there.

```swift
let document = try OpenAPIDocument.read(contentsOf: URL(fileURLWithPath: "api/openapi.yaml"))
```

JSON and YAML are both read. YAML values follow JSON's rules: `NO`, `on` and `2026-01-15` stay text, as in YAML 1.2. Objects keep the order of their keys and numbers keep their text, so ``OpenAPIDocument/operations`` come in the order the file has them.

Reading is synchronous. Read the file once, when your program starts, and keep the document.

## Errors and issues

A file that can't be read at all throws ``OpenAPIError``. Its ``OpenAPIError/kind`` says why, and it has the file, line and column when known:

```swift
do {
    let document = try OpenAPIDocument.read(contentsOf: url)
} catch {
    print(error)  // openapi.yaml, line 12, column 5: isn't valid YAML: …
}
```

The function throws only ``OpenAPIError``, so `error` has that type in the `catch`.

Smaller problems don't stop the reading. Each one becomes an ``OpenAPIIssue`` in ``OpenAPIDocument/issues``, with a JSON Pointer to where it is, and the rest of the file still reads: a reference that leads nowhere, a loop of references, an operation that isn't an object.

## References

A `$ref` is followed in the file it is written in, or in another file: `$ref: ./schemas/user.yaml#/User`. Files are loaded once each, as they are read, and a loop of files ends.

Schemas stay as the file writes them, in ``OpenAPISchema``, with the place they are at. To read a schema, follow its reference with ``OpenAPIDocument/resolved(_:)``:

```swift
if let schema = media.schema, let target = document.resolved(schema) {
    print(target.value["type"]?.string ?? "any type")
}
```

``OpenAPIDocument/resolved(_:)`` follows only the schema's own `$ref`. Read each nested schema through it too.

## Swagger 2.0

A Swagger 2.0 file comes out in OpenAPI 3.0 form, so the rest of your code handles one shape:

- `host`, `basePath` and `schemes` become ``OpenAPIDocument/servers``.
- `body` and `formData` parameters become ``OpenAPIOperation/requestBody``, with `consumes` as its media types.
- `produces` becomes the media types of each response.
- `collectionFormat` becomes ``OpenAPIParameter/style`` and ``OpenAPIParameter/explode``.
- `securityDefinitions` become ``OpenAPIDocument/securitySchemes``.

``OpenAPIDocument/root``, ``OpenAPIDocument/files`` and every ``OpenAPIPlace`` still point into the file as it is written, so errors and issues name the real place. ``OpenAPIDocument/version`` is `"2.0"`.

## Files you didn't write

A mock server often reads a file from someone else's repository. ``OpenAPIReadOptions`` sets what references may load:

```swift
let options = OpenAPIReadOptions(
    allowedFolder: URL(fileURLWithPath: "api"),  // The default: the document's folder.
    maxFiles: 2000,
    maxBytes: 256 << 20
)
let document = try OpenAPIDocument.read(contentsOf: url, options: options)
```

- References load only local files inside `allowedFolder`. A `$ref` to `../../.ssh/id_ed25519`, or a symbolic link that leads out of the folder, is refused and becomes an issue.
- Addresses on the network are never fetched, and neither is `externalValue`.
- Past `maxFiles` files or `maxBytes` bytes, reading stops with ``OpenAPIError/Kind/tooLarge``.
- More than 128 levels of nesting, or a YAML file whose anchors repeat into more than 5 million values, is refused. So is a YAML key that isn't text.

A `pattern` in a schema is run as a regular expression when a request is checked. The patterns of one check share 100 ms of matching time, so one that backtracks for hours can't hold up a request: past that time, the remaining values pass.
