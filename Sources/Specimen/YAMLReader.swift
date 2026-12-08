import CYaml // Yams' libyaml target, for `precheck`.
import Foundation
import Yams

/// Reads YAML with JSON's types: `NO`, `on` and `2026-01-15` stay strings, as
/// in YAML 1.2, not booleans and dates as in YAML 1.1.
enum YAMLReader {
    struct Failure: Error {
        var line: Int?
        var column: Int?
        var message: String
    }

    /// Anchors and aliases can multiply values; past this many the file is refused.
    static let maxValues = 5_000_000
    static let maxDepth = JSONReader.maxDepth

    // The patterns are fixed and tested: they compile.
    // swiftlint:disable force_try
    static let resolver: Yams.Resolver = try! Yams.Resolver.basic
        .appending(.null, "^(?:~|null|Null|NULL|)$")
        .appending(.bool, "^(?:true|True|TRUE|false|False|FALSE)$")
        .appending(.int, "^[-+]?[0-9]+$")
        .appending(.float, "^[-+]?(?:\\.[0-9]+|[0-9]+(?:\\.[0-9]*)?)(?:[eE][-+]?[0-9]+)?$")
    // swiftlint:enable force_try

    static let stackSize = 64 << 20

    /// Runs on a thread with a large stack. Yams builds and frees its nodes
    /// recursively: 990 levels crashed a 512 KB background thread, below
    /// libyaml's own limit of 1000, which it reports as an error.
    static func read(_ text: String) throws(Failure) -> OpenAPIValue {
        final class Outcome: @unchecked Sendable {
            var result: Result<OpenAPIValue, Failure> = .failure(Failure(message: "not read"))
        }
        let outcome = Outcome()
        let done = DispatchSemaphore(value: 0)
        let thread = Thread {
            outcome.result = Result { () throws(Failure) -> OpenAPIValue in try readHere(text) }
            done.signal()
        }
        thread.stackSize = stackSize
        thread.start()
        done.wait()
        return try outcome.result.get()
    }

    private static func readHere(_ text: String) throws(Failure) -> OpenAPIValue {
        try precheck(text)
        let node: Node?
        do {
            node = try Yams.compose(yaml: text, resolver)
        } catch let error as YamlError {
            throw failure(error)
        } catch {
            throw Failure(message: "\(error)")
        }
        guard let node else { return .null }
        var count = 0
        return try value(node, count: &count, depth: 0)
    }

    /// Counts values and depth with aliases expanded, before Yams builds its tree:
    /// Yams hashes keys with aliases expanded, and frees the tree recursively.
    static func precheck(_ text: String) throws(Failure) {
        struct Frame {
            let isMapping: Bool
            let anchor: String?
            var size = 1
            var depth = 1
            var entries = 0
        }
        var parser = yaml_parser_t()
        guard yaml_parser_initialize(&parser) == 1 else { return }
        defer { yaml_parser_delete(&parser) }
        yaml_parser_set_encoding(&parser, YAML_UTF8_ENCODING)
        var bytes = Array(text.utf8)
        var outcome: Failure?
        bytes.withUnsafeMutableBufferPointer { buffer in
            yaml_parser_set_input_string(&parser, buffer.baseAddress, buffer.count)
            var stack: [Frame] = []
            var anchors: [String: (size: Int, depth: Int, isScalar: Bool)] = [:]
            func name(_ pointer: UnsafeMutablePointer<yaml_char_t>?) -> String? {
                pointer.map { String(cString: $0) }
            }
            func add(size: Int, depth: Int, isScalar: Bool) -> Failure? {
                guard var top = stack.popLast() else { return nil }
                defer { stack.append(top) }
                // Keys must be text, as in JSON, and don't count toward `maxValues`.
                let isKey = top.isMapping && top.entries % 2 == 0
                if isKey, !isScalar { return Failure(message: "a mapping key that isn't text") }
                top.entries += 1
                if !isKey { top.size += size }
                top.depth = max(top.depth, depth + 1)
                if top.size > maxValues { return Failure(message: "more than \(maxValues) values: anchors and aliases repeat too much") }
                if top.depth > maxDepth { return Failure(message: "nesting deeper than \(maxDepth) levels") }
                return nil
            }
            var event = yaml_event_t()
            while outcome == nil {
                guard yaml_parser_parse(&parser, &event) == 1 else { return }
                defer { yaml_event_delete(&event) }
                switch event.type {
                case YAML_SCALAR_EVENT:
                    if let anchor = name(event.data.scalar.anchor) { anchors[anchor] = (1, 1, true) }
                    outcome = add(size: 1, depth: 1, isScalar: true)
                case YAML_ALIAS_EVENT:
                    guard let anchor = name(event.data.alias.anchor), let known = anchors[anchor] else { return }
                    outcome = add(size: known.size, depth: known.depth, isScalar: known.isScalar)
                case YAML_SEQUENCE_START_EVENT:
                    stack.append(Frame(isMapping: false, anchor: name(event.data.sequence_start.anchor)))
                case YAML_MAPPING_START_EVENT:
                    stack.append(Frame(isMapping: true, anchor: name(event.data.mapping_start.anchor)))
                case YAML_SEQUENCE_END_EVENT, YAML_MAPPING_END_EVENT:
                    guard let done = stack.popLast() else { return }
                    if let anchor = done.anchor { anchors[anchor] = (done.size, done.depth, false) }
                    outcome = add(size: done.size, depth: done.depth, isScalar: false)
                case YAML_STREAM_END_EVENT:
                    return
                default:
                    break
                }
            }
        }
        if let outcome { throw outcome }
    }

    private static func failure(_ error: YamlError) -> Failure {
        switch error {
        case .scanner(_, let problem, let mark, _), .parser(_, let problem, let mark, _), .composer(_, let problem, let mark, _):
            return Failure(line: mark.line, column: mark.column, message: problem)
        default:
            return Failure(message: error.description)
        }
    }

    private static func value(_ node: Node, count: inout Int, depth: Int) throws(Failure) -> OpenAPIValue {
        count += 1
        guard count <= maxValues else { throw Failure(message: "more than \(maxValues) values: anchors and aliases repeat too much") }
        guard depth < maxDepth else { throw Failure(message: "nesting deeper than \(maxDepth) levels") }
        switch node {
        case .scalar(let scalar):
            return scalarValue(scalar, tag: Tag.Name(rawValue: node.tag.rawValue))
        case .sequence(let sequence):
            var array: [OpenAPIValue] = []
            array.reserveCapacity(sequence.count)
            for element in sequence { array.append(try value(element, count: &count, depth: depth + 1)) }
            return .array(array)
        case .mapping(let mapping):
            var object = OrderedObject()
            var merged: [OrderedObject] = []
            for (key, element) in mapping {
                let name = key.scalar?.string ?? ""
                // `<<: *base` merges another mapping's keys, unless written here.
                if name == "<<", key.scalar?.style == .plain {
                    let source = try value(element, count: &count, depth: depth + 1)
                    if case .object(let other) = source { merged.append(other) }
                    if case .array(let others) = source { merged.append(contentsOf: others.compactMap(\.object)) }
                    continue
                }
                object[name] = try value(element, count: &count, depth: depth + 1)
            }
            for other in merged {
                for entry in other where object[entry.key] == nil { object[entry.key] = entry.value }
            }
            return .object(object)
        case .alias:
            throw Failure(message: "an alias that points nowhere")
        }
    }

    private static func scalarValue(_ scalar: Node.Scalar, tag: Tag.Name) -> OpenAPIValue {
        let text = scalar.string
        switch tag {
        case .null: return .null
        case .bool: return .bool(text.lowercased() == "true")
        case .int:
            // In JSON form: no plus sign, no leading zeros.
            var digits = Substring(text)
            var negative = false
            if digits.first == "+" || digits.first == "-" { negative = digits.first == "-"; digits = digits.dropFirst() }
            let trimmed = digits.drop { $0 == "0" }
            let body = trimmed.isEmpty ? "0" : String(trimmed)
            let number = negative && body != "0" ? "-" + body : body
            // `!!int 0x10` and the like: not a JSON number, so text.
            return ParameterShape.isJSONNumber(number) ? .number(number) : .string(text)
        case .float:
            var body = text
            var sign = ""
            if body.hasPrefix("+") { body.removeFirst() } else if body.hasPrefix("-") { body.removeFirst(); sign = "-" }
            if body.hasPrefix(".") { body = "0" + body }
            if let dot = body.firstIndex(of: "."), body.index(after: dot) == body.endIndex || "eE".contains(body[body.index(after: dot)]) {
                body.insert("0", at: body.index(after: dot))
            }
            let mantissa = body.prefix { $0 != "e" && $0 != "E" }
            let integerPart = mantissa.prefix { $0 != "." }
            let rest = body.dropFirst(integerPart.count)
            let integer = integerPart.drop { $0 == "0" }
            let number = sign + (integer.isEmpty ? "0" : String(integer)) + rest
            // `!!float nan`, `!!float inf`: not JSON numbers, so text.
            return ParameterShape.isJSONNumber(number) ? .number(number) : .string(text)
        default:
            return .string(text)
        }
    }
}
