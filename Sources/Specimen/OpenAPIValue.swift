import Foundation

/// A JSON value as written in the file, YAML included: objects keep the
/// order of their keys, numbers keep their text.
public enum OpenAPIValue: Sendable, Hashable {
    case object(OrderedObject)
    case array([OpenAPIValue])
    case string(String)
    /// The number as written, in JSON form: `42`, `-0.5`, `1e3`.
    case number(String)
    case bool(Bool)
    case null

    public subscript(key: String) -> OpenAPIValue? {
        if case .object(let object) = self { return object[key] }
        return nil
    }

    public var object: OrderedObject? {
        if case .object(let object) = self { return object }
        return nil
    }

    public var array: [OpenAPIValue]? {
        if case .array(let array) = self { return array }
        return nil
    }

    public var string: String? {
        if case .string(let string) = self { return string }
        return nil
    }

    public var bool: Bool? {
        if case .bool(let bool) = self { return bool }
        return nil
    }

    /// The number, when this is one.
    public var double: Double? {
        if case .number(let text) = self { return Double(text) }
        return nil
    }

    /// The number, when this is a whole one that fits.
    public var int: Int? {
        if case .number(let text) = self {
            if let int = Int(text) { return int }
            if let double = Double(text), double.rounded() == double, abs(double) < 9.0e15 { return Int(double) }
        }
        return nil
    }

    /// The value at a JSON Pointer (RFC 6901), such as `/paths/~1users/get`.
    /// The pointer is already percent-decoded.
    public func value(at pointer: String) -> OpenAPIValue? {
        guard !pointer.isEmpty else { return self }
        guard pointer.hasPrefix("/") else { return nil }
        var current = self
        for token in pointer.dropFirst().split(separator: "/", omittingEmptySubsequences: false) {
            let key = JSONPointer.unescape(String(token))
            switch current {
            case .object(let object):
                guard let next = object[key] else { return nil }
                current = next
            case .array(let array):
                guard let index = Int(key), array.indices.contains(index) else { return nil }
                current = array[index]
            default:
                return nil
            }
        }
        return current
    }
}

/// An object's keys and values in the order the file has them. A key
/// written twice keeps its last value, in the place of the first.
public struct OrderedObject: Sendable, Hashable, Sequence {
    public struct Entry: Sendable, Hashable {
        public var key: String
        public var value: OpenAPIValue

        public init(key: String, value: OpenAPIValue) {
            self.key = key
            self.value = value
        }
    }

    public private(set) var entries: [Entry]
    private var index: [String: Int]

    public init(_ entries: [Entry] = []) {
        self.entries = []
        self.index = [:]
        self.entries.reserveCapacity(entries.count)
        for entry in entries { self[entry.key] = entry.value }
    }

    public var keys: [String] { entries.map(\.key) }
    public var count: Int { entries.count }
    public var isEmpty: Bool { entries.isEmpty }

    public subscript(key: String) -> OpenAPIValue? {
        get { index[key].map { entries[$0].value } }
        set {
            if let newValue {
                if let at = index[key] {
                    entries[at].value = newValue
                } else {
                    index[key] = entries.count
                    entries.append(Entry(key: key, value: newValue))
                }
            } else if let at = index[key] {
                entries.remove(at: at)
                index = Dictionary(uniqueKeysWithValues: entries.enumerated().map { ($1.key, $0) })
            }
        }
    }

    public func makeIterator() -> IndexingIterator<[Entry]> { entries.makeIterator() }

    public static func == (lhs: OrderedObject, rhs: OrderedObject) -> Bool { lhs.entries == rhs.entries }
    public func hash(into hasher: inout Hasher) { hasher.combine(entries) }
}

enum JSONPointer {
    /// `~1` is `/` and `~0` is `~`, in that order.
    static func unescape(_ token: String) -> String {
        guard token.contains("~") else { return token }
        return token.replacingOccurrences(of: "~1", with: "/").replacingOccurrences(of: "~0", with: "~")
    }

    static func escape(_ key: String) -> String {
        guard key.utf8.contains(where: { $0 == UInt8(ascii: "~") || $0 == UInt8(ascii: "/") }) else { return key }
        return key.replacingOccurrences(of: "~", with: "~0").replacingOccurrences(of: "/", with: "~1")
    }

    static func make(_ keys: [String]) -> String {
        keys.map { "/" + escape($0) }.joined()
    }
}

extension OpenAPIValue {
    /// The value as JSON text: compact, or indented by two spaces.
    public func jsonText(pretty: Bool = false) -> String {
        var out = ""
        write(to: &out, pretty: pretty, indent: 0)
        return out
    }

    private func write(to out: inout String, pretty: Bool, indent: Int) {
        switch self {
        case .null: out += "null"
        case .bool(let bool): out += bool ? "true" : "false"
        case .number(let text): out += text
        case .string(let string): Self.writeString(string, to: &out)
        case .array(let array):
            guard !array.isEmpty else { out += "[]"; return }
            out += "["
            for (offset, element) in array.enumerated() {
                if offset > 0 { out += "," }
                if pretty { out += "\n" + String(repeating: " ", count: indent + 2) }
                element.write(to: &out, pretty: pretty, indent: indent + 2)
            }
            if pretty { out += "\n" + String(repeating: " ", count: indent) }
            out += "]"
        case .object(let object):
            guard !object.isEmpty else { out += "{}"; return }
            out += "{"
            for (offset, entry) in object.entries.enumerated() {
                if offset > 0 { out += "," }
                if pretty { out += "\n" + String(repeating: " ", count: indent + 2) }
                Self.writeString(entry.key, to: &out)
                out += pretty ? ": " : ":"
                entry.value.write(to: &out, pretty: pretty, indent: indent + 2)
            }
            if pretty { out += "\n" + String(repeating: " ", count: indent) }
            out += "}"
        }
    }

    private static func writeString(_ string: String, to out: inout String) {
        out += "\""
        for scalar in string.unicodeScalars {
            switch scalar {
            case "\"": out += "\\\""
            case "\\": out += "\\\\"
            case "\n": out += "\\n"
            case "\r": out += "\\r"
            case "\t": out += "\\t"
            case "\u{08}": out += "\\b"
            case "\u{0C}": out += "\\f"
            default:
                if scalar.value < 0x20 {
                    out += String(format: "\\u%04x", scalar.value)
                } else {
                    out.unicodeScalars.append(scalar)
                }
            }
        }
        out += "\""
    }
}
