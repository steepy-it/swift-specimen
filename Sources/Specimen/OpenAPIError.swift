import Foundation

/// Why a file couldn't be read as an OpenAPI document at all.
public struct OpenAPIError: Error, Sendable, CustomStringConvertible {
    public enum Kind: Sendable, Hashable {
        /// The file couldn't be opened or isn't text.
        case unreadable
        /// It isn't valid JSON or YAML.
        case syntax
        /// It's JSON or YAML, but not an OpenAPI document.
        case notOpenAPI
        /// An OpenAPI or Swagger version this library doesn't read.
        case unsupportedVersion
        /// Too many files or bytes, as a reference loop of files could make.
        case tooLarge
    }

    public var kind: Kind
    /// The file with the problem, when the document has an address.
    public var file: URL?
    /// From 1, when known.
    public var line: Int?
    public var column: Int?
    /// What is wrong, in English.
    public var message: String

    public init(_ kind: Kind, file: URL? = nil, line: Int? = nil, column: Int? = nil, message: String) {
        self.kind = kind
        self.file = file
        self.line = line
        self.column = column
        self.message = message
    }

    public var description: String {
        var place = file?.lastPathComponent ?? "The document"
        if let line {
            place += ", line \(line)"
            if let column { place += ", column \(column)" }
        }
        return place + ": " + message
    }
}

/// Something in a document that was left out or couldn't be followed,
/// while the rest still reads.
public struct OpenAPIIssue: Sendable, Hashable, CustomStringConvertible {
    public var file: URL?
    /// A JSON Pointer to the value with the problem, such as `/paths/~1users/get`.
    public var pointer: String
    public var message: String

    public init(file: URL?, pointer: String, message: String) {
        self.file = file
        self.pointer = pointer
        self.message = message
    }

    public var description: String {
        (file?.lastPathComponent ?? "document") + "#" + pointer + ": " + message
    }
}
