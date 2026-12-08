import Foundation

extension OpenAPIDocument {
    /// The operation's security requirements when `request` meets none of them; empty when it meets one.
    /// A credential counts when it is there and not empty: its value isn't checked.
    public func unmetSecurity(_ request: OpenAPIRequest, for operation: OpenAPIOperation) -> [OpenAPISecurityRequirement] {
        let requirements = operation.security
        guard !requirements.isEmpty else { return [] }
        var schemes: [String: OpenAPISecurityScheme] = [:]
        for scheme in securitySchemes where schemes[scheme.name] == nil { schemes[scheme.name] = scheme }
        let cookies = RequestChecker.cookies(request)
        // An empty requirement (`security: [{}]`) is always met: credentials are optional.
        for requirement in requirements
        where requirement.entries.allSatisfy({ Self.isMet($0, schemes[$0.scheme], request, cookies) }) {
            return []
        }
        return requirements
    }

    private static func isMet(_ entry: OpenAPISecurityRequirement.Entry, _ scheme: OpenAPISecurityScheme?,
                              _ request: OpenAPIRequest, _ cookies: [OpenAPIRequest.Field]) -> Bool {
        // A scheme the file doesn't describe can't be checked, so it passes.
        guard let scheme else { return true }
        switch scheme.type.lowercased() {
        case "http":
            return hasAuthorization(request, scheme: scheme.scheme ?? "")
        case "apikey":
            guard let name = scheme.parameterName else { return true }
            switch scheme.location?.lowercased() {
            case "header": return !(request.header(name) ?? "").isEmpty
            case "query": return request.query.contains { $0.name == name && !$0.value.isEmpty }
            case "cookie": return cookies.contains { $0.name == name && !$0.value.isEmpty }
            default: return true
            }
        case "oauth2", "openidconnect":
            return hasAuthorization(request, scheme: "bearer")
        default:
            // `mutualTLS` lives below HTTP, where the request can't show it.
            return true
        }
    }

    /// `Authorization: <scheme> <credentials>`, the scheme in any case; any scheme when `scheme` is empty.
    private static func hasAuthorization(_ request: OpenAPIRequest, scheme: String) -> Bool {
        guard let value = request.header("Authorization") else { return false }
        let parts = value.split(separator: " ", maxSplits: 1)
        guard parts.count == 2, !parts[1].trimmingCharacters(in: .whitespaces).isEmpty else { return false }
        return scheme.isEmpty || parts[0].caseInsensitiveCompare(scheme) == .orderedSame
    }
}
