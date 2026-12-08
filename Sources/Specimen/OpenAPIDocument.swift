import Foundation

/// An OpenAPI 3.0, 3.1 or 3.2 document, or a Swagger 2.0 one in OpenAPI 3.0
/// form, with the files its references load.
public struct OpenAPIDocument: Sendable {
    /// The `openapi` field, such as `3.1.0`, or `2.0` for Swagger 2.0.
    public let version: String
    public let title: String?
    /// The `info.version` field: the API's own version.
    public let apiVersion: String?
    /// The document's own servers; an operation may have others.
    public let servers: [OpenAPIServer]
    /// Every operation of every path, in the order the file has them.
    public let operations: [OpenAPIOperation]
    /// The `components.securitySchemes`, or Swagger 2.0's `securityDefinitions`.
    public let securitySchemes: [OpenAPISecurityScheme]
    /// The files read: the document first, then each file a reference loaded.
    public let files: [OpenAPIFile]
    /// What was left out or couldn't be followed.
    public let issues: [OpenAPIIssue]
    /// By real path, the index of each file in `files`.
    let fileIndex: [String: Int]

    init(version: String, title: String?, apiVersion: String?, servers: [OpenAPIServer], operations: [OpenAPIOperation],
         securitySchemes: [OpenAPISecurityScheme], files: [OpenAPIFile], fileIndex: [String: Int], issues: [OpenAPIIssue]) {
        self.version = version
        self.title = title
        self.apiVersion = apiVersion
        self.servers = servers
        self.operations = operations
        self.securitySchemes = securitySchemes
        self.files = files
        self.fileIndex = fileIndex
        self.issues = issues
    }

    /// The document's own JSON value, as written.
    public var root: OpenAPIValue { files[0].value }

    /// The rules its schemas follow.
    public var schemaDialect: OpenAPISchemaDialect {
        version == "2.0" || version.hasPrefix("3.0") ? .openAPI30 : .jsonSchema2020
    }
}

/// The rules a document's schemas follow. They differ on `nullable`,
/// `exclusiveMinimum`, `example` and a list as `type`.
public enum OpenAPISchemaDialect: Sendable, Hashable {
    /// OpenAPI 3.0's subset of JSON Schema. Swagger 2.0 schemas come in this form.
    case openAPI30
    /// JSON Schema 2020-12, as OpenAPI 3.1 and 3.2 use it.
    case jsonSchema2020
}

/// What a reference may load.
public struct OpenAPIReadOptions: Sendable {
    /// References may load only files inside this folder; nil means the
    /// document's own folder.
    public var allowedFolder: URL?
    /// At most this many files, the document included.
    public var maxFiles: Int
    /// At most this many bytes in all.
    public var maxBytes: Int

    public init(allowedFolder: URL? = nil, maxFiles: Int = 2000, maxBytes: Int = 256 << 20) {
        self.allowedFolder = allowedFolder
        self.maxFiles = maxFiles
        self.maxBytes = maxBytes
    }
}

/// A file the document is made of.
public struct OpenAPIFile: Sendable {
    /// Nil for a document read from text with no address.
    public let url: URL?
    /// The file's JSON value, as written.
    public let value: OpenAPIValue
}

/// Where a value is: a file of the document and a JSON Pointer in it.
public struct OpenAPIPlace: Sendable, Hashable, CustomStringConvertible {
    /// An index into `OpenAPIDocument.files`.
    public let file: Int
    /// A JSON Pointer such as `/components/schemas/User`; empty for the whole file.
    public let pointer: String

    public init(file: Int, pointer: String) {
        self.file = file
        self.pointer = pointer
    }

    public var description: String { "#" + pointer + (file == 0 ? "" : " in file \(file)") }

    func appending(_ keys: String...) -> OpenAPIPlace {
        OpenAPIPlace(file: file, pointer: pointer + JSONPointer.make(keys))
    }
}

/// A JSON Schema as the file writes it, with where it is, so that its
/// references lead to the right file. Read it through `OpenAPIDocument.resolved(_:)`.
///
/// In Swagger 2.0, a parameter, header or form field schema is built from its
/// fields, and its place is the parameter's: for messages, not for pointers.
public struct OpenAPISchema: Sendable, Hashable {
    public let value: OpenAPIValue
    public let place: OpenAPIPlace

    public init(value: OpenAPIValue, place: OpenAPIPlace) {
        self.value = value
        self.place = place
    }
}

/// A server an operation answers under.
public struct OpenAPIServer: Sendable, Hashable {
    /// As written, such as `https://{region}.example.com/v1`.
    public let url: String
    /// With each variable's default.
    public let resolvedURL: String
    /// The path part, without a trailing slash: `/v1`, or empty.
    public let basePath: String
    public let description: String?
}

/// One method of one path, such as `GET /orders/{id}`.
public struct OpenAPIOperation: Sendable {
    /// `GET`, `POST`… `QUERY`; for `additionalOperations`, as the file writes it.
    public let method: String
    /// The path template, such as `/orders/{id}`.
    public let path: String
    public let operationID: String?
    public let summary: String?
    public let description: String?
    public let tags: [String]
    public let deprecated: Bool
    /// The path item's and the operation's, the operation's winning.
    public let parameters: [OpenAPIParameter]
    public let requestBody: OpenAPIRequestBody?
    /// In the order the file has them.
    public let responses: [OpenAPIResponse]
    /// Alternatives: one of them must be met. Empty means no security.
    public let security: [OpenAPISecurityRequirement]
    /// The operation's servers, else its path's, else the document's, else `/`.
    public let servers: [OpenAPIServer]
    public let place: OpenAPIPlace
}

/// A parameter of an operation, in its path, query, headers or cookies.
public struct OpenAPIParameter: Sendable {
    public let name: String
    /// `path`, `query`, `header`, `cookie`, or `querystring` (3.2).
    public let location: String
    public let required: Bool
    public let deprecated: Bool
    public let schema: OpenAPISchema?
    /// As written. A Swagger 2.0 `tsv` becomes `tabDelimited`, which OpenAPI 3 doesn't have.
    public let style: String?
    public let explode: Bool?
    /// For a parameter described by a media type instead of a schema.
    public let content: [OpenAPIMediaType]
    public let example: OpenAPIValue?
    public let examples: [OpenAPIExample]
    public let place: OpenAPIPlace
}

/// The body an operation takes, one schema per media type.
public struct OpenAPIRequestBody: Sendable {
    public let description: String?
    public let required: Bool
    public let content: [OpenAPIMediaType]
    public let place: OpenAPIPlace
}

/// One response of an operation, for a status code or a range of them.
public struct OpenAPIResponse: Sendable {
    /// `200`, `2XX` or `default`, as the file writes it.
    public let status: String
    public let description: String?
    public let content: [OpenAPIMediaType]
    public let headers: [OpenAPIHeader]
    public let place: OpenAPIPlace

    /// The code, for a status that is one number.
    public var code: Int? { Int(status) }
}

/// A header a response sends.
public struct OpenAPIHeader: Sendable {
    public let name: String
    public let required: Bool
    public let schema: OpenAPISchema?
    public let example: OpenAPIValue?
}

/// A body in one media type: its schema and its examples.
public struct OpenAPIMediaType: Sendable {
    /// Such as `application/json`, or a range like `image/*`.
    public let type: String
    public let schema: OpenAPISchema?
    /// The schema of each item of a stream (3.2), such as `text/event-stream`.
    public let itemSchema: OpenAPISchema?
    public let example: OpenAPIValue?
    /// In the order the file has them.
    public let examples: [OpenAPIExample]
    /// How form fields are sent, in the order the file has them.
    public let encoding: [OpenAPIEncoding]
    public let place: OpenAPIPlace
}

/// How one field of a form body is sent.
public struct OpenAPIEncoding: Sendable {
    /// The property of the body's schema.
    public let property: String
    public let contentType: String?
    /// As for parameters, with `tabDelimited` for a Swagger 2.0 `tsv`.
    public let style: String?
    public let explode: Bool?
}

/// A named example of a body or a parameter.
public struct OpenAPIExample: Sendable {
    /// The key in `examples`, or `example` for a lone `example` field.
    public let name: String
    public let summary: String?
    /// `dataValue` (3.2), else `value`.
    public let value: OpenAPIValue?
    /// The example as text on the wire (3.2).
    public let serializedValue: String?
    /// An address the example's text is at. Never fetched.
    public let externalValue: String?
}

/// A way to send credentials, from `components.securitySchemes`.
public struct OpenAPISecurityScheme: Sendable {
    /// The key it has in `securitySchemes`.
    public let name: String
    /// `http`, `apiKey`, `oauth2`, `openIdConnect`, `mutualTLS`.
    public let type: String
    /// For `http`: `bearer`, `basic`…
    public let scheme: String?
    /// For `apiKey`: `header`, `query` or `cookie`.
    public let location: String?
    /// For `apiKey`: the header, query or cookie name.
    public let parameterName: String?
}

/// Schemes that must all be met together, with their scopes.
public struct OpenAPISecurityRequirement: Sendable, Hashable {
    public struct Entry: Sendable, Hashable {
        /// The name of an `OpenAPISecurityScheme`.
        public let scheme: String
        public let scopes: [String]
    }

    public let entries: [Entry]
}
