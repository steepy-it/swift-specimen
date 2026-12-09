import Foundation

/// Finds the operation a request is for, from its method and path.
///
/// Paths under a server's path are tried first, then the path alone. Fixed
/// segments win over variables from the left; between equals, the file's
/// order wins. A trailing slash is ignored, and paths are case-sensitive.
public struct OpenAPIRouter: Sendable {
    /// An operation found for a request.
    public struct Route: Sendable {
        public let operation: OpenAPIOperation
        /// By name, percent-decoded.
        public let pathParameters: [String: String]
        /// The server path the request came under, or empty.
        public let basePath: String
    }

    /// What `route(method:path:)` found.
    public enum Result: Sendable {
        case found(Route)
        /// The path is known, for other methods.
        case methodNotAllowed(allowed: [String])
        case notFound
    }

    private struct Candidate: Sendable {
        let operation: Int
        let basePath: String
        let segments: [Segment]
    }

    private let operations: [OpenAPIOperation]
    private let withBase: [Candidate]
    private let bare: [Candidate]

    /// Prepares the routes of every operation of `document`.
    public init(_ document: OpenAPIDocument) {
        operations = document.operations
        var withBase: [Candidate] = []
        var bare: [Candidate] = []
        for (index, operation) in document.operations.enumerated() {
            let path = Self.segments(Self.split(operation.path))
            var bases: [String] = []
            for server in operation.servers where !bases.contains(server.basePath) { bases.append(server.basePath) }
            if bases.isEmpty { bases = [""] }
            for base in bases {
                withBase.append(Candidate(operation: index, basePath: base, segments: Self.split(base).map { .literal($0) } + path))
            }
            bare.append(Candidate(operation: index, basePath: "", segments: path))
        }
        self.withBase = withBase
        self.bare = bare
    }

    /// The operation for `method` and `path`. The path is the request's,
    /// without the query, as sent: percent-encoded.
    public func route(method: String, path: String) -> Result {
        let request = Self.split(path).map { $0.removingPercentEncoding ?? $0 }
        var spent = 0
        let first = route(method: method, request: request, in: withBase, spent: &spent)
        if case .notFound = first { return route(method: method, request: request, in: bare, spent: &spent) }
        return first
    }

    /// Backtracking over a long segment costs n² for two variables, n⁴ for four:
    /// a path that needs more steps doesn't match. Each path has its own budget,
    /// so a costly one doesn't hide the paths after it.
    static let matchBudget = 100_000
    /// All the paths of one request share this many steps. Past it, a path
    /// still gets steps in line with the request's length: enough for one
    /// variable in each segment, not for backtracking.
    static let requestBudget = 400_000

    private func route(method: String, request: [String], in candidates: [Candidate], spent: inout Int) -> Result {
        let linear = request.reduce(8) { $0 + 2 * ($1.count + 2) }
        var best: (score: [Int], route: Route)?
        var allowed: [String] = []
        for candidate in candidates where candidate.segments.count == request.count {
            let given = max(min(Self.matchBudget, Self.requestBudget - spent), linear)
            var budget = given
            defer { spent += given - max(budget, 0) }
            guard let (score, values) = Self.match(candidate.segments, request, budget: &budget) else { continue }
            let operation = operations[candidate.operation]
            guard operation.method == method else {
                if !allowed.contains(operation.method) { allowed.append(operation.method) }
                continue
            }
            if let current = best, !Self.beats(score, current.score) { continue }
            best = (score, Route(operation: operation, pathParameters: values, basePath: candidate.basePath))
        }
        if let best { return .found(best.route) }
        return allowed.isEmpty ? .notFound : .methodNotAllowed(allowed: allowed)
    }

    /// Higher wins, compared from the left; equal means the earlier stays.
    private static func beats(_ score: [Int], _ other: [Int]) -> Bool {
        for (a, b) in zip(score, other) where a != b { return a > b }
        return false
    }

    // MARK: Templates

    private enum Part: Sendable {
        case text(String)
        case variable(String)
    }

    private enum Segment: Sendable {
        case literal(String)
        case template([Part])
    }

    static func split(_ path: String) -> [String] {
        var parts = path.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        if parts.first == "" { parts.removeFirst() }
        if parts.count > 1, parts.last == "" { parts.removeLast() }
        if parts == [""] { parts = [] }
        return parts
    }

    private static func segments(_ parts: [String]) -> [Segment] {
        parts.map { part in
            guard part.contains("{") else { return .literal(part) }
            var pieces: [Part] = []
            var rest = Substring(part)
            while let open = rest.firstIndex(of: "{"), let close = rest[open...].firstIndex(of: "}") {
                if open > rest.startIndex { pieces.append(.text(String(rest[..<open]))) }
                pieces.append(.variable(String(rest[rest.index(after: open)..<close])))
                rest = rest[rest.index(after: close)...]
            }
            if !rest.isEmpty { pieces.append(.text(String(rest))) }
            return .template(pieces)
        }
    }

    /// Per segment: 2 fixed, 1 part fixed, 0 a whole variable.
    private static func match(_ segments: [Segment], _ request: [String], budget: inout Int) -> (score: [Int], values: [String: String])? {
        var score: [Int] = []
        var values: [String: String] = [:]
        for (segment, actual) in zip(segments, request) {
            switch segment {
            case .literal(let literal):
                guard literal == actual else { return nil }
                score.append(2)
            case .template(let parts):
                guard let found = match(parts[...], Substring(actual), budget: &budget) else { return nil }
                values.merge(found) { first, _ in first }
                score.append(parts.count == 1 ? 0 : 1)
            }
        }
        return (score, values)
    }

    /// Variables take at least one character; the first way that fits wins,
    /// each variable taking as little as it can.
    private static func match(_ parts: ArraySlice<Part>, _ text: Substring, budget: inout Int) -> [String: String]? {
        budget -= 1
        guard budget > 0 else { return nil }
        guard let part = parts.first else { return text.isEmpty ? [:] : nil }
        switch part {
        case .text(let fixed):
            guard text.hasPrefix(fixed) else { return nil }
            return match(parts.dropFirst(), text.dropFirst(fixed.count), budget: &budget)
        case .variable(let name):
            guard !text.isEmpty else { return nil }
            if parts.count == 1 { return [name: String(text)] }
            var end = text.index(after: text.startIndex)
            while true {
                if var rest = match(parts.dropFirst(), text[end...], budget: &budget) {
                    rest[name] = String(text[..<end])
                    return rest
                }
                guard end < text.endIndex else { return nil }
                end = text.index(after: end)
            }
        }
    }
}
