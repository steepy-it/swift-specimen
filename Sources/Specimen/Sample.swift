import Foundation

/// How `OpenAPIDocument.sample(_:options:)` builds a value.
public struct OpenAPISampleOptions: Sendable {
    /// Which way a value travels: a response leaves out `writeOnly` properties, a request `readOnly` ones.
    public enum Direction: Sendable {
        case response
        case request
    }

    public var direction: Direction
    /// The request's path parameters, percent-decoded: top-level properties with their names take their values.
    public var pathParameters: [String: String]
    /// Deeper objects and arrays come out empty.
    public var maxDepth: Int
    /// After this many values, objects and arrays come out empty.
    public var maxValues: Int
    /// Time shared with other samples, such as all those of one file. Nil: each sample has its own second.
    public var sharedTime: OpenAPISampleTime?

    public init(direction: Direction = .response, pathParameters: [String: String] = [:], maxDepth: Int = 32, maxValues: Int = 10_000,
                sharedTime: OpenAPISampleTime? = nil) {
        self.direction = direction
        self.pathParameters = pathParameters
        self.maxDepth = maxDepth
        self.maxValues = maxValues
        self.sharedTime = sharedTime
    }
}

/// The time that the `pattern` checks of many samples share. Each sample still has at most a second of its own.
/// Once the time runs out, or after `end()`, a string with a `pattern` takes its usual value, unchecked:
/// `"code"` instead of `"AB"`.
public final class OpenAPISampleTime: @unchecked Sendable {
    private let lock = NSLock()
    private var left: Duration
    private var skipped = false

    public init(_ total: Duration) {
        left = total
    }

    /// Whether a sample skipped a check because the time had run out.
    public var ranOut: Bool {
        lock.withLock { skipped }
    }

    /// Whether there is time left; if not, the check that asked is skipped.
    func hasTime() -> Bool {
        lock.withLock {
            if left <= .zero { skipped = true }
            return left > .zero
        }
    }

    func spend(_ duration: Duration) {
        lock.withLock { left -= duration }
    }

    /// Spends what is left: the next checks are skipped. A task that is cancelled can call it to stop sooner.
    public func end() {
        lock.withLock { left = .zero }
    }
}

extension OpenAPIDocument {
    /// A value that fits `schema`, the same on every call.
    /// A nullable value is never `null`, unless `null` is its only type.
    public func sample(_ schema: OpenAPISchema, options: OpenAPISampleOptions = OpenAPISampleOptions()) -> OpenAPIValue {
        var builder = SampleBuilder(document: self, options: options, generator: SystemRandomNumberGenerator(), random: false)
        return builder.build(schema)
    }

    /// A value that fits `schema`, new on every call: pass a seeded `generator` to get the same values again.
    /// Examples and defaults are skipped where the type can vary; `const` and path parameters still win.
    public func randomSample<G: RandomNumberGenerator>(_ schema: OpenAPISchema, options: OpenAPISampleOptions = OpenAPISampleOptions(),
                                                       using generator: inout G) -> OpenAPIValue {
        var builder = SampleBuilder(document: self, options: options, generator: generator, random: true)
        let value = builder.build(schema)
        generator = builder.generator
        return value
    }
}

struct SampleBuilder<G: RandomNumberGenerator> {
    let document: OpenAPIDocument
    let options: OpenAPISampleOptions
    var generator: G
    /// The generator is used only when this is true.
    let random: Bool
    private var count = 0
    /// The schemas being built further out, to find one that contains itself.
    private var path: Set<OpenAPIPlace> = []
    var people: [PersonFrame] = []
    private var followed: [FollowedKey: OpenAPISchema?] = [:]
    private var patterns: [String: ParsedPattern?] = [:]
    private var checked: [Checked: Bool] = [:]
    /// Pattern checks of one sample share this time: a file can make each take the validator's 100 ms.
    private static var checkTime: Duration { .seconds(1) }
    private var checkTimeLeft = checkTime

    private struct FollowedKey: Hashable {
        let file: Int
        let value: OpenAPIValue
    }

    private struct Checked: Hashable {
        let text: String
        let schemas: [OpenAPISchema]
    }

    init(document: OpenAPIDocument, options: OpenAPISampleOptions, generator: G, random: Bool) {
        self.document = document
        self.options = options
        self.generator = generator
        self.random = random
    }

    mutating func build(_ schema: OpenAPISchema) -> OpenAPIValue {
        switch value(of: [schema], name: nil, depth: 0, pathValue: nil) {
        case .value(let value): value
        case .cycle, .hidden: .null
        }
    }

    /// Cached: a big schema follows the same references thousands of times.
    private mutating func resolved(_ schema: OpenAPISchema) -> OpenAPISchema? {
        guard schema.value["$ref"] != nil else {
            guard document.version == "2.0" else { return schema }
            return OpenAPISchema(value: SwaggerSchema.openAPI30Form(schema.value), place: schema.place)
        }
        let key = FollowedKey(file: schema.place.file, value: schema.value)
        if let known = followed[key] { return known }
        let target = document.resolved(schema)
        followed[key] = target
        return target
    }

    // MARK: Shapes

    /// A keyword with its place, so that references in it lead to the right file.
    struct Keyword {
        let value: OpenAPIValue
        /// The keyword's own place is made only when needed: most keywords never need one.
        let parent: OpenAPIPlace
        let key: String

        var place: OpenAPIPlace { parent.appending(key) }
        var schema: OpenAPISchema { OpenAPISchema(value: value, place: place) }
    }

    /// A schema with its `$ref`s followed, its `allOf` merged and one `oneOf`/`anyOf` alternative chosen.
    /// The first value of a keyword wins: the schema's own, then its `allOf` in order.
    struct Shape {
        var keywords: [String: Keyword] = [:]
        /// A property that several `allOf` parts write keeps all their schemas.
        var properties: [(name: String, schemas: [OpenAPISchema])] = []
        var propertyIndex: [String: Int] = [:]
        var required: Set<String> = []
        /// So that a loop of `allOf` ends.
        var visited: Set<OpenAPIPlace> = []
        /// The schema and its chosen alternatives: one already being built further out is a cycle.
        var own: Set<OpenAPIPlace> = []
        /// For a discriminator: the first schema with a name, and the alternative chosen.
        var named: OpenAPIPlace?
        var chosen: OpenAPIPlace?

        subscript(key: String) -> OpenAPIValue? { keywords[key]?.value }

        func number(_ key: String) -> Double? { keywords[key]?.value.double }
        func integer(_ key: String) -> Int? { keywords[key]?.value.int }
    }

    private mutating func shape(of schemas: [OpenAPISchema]) -> Shape {
        var shape = Shape()
        for (offset, schema) in schemas.enumerated() {
            merge(schema, into: &shape, depth: 0, isOwn: offset == 0)
        }
        return shape
    }

    private mutating func merge(_ schema: OpenAPISchema, into shape: inout Shape, depth: Int, isOwn: Bool) {
        guard depth < 64 else { return }
        if case .object(let object) = schema.value, object["$ref"] != nil {
            // 3.1: keywords beside a `$ref` are this use's own; they come first.
            if document.schemaDialect == .jsonSchema2020, object.count > 1 {
                var siblings = object
                siblings["$ref"] = nil
                mergeKeywords(siblings, at: schema.place, into: &shape, depth: depth)
            }
            guard let target = resolved(schema), shape.visited.insert(target.place).inserted else { return }
            if isOwn { shape.own.insert(target.place) }
            if shape.named == nil { shape.named = target.place }
            if case .object(let resolved) = target.value { mergeKeywords(resolved, at: target.place, into: &shape, depth: depth) }
            return
        }
        // Swagger 2.0 schemas come in 3.0 form only through `resolved`.
        guard let resolved = resolved(schema), shape.visited.insert(resolved.place).inserted else { return }
        if isOwn { shape.own.insert(resolved.place) }
        if case .object(let object) = resolved.value { mergeKeywords(object, at: resolved.place, into: &shape, depth: depth) }
    }

    private mutating func mergeKeywords(_ object: OrderedObject, at place: OpenAPIPlace, into shape: inout Shape, depth: Int) {
        for entry in object {
            switch entry.key {
            case "$ref", "allOf", "oneOf", "anyOf":
                continue
            case "properties":
                guard case .object(let properties) = entry.value else { continue }
                for property in properties {
                    let schema = OpenAPISchema(value: property.value, place: place.appending("properties", property.key))
                    if let at = shape.propertyIndex[property.key] {
                        shape.properties[at].schemas.append(schema)
                    } else {
                        shape.propertyIndex[property.key] = shape.properties.count
                        shape.properties.append((property.key, [schema]))
                    }
                }
            case "required":
                for name in entry.value.array ?? [] {
                    if let name = name.string { shape.required.insert(name) }
                }
            default:
                if shape.keywords[entry.key] == nil {
                    shape.keywords[entry.key] = Keyword(value: entry.value, parent: place, key: entry.key)
                }
            }
        }
        for (offset, member) in (object["allOf"]?.array ?? []).enumerated() {
            merge(OpenAPISchema(value: member, place: place.appending("allOf", String(offset))), into: &shape, depth: depth + 1, isOwn: false)
        }
        for key in ["oneOf", "anyOf"] {
            guard let alternatives = object[key]?.array, !alternatives.isEmpty else { continue }
            let schemas = alternatives.indices.map { OpenAPISchema(value: alternatives[$0], place: place.appending(key, String($0))) }
            guard let choice = choose(among: schemas, visited: shape.visited) else { continue }
            if schemas[choice].value["$ref"] != nil, let target = resolved(schemas[choice]) {
                shape.chosen = target.place
                shape.own.insert(target.place)
            }
            merge(schemas[choice], into: &shape, depth: depth + 1, isOwn: false)
            break
        }
    }

    /// Skips alternatives already being built, and those that are only `null` unless no other is left.
    private mutating func choose(among schemas: [OpenAPISchema], visited: Set<OpenAPIPlace>) -> Int? {
        var candidates: [Int] = []
        var onlyNull: [Int] = []
        for (offset, schema) in schemas.enumerated() {
            guard let target = resolved(schema) else { continue }
            if path.contains(target.place) || visited.contains(target.place) { continue }
            let type = target.value["type"]
            if type == .string("null") || type == .array([.string("null")]) {
                onlyNull.append(offset)
            } else {
                candidates.append(offset)
            }
        }
        let pool = candidates.isEmpty ? onlyNull : candidates
        guard !pool.isEmpty else { return nil }
        return random ? pool.randomElement(using: &generator) : pool[0]
    }

    // MARK: Values

    enum Built {
        case value(OpenAPIValue)
        case cycle
        /// `readOnly` in a request, `writeOnly` in a response.
        case hidden
    }

    private mutating func value(of schemas: [OpenAPISchema], name: String?, depth: Int, pathValue: String?) -> Built {
        let shape = shape(of: schemas)
        if !shape.own.isDisjoint(with: path) { return .cycle }
        switch options.direction {
        case .request where shape["readOnly"]?.bool == true: return .hidden
        case .response where shape["writeOnly"]?.bool == true: return .hidden
        default: break
        }
        count += 1
        let types = Self.types(of: shape)
        if let pathValue, let typed = Self.typed(pathValue, as: types.first) { return .value(typed) }
        if let constant = shape["const"] { return .value(constant) }
        let given = shape["example"] ?? shape["examples"]?.array?.first ?? shape["default"]
        if let given, !random { return .value(given) }
        if let choices = shape["enum"]?.array, !choices.isEmpty {
            let values = choices.filter { $0 != .null }
            guard !values.isEmpty else { return .value(.null) }
            return .value(random ? values.randomElement(using: &generator)! : values[0])
        }
        guard let type = types.first else {
            if shape.properties.isEmpty, shape["additionalProperties"] == nil {
                return .value(given ?? .object(OrderedObject()))
            }
            return object(shape, depth: depth)
        }
        switch type {
        case "object":
            if random, let given, shape.properties.isEmpty, shape["additionalProperties"]?.object == nil { return .value(given) }
            return object(shape, depth: depth)
        case "array":
            if random, let given, shape["items"] == nil, shape["prefixItems"] == nil { return .value(given) }
            return array(shape, depth: depth)
        case "string": return .value(.string(string(shape, name: name, schemas: schemas)))
        case "integer": return .value(.number(integer(shape)))
        case "number": return .value(.number(number(shape)))
        case "boolean": return .value(.bool(random ? Bool.random(using: &generator) : true))
        case "null": return .value(.null)
        default: return .value(given ?? .null)
        }
    }

    /// `null` last; inferred from other keywords when there is no `type`.
    static func types(of shape: Shape) -> [String] {
        var types: [String] = []
        switch shape["type"] {
        case .string(let type): types = [type]
        case .array(let list): types = list.compactMap(\.string)
        default: break
        }
        if types.count > 1, let null = types.firstIndex(of: "null") { types.append(types.remove(at: null)) }
        if !types.isEmpty { return types }
        if !shape.properties.isEmpty || shape["additionalProperties"] != nil || shape["patternProperties"] != nil || shape["minProperties"] != nil
            || shape["discriminator"] != nil { return ["object"] }
        if shape["items"] != nil || shape["prefixItems"] != nil { return ["array"] }
        if shape["format"] != nil || shape["minLength"] != nil || shape["maxLength"] != nil || shape["pattern"] != nil { return ["string"] }
        if shape["minimum"] != nil || shape["maximum"] != nil || shape["multipleOf"] != nil { return ["number"] }
        return []
    }

    static func typed(_ text: String, as type: String?) -> OpenAPIValue? {
        switch type {
        case "integer": Int(text).map { .number(String($0)) }
        case "number": Double(text).flatMap { $0.isFinite ? .number(text) : nil }
        case "boolean": text == "true" ? .bool(true) : text == "false" ? .bool(false) : nil
        case "string", nil: .string(text)
        default: nil
        }
    }

    private var exhausted: Bool { count >= options.maxValues }

    // MARK: Objects and arrays

    private mutating func object(_ shape: Shape, depth: Int) -> Built {
        guard depth < options.maxDepth, !exhausted else { return .value(.object(OrderedObject())) }
        let added = shape.own.subtracting(path)
        path.formUnion(added)
        // Fixed strings never look at the person.
        people.append(random ? personFrame(shape) : PersonFrame(looksLikePerson: false))
        defer {
            path.subtract(added)
            people.removeLast()
        }
        var object = OrderedObject()
        let fromPath = depth == 0 ? pathValues(for: shape) : [:]
        for property in shape.properties {
            switch value(of: property.schemas, name: property.name, depth: depth + 1, pathValue: fromPath[property.name]) {
            case .value(let value):
                object[property.name] = value
            case .cycle where shape.required.contains(property.name):
                object[property.name] = emptyValue(of: property.schemas)
            case .cycle, .hidden:
                continue
            }
        }
        if let discriminator = shape.keywords["discriminator"], let name = discriminator.value["propertyName"]?.string,
           let value = discriminatorValue(shape, discriminator) {
            // A property whose `enum` lacks the name keeps its value.
            let allowed = shape.properties.first { $0.name == name }.flatMap { self.shape(of: $0.schemas)["enum"]?.array }
            if allowed?.contains(.string(value)) ?? true { object[name] = .string(value) }
        }
        if shape.properties.isEmpty, let extra = shape.keywords["additionalProperties"], extra.value.object != nil {
            let entries = random ? Int.random(in: 1...3, using: &generator) : 1
            for index in 1...entries {
                guard case .value(let value) = value(of: [extra.schema], name: nil, depth: depth + 1, pathValue: nil) else { break }
                object["property\(index)"] = value
            }
        }
        // Capped as `minItems` is.
        let least = min(max(shape.integer("minProperties") ?? 0, 0), 1_000_000)
        if object.count < least { fill(&object, upTo: least, shape, depth: depth) }
        return .value(.object(object))
    }

    /// Up to `minProperties`: first keys made from `patternProperties`, then `property1`, `property2`… for `additionalProperties`.
    private mutating func fill(_ object: inout OrderedObject, upTo least: Int, _ shape: Shape, depth: Int) {
        let declared = Set(shape.properties.map(\.name))
        if let keyword = shape.keywords["patternProperties"], let patterns = keyword.value.object {
            for entry in patterns {
                guard object.count < least, !exhausted else { return }
                guard let parsed = parsedPattern(entry.key) else { continue }
                let schema = OpenAPISchema(value: entry.value, place: keyword.place.appending(entry.key))
                var variants = SplitMix64(state: 1)
                while object.count < least, !exhausted, let key = patternKey(parsed, taken: object, declared: declared, variants: &variants),
                      case .value(let value) = value(of: [schema], name: nil, depth: depth + 1, pathValue: nil) {
                    object[key] = value
                }
            }
        }
        // Without `additionalProperties` any property is allowed, as with `true`; that schema has no references, so any place in the file does.
        let extra = shape.keywords["additionalProperties"]
        guard extra?.value != .bool(false),
              let schema = extra?.schema ?? shape.keywords["minProperties"].map({ OpenAPISchema(value: .bool(true), place: $0.place) })
        else { return }
        var number = 0
        while object.count < least, !exhausted {
            number += 1
            let key = "property\(number)"
            guard object[key] == nil, !declared.contains(key) else { continue }
            guard case .value(let value) = value(of: [schema], name: nil, depth: depth + 1, pathValue: nil) else { return }
            object[key] = value
        }
    }

    /// A key that matches the pattern and isn't taken, or nil after a few tries.
    private mutating func patternKey(_ parsed: ParsedPattern, taken object: OrderedObject, declared: Set<String>,
                                     variants: inout SplitMix64) -> String? {
        for attempt in 0..<16 {
            // Fixed keys after the first vary through a generator of their own, the same on every run.
            let base = attempt == 0 || random
                ? parsed.sample.text(minLength: 0, maxLength: nil, random: random, using: &generator)
                : parsed.sample.text(minLength: 0, maxLength: nil, random: true, using: &variants)
            guard let base else { return nil }
            for key in [base, base + String(object.count + 1)] where object[key] == nil && !declared.contains(key) {
                if matches(parsed.expression, key) { return key }
            }
        }
        return nil
    }

    // MARK: Patterns

    struct ParsedPattern {
        let sample: PatternSample
        let expression: NSRegularExpression
    }

    /// Cached: a big schema follows the same references thousands of times.
    mutating func parsedPattern(_ pattern: String) -> ParsedPattern? {
        guard pattern.utf8.count <= 4 * PatternSample.maxPatternLength else { return nil }
        if let known = patterns[pattern] { return known }
        // A pattern that `NSRegularExpression` can't read is never checked, so text made from it proves nothing.
        let parsed = (try? PatternSample(pattern)).flatMap { sample in
            (try? NSRegularExpression(pattern: pattern)).map { ParsedPattern(sample: sample, expression: $0) }
        }
        patterns[pattern] = parsed
        return parsed
    }

    /// Whether every schema accepts `text` with nothing left unchecked. Cached, as patterns are.
    mutating func accepts(_ text: String, _ schemas: [OpenAPISchema]) -> Bool {
        let key = Checked(text: text, schemas: schemas)
        if let known = checked[key] { return known }
        guard checkTimeLeft > .zero, options.sharedTime?.hasTime() ?? true else { return false }
        let start = ContinuousClock.now
        defer { options.sharedTime?.spend(ContinuousClock.now - start) }
        var accepted = true
        for schema in schemas where !surelyFits(.string(text), schema) {
            accepted = false
            // No violation and no sure fit: the check was cut short, as by the patterns' 100 ms, and the next could cost as much.
            if document.validate(.string(text), against: schema, direction: options.direction, limit: 1).isEmpty { checkTimeLeft = .zero }
            break
        }
        checkTimeLeft -= ContinuousClock.now - start
        checked[key] = accepted
        return accepted
    }

    /// Whether `key` surely matches, within the checks' time.
    private mutating func matches(_ expression: NSRegularExpression, _ key: String) -> Bool {
        guard checkTimeLeft > .zero, options.sharedTime?.hasTime() ?? true else { return false }
        let start = ContinuousClock.now
        defer { options.sharedTime?.spend(ContinuousClock.now - start) }
        var checker = SchemaValidator(document: document, direction: options.direction, location: .body, limit: 1)
        let matched = checker.matches(expression, key)
        if matched == nil { checkTimeLeft = .zero }
        checkTimeLeft -= ContinuousClock.now - start
        return matched == true
    }

    /// `not` reports a match only when it is sure: a check cut short, as by the patterns' time, adds nothing.
    private func surelyFits(_ value: OpenAPIValue, _ schema: OpenAPISchema) -> Bool {
        let negated = OpenAPISchema(value: .object(OrderedObject([.init(key: "not", value: schema.value)])), place: schema.place)
        return document.validate(value, against: negated, direction: options.direction, limit: 1).contains { $0.kind == .schema(keyword: "not") }
    }

    private mutating func array(_ shape: Shape, depth: Int) -> Built {
        guard depth < options.maxDepth, !exhausted else { return .value(.array([])) }
        let added = shape.own.subtracting(path)
        path.formUnion(added)
        defer { path.subtract(added) }
        // Capped so a `minItems` near Int's limit can't overflow; `maxValues` stops far earlier anyway.
        let minimum = min(max(shape.integer("minItems") ?? 0, 0), 1_000_000)
        let maximum = shape.integer("maxItems").map { max($0, minimum) }
        var length: Int
        if random {
            let upper = min(maximum ?? max(minimum, 1) + 4, max(minimum, 1) + 9)
            length = Int.random(in: min(max(minimum, 1), upper)...upper, using: &generator)
        } else {
            length = max(minimum, 1)
        }
        if let maximum { length = min(length, maximum) }
        var items: [OpenAPIValue] = []
        if let prefix = shape.keywords["prefixItems"], let list = prefix.value.array {
            for offset in list.indices {
                let schema = OpenAPISchema(value: list[offset], place: prefix.place.appending(String(offset)))
                guard case .value(let value) = value(of: [schema], name: nil, depth: depth + 1, pathValue: nil) else { return .value(.array(items)) }
                items.append(value)
            }
            return .value(.array(items))
        }
        guard let item = shape.keywords["items"], item.value.object != nil else { return .value(.array([])) }
        let unique = shape["uniqueItems"]?.bool == true
        var seen: Set<OpenAPIValue> = []
        while items.count < length, !exhausted {
            guard case .value(let value) = value(of: [item.schema], name: nil, depth: depth + 1, pathValue: nil) else { break }
            if unique, !seen.insert(value).inserted { break }
            items.append(value)
        }
        return .value(.array(items))
    }

    /// For a required property that contains its own schema.
    private mutating func emptyValue(of schemas: [OpenAPISchema]) -> OpenAPIValue {
        Self.types(of: shape(of: schemas)).first == "array" ? .array([]) : .object(OrderedObject())
    }

    private func pathValues(for shape: Shape) -> [String: String] {
        let parameters = options.pathParameters
        guard !parameters.isEmpty else { return [:] }
        var values: [String: String] = [:]
        for property in shape.properties {
            if let value = parameters[property.name] { values[property.name] = value }
        }
        if values["id"] == nil, shape.properties.contains(where: { $0.name == "id" }) {
            let left = parameters.keys.filter { values[$0] == nil && $0.count > 2 && $0.lowercased().hasSuffix("id") }
            if left.count == 1 { values["id"] = parameters[left[0]] }
        }
        return values
    }

    private func discriminatorValue(_ shape: Shape, _ discriminator: Keyword) -> String? {
        guard let place = shape.chosen ?? shape.named else { return nil }
        if let mapping = discriminator.value["mapping"]?.object {
            for entry in mapping {
                guard let target = entry.value.string else { continue }
                if target.contains("/") || target.contains("#") || target.contains(".") {
                    if document.target(ofReference: target, from: discriminator.place) == place { return entry.key }
                } else if target == Self.name(of: place) {
                    return entry.key
                }
            }
        }
        return Self.name(of: place)
    }

    static func name(of place: OpenAPIPlace) -> String? {
        guard let last = place.pointer.split(separator: "/").last else { return nil }
        return JSONPointer.unescape(String(last))
    }
}
