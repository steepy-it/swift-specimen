import Foundation

extension OpenAPIDocument {
    /// Reads the document at `url` and every local file its references load.
    public static func read(contentsOf url: URL, options: OpenAPIReadOptions = OpenAPIReadOptions()) throws(OpenAPIError) -> OpenAPIDocument {
        guard url.isFileURL else {
            throw OpenAPIError(.unreadable, file: url, message: "can't be read: only local files are read")
        }
        if let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize, size > options.maxBytes {
            throw OpenAPIError(.tooLarge, file: url, message: "the document passes the limit of \(options.maxBytes >> 20) MB")
        }
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch {
            throw OpenAPIError(.unreadable, file: url, message: "can't be read: \(error.localizedDescription)")
        }
        return try read(data, url: url, options: options)
    }

    /// Reads a document from its text. With no `url`, references to other
    /// files can't be followed and become issues.
    public static func read(_ data: Data, url: URL? = nil, options: OpenAPIReadOptions = OpenAPIReadOptions()) throws(OpenAPIError) -> OpenAPIDocument {
        var loader = FileLoader(options: options, documentURL: url)
        let root = try loader.parse(data, url: url)
        let version = try checkVersion(root, url: url)
        loader.swagger = version == "2.0"
        try loader.add(OpenAPIFile(url: url?.standardizedFileURL, value: root), bytes: data.count)
        try loader.loadReferencedFiles()
        let builder = DocumentBuilder(files: loader.files, fileIndex: loader.fileIndex, issues: loader.issues)
        return builder.build(version: version)
    }

    static func checkVersion(_ root: OpenAPIValue, url: URL?) throws(OpenAPIError) -> String {
        guard case .object = root else {
            throw OpenAPIError(.notOpenAPI, file: url, message: "isn't an OpenAPI document: it should be an object with an «openapi» or «swagger» field")
        }
        if root["openapi"] == nil, let swagger = root["swagger"].flatMap(Self.text) {
            guard swagger == "2.0" else {
                throw OpenAPIError(.unsupportedVersion, file: url, message: "is Swagger \(swagger); Swagger 2.0 and OpenAPI 3.0, 3.1 and 3.2 are read")
            }
            return swagger
        }
        guard let version = root["openapi"].flatMap(Self.text) else {
            throw OpenAPIError(.notOpenAPI, file: url, message: "isn't an OpenAPI document: it has no «openapi» or «swagger» field")
        }
        guard ["3.0", "3.1", "3.2"].contains(where: { version == $0 || version.hasPrefix($0 + ".") }) else {
            throw OpenAPIError(.unsupportedVersion, file: url, message: "is OpenAPI \(version); Swagger 2.0 and OpenAPI 3.0, 3.1 and 3.2 are read")
        }
        return version
    }

    /// A field written as text or, unquoted in YAML, as a number.
    static func text(_ value: OpenAPIValue) -> String? {
        switch value {
        case .string(let string): string
        case .number(let number): number
        default: nil
        }
    }

    /// Follows `$ref`s from a value to the one they lead to. Nil when a
    /// reference leads nowhere or round in a loop.
    public func resolved(_ value: OpenAPIValue, at place: OpenAPIPlace) -> (value: OpenAPIValue, place: OpenAPIPlace)? {
        var resolver = ReferenceResolver(files: files, fileIndex: fileIndex)
        return resolver.resolve(value, at: place)
    }

    /// The schema a `$ref` leads to, or the schema itself. Keywords beside the
    /// `$ref` (3.1) are left to the caller; Swagger 2.0 schemas come in 3.0 form.
    public func resolved(_ schema: OpenAPISchema) -> OpenAPISchema? {
        guard let (value, place) = resolved(schema.value, at: schema.place) else { return nil }
        guard version == "2.0" else { return OpenAPISchema(value: value, place: place) }
        let besideReference = schema.value["$ref"] == nil ? nil : (schema.value["x-nullable"] ?? schema.value["nullable"])
        return OpenAPISchema(value: SwaggerSchema.openAPI30Form(value, nullable: besideReference), place: place)
    }

    /// Where a reference written at `place` points.
    public func target(ofReference reference: String, from place: OpenAPIPlace) -> OpenAPIPlace? {
        ReferenceResolver(files: files, fileIndex: fileIndex).target(of: reference, from: place.file)
    }
}

struct FileLoader {
    let options: OpenAPIReadOptions
    let allowedFolder: String?
    var swagger = false
    var files: [OpenAPIFile] = []
    /// By real path, the index of each file read.
    var fileIndex: [String: Int] = [:]
    var issues: [OpenAPIIssue] = []
    private var noted: Set<OpenAPIIssue> = []
    private var bytes = 0

    init(options: OpenAPIReadOptions, documentURL: URL?) {
        self.options = options
        let folder = options.allowedFolder ?? documentURL?.deletingLastPathComponent()
        allowedFolder = folder.map { Self.realPath($0) }
    }

    static func realPath(_ url: URL) -> String {
        var path = url.standardizedFileURL.resolvingSymlinksInPath().path
        while path.count > 1, path.hasSuffix("/") { path.removeLast() }
        return path
    }

    func parse(_ data: Data, url: URL?) throws(OpenAPIError) -> OpenAPIValue {
        let first = data.drop { [0x20, 0x09, 0x0A, 0x0D, 0xEF, 0xBB, 0xBF].contains($0) }.first
        if first == UInt8(ascii: "{") || first == UInt8(ascii: "[") {
            do {
                return try JSONReader.read(data)
            } catch {
                let position = JSONReader.position(of: error.offset, in: data)
                throw OpenAPIError(.syntax, file: url, line: position.line, column: position.column, message: "isn't valid JSON: \(error.message)")
            }
        }
        guard let text = String(data: data, encoding: .utf8) else {
            throw OpenAPIError(.unreadable, file: url, message: "isn't UTF-8 text")
        }
        do {
            return try YAMLReader.read(text)
        } catch {
            throw OpenAPIError(.syntax, file: url, line: error.line, column: error.column, message: "isn't valid YAML: \(error.message)")
        }
    }

    mutating func add(_ file: OpenAPIFile, bytes count: Int) throws(OpenAPIError) {
        bytes += count
        guard files.count < options.maxFiles, bytes <= options.maxBytes else {
            throw OpenAPIError(.tooLarge, file: file.url, message: "the document and its references pass the limit of \(options.maxFiles) files or \(options.maxBytes >> 20) MB")
        }
        if let url = file.url { fileIndex[Self.realPath(url)] = files.count }
        files.append(file)
    }

    mutating func loadReferencedFiles() throws(OpenAPIError) {
        var next = 0
        while next < files.count {
            let file = next
            next += 1
            var found: [(reference: String, place: OpenAPIPlace)] = []
            ReferenceWalker.collect(files[file].value, place: OpenAPIPlace(file: file, pointer: ""), swagger: swagger, into: &found)
            for (reference, place) in found {
                guard let filePart = Self.filePart(of: reference) else { continue }
                try load(filePart, writtenIn: file, at: place)
            }
        }
    }

    static func filePart(of reference: String) -> String? {
        let part = reference.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? ""
        return part.isEmpty ? nil : part
    }

    private mutating func load(_ filePart: String, writtenIn file: Int, at place: OpenAPIPlace) throws(OpenAPIError) {
        let fileURL = files[file].url
        switch Self.url(of: filePart, relativeTo: fileURL) {
        case .remote:
            note(place, in: fileURL, "refers to \(filePart), on the network: addresses are never fetched")
        case .noBase:
            note(place, in: fileURL, "refers to the file \(filePart), but the document was read with no address to find it from")
        case .local(let url):
            let path = Self.realPath(url)
            guard fileIndex[path] == nil else { return }
            guard let allowedFolder, path == allowedFolder || path.hasPrefix(allowedFolder == "/" ? "/" : allowedFolder + "/") else {
                note(place, in: fileURL, "refers to \(filePart), outside the folder references may read")
                return
            }
            // Checked before reading: a pipe would block, a huge file would be read whole.
            let attributes = try? FileManager.default.attributesOfItem(atPath: path)
            guard attributes?[.type] as? FileAttributeType == .typeRegular else {
                note(place, in: fileURL, "refers to \(filePart), which isn't a file that can be read")
                return
            }
            let size = (attributes?[.size] as? NSNumber)?.intValue ?? 0
            guard bytes + size <= options.maxBytes else {
                throw OpenAPIError(.tooLarge, file: url, message: "the document and its references pass the limit of \(options.maxFiles) files or \(options.maxBytes >> 20) MB")
            }
            guard let data = FileManager.default.contents(atPath: path) else {
                note(place, in: fileURL, "refers to \(filePart), which can't be read")
                return
            }
            let value: OpenAPIValue
            do {
                value = try parse(data, url: url)
            } catch {
                note(place, in: fileURL, "refers to \(filePart): \(error.description)")
                return
            }
            try add(OpenAPIFile(url: url.standardizedFileURL, value: value), bytes: data.count)
        }
    }

    enum Location {
        case local(URL)
        case remote
        case noBase
    }

    static func url(of filePart: String, relativeTo base: URL?) -> Location {
        if let url = URL(string: filePart), let scheme = url.scheme, scheme.count > 1 {
            return scheme == "file" ? .local(url) : .remote
        }
        let decoded = filePart.removingPercentEncoding ?? filePart
        if decoded.hasPrefix("/") { return .local(URL(fileURLWithPath: decoded)) }
        guard let base else { return .noBase }
        return .local(URL(fileURLWithPath: decoded, relativeTo: base.deletingLastPathComponent()).standardizedFileURL)
    }

    private mutating func note(_ place: OpenAPIPlace, in url: URL?, _ message: String) {
        let issue = OpenAPIIssue(file: url, pointer: place.pointer, message: message)
        if noted.insert(issue).inserted { issues.append(issue) }
    }
}

/// Finds every `$ref`, skipping data (`example`, `default`…) and extensions,
/// but not names that happen to be those words, such as a property `example`.
enum ReferenceWalker {
    static let dataKeys: Set<String> = ["example", "default", "const", "enum", "value", "dataValue"]
    /// Keys whose value maps names to things: no key under them is data.
    static let nameMaps: Set<String> = [
        "paths", "webhooks", "properties", "patternProperties", "$defs", "definitions", "dependentSchemas",
        "schemas", "responses", "parameters", "examples", "requestBodies", "headers", "securitySchemes",
        "links", "callbacks", "pathItems", "mediaTypes", "content", "encoding", "variables", "additionalOperations",
        "securityDefinitions",
    ]

    /// In Swagger 2.0 every `examples` is data: it maps media types to examples.
    static func collect(_ value: OpenAPIValue, place: OpenAPIPlace, namesHere: Bool = false, swagger: Bool = false,
                        into found: inout [(reference: String, place: OpenAPIPlace)]) {
        switch value {
        case .object(let object):
            if !namesHere, let reference = object["$ref"]?.string { found.append((reference, place)) }
            for entry in object {
                if !namesHere {
                    if dataKeys.contains(entry.key) || entry.key.hasPrefix("x-") { continue }
                    // Schema `examples` (3.1) is a list of data.
                    if entry.key == "examples", swagger || entry.value.array != nil { continue }
                }
                collect(entry.value, place: place.appending(entry.key), namesHere: !namesHere && nameMaps.contains(entry.key), swagger: swagger, into: &found)
            }
        case .array(let array):
            for (index, element) in array.enumerated() {
                collect(element, place: place.appending(String(index)), swagger: swagger, into: &found)
            }
        default:
            break
        }
    }
}

struct ReferenceResolver {
    let files: [OpenAPIFile]
    let fileIndex: [String: Int]
    var issues: [OpenAPIIssue] = []
    private var noted: Set<OpenAPIIssue> = []

    init(files: [OpenAPIFile], fileIndex: [String: Int]) {
        self.files = files
        self.fileIndex = fileIndex
    }

    func target(of reference: String, from file: Int) -> OpenAPIPlace? {
        let parts = reference.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false)
        let filePart = parts.first.map(String.init) ?? ""
        let fragment = parts.count == 2 ? String(parts[1]) : ""
        let pointer = fragment.removingPercentEncoding ?? fragment
        guard pointer.isEmpty || pointer.hasPrefix("/") else { return nil }
        if filePart.isEmpty { return OpenAPIPlace(file: file, pointer: pointer) }
        guard case .local(let url) = FileLoader.url(of: filePart, relativeTo: files[file].url),
              let index = fileIndex[FileLoader.realPath(url)]
        else { return nil }
        return OpenAPIPlace(file: index, pointer: pointer)
    }

    mutating func resolve(_ value: OpenAPIValue, at place: OpenAPIPlace) -> (value: OpenAPIValue, place: OpenAPIPlace)? {
        var current = value
        var currentPlace = place
        var seen: Set<OpenAPIPlace> = [place]
        while let reference = current["$ref"]?.string {
            guard let target = target(of: reference, from: currentPlace.file) else {
                note(currentPlace, "the reference \(reference) can't be followed")
                return nil
            }
            guard seen.insert(target).inserted else {
                note(currentPlace, "the reference \(reference) leads round in a loop")
                return nil
            }
            guard let found = files[target.file].value.value(at: target.pointer) else {
                note(currentPlace, "the reference \(reference) points to nothing")
                return nil
            }
            current = found
            currentPlace = target
        }
        return (current, currentPlace)
    }

    mutating func note(_ place: OpenAPIPlace, _ message: String) {
        let issue = OpenAPIIssue(file: files[place.file].url, pointer: place.pointer, message: message)
        if noted.insert(issue).inserted { issues.append(issue) }
    }
}
