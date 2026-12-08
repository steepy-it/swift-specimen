import Foundation

/// A request as it came, for `OpenAPIDocument.check(_:for:)`.
public struct OpenAPIRequest: Sendable {
    public struct Field: Sendable, Hashable {
        public var name: String
        public var value: String

        public init(_ name: String, _ value: String) {
            self.name = name
            self.value = value
        }
    }

    /// By name, percent-decoded, as `OpenAPIRouter` gives them.
    public var pathParameters: [String: String]
    /// The query's items in order, decoded: `+` is a space.
    public var query: [Field]
    public var headers: [Field]
    public var body: Data

    public init(pathParameters: [String: String] = [:], query: [Field] = [], headers: [Field] = [], body: Data = Data()) {
        self.pathParameters = pathParameters
        self.query = query
        self.headers = headers
        self.body = body
    }

    /// The values of a header, in any case, joined by commas.
    public func header(_ name: String) -> String? {
        let values = headers.filter { $0.name.caseInsensitiveCompare(name) == .orderedSame }.map(\.value)
        return values.isEmpty ? nil : values.joined(separator: ", ")
    }
}

extension OpenAPIDocument {
    /// What in `request` doesn't match `operation`, at most `limit` things.
    /// See <doc:CheckingRequests> for what is checked.
    public func check(_ request: OpenAPIRequest, for operation: OpenAPIOperation, limit: Int = 50) -> [OpenAPIViolation] {
        var checker = RequestChecker(document: self, request: request, limit: limit)
        checker.run(operation)
        return checker.found
    }
}

struct RequestChecker {
    let document: OpenAPIDocument
    let request: OpenAPIRequest
    let limit: Int
    var found: [OpenAPIViolation] = []
    private var validators: [OpenAPIViolation.Location: SchemaValidator] = [:]
    private var patternTimeLeft = SchemaValidator.patternTime

    /// OpenAPI says header parameters with these names are ignored.
    static let ignoredHeaders: Set<String> = ["accept", "content-type", "authorization"]

    init(document: OpenAPIDocument, request: OpenAPIRequest, limit: Int) {
        self.document = document
        self.request = request
        self.limit = limit
    }

    mutating func run(_ operation: OpenAPIOperation) {
        let cookies = Self.cookies(request)
        let named = Set(operation.parameters.filter { $0.location == "query" }.map(\.name))
        for parameter in operation.parameters {
            guard found.count < limit else { return }
            if parameter.location == "header", Self.ignoredHeaders.contains(parameter.name.lowercased()) { continue }
            check(parameter, cookies: cookies, queryNames: named)
        }
        if let body = operation.requestBody, found.count < limit { check(body) }
    }

    // MARK: Parameters

    private mutating func check(_ parameter: OpenAPIParameter, cookies: [OpenAPIRequest.Field], queryNames: Set<String>) {
        guard let location = OpenAPIViolation.Location(rawValue: parameter.location) else { return }
        let at = SchemaValidator.child(parameter.location, parameter.name)
        if parameter.schema == nil, let media = parameter.content.first {
            guard let text = text(of: parameter, cookies: cookies) else {
                if parameter.required { add(location, at, "is required", .missing) }
                return
            }
            guard let schema = media.schema else { return }
            var value = OpenAPIValue.string(text)
            if MediaTypes.isJSON(media.type) {
                do {
                    value = try JSONReader.read(Data(text.utf8))
                } catch {
                    add(location, at, "isn't valid JSON: " + error.message, .syntax)
                    return
                }
            }
            validate(value, schema, location, at)
            return
        }
        guard let schema = parameter.schema else {
            if parameter.required, text(of: parameter, cookies: cookies) == nil { add(location, at, "is required", .missing) }
            return
        }
        let parameterShape = shape(of: schema, location)
        guard let value = value(of: parameter, shape: parameterShape, cookies: cookies, queryNames: queryNames) else {
            if parameter.required { add(location, at, "is required", .missing) }
            return
        }
        let wrong = violations(of: value, schema, location, at)
        guard !wrong.isEmpty else { return }
        // Other readings a client may mean; if one fits, the request passes.
        let items = parameter.location == "query" ? request.query.filter { $0.name == parameter.name } : []
        var others: [OpenAPIValue] = []
        // A schema that takes a value or a list (`oneOf: [string, array]`),
        // unless the query repeats the name, which only a list can do.
        if parameterShape.kind != .primitive, parameterShape.allowsPrimitive, items.count <= 1 {
            var single = parameterShape
            single.kind = .primitive
            if let other = self.value(of: parameter, shape: single, cookies: cookies, queryNames: queryNames) { others.append(other) }
        }
        // `?ids=1,2` for a list the file wants as `?ids=1&ids=2`: many
        // servers take both.
        if parameterShape.kind == .array, items.count == 1, items[0].value.contains(","),
           parameter.explode ?? ((parameter.style ?? "form") == "form") {
            others.append(.array(items[0].value.components(separatedBy: ",").map { parameterShape.typedItem($0) }))
        }
        for other in others where violations(of: other, schema, location, at).isEmpty { return }
        for violation in wrong where found.count < limit { found.append(violation) }
    }

    private func text(of parameter: OpenAPIParameter, cookies: [OpenAPIRequest.Field]) -> String? {
        switch parameter.location {
        case "query": request.query.first { $0.name == parameter.name }?.value
        case "header": request.header(parameter.name)
        case "cookie": cookies.first { $0.name == parameter.name }?.value
        case "path": request.pathParameters[parameter.name]
        default: nil
        }
    }

    private func value(of parameter: OpenAPIParameter, shape: ParameterShape, cookies: [OpenAPIRequest.Field],
                       queryNames: Set<String>) -> OpenAPIValue? {
        let name = parameter.name
        switch parameter.location {
        case "query":
            let style = parameter.style ?? "form"
            let explode = parameter.explode ?? (style == "form")
            let items = request.query.filter { $0.name == name }
            switch shape.kind {
            case .array:
                if style == "deepObject" { return nil }
                guard !items.isEmpty else { return nil }
                let values = explode ? items.map(\.value) : items.flatMap { Self.split($0.value, by: Self.delimiter(style)) }
                return .array(values.map { shape.typedItem($0) })
            case .object:
                if style == "deepObject" {
                    let prefix = name + "["
                    let fields = request.query.compactMap { item -> (String, String)? in
                        guard item.name.hasPrefix(prefix), item.name.hasSuffix("]") else { return nil }
                        return (String(item.name.dropFirst(prefix.count).dropLast()), item.value)
                    }
                    return fields.isEmpty ? nil : shape.typedObject(fields)
                }
                if explode {
                    // Each property is an item of its own.
                    let fields = request.query.compactMap { item -> (String, String)? in
                        if shape.properties.isEmpty {
                            guard item.name == name || !queryNames.contains(item.name) else { return nil }
                        } else if shape.properties[item.name] == nil {
                            return nil
                        }
                        return (item.name, item.value)
                    }
                    return fields.isEmpty ? nil : shape.typedObject(fields)
                }
                guard let item = items.first else { return nil }
                return shape.typedObject(Self.pairs(Self.split(item.value, by: ",")))
            case .primitive:
                return items.first.map { shape.typed($0.value) }
            }
        case "path":
            guard var text = request.pathParameters[name] else { return nil }
            let style = parameter.style ?? "simple"
            let explode = parameter.explode ?? false
            var delimiter = ","
            switch style {
            case "label":
                if text.hasPrefix(".") { text.removeFirst() }
                if explode { delimiter = "." }
            case "matrix":
                // Counted on the joined text: a name may join the `;` in one Character.
                for prefix in [";" + name + "=", ";" + name] where text.hasPrefix(prefix) {
                    text = String(text.dropFirst(prefix.count))
                    break
                }
                if explode { delimiter = ";" + name + "=" }
            default:
                break
            }
            return simple(text, explode: explode, delimiter: delimiter, shape: shape)
        case "header":
            guard let text = request.header(name) else { return nil }
            return simple(text, explode: parameter.explode ?? false, delimiter: ",", shape: shape)
        case "cookie":
            let values = cookies.filter { $0.name == name }.map(\.value)
            guard let first = values.first else { return nil }
            let explode = parameter.explode ?? true
            switch shape.kind {
            case .array: return .array((explode && values.count > 1 ? values : Self.split(first, by: ",")).map { shape.typedItem($0) })
            case .object: return shape.typedObject(Self.pairs(Self.split(first, by: ",")))
            case .primitive: return shape.typed(first)
            }
        default:
            return nil
        }
    }

    /// `simple` style: `1,2,3`; an object `k,v,k,v`, or `k=v,k=v` exploded.
    private func simple(_ text: String, explode: Bool, delimiter: String, shape: ParameterShape) -> OpenAPIValue {
        switch shape.kind {
        case .array:
            return .array(Self.split(text, by: delimiter).map { shape.typedItem($0.trimmingCharacters(in: .whitespaces)) })
        case .object:
            let parts = Self.split(text, by: delimiter).map { $0.trimmingCharacters(in: .whitespaces) }
            if explode {
                return shape.typedObject(parts.map { part in
                    let halves = part.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
                    return (String(halves[0]), halves.count > 1 ? String(halves[1]) : "")
                })
            }
            return shape.typedObject(Self.pairs(parts))
        case .primitive:
            return shape.typed(text)
        }
    }

    static func delimiter(_ style: String) -> String {
        switch style {
        case "spaceDelimited": " "
        case "pipeDelimited": "|"
        case "tabDelimited": "\t"
        default: ","
        }
    }

    /// Empty text is an empty list.
    static func split(_ text: String, by delimiter: String) -> [String] {
        text.isEmpty ? [] : text.components(separatedBy: delimiter)
    }

    /// `[k, v, k, v]` → `[(k, v), (k, v)]`.
    static func pairs(_ parts: [String]) -> [(String, String)] {
        stride(from: 0, to: parts.count, by: 2).map { (parts[$0], $0 + 1 < parts.count ? parts[$0 + 1] : "") }
    }

    static func cookies(_ request: OpenAPIRequest) -> [OpenAPIRequest.Field] {
        var cookies: [OpenAPIRequest.Field] = []
        for header in request.headers where header.name.caseInsensitiveCompare("Cookie") == .orderedSame {
            for pair in header.value.split(separator: ";") {
                let halves = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
                let name = halves[0].trimmingCharacters(in: .whitespaces)
                guard !name.isEmpty else { continue }
                var value = halves.count > 1 ? halves[1].trimmingCharacters(in: .whitespaces) : ""
                if value.count >= 2, value.hasPrefix("\""), value.hasSuffix("\"") { value = String(value.dropFirst().dropLast()) }
                cookies.append(OpenAPIRequest.Field(name, value))
            }
        }
        return cookies
    }

    // MARK: The body

    private mutating func check(_ body: OpenAPIRequestBody) {
        guard !request.body.isEmpty else {
            if body.required { add(.body, "body", "is required", .missing) }
            return
        }
        guard !body.content.isEmpty else { return }
        let sent = request.header("Content-Type")
        let media: OpenAPIMediaType
        if let sent {
            guard let matched = MediaTypes.match(sent, body.content) else {
                let accepted = body.content.map(\.type)
                add(.header, "header.Content-Type", "is " + MediaTypes.base(sent) + "; the operation takes " + SchemaValidator.list(accepted, or: true), .mediaType)
                return
            }
            media = matched
        } else {
            // No Content-Type: assume JSON when the operation takes it.
            media = body.content.first { MediaTypes.isJSON($0.type) } ?? body.content[0]
        }
        guard let schema = media.schema else { return }
        let type = sent.map(MediaTypes.base).flatMap { $0.contains("*") ? nil : $0 } ?? MediaTypes.base(media.type)
        if MediaTypes.isJSON(type) {
            let value: OpenAPIValue
            do {
                value = try JSONReader.read(request.body)
            } catch {
                let position = JSONReader.position(of: error.offset, in: request.body)
                add(.body, "body", "isn't valid JSON: \(error.message) (line \(position.line), column \(position.column))", .syntax)
                return
            }
            validate(value, schema, .body, "body")
        } else if type == "application/x-www-form-urlencoded" {
            guard let text = String(data: request.body, encoding: .utf8) else { return }
            validate(form(text, media: media, schema: schema), schema, .body, "body")
        } else if type.hasPrefix("text/"), let text = String(data: request.body, encoding: .utf8) {
            validate(.string(text), schema, .body, "body")
        }
    }

    private mutating func form(_ text: String, media: OpenAPIMediaType, schema: OpenAPISchema) -> OpenAPIValue {
        let fields: [OpenAPIRequest.Field] = text.split(separator: "&").map { pair in
            let halves = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            return OpenAPIRequest.Field(Self.decoded(halves[0]), halves.count > 1 ? Self.decoded(halves[1]) : "")
        }
        let formShape = shape(of: schema, .body)
        var object = OrderedObject()
        for field in fields where object[field.name] == nil {
            let encoding = media.encoding.first { $0.property == field.name }
            let property = formShape.properties[field.name]
            if let contentType = encoding?.contentType, MediaTypes.isJSON(contentType), let value = try? JSONReader.read(Data(field.value.utf8)) {
                object[field.name] = value
                continue
            }
            guard let property else {
                object[field.name] = .string(field.value)
                continue
            }
            let fieldShape = shape(of: property, .body)
            switch fieldShape.kind {
            case .array:
                let explode = encoding?.explode ?? ((encoding?.style ?? "form") == "form")
                let values = fields.filter { $0.name == field.name }.map(\.value)
                let items = explode ? values : values.flatMap { Self.split($0, by: Self.delimiter(encoding?.style ?? "form")) }
                object[field.name] = .array(items.map { fieldShape.typedItem($0) })
            default:
                object[field.name] = fieldShape.typed(field.value)
            }
        }
        return .object(object)
    }

    static func decoded(_ text: Substring) -> String {
        let spaced = text.replacingOccurrences(of: "+", with: " ")
        return spaced.removingPercentEncoding ?? spaced
    }

    // MARK: Checking

    private func validator(_ location: OpenAPIViolation.Location) -> SchemaValidator {
        SchemaValidator(document: document, direction: .request, location: location, limit: limit)
    }

    /// One validator per location, so references are followed once.
    private mutating func shape(of schema: OpenAPISchema, _ location: OpenAPIViolation.Location) -> ParameterShape {
        var validator = validators[location] ?? validator(location)
        let shape = ParameterShape(schema, validator: &validator)
        validators[location] = validator
        return shape
    }

    private mutating func validate(_ value: OpenAPIValue, _ schema: OpenAPISchema, _ location: OpenAPIViolation.Location, _ at: String) {
        for violation in violations(of: value, schema, location, at) where found.count < limit { found.append(violation) }
    }

    private mutating func violations(of value: OpenAPIValue, _ schema: OpenAPISchema, _ location: OpenAPIViolation.Location,
                                     _ at: String) -> [OpenAPIViolation] {
        var validator = validators[location] ?? validator(location)
        // One time for the patterns of the whole request, not one per location.
        validator.patternTimeLeft = patternTimeLeft
        var more: [OpenAPIViolation] = []
        validator.validate(value, schema, at: at, context: SchemaValidator.Context(), into: &more)
        patternTimeLeft = validator.patternTimeLeft
        validators[location] = validator
        return more
    }

    private mutating func add(_ location: OpenAPIViolation.Location, _ at: String, _ message: String, _ kind: OpenAPIViolation.Kind) {
        guard found.count < limit else { return }
        found.append(OpenAPIViolation(location: location, at: at, message: message, kind: kind))
    }
}

struct ParameterShape {
    enum Kind {
        case array
        case object
        case primitive
    }

    var kind = Kind.primitive
    /// The types the value may have, from `type`, `allOf`, `oneOf`, `anyOf`.
    var types: Set<String> = []
    var items: OpenAPISchema?
    var properties: [String: OpenAPISchema] = [:]
    private var itemShape: Box?
    private var propertyShapes: [String: Box] = [:]

    /// A reference type, so `ParameterShape` can hold shapes of its parts.
    final class Box {
        let shape: ParameterShape
        init(_ shape: ParameterShape) { self.shape = shape }
    }

    init(_ schema: OpenAPISchema, validator: inout SchemaValidator, depth: Int = 0) {
        var visited: Set<OpenAPIPlace> = []
        collect(schema, validator: &validator, visited: &visited, depth: 0)
        if types.contains("array") || (types.isEmpty && items != nil) {
            kind = .array
        } else if types.contains("object") || (types.isEmpty && !properties.isEmpty) {
            kind = .object
        }
        // `typedItem` and `typedObject` read one level; more would cost P⁴ for P properties.
        guard depth < 1 else { return }
        if kind == .array, let items { itemShape = Box(ParameterShape(items, validator: &validator, depth: depth + 1)) }
        if kind == .object {
            for (name, property) in properties { propertyShapes[name] = Box(ParameterShape(property, validator: &validator, depth: depth + 1)) }
        }
    }

    private mutating func collect(_ schema: OpenAPISchema, validator: inout SchemaValidator, visited: inout Set<OpenAPIPlace>, depth: Int) {
        guard depth < 16, let resolved = validator.resolved(schema), visited.insert(resolved.place).inserted,
              let object = resolved.value.object else { return }
        types.formUnion(SchemaValidator.types(object))
        if items == nil, let value = object["items"], value.object != nil { items = OpenAPISchema(value: value, place: resolved.place.appending("items")) }
        properties.merge(SchemaValidator.ownProperties(object, at: resolved.place)) { first, _ in first }
        for key in ["allOf", "oneOf", "anyOf"] {
            for (offset, member) in (object[key]?.array ?? []).enumerated() {
                collect(OpenAPISchema(value: member, place: resolved.place.appending(key, String(offset))), validator: &validator,
                        visited: &visited, depth: depth + 1)
            }
        }
    }

    var allowsPrimitive: Bool {
        !types.isDisjoint(with: ["string", "integer", "number", "boolean"])
    }

    /// Text as the first type it fits, else as a string so the check reports it.
    func typed(_ text: String) -> OpenAPIValue {
        if types.isEmpty { return .string(text) }
        if types.contains("boolean"), text == "true" || text == "false" { return .bool(text == "true") }
        if types.contains("integer"), let number = Self.integer(text) { return .number(number) }
        if types.contains("number"), let number = Self.number(text) { return .number(number) }
        if types.contains("null"), text == "null" || (text.isEmpty && !types.contains("string")) { return .null }
        return .string(text)
    }

    func typedItem(_ text: String) -> OpenAPIValue {
        itemShape?.shape.typed(text) ?? .string(text)
    }

    func typedObject(_ fields: [(String, String)]) -> OpenAPIValue {
        var object = OrderedObject()
        for (name, value) in fields where object[name] == nil {
            object[name] = propertyShapes[name]?.shape.typed(value) ?? .string(value)
        }
        return .object(object)
    }

    /// `42`, `-7`, `+7` and `007` as JSON numbers; `1.0` too.
    static func integer(_ text: String) -> String? {
        if let int = Int(text) { return String(int) }
        let digits = text.hasPrefix("-") || text.hasPrefix("+") ? text.dropFirst() : Substring(text)
        if !digits.isEmpty, digits.allSatisfy({ $0.isASCII && $0.isNumber }) {
            let trimmed = digits.drop { $0 == "0" }
            return (text.hasPrefix("-") ? "-" : "") + (trimmed.isEmpty ? "0" : String(trimmed))
        }
        if let number = number(text), SchemaValidator.isInteger(number) { return number }
        return nil
    }

    /// A decimal number as JSON text; not `0x1F`, `inf` or `nan`.
    static func number(_ text: String) -> String? {
        guard !text.isEmpty, text.allSatisfy({ $0.isASCII && ($0.isNumber || "+-.eE".contains($0)) }),
              let number = Double(text), number.isFinite else { return nil }
        return isJSONNumber(text) ? text : String(number)
    }

    static func isJSONNumber(_ text: String) -> Bool {
        var scalars = Substring(text).unicodeScalars[...]
        func digits() -> Int {
            var count = 0
            while let first = scalars.first, ("0"..."9").contains(first) { scalars.removeFirst(); count += 1 }
            return count
        }
        if scalars.first == "-" { scalars.removeFirst() }
        if scalars.first == "0" {
            scalars.removeFirst()
        } else if digits() == 0 {
            return false
        }
        if scalars.first == "." {
            scalars.removeFirst()
            if digits() == 0 { return false }
        }
        if scalars.first == "e" || scalars.first == "E" {
            scalars.removeFirst()
            if scalars.first == "+" || scalars.first == "-" { scalars.removeFirst() }
            if digits() == 0 { return false }
        }
        return scalars.isEmpty
    }
}

enum MediaTypes {
    /// `Application/JSON; charset=utf-8` → `application/json`.
    static func base(_ type: String) -> String {
        String(type.split(separator: ";", maxSplits: 1).first ?? "").trimmingCharacters(in: .whitespaces).lowercased()
    }

    static func isJSON(_ type: String) -> Bool {
        let base = base(type)
        return base == "application/json" || base.hasSuffix("+json")
    }

    static func match(_ sent: String, _ content: [OpenAPIMediaType]) -> OpenAPIMediaType? {
        let type = base(sent)
        if let exact = content.first(where: { base($0.type) == type }) { return exact }
        let major = type.split(separator: "/", maxSplits: 1).first.map(String.init) ?? type
        if let range = content.first(where: { base($0.type) == major + "/*" }) { return range }
        return content.first { base($0.type) == "*/*" }
    }
}
