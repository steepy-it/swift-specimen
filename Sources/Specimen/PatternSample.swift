import Foundation

/// A `pattern` read for building text that matches it: literals, `.`, classes, `\d \w \s` and their
/// opposites, groups, `|`, `^ $` and quantifiers. Anything else, such as lookarounds, isn't read.
struct PatternSample: Sendable {
    enum Failure: Error, Equatable {
        case tooLong
        case tooDeep
        /// What wasn't understood, such as `(?=` or `\b`.
        case unsupported(String)
    }

    // Patterns come from files nobody checked, so each cap stops one way to make the work explode.
    static let maxPatternLength = 1_000
    static let maxNesting = 32
    static let maxTextLength = 1_000
    static let maxSteps = 100_000
    /// Counts are clamped here when read, so a huge one can't overflow; past `maxSteps`, it is turned down.
    static let maxCount = maxSteps + 1
    /// No upper bound; lengths saturate here.
    static let infinite = 1 << 30

    fileprivate struct Node: Sendable {
        let kind: Kind
        let minLength: Int
        let maxLength: Int
        /// The repetition counts nested in this node, multiplied: about the work `NSRegularExpression` does to check it.
        let weight: Int
    }

    fileprivate enum Kind: Sendable {
        case character(Choice)
        /// `rest[i]`: the shortest text the items from `i` on can make.
        case sequence([Int], rest: [Int])
        case alternation([Int])
        case repeated(Int, least: Int, most: Int)
        case anchor
    }

    fileprivate struct Choice: Sendable {
        let fixed: Unicode.Scalar
        /// Letters and digits when there are any, else printable ASCII, else all: random text reads well.
        let pool: [ClosedRange<UInt32>]
        let poolSize: Int

        init(_ ranges: [ClosedRange<UInt32>]) {
            let alphanumerics: [ClosedRange<UInt32>] = [0x30...0x39, 0x41...0x5A, 0x61...0x7A]
            let readable = ranges.flatMap { range in alphanumerics.compactMap { Self.overlap(range, $0) } }
            let printable = ranges.compactMap { Self.overlap($0, 0x20...0x7E) }
            pool = !readable.isEmpty ? readable : !printable.isEmpty ? printable : ranges
            poolSize = pool.reduce(0) { $0 + Int($1.upperBound - $1.lowerBound) + 1 }
            fixed = pool.first.flatMap { Unicode.Scalar($0.lowerBound) } ?? "a"
        }

        func random(using generator: inout some RandomNumberGenerator) -> Unicode.Scalar {
            var offset = Int.random(in: 0..<poolSize, using: &generator)
            for range in pool {
                let size = Int(range.upperBound - range.lowerBound) + 1
                if offset < size { return Unicode.Scalar(range.lowerBound + UInt32(offset)) ?? fixed }
                offset -= size
            }
            return fixed
        }

        static func overlap(_ a: ClosedRange<UInt32>, _ b: ClosedRange<UInt32>) -> ClosedRange<UInt32>? {
            let lower = max(a.lowerBound, b.lowerBound)
            let upper = min(a.upperBound, b.upperBound)
            return lower <= upper ? lower...upper : nil
        }
    }

    private let nodes: [Node]
    private let root: Int

    init(_ pattern: String) throws(Failure) {
        guard pattern.utf8.count <= 4 * Self.maxPatternLength else { throw .tooLong }
        let scalars = Array(pattern.unicodeScalars)
        guard scalars.count <= Self.maxPatternLength else { throw .tooLong }
        var parser = Parser(scalars: scalars)
        root = try parser.alternation(depth: 0)
        guard parser.index == scalars.count else { throw .unsupported(")") }
        nodes = parser.nodes
    }

    /// Text that matches, with `minLength` to `maxLength` characters when it can; nil when it can't be made.
    /// Fixed text takes the fewest repetitions and the first alternative that fits; `generator` is used only when `random`.
    func text<G: RandomNumberGenerator>(minLength: Int, maxLength: Int?, random: Bool, using generator: inout G) -> String? {
        let maximum = min(max(maxLength ?? Self.maxTextLength, 0), Self.maxTextLength)
        guard nodes[root].minLength <= maximum else { return nil }
        var writer = Writer(nodes: nodes, minimum: max(minLength, 0), maximum: maximum, random: random, generator: generator)
        let written = writer.write(root, after: 0)
        generator = writer.generator
        guard written, writer.output.count >= minLength else { return nil }
        var text = String.UnicodeScalarView()
        text.append(contentsOf: writer.output)
        return String(text)
    }

    static func plus(_ a: Int, _ b: Int) -> Int {
        let (sum, overflow) = a.addingReportingOverflow(b)
        return overflow ? infinite : min(sum, infinite)
    }

    static func times(_ a: Int, _ b: Int) -> Int {
        let (product, overflow) = a.multipliedReportingOverflow(by: b)
        return overflow ? infinite : min(product, infinite)
    }

    // MARK: Reading

    static let digits: [ClosedRange<UInt32>] = [0x30...0x39]
    static let word: [ClosedRange<UInt32>] = [0x61...0x7A, 0x41...0x5A, 0x30...0x39, 0x5F...0x5F]
    static let space: [ClosedRange<UInt32>] = [0x20...0x20, 0x09...0x0D]
    /// Printable ASCII, letters and digits first so that fixed text reads well.
    static let printable: [ClosedRange<UInt32>] = [0x61...0x7A, 0x41...0x5A, 0x30...0x39, 0x20...0x2F, 0x3A...0x40, 0x5B...0x60, 0x7B...0x7E]

    /// What `.`, `[^…]`, `\D`, `\W` and `\S` allow: printable ASCII outside `excluded`.
    static func printable(excluding excluded: [ClosedRange<UInt32>]) -> [ClosedRange<UInt32>] {
        var ranges: [ClosedRange<UInt32>] = []
        for block in printable {
            for value in block where !excluded.contains(where: { $0.contains(value) }) {
                if let last = ranges.last, last.upperBound + 1 == value {
                    ranges[ranges.count - 1] = last.lowerBound...value
                } else {
                    ranges.append(value...value)
                }
            }
        }
        return ranges
    }

    private struct Parser {
        let scalars: [Unicode.Scalar]
        var index = 0
        var nodes: [Node] = []

        var next: Unicode.Scalar? { index < scalars.count ? scalars[index] : nil }

        mutating func add(_ kind: Kind) -> Int {
            var lengths = (0, 0)
            var weight = 1
            switch kind {
            case .character: lengths = (1, 1)
            case .anchor: break
            case .sequence(let items, _), .alternation(let items):
                weight = items.map { nodes[$0].weight }.max() ?? 1
                if case .sequence = kind {
                    for item in items { lengths = (plus(lengths.0, nodes[item].minLength), plus(lengths.1, nodes[item].maxLength)) }
                } else {
                    lengths = (items.map { nodes[$0].minLength }.min() ?? 0, items.map { nodes[$0].maxLength }.max() ?? 0)
                }
            case .repeated(let item, let least, let most):
                let child = nodes[item]
                let longest = most == infinite ? (child.maxLength == 0 ? 0 : infinite) : times(child.maxLength, most)
                lengths = (times(child.minLength, least), longest)
                weight = times(child.weight, most == infinite ? max(least, 1) : most)
            }
            nodes.append(Node(kind: kind, minLength: lengths.0, maxLength: lengths.1, weight: weight))
            return nodes.count - 1
        }

        mutating func alternation(depth: Int) throws(Failure) -> Int {
            var branches = [try sequence(depth: depth)]
            while next == "|" {
                index += 1
                branches.append(try sequence(depth: depth))
            }
            return branches.count == 1 ? branches[0] : add(.alternation(branches))
        }

        mutating func sequence(depth: Int) throws(Failure) -> Int {
            var items: [Int] = []
            while let scalar = next, scalar != "|", scalar != ")" {
                let item = try atom(depth: depth)
                items.append(try quantified(item))
            }
            if items.count == 1 { return items[0] }
            var rest = Array(repeating: 0, count: items.count + 1)
            for offset in items.indices.reversed() { rest[offset] = plus(rest[offset + 1], nodes[items[offset]].minLength) }
            return add(.sequence(items, rest: rest))
        }

        mutating func atom(depth: Int) throws(Failure) -> Int {
            let scalar = scalars[index]
            index += 1
            switch scalar {
            case "(":
                guard depth < maxNesting else { throw .tooDeep }
                if next == "?" {
                    guard index + 1 < scalars.count, scalars[index + 1] == ":" else {
                        throw .unsupported("(?" + (index + 1 < scalars.count ? String(scalars[index + 1]) : ""))
                    }
                    index += 2
                }
                let inner = try alternation(depth: depth + 1)
                guard next == ")" else { throw .unsupported("(") }
                index += 1
                return inner
            case "[": return add(.character(Choice(try characterClass())))
            case ".": return add(.character(Choice(printable)))
            case "^", "$": return add(.anchor)
            case "\\": return add(.character(Choice(try escape())))
            case "*", "+", "?", "{": throw .unsupported(String(scalar))
            default: return add(.character(Choice([scalar.value...scalar.value])))
            }
        }

        mutating func quantified(_ item: Int) throws(Failure) -> Int {
            let bounds: (least: Int, most: Int)
            switch next {
            case "*": bounds = (0, infinite)
            case "+": bounds = (1, infinite)
            case "?": bounds = (0, 1)
            case "{":
                guard let interval = interval() else { throw .unsupported("{") }
                bounds = interval
            default: return item
            }
            index += 1
            if case .anchor = nodes[item].kind { throw .unsupported("a repeated anchor") }
            // Lazy matches the same texts.
            if next == "?" { index += 1 }
            // Possessive quantifiers can make a pattern fail, and stacked ones would nest without parentheses.
            if let scalar = next, "*+?{".unicodeScalars.contains(scalar) { throw .unsupported("a quantifier after a quantifier") }
            let repeated = add(.repeated(item, least: bounds.least, most: bounds.most))
            // `((a?){1000}){1000}` writes nothing, but checking it would take `NSRegularExpression` hours.
            guard nodes[repeated].weight <= maxSteps else { throw .unsupported("counts that multiply past \(maxSteps)") }
            return repeated
        }

        mutating func interval() -> (least: Int, most: Int)? {
            var position = index + 1
            guard let least = number(at: &position) else { return nil }
            var most = least
            if position < scalars.count, scalars[position] == "," {
                position += 1
                most = number(at: &position) ?? infinite
            }
            guard position < scalars.count, scalars[position] == "}", least <= most else { return nil }
            index = position
            return (least, most)
        }

        func number(at position: inout Int) -> Int? {
            var value: Int?
            while position < scalars.count, ("0"..."9").contains(scalars[position]) {
                value = min((value ?? 0) * 10 + Int(scalars[position].value - 0x30), maxCount)
                position += 1
            }
            return value
        }

        mutating func escape() throws(Failure) -> [ClosedRange<UInt32>] {
            guard let scalar = next else { throw .unsupported("\\") }
            index += 1
            switch scalar {
            case "d": return digits
            case "w": return word
            case "s": return space
            case "D": return printable(excluding: digits)
            case "W": return printable(excluding: word)
            case "S": return printable(excluding: space)
            default:
                let value = try escaped(scalar)
                return [value...value]
            }
        }

        mutating func escaped(_ scalar: Unicode.Scalar) throws(Failure) -> UInt32 {
            switch scalar {
            case "t": return 0x09
            case "n": return 0x0A
            case "f": return 0x0C
            case "r": return 0x0D
            case "x":
                if next == "{" {
                    index += 1
                    return try hex(maxDigits: 6, closing: "}")
                }
                return try hex(maxDigits: 2, closing: nil)
            case "u": return try hex(maxDigits: 4, closing: nil)
            default:
                // A letter or digit after `\` means something (`\b`, `\p`, `\1`); anything else stands for itself.
                guard !("a"..."z").contains(scalar), !("A"..."Z").contains(scalar), !("0"..."9").contains(scalar) else {
                    throw .unsupported("\\" + String(scalar))
                }
                return scalar.value
            }
        }

        mutating func hex(maxDigits: Int, closing: Unicode.Scalar?) throws(Failure) -> UInt32 {
            var value: UInt32 = 0
            var digits = 0
            while digits < maxDigits, let scalar = next, let digit = Int(String(scalar), radix: 16) {
                value = value * 16 + UInt32(digit)
                digits += 1
                index += 1
            }
            if let closing {
                guard digits > 0, next == closing else { throw .unsupported("\\x{") }
                index += 1
            } else if digits != maxDigits {
                throw .unsupported("\\x")
            }
            guard Unicode.Scalar(value) != nil else { throw .unsupported("\\u" + String(value, radix: 16)) }
            return value
        }

        mutating func characterClass() throws(Failure) -> [ClosedRange<UInt32>] {
            var negated = false
            if next == "^" {
                negated = true
                index += 1
            }
            var ranges: [ClosedRange<UInt32>] = []
            var first = true
            while true {
                guard let scalar = next else { throw .unsupported("[") }
                index += 1
                if scalar == "]" {
                    guard !first else { throw .unsupported("[]") }
                    break
                }
                first = false
                // ICU reads `[` and `&&` in a class as sets inside sets.
                if scalar == "[" { throw .unsupported("[[") }
                if scalar == "&", next == "&" { throw .unsupported("&&") }
                guard let low = try member(scalar, into: &ranges) else { continue }
                if next == "-", index + 1 < scalars.count, scalars[index + 1] != "]" {
                    index += 1
                    let end = scalars[index]
                    index += 1
                    var ignored: [ClosedRange<UInt32>] = []
                    guard end != "[", let high = try member(end, into: &ignored), low <= high else { throw .unsupported("[a-z]") }
                    ranges.append(low...high)
                } else {
                    ranges.append(low...low)
                }
            }
            if negated { ranges = printable(excluding: ranges) }
            guard !ranges.isEmpty else { throw .unsupported("an empty class") }
            return ranges
        }

        /// One character of a class; a class escape such as `\d` goes into `ranges` and gives nil.
        mutating func member(_ scalar: Unicode.Scalar, into ranges: inout [ClosedRange<UInt32>]) throws(Failure) -> UInt32? {
            guard scalar == "\\" else { return scalar.value }
            guard let escapedScalar = next else { throw .unsupported("\\") }
            if "dDwWsS".unicodeScalars.contains(escapedScalar) {
                ranges += try escape()
                return nil
            }
            index += 1
            return try escaped(escapedScalar)
        }
    }

    // MARK: Writing

    private struct Writer<G: RandomNumberGenerator> {
        let nodes: [Node]
        let minimum: Int
        let maximum: Int
        let random: Bool
        var generator: G
        var output: [Unicode.Scalar] = []
        var steps = 0

        init(nodes: [Node], minimum: Int, maximum: Int, random: Bool, generator: G) {
            self.nodes = nodes
            self.minimum = minimum
            self.maximum = maximum
            self.random = random
            self.generator = generator
        }

        /// `after`: the shortest text the rest of the pattern will add.
        mutating func write(_ index: Int, after: Int) -> Bool {
            steps += 1
            guard steps <= maxSteps else { return false }
            switch nodes[index].kind {
            case .anchor:
                return true
            case .character(let choice):
                guard output.count < maximum else { return false }
                output.append(random ? choice.random(using: &generator) : choice.fixed)
                return true
            case .sequence(let items, let rest):
                for offset in items.indices {
                    guard write(items[offset], after: plus(after, rest[offset + 1])) else { return false }
                }
                return true
            case .alternation(let branches):
                // The alternatives that fit in what is left, and among them those that can reach `minimum`.
                let fitting = branches.filter { plus(output.count + after, nodes[$0].minLength) <= maximum }
                let reaching = fitting.filter { plus(output.count + after, nodes[$0].maxLength) >= minimum }
                let pool = reaching.isEmpty ? fitting : reaching
                guard let first = pool.first else { return false }
                return write(random ? pool[Int.random(in: 0..<pool.count, using: &generator)] : first, after: after)
            case .repeated(let item, let least, let most):
                let child = nodes[item]
                var wanted = least
                if random { wanted = Int.random(in: least...(most == infinite ? least + 3 : min(most, least + 8)), using: &generator) }
                var count = 0
                while count < most {
                    if count >= least {
                        let short = output.count + after < minimum
                        guard count < wanted || short, child.maxLength > 0, plus(output.count + after, child.minLength) <= maximum else { break }
                    }
                    let before = output.count
                    guard write(item, after: plus(after, times(max(least - count - 1, 0), child.minLength))) else { return false }
                    count += 1
                    // A repetition that wrote nothing matches empty, and so do the ones left.
                    if output.count == before { break }
                }
                return true
            }
        }
    }
}

/// SplitMix64: the same numbers for the same seed on every platform, for fixed keys that must differ.
struct SplitMix64: RandomNumberGenerator {
    var state: UInt64

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}
