import Foundation

/// Something in a request that doesn't match the document.
public struct OpenAPIViolation: Sendable, Hashable, CustomStringConvertible {
    /// The part of the request the value is in.
    public enum Location: String, Sendable, Hashable {
        case path, query, header, cookie, body
    }

    /// What kind of mismatch it is.
    public enum Kind: Sendable, Hashable {
        /// A required parameter, body or property isn't there.
        case missing
        /// The body's `Content-Type` isn't one the operation accepts.
        case mediaType
        /// The body can't be read as its type says, as JSON with a typo.
        case syntax
        /// The value breaks a keyword of its schema, such as `type` or `minimum`.
        case schema(keyword: String)
    }

    public let location: Location
    /// Where: `body.items[0].quantity`, `query.page`, `header.X-Trace`.
    public let at: String
    /// What is wrong, in English: `must be an integer, got the string "three"`.
    public let message: String
    public let kind: Kind

    public init(location: Location, at: String, message: String, kind: Kind) {
        self.location = location
        self.at = at
        self.message = message
        self.kind = kind
    }

    public var description: String { at + " " + message }
}

extension OpenAPIDocument {
    /// What in `value` doesn't fit `schema`.
    ///
    /// - Parameters:
    ///   - value: the value to check.
    ///   - schema: the schema it should fit.
    ///   - direction: `.request` skips `readOnly` properties, `.response` `writeOnly` ones.
    ///   - location: each violation's ``OpenAPIViolation/location``.
    ///   - at: where the value is, for messages: `body`.
    ///   - limit: at most this many violations come back.
    public func validate(_ value: OpenAPIValue, against schema: OpenAPISchema, direction: OpenAPISampleOptions.Direction = .request,
                         location: OpenAPIViolation.Location = .body, at: String = "body", limit: Int = 50) -> [OpenAPIViolation] {
        var validator = SchemaValidator(document: self, direction: direction, location: location, limit: limit)
        var found: [OpenAPIViolation] = []
        validator.validate(value, schema, at: at, context: SchemaValidator.Context(), into: &found)
        return found
    }
}

struct SchemaValidator {
    let document: OpenAPIDocument
    let direction: OpenAPISampleOptions.Direction
    let location: OpenAPIViolation.Location
    let limit: Int
    /// Schemas applied so far; past `budget`, the rest passes.
    private var steps = 0
    private static let budget = 200_000
    /// Schemas nested now; past `maxDepth`, the rest passes. In a Debug build each takes up to
    /// 13 KB of stack, and a Task's thread has 512 KB: 20 fit in half of it (measured 2026-12-03).
    private var depth = 0
    private static let maxDepth = 20
    private var cutShort = false
    private var followed: [FollowedKey: OpenAPISchema?] = [:]
    private var patterns: [String: NSRegularExpression?] = [:]

    private struct FollowedKey: Hashable {
        let file: Int
        let value: OpenAPIValue
    }

    /// What holds for one value while its schemas apply.
    struct Context {
        /// Schemas already applying to this value: one met again is a loop of references.
        var active: Set<OpenAPIPlace> = []
        /// Properties named by the schemas joined to this one by `allOf`.
        var siblings: [String: OpenAPISchema] = [:]
    }

    init(document: OpenAPIDocument, direction: OpenAPISampleOptions.Direction, location: OpenAPIViolation.Location, limit: Int) {
        self.document = document
        self.direction = direction
        self.location = location
        self.limit = limit
        is30 = document.schemaDialect == .openAPI30
    }

    let is30: Bool

    /// Cached; Swagger 2.0 schemas come back in 3.0 form.
    mutating func resolved(_ schema: OpenAPISchema) -> OpenAPISchema? {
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

    // MARK: Applying a schema

    mutating func validate(_ value: OpenAPIValue, _ schema: OpenAPISchema, at path: String, context: Context,
                           into found: inout [OpenAPIViolation]) {
        guard found.count < limit else { return }
        guard steps < Self.budget, depth < Self.maxDepth else {
            cutShort = true
            return
        }
        steps += 1
        depth += 1
        defer { depth -= 1 }
        switch schema.value {
        case .bool(true):
            return
        case .bool(false):
            add("isn't allowed here", at: path, kind: .schema(keyword: "false"), into: &found)
            return
        case .object(let object):
            var context = context
            if object["$ref"] != nil {
                // 3.0 ignores keywords beside a `$ref`, but files often mean a `nullable` there.
                if value == .null, object["nullable"]?.bool == true { return }
                // 3.1: keywords beside a `$ref` apply too.
                if !is30, object.count > 1 {
                    var siblings = object
                    siblings["$ref"] = nil
                    apply(value, siblings, at: schema.place, path: path, context: context, into: &found)
                }
                guard let target = resolved(schema), !context.active.contains(target.place) else { return }
                validate(value, target, at: path, context: context, into: &found)
                return
            }
            guard let resolved = resolved(schema), let own = resolved.value.object, context.active.insert(resolved.place).inserted else { return }
            apply(value, own, at: resolved.place, path: path, context: context, into: &found)
        default:
            return
        }
    }

    private mutating func apply(_ value: OpenAPIValue, _ schema: OrderedObject, at place: OpenAPIPlace, path: String, context: Context,
                                into found: inout [OpenAPIViolation]) {
        if value == .null, is30, schema["nullable"]?.bool == true { return }
        let types = Self.types(schema)
        if !types.isEmpty, !types.contains(where: { Self.value(value, is: $0) }) {
            add("must be " + Self.list(types.map(Self.article), or: true) + ", got " + Self.describe(value), at: path, kind: .schema(keyword: "type"), into: &found)
            return
        }
        // A long `enum`, repeated by alternatives, uses up the budget too.
        if let choices = schema["enum"]?.array { steps += choices.count / 16 }
        if let choices = schema["enum"]?.array, !choices.contains(where: { Self.same($0, value) }) {
            let shown = choices.prefix(10).map { $0.jsonText() }.joined(separator: ", ") + (choices.count > 10 ? ", …" : "")
            add("must be one of " + shown + ", got " + Self.shown(value), at: path, kind: .schema(keyword: "enum"), into: &found)
        }
        if let constant = schema["const"], !Self.same(constant, value) {
            add("must be " + constant.jsonText() + ", got " + Self.shown(value), at: path, kind: .schema(keyword: "const"), into: &found)
        }
        switch value {
        case .number(let text): number(text, schema, path, &found)
        case .string(let text): string(text, schema, path, &found)
        case .array(let items): array(items, schema, place, path, &found)
        case .object(let object): self.object(object, schema, place, path, context, &found)
        default: break
        }

        // Applicators: the same value, so the same context.
        var group = context
        if let members = schema["allOf"]?.array {
            group.siblings.merge(declaredProperties(schema, at: place)) { first, _ in first }
            for (offset, member) in members.enumerated() {
                validate(value, OpenAPISchema(value: member, place: place.appending("allOf", String(offset))), at: path, context: group, into: &found)
            }
        }
        if !is30, let dependents = schema["dependentSchemas"]?.object {
            var inner = group
            inner.siblings.merge(declaredProperties(schema, at: place)) { first, _ in first }
            for entry in dependents where value[entry.key] != nil {
                validate(value, OpenAPISchema(value: entry.value, place: place.appending("dependentSchemas", entry.key)), at: path, context: inner, into: &found)
            }
        }
        for key in ["oneOf", "anyOf"] {
            guard let alternatives = schema[key]?.array, !alternatives.isEmpty else { continue }
            var inner = group
            inner.siblings.merge(Self.ownProperties(schema, at: place)) { first, _ in first }
            let schemas = alternatives.indices.map { OpenAPISchema(value: alternatives[$0], place: place.appending(key, String($0))) }
            alternativesFit(value, schemas, keyword: key, discriminator: schema["discriminator"], discriminatorPlace: place.appending("discriminator"),
                            path: path, context: inner, into: &found)
        }
        if let not = schema["not"], fits(value, OpenAPISchema(value: not, place: place.appending("not")), at: path) == true {
            add("must not match the schema in «not»", at: path, kind: .schema(keyword: "not"), into: &found)
        }
    }

    /// Whether `value` fits `schema`; nil when part of it was left unchecked.
    private mutating func fits(_ value: OpenAPIValue, _ schema: OpenAPISchema, at path: String) -> Bool? {
        let before = cutShort
        cutShort = false
        defer { cutShort = cutShort || before }
        var probe: [OpenAPIViolation] = []
        validate(value, schema, at: path, context: Context(), into: &probe)
        if !probe.isEmpty { return false }
        return cutShort ? nil : true
    }

    /// `oneOf` is checked as `anyOf`: at least one alternative must fit. A discriminator picks the one.
    private mutating func alternativesFit(_ value: OpenAPIValue, _ schemas: [OpenAPISchema], keyword: String, discriminator: OpenAPIValue?,
                                          discriminatorPlace: OpenAPIPlace, path: String, context: Context, into found: inout [OpenAPIViolation]) {
        if let name = discriminator?["propertyName"]?.string, let chosen = value[name]?.string {
            let names = schemas.map { candidateName($0, discriminator: discriminator, place: discriminatorPlace) }
            if let index = names.firstIndex(where: { $0.contains(chosen) }) {
                validate(value, schemas[index], at: path, context: context, into: &found)
                return
            }
            // Alternatives written in place have no name to pick by.
            if names.contains(where: { !$0.isEmpty }) {
                let allowed = names.flatMap { $0 }.map { "\"" + $0 + "\"" }
                add("must be one of " + allowed.joined(separator: ", ") + ", got " + Self.shown(.string(chosen)), at: Self.child(path, name),
                    kind: .schema(keyword: "discriminator"), into: &found)
                return
            }
        }
        // The closest: of the right type, then with the fewest errors.
        var closest: (index: Int, score: [Int], found: [OpenAPIViolation])?
        for (index, schema) in schemas.enumerated() {
            var probe: [OpenAPIViolation] = []
            validate(value, schema, at: path, context: context, into: &probe)
            if probe.isEmpty { return }
            let wrongType = probe.contains { $0.at == path && $0.kind == .schema(keyword: "type") }
            let score = [wrongType ? 1 : 0, probe.count]
            if closest == nil || score.lexicographicallyPrecedes(closest!.score) { closest = (index, score, probe) }
            guard steps < Self.budget else { return }
        }
        guard let closest else { return }
        let name = resolved(schemas[closest.index]).flatMap { Self.schemaName($0.place) } ?? "number \(closest.index + 1)"
        add("matches none of the \(schemas.count) alternatives in \(keyword); the closest is \(name)", at: path, kind: .schema(keyword: keyword), into: &found)
        for violation in closest.found where found.count < limit { found.append(violation) }
    }

    /// The mapping's keys that lead to this alternative, and its schema's name.
    private mutating func candidateName(_ schema: OpenAPISchema, discriminator: OpenAPIValue?, place: OpenAPIPlace) -> [String] {
        guard schema.value["$ref"] != nil, let target = resolved(schema) else { return [] }
        var names: [String] = []
        for entry in discriminator?["mapping"]?.object ?? OrderedObject() {
            guard let reference = entry.value.string else { continue }
            if reference.contains("/") || reference.contains("#") || reference.contains(".") {
                if document.target(ofReference: reference, from: place) == target.place { names.append(entry.key) }
            } else if reference == Self.schemaName(target.place) {
                names.append(entry.key)
            }
        }
        if let name = Self.schemaName(target.place), !names.contains(name) { names.append(name) }
        return names
    }

    // MARK: Numbers and strings

    private mutating func number(_ text: String, _ schema: OrderedObject, _ path: String, _ found: inout [OpenAPIViolation]) {
        guard let number = Double(text) else { return }
        let shown = text
        if let minimum = schema["minimum"]?.double {
            if is30, schema["exclusiveMinimum"]?.bool == true {
                if number <= minimum { add("must be more than \(Self.text(minimum)), got \(shown)", at: path, kind: .schema(keyword: "exclusiveMinimum"), into: &found) }
            } else if number < minimum {
                add("must be at least \(Self.text(minimum)), got \(shown)", at: path, kind: .schema(keyword: "minimum"), into: &found)
            }
        }
        if let maximum = schema["maximum"]?.double {
            if is30, schema["exclusiveMaximum"]?.bool == true {
                if number >= maximum { add("must be less than \(Self.text(maximum)), got \(shown)", at: path, kind: .schema(keyword: "exclusiveMaximum"), into: &found) }
            } else if number > maximum {
                add("must be at most \(Self.text(maximum)), got \(shown)", at: path, kind: .schema(keyword: "maximum"), into: &found)
            }
        }
        // 3.1, or a 3.0 file that writes the 3.1 form.
        if let bound = schema["exclusiveMinimum"]?.double, number <= bound {
            add("must be more than \(Self.text(bound)), got \(shown)", at: path, kind: .schema(keyword: "exclusiveMinimum"), into: &found)
        }
        if let bound = schema["exclusiveMaximum"]?.double, number >= bound {
            add("must be less than \(Self.text(bound)), got \(shown)", at: path, kind: .schema(keyword: "exclusiveMaximum"), into: &found)
        }
        if let step = schema["multipleOf"]?.double, step > 0 {
            let ratio = number / step
            if ratio.isFinite, abs(ratio - ratio.rounded()) > 1e-9 * max(1, abs(ratio)) {
                add("must be a multiple of \(Self.text(step)), got \(shown)", at: path, kind: .schema(keyword: "multipleOf"), into: &found)
            }
        }
        switch schema["format"]?.string {
        case "int32" where Self.isInteger(text) && (number < -2_147_483_648 || number > 2_147_483_647):
            add("must fit in 32 bits (int32), got \(shown)", at: path, kind: .schema(keyword: "format"), into: &found)
        case "int64" where Self.isInteger(text) && (number < -9.223372036854775808e18 || number >= 9.223372036854775808e18):
            add("must fit in 64 bits (int64), got \(shown)", at: path, kind: .schema(keyword: "format"), into: &found)
        default:
            break
        }
    }

    private mutating func string(_ text: String, _ schema: OrderedObject, _ path: String, _ found: inout [OpenAPIViolation]) {
        let length = text.unicodeScalars.count
        if let minimum = schema["minLength"]?.int, length < minimum {
            add("must be at least \(Self.count(minimum, "character")), got \(length)", at: path, kind: .schema(keyword: "minLength"), into: &found)
        }
        if let maximum = schema["maxLength"]?.int, length > maximum {
            add("must be at most \(Self.count(maximum, "character")), got \(length)", at: path, kind: .schema(keyword: "maxLength"), into: &found)
        }
        if let pattern = schema["pattern"]?.string, let expression = regularExpression(pattern),
           matches(expression, text) == false {
            add("must match the pattern " + pattern + ", got " + Self.shown(.string(text)), at: path, kind: .schema(keyword: "pattern"), into: &found)
        }
        if let format = schema["format"]?.string, let example = StringFormat.check(text, format: format) {
            add("must be " + example + ", got " + Self.shown(.string(text)), at: path, kind: .schema(keyword: "format"), into: &found)
        }
    }

    /// Matching time the patterns of one validator share. A pattern from a file can
    /// backtrack for hours on some values; once the time is spent, the rest pass.
    static let patternTime = Duration.milliseconds(100)
    var patternTimeLeft = SchemaValidator.patternTime

    /// Nil when the time for patterns ran out: the value passes.
    mutating func matches(_ expression: NSRegularExpression, _ text: String) -> Bool? {
        guard patternTimeLeft > .zero else {
            cutShort = true
            return nil
        }
        let clock = ContinuousClock()
        let start = clock.now
        let deadline = start + patternTimeLeft
        var found = false
        var outOfTime = false
        // `reportProgress` calls the block during a long match, and `stop` ends it.
        expression.enumerateMatches(in: text, options: [.reportProgress], range: NSRange(text.startIndex..., in: text)) { result, _, stop in
            if result != nil {
                found = true
                stop.pointee = true
            } else if clock.now >= deadline {
                outOfTime = true
                stop.pointee = true
            }
        }
        patternTimeLeft -= clock.now - start
        if found { return true }
        if outOfTime {
            cutShort = true
            return nil
        }
        return false
    }

    /// Nil for a pattern that doesn't compile, so it isn't checked.
    mutating func regularExpression(_ pattern: String) -> NSRegularExpression? {
        if let known = patterns[pattern] { return known }
        let expression = try? NSRegularExpression(pattern: pattern)
        patterns[pattern] = expression
        return expression
    }

    // MARK: Arrays and objects

    private mutating func array(_ items: [OpenAPIValue], _ schema: OrderedObject, _ place: OpenAPIPlace, _ path: String,
                                _ found: inout [OpenAPIViolation]) {
        if let minimum = schema["minItems"]?.int, items.count < minimum {
            add("must have at least \(Self.count(minimum, "item")), got \(items.count)", at: path, kind: .schema(keyword: "minItems"), into: &found)
        }
        if let maximum = schema["maxItems"]?.int, items.count > maximum {
            add("must have at most \(Self.count(maximum, "item")), got \(items.count)", at: path, kind: .schema(keyword: "maxItems"), into: &found)
        }
        if schema["uniqueItems"]?.bool == true {
            steps += items.count / 16
            var seen: [String: Int] = [:]
            for (index, item) in items.enumerated() {
                let key = Self.canonical(item)
                if let first = seen[key] {
                    add("must not repeat items: [\(first)] and [\(index)] are the same", at: path, kind: .schema(keyword: "uniqueItems"), into: &found)
                    break
                }
                seen[key] = index
            }
        }
        // `prefixItems` (3.1), or `items` as a list as in older JSON Schema.
        var prefix: [OpenAPISchema] = []
        if let list = schema["prefixItems"]?.array {
            prefix = list.indices.map { OpenAPISchema(value: list[$0], place: place.appending("prefixItems", String($0))) }
        } else if let list = schema["items"]?.array {
            prefix = list.indices.map { OpenAPISchema(value: list[$0], place: place.appending("items", String($0))) }
        }
        let rest = schema["items"].flatMap { $0.array == nil ? OpenAPISchema(value: $0, place: place.appending("items")) : nil }
        for (index, item) in items.enumerated() {
            guard found.count < limit else { return }
            if index < prefix.count {
                validate(item, prefix[index], at: path + "[\(index)]", context: Context(), into: &found)
            } else if let rest {
                validate(item, rest, at: path + "[\(index)]", context: Context(), into: &found)
            }
        }
        if let contains = schema["contains"] {
            let containsSchema = OpenAPISchema(value: contains, place: place.appending("contains"))
            // An item left unchecked counts the way that passes.
            var matches = 0
            var unchecked = 0
            for item in items {
                switch fits(item, containsSchema, at: path) {
                case true?: matches += 1
                case nil: unchecked += 1
                case false?: break
                }
            }
            let minimum = schema["minContains"]?.int ?? 1
            if matches + unchecked < minimum {
                add("must have at least \(Self.count(minimum, "item")) that fit «contains», got \(matches)", at: path, kind: .schema(keyword: "contains"), into: &found)
            }
            if let maximum = schema["maxContains"]?.int, matches > maximum {
                add("must have at most \(Self.count(maximum, "item")) that fit «contains», got \(matches)", at: path, kind: .schema(keyword: "maxContains"), into: &found)
            }
        }
    }

    private mutating func object(_ object: OrderedObject, _ schema: OrderedObject, _ place: OpenAPIPlace, _ path: String, _ context: Context,
                                 _ found: inout [OpenAPIViolation]) {
        let properties = schema["properties"]?.object ?? OrderedObject()
        if let minimum = schema["minProperties"]?.int, object.count < minimum {
            add("must have at least \(Self.count(minimum, "property", plural: "properties")), got \(object.count)", at: path, kind: .schema(keyword: "minProperties"), into: &found)
        }
        if let maximum = schema["maxProperties"]?.int, object.count > maximum {
            add("must have at most \(Self.count(maximum, "property", plural: "properties")), got \(object.count)", at: path, kind: .schema(keyword: "maxProperties"), into: &found)
        }
        if !is30, let names = schema["propertyNames"] {
            let namesSchema = OpenAPISchema(value: names, place: place.appending("propertyNames"))
            for entry in object {
                guard found.count < limit else { break }
                var probe: [OpenAPIViolation] = []
                validate(.string(entry.key), namesSchema, at: path, context: Context(), into: &probe)
                for violation in probe {
                    add("has a property name " + Self.shown(.string(entry.key)) + " that " + violation.message, at: path,
                        kind: .schema(keyword: "propertyNames"), into: &found)
                }
            }
        }
        for entry in schema["dependentRequired"]?.object ?? OrderedObject() where object[entry.key] != nil {
            for name in entry.value.array?.compactMap(\.string) ?? [] where object[name] == nil {
                add("is required when " + entry.key + " is there", at: Self.child(path, name), kind: .missing, into: &found)
            }
        }
        let additional = schema["additionalProperties"]
        var known: [String: OpenAPISchema]?
        for entry in object {
            guard found.count < limit else { break }
            let at = Self.child(path, entry.key)
            let declared = properties[entry.key].map { OpenAPISchema(value: $0, place: place.appending("properties", entry.key)) }
            if let declared {
                if isHidden(declared) { continue }
                validate(entry.value, declared, at: at, context: Context(), into: &found)
            }
            // 3.0 doesn't define `patternProperties`: there a match only lets a name through `additionalProperties`.
            let patterned = is30 ? false : matchesPatternProperty(entry, schema, place, at: at, check: true, into: &found)
            guard declared == nil, let additional, additional != .bool(true) else { continue }
            if known == nil { known = context.siblings.merging(declaredProperties(schema, at: place)) { first, _ in first } }
            if known![entry.key] != nil || patterned { continue }
            if is30, matchesPatternProperty(entry, schema, place, at: at, check: false, into: &found) { continue }
            if additional == .bool(false) {
                let allowed = properties.keys
                let list = allowed.isEmpty ? "none" : allowed.prefix(12).joined(separator: ", ") + (allowed.count > 12 ? ", …" : "")
                add("isn't allowed: the file allows " + list, at: at, kind: .schema(keyword: "additionalProperties"), into: &found)
            } else if additional.object != nil {
                validate(entry.value, OpenAPISchema(value: additional, place: place.appending("additionalProperties")), at: at, context: Context(), into: &found)
            }
        }
        // What is missing comes after what is wrong.
        for name in schema["required"]?.array?.compactMap(\.string) ?? [] where object[name] == nil {
            let declared = properties[name].map { OpenAPISchema(value: $0, place: place.appending("properties", name)) } ?? context.siblings[name]
            if let declared, isHidden(declared) { continue }
            add("is required", at: Self.child(path, name), kind: .missing, into: &found)
        }
    }

    /// With `check`, the value must also fit the schema of each pattern its name matches.
    private mutating func matchesPatternProperty(_ entry: OrderedObject.Entry, _ schema: OrderedObject, _ place: OpenAPIPlace, at path: String,
                                                 check: Bool, into found: inout [OpenAPIViolation]) -> Bool {
        var matched = false
        for pattern in schema["patternProperties"]?.object ?? OrderedObject() {
            // A pattern that doesn't compile, or runs out of time, counts as a match whose schema isn't applied: the name passes.
            let match = regularExpression(pattern.key).flatMap { matches($0, entry.key) }
            guard match != false else { continue }
            if !check { return true }
            matched = true
            if match == true {
                validate(entry.value, OpenAPISchema(value: pattern.value, place: place.appending("patternProperties", pattern.key)), at: path,
                         context: Context(), into: &found)
            }
        }
        return matched
    }

    /// `readOnly` in a request, `writeOnly` in a response, also through `$ref` and `allOf`.
    private mutating func isHidden(_ schema: OpenAPISchema, depth: Int = 0) -> Bool {
        let keyword = direction == .request ? "readOnly" : "writeOnly"
        guard depth < 8, let object = schema.value.object else { return false }
        if object[keyword]?.bool == true { return true }
        if object["$ref"] != nil, is30 || object.count == 1 || object[keyword] == nil {
            if let target = resolved(schema), target.place != schema.place, isHidden(target, depth: depth + 1) { return true }
        }
        for (offset, member) in (object["allOf"]?.array ?? []).enumerated()
            where isHidden(OpenAPISchema(value: member, place: schema.place.appending("allOf", String(offset))), depth: depth + 1) {
            return true
        }
        return false
    }

    private mutating func declaredProperties(_ schema: OrderedObject, at place: OpenAPIPlace) -> [String: OpenAPISchema] {
        var names: [String: OpenAPISchema] = [:]
        var visited: Set<OpenAPIPlace> = [place]
        collectProperties(schema, at: place, into: &names, visited: &visited, depth: 0)
        return names
    }

    private mutating func collectProperties(_ schema: OrderedObject, at place: OpenAPIPlace, into names: inout [String: OpenAPISchema],
                                            visited: inout Set<OpenAPIPlace>, depth: Int) {
        guard depth < 16 else { return }
        names.merge(Self.ownProperties(schema, at: place)) { first, _ in first }
        for (offset, member) in (schema["allOf"]?.array ?? []).enumerated() {
            guard let target = resolved(OpenAPISchema(value: member, place: place.appending("allOf", String(offset)))),
                  visited.insert(target.place).inserted, let object = target.value.object else { continue }
            collectProperties(object, at: target.place, into: &names, visited: &visited, depth: depth + 1)
        }
    }

    static func ownProperties(_ schema: OrderedObject, at place: OpenAPIPlace) -> [String: OpenAPISchema] {
        var properties: [String: OpenAPISchema] = [:]
        for entry in schema["properties"]?.object ?? OrderedObject() {
            properties[entry.key] = OpenAPISchema(value: entry.value, place: place.appending("properties", entry.key))
        }
        return properties
    }

    // MARK: Words

    private func add(_ message: String, at path: String, kind: OpenAPIViolation.Kind, into found: inout [OpenAPIViolation]) {
        guard found.count < limit else { return }
        found.append(OpenAPIViolation(location: location, at: path, message: message, kind: kind))
    }

    /// `body.name`, or `body["full name"]` for a name that isn't a word.
    static func child(_ path: String, _ name: String) -> String {
        // Every item below copies this path, so a long name is cut.
        let name = name.utf8.count > 100 ? String(name.prefix(40)) + "…" : name
        let plain = !name.isEmpty && name.unicodeScalars.allSatisfy { CharacterSet.alphanumerics.contains($0) || $0 == "_" || $0 == "-" || $0 == "$" }
        return plain ? path + "." + name : path + "[" + OpenAPIValue.string(name).jsonText() + "]"
    }

    /// Empty for any type.
    static func types(_ schema: OrderedObject) -> [String] {
        switch schema["type"] {
        case .string(let type): [type]
        case .array(let list): list.compactMap(\.string)
        default: []
        }
    }

    static func value(_ value: OpenAPIValue, is type: String) -> Bool {
        switch (type, value) {
        case ("string", .string), ("boolean", .bool), ("object", .object), ("array", .array), ("null", .null), ("number", .number): true
        case ("integer", .number(let text)): isInteger(text)
        default: false
        }
    }

    /// Written without a fraction, or with one that is zero (`1.0`, `1e3`).
    static func isInteger(_ text: String) -> Bool {
        if !text.contains(where: { $0 == "." || $0 == "e" || $0 == "E" }) { return true }
        guard let number = Double(text), number.isFinite else { return false }
        return number.rounded() == number
    }

    static func article(_ type: String) -> String {
        switch type {
        case "integer", "object", "array": "an " + type
        case "null": "null"
        default: "a " + type
        }
    }

    /// `the string "three"`, `the number 3`, `true`, `null`, `an object`.
    static func describe(_ value: OpenAPIValue) -> String {
        switch value {
        case .string: "the string " + shown(value)
        case .number(let text): "the number " + text
        case .bool(let bool): bool ? "true" : "false"
        case .null: "null"
        case .object: "an object"
        case .array: "an array"
        }
    }

    static func shown(_ value: OpenAPIValue) -> String {
        switch value {
        case .object: return "an object"
        case .array: return "an array"
        case .string(let text) where text.count > 60: return OpenAPIValue.string(String(text.prefix(60)) + "…").jsonText()
        default: return value.jsonText()
        }
    }

    static func list(_ words: [String], or: Bool) -> String {
        guard words.count > 1 else { return words.first ?? "" }
        return words.dropLast().joined(separator: ", ") + (or ? " or " : " and ") + words.last!
    }

    static func count(_ number: Int, _ word: String, plural: String? = nil) -> String {
        "\(number) " + (number == 1 ? word : plural ?? word + "s")
    }

    static func text(_ number: Double) -> String {
        number.rounded() == number && abs(number) < 1e15 ? String(Int(number)) : String(number)
    }

    static func schemaName(_ place: OpenAPIPlace) -> String? {
        guard place.pointer.contains("/schemas/") || place.pointer.contains("/definitions/") || place.pointer.contains("/$defs/"),
              let last = place.pointer.split(separator: "/").last else { return nil }
        return JSONPointer.unescape(String(last))
    }

    // MARK: Equality

    /// Equal as JSON: `1` and `1.0` are, and the order of keys doesn't count.
    static func same(_ a: OpenAPIValue, _ b: OpenAPIValue) -> Bool {
        switch (a, b) {
        case (.number(let x), .number(let y)):
            if x == y { return true }
            guard let x = Double(x), let y = Double(y) else { return false }
            return x == y
        case (.array(let x), .array(let y)):
            return x.count == y.count && zip(x, y).allSatisfy { same($0, $1) }
        case (.object(let x), .object(let y)):
            guard x.count == y.count else { return false }
            return x.allSatisfy { entry in y[entry.key].map { same(entry.value, $0) } ?? false }
        default:
            return a == b
        }
    }

    /// The same text for values that are `same`.
    static func canonical(_ value: OpenAPIValue) -> String {
        switch value {
        case .number(let text): Double(text).map { "n" + String($0) } ?? "n" + text
        case .array(let items): "[" + items.map(canonical).joined(separator: ",") + "]"
        case .object(let object):
            "{" + object.entries.sorted { $0.key < $1.key }.map { OpenAPIValue.string($0.key).jsonText() + ":" + canonical($0.value) }.joined(separator: ",") + "}"
        default: value.jsonText()
        }
    }
}

enum StringFormat {
    /// Nil when `text` fits `format`, else what it should be like.
    static func check(_ text: String, format: String) -> String? {
        switch format {
        case "date-time": isDateTime(text) ? nil : "a date-time like 2026-01-15T09:30:00Z"
        case "date": isDate(text) ? nil : "a date like 2026-01-15"
        case "time": isTime(text, zoneRequired: false) ? nil : "a time like 09:30:00"
        case "email": isEmail(text) ? nil : "an email address like user@example.com"
        case "uuid": isUUID(text) ? nil : "a UUID like 3fa85f64-5717-4562-b3fc-2c963f66afa6"
        case "uri": isURI(text) ? nil : "an absolute URI like https://example.com/a"
        case "ipv4": isIPv4(text) ? nil : "an IPv4 address like 192.168.1.10"
        case "ipv6": isIPv6(text) ? nil : "an IPv6 address like 2001:db8::1"
        case "byte": isBase64(text) ? nil : "Base64 text like aGVsbG8="
        default: nil
        }
    }

    static func isDate(_ text: String) -> Bool {
        let parts = text.split(separator: "-", omittingEmptySubsequences: false)
        guard parts.count == 3, parts[0].count == 4, parts[1].count == 2, parts[2].count == 2,
              parts.allSatisfy({ $0.allSatisfy(\.isASCIIDigit) }),
              let year = Int(parts[0]), let month = Int(parts[1]), let day = Int(parts[2]), (1...12).contains(month) else { return false }
        let leap = year % 4 == 0 && (year % 100 != 0 || year % 400 == 0)
        let days = [31, leap ? 29 : 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31][month - 1]
        return (1...days).contains(day)
    }

    /// `09:30:00`, with a fraction and a zone (`Z`, `+01:00`) when given.
    static func isTime(_ text: String, zoneRequired: Bool) -> Bool {
        let scalars = Array(text.unicodeScalars)
        guard scalars.count >= 8, scalars[2] == ":", scalars[5] == ":" else { return false }
        func number(_ range: Range<Int>) -> Int? {
            let digits = scalars[range]
            guard digits.allSatisfy({ ("0"..."9").contains($0) }) else { return nil }
            return Int(String(String.UnicodeScalarView(digits)))
        }
        guard let hour = number(0..<2), let minute = number(3..<5), let second = number(6..<8),
              hour < 24, minute < 60, second <= 60 else { return false }
        var at = 8
        if at < scalars.count, scalars[at] == "." {
            at += 1
            let start = at
            while at < scalars.count, ("0"..."9").contains(scalars[at]) { at += 1 }
            guard at > start else { return false }
        }
        if at == scalars.count { return !zoneRequired }
        if scalars[at] == "Z" || scalars[at] == "z" { return at + 1 == scalars.count }
        guard scalars[at] == "+" || scalars[at] == "-", scalars.count - at == 6, scalars[at + 3] == ":",
              let zoneHour = number(at + 1..<at + 3), let zoneMinute = number(at + 4..<at + 6) else { return false }
        return zoneHour < 24 && zoneMinute < 60
    }

    /// RFC 3339: a date, `T` (or a space), a time with its zone.
    static func isDateTime(_ text: String) -> Bool {
        guard text.count > 11 else { return false }
        let date = text.prefix(10)
        let separator = text[text.index(text.startIndex, offsetBy: 10)]
        guard separator == "T" || separator == "t" || separator == " " else { return false }
        return isDate(String(date)) && isTime(String(text.dropFirst(11)), zoneRequired: true)
    }

    static func isEmail(_ text: String) -> Bool {
        guard let at = text.lastIndex(of: "@") else { return false }
        let local = text[..<at]
        let domain = text[text.index(after: at)...]
        return !local.isEmpty && !domain.isEmpty && !text.contains(where: \.isWhitespace)
            && !domain.hasPrefix(".") && !domain.hasSuffix(".") && !domain.contains("..")
    }

    static func isUUID(_ text: String) -> Bool {
        let groups = text.split(separator: "-", omittingEmptySubsequences: false)
        return groups.map(\.count) == [8, 4, 4, 4, 12] && groups.allSatisfy { $0.allSatisfy { $0.isASCII && $0.isHexDigit } }
    }

    static func isURI(_ text: String) -> Bool {
        guard let colon = text.firstIndex(of: ":"), colon > text.startIndex, !text.contains(where: \.isWhitespace) else { return false }
        let scheme = text[..<colon]
        return scheme.first!.isASCIILetter && scheme.allSatisfy { $0.isASCIILetter || $0.isASCIIDigit || $0 == "+" || $0 == "-" || $0 == "." }
    }

    static func isIPv4(_ text: String) -> Bool {
        let parts = text.split(separator: ".", omittingEmptySubsequences: false)
        return parts.count == 4 && parts.allSatisfy { part in
            !part.isEmpty && part.count <= 3 && part.allSatisfy(\.isASCIIDigit) && (part.count == 1 || part.first != "0") && Int(part)! <= 255
        }
    }

    static func isIPv6(_ text: String) -> Bool {
        var text = Substring(text)
        if let zone = text.firstIndex(of: "%") { text = text[..<zone] }
        let halves = text.components(separatedBy: "::")
        guard halves.count <= 2 else { return false }
        var groups = 0
        for (index, half) in halves.enumerated() where !half.isEmpty {
            let parts = half.split(separator: ":", omittingEmptySubsequences: false)
            for (offset, part) in parts.enumerated() {
                if index == halves.count - 1, offset == parts.count - 1, part.contains(".") {
                    guard isIPv4(String(part)) else { return false }
                    groups += 2
                    continue
                }
                guard (1...4).contains(part.count), part.allSatisfy({ $0.isASCII && $0.isHexDigit }) else { return false }
                groups += 1
            }
        }
        return halves.count == 2 ? groups < 8 : groups == 8
    }

    static func isBase64(_ text: String) -> Bool {
        let body = text.filter { !$0.isWhitespace }
        guard body.count % 4 == 0 else { return false }
        let padding = body.reversed().prefix { $0 == "=" }.count
        guard padding <= 2 else { return false }
        return body.dropLast(padding).allSatisfy { $0.isASCIILetter || $0.isASCIIDigit || $0 == "+" || $0 == "/" || $0 == "-" || $0 == "_" }
    }
}

fileprivate extension Character {
    var isASCIIDigit: Bool { isASCII && isNumber }
    var isASCIILetter: Bool { isASCII && isLetter }
}
