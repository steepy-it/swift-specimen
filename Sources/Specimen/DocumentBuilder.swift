import Foundation

struct DocumentBuilder {
    static let methods = ["get", "put", "post", "delete", "options", "head", "patch", "trace", "query"]

    let files: [OpenAPIFile]
    let fileIndex: [String: Int]
    var resolver: ReferenceResolver
    var issues: [OpenAPIIssue]
    var noted: Set<OpenAPIIssue>

    init(files: [OpenAPIFile], fileIndex: [String: Int], issues: [OpenAPIIssue]) {
        self.files = files
        self.fileIndex = fileIndex
        self.resolver = ReferenceResolver(files: files, fileIndex: fileIndex)
        self.issues = issues
        self.noted = Set(issues)
    }

    consuming func build(version: String) -> OpenAPIDocument {
        if version == "2.0" { return buildSwagger() }
        let root = files[0].value
        let rootPlace = OpenAPIPlace(file: 0, pointer: "")
        let info = root["info"]
        let servers = servers(root["servers"], at: rootPlace.appending("servers")) ?? []
        let security = root["security"].map { requirements($0) } ?? []
        var operations: [OpenAPIOperation] = []
        if let paths = root["paths"]?.object {
            // Extensions (`x-…`) may sit among the paths and the responses.
            for entry in paths where !entry.key.hasPrefix("x-") {
                operations += pathOperations(entry.key, entry.value, at: rootPlace.appending("paths", entry.key), servers: servers, security: security)
            }
        } else if root["paths"] != nil {
            note(rootPlace.appending("paths"), "«paths» should be an object")
        }
        let schemes = securitySchemes(root["components"]?["securitySchemes"], at: rootPlace.appending("components", "securitySchemes"))
        for issue in resolver.issues where noted.insert(issue).inserted { issues.append(issue) }
        return OpenAPIDocument(
            version: version,
            title: info?["title"].flatMap(OpenAPIDocument.text),
            apiVersion: info?["version"].flatMap(OpenAPIDocument.text),
            servers: servers,
            operations: operations,
            securitySchemes: schemes,
            files: files,
            fileIndex: fileIndex,
            issues: issues
        )
    }

    mutating func note(_ place: OpenAPIPlace, _ message: String) {
        let issue = OpenAPIIssue(file: files[place.file].url, pointer: place.pointer, message: message)
        if noted.insert(issue).inserted { issues.append(issue) }
    }

    mutating func resolve(_ value: OpenAPIValue, at place: OpenAPIPlace) -> (value: OpenAPIValue, place: OpenAPIPlace)? {
        resolver.resolve(value, at: place)
    }

    // MARK: Paths and operations

    private mutating func pathOperations(_ path: String, _ value: OpenAPIValue, at place: OpenAPIPlace,
                                         servers documentServers: [OpenAPIServer], security: [OpenAPISecurityRequirement]) -> [OpenAPIOperation] {
        guard let (item, itemPlace) = resolve(value, at: place) else { return [] }
        guard let object = item.object else {
            note(itemPlace, "a path item should be an object")
            return []
        }
        let pathServers = servers(object["servers"], at: itemPlace.appending("servers")) ?? documentServers
        let pathParameters = parameters(object["parameters"], at: itemPlace.appending("parameters"))
        var operations: [OpenAPIOperation] = []
        for entry in object where Self.methods.contains(entry.key) {
            if let operation = operation(entry.key.uppercased(), path: path, entry.value, at: itemPlace.appending(entry.key),
                                         pathParameters: pathParameters, servers: pathServers, security: security) {
                operations.append(operation)
            }
        }
        if let additional = object["additionalOperations"]?.object {
            for entry in additional {
                if let operation = operation(entry.key, path: path, entry.value, at: itemPlace.appending("additionalOperations", entry.key),
                                             pathParameters: pathParameters, servers: pathServers, security: security) {
                    operations.append(operation)
                }
            }
        }
        return operations
    }

    private mutating func operation(_ method: String, path: String, _ value: OpenAPIValue, at place: OpenAPIPlace,
                                    pathParameters: [OpenAPIParameter], servers: [OpenAPIServer], security: [OpenAPISecurityRequirement]) -> OpenAPIOperation? {
        guard let (value, place) = resolve(value, at: place) else { return nil }
        guard let object = value.object else {
            note(place, "an operation should be an object")
            return nil
        }
        var merged = pathParameters
        var positions: [String: Int] = [:]
        for (index, parameter) in merged.enumerated() where positions[parameter.location + "\u{0}" + parameter.name] == nil {
            positions[parameter.location + "\u{0}" + parameter.name] = index
        }
        for parameter in parameters(object["parameters"], at: place.appending("parameters")) {
            let key = parameter.location + "\u{0}" + parameter.name
            if let index = positions[key] {
                merged[index] = parameter
            } else {
                positions[key] = merged.count
                merged.append(parameter)
            }
        }
        var responses: [OpenAPIResponse] = []
        if let map = object["responses"]?.object {
            for entry in map where !entry.key.hasPrefix("x-") {
                if let response = response(entry.key, entry.value, at: place.appending("responses", entry.key)) { responses.append(response) }
            }
        }
        return OpenAPIOperation(
            method: method,
            path: path,
            operationID: object["operationId"]?.string,
            summary: object["summary"]?.string,
            description: object["description"]?.string,
            tags: object["tags"]?.array?.compactMap(\.string) ?? [],
            deprecated: object["deprecated"]?.bool ?? false,
            parameters: merged,
            requestBody: object["requestBody"].flatMap { requestBody($0, at: place.appending("requestBody")) },
            responses: responses,
            security: object["security"].map { requirements($0) } ?? security,
            servers: self.servers(object["servers"], at: place.appending("servers")) ?? servers,
            place: place
        )
    }

    private mutating func parameters(_ value: OpenAPIValue?, at place: OpenAPIPlace) -> [OpenAPIParameter] {
        guard let array = value?.array else { return [] }
        return array.enumerated().compactMap { index, element in parameter(element, at: place.appending(String(index))) }
    }

    private mutating func parameter(_ value: OpenAPIValue, at place: OpenAPIPlace) -> OpenAPIParameter? {
        guard let (value, place) = resolve(value, at: place) else { return nil }
        guard let name = value["name"]?.string, let location = value["in"]?.string else {
            note(place, "a parameter needs «name» and «in»")
            return nil
        }
        return OpenAPIParameter(
            name: name,
            location: location,
            required: location == "path" ? true : (value["required"]?.bool ?? false),
            deprecated: value["deprecated"]?.bool ?? false,
            schema: value["schema"].map { OpenAPISchema(value: $0, place: place.appending("schema")) },
            style: value["style"]?.string,
            explode: value["explode"]?.bool,
            content: mediaTypes(value["content"], at: place.appending("content")),
            example: value["example"],
            examples: examples(value["examples"], at: place.appending("examples")),
            place: place
        )
    }

    private mutating func requestBody(_ value: OpenAPIValue, at place: OpenAPIPlace) -> OpenAPIRequestBody? {
        guard let (value, place) = resolve(value, at: place) else { return nil }
        return OpenAPIRequestBody(
            description: value["description"]?.string,
            required: value["required"]?.bool ?? false,
            content: mediaTypes(value["content"], at: place.appending("content")),
            place: place
        )
    }

    private mutating func response(_ status: String, _ value: OpenAPIValue, at place: OpenAPIPlace) -> OpenAPIResponse? {
        guard let (value, place) = resolve(value, at: place) else { return nil }
        var headers: [OpenAPIHeader] = []
        if let map = value["headers"]?.object {
            for entry in map {
                guard let (header, headerPlace) = resolve(entry.value, at: place.appending("headers", entry.key)) else { continue }
                headers.append(OpenAPIHeader(
                    name: entry.key,
                    required: header["required"]?.bool ?? false,
                    schema: header["schema"].map { OpenAPISchema(value: $0, place: headerPlace.appending("schema")) },
                    example: header["example"]
                ))
            }
        }
        return OpenAPIResponse(
            status: status,
            description: value["description"]?.string,
            content: mediaTypes(value["content"], at: place.appending("content")),
            headers: headers,
            place: place
        )
    }

    private mutating func mediaTypes(_ value: OpenAPIValue?, at place: OpenAPIPlace) -> [OpenAPIMediaType] {
        guard let map = value?.object else { return [] }
        var types: [OpenAPIMediaType] = []
        for entry in map {
            guard let (media, mediaPlace) = resolve(entry.value, at: place.appending(entry.key)) else { continue }
            types.append(OpenAPIMediaType(
                type: entry.key,
                schema: media["schema"].map { OpenAPISchema(value: $0, place: mediaPlace.appending("schema")) },
                itemSchema: media["itemSchema"].map { OpenAPISchema(value: $0, place: mediaPlace.appending("itemSchema")) },
                example: media["example"],
                examples: examples(media["examples"], at: mediaPlace.appending("examples")),
                encoding: (media["encoding"]?.object ?? OrderedObject()).map { entry in
                    OpenAPIEncoding(property: entry.key, contentType: entry.value["contentType"]?.string,
                                    style: entry.value["style"]?.string, explode: entry.value["explode"]?.bool)
                },
                place: mediaPlace
            ))
        }
        return types
    }

    private mutating func examples(_ value: OpenAPIValue?, at place: OpenAPIPlace) -> [OpenAPIExample] {
        guard let map = value?.object else { return [] }
        var examples: [OpenAPIExample] = []
        for entry in map {
            guard let (example, examplePlace) = resolve(entry.value, at: place.appending(entry.key)) else { continue }
            examples.append(OpenAPIExample(
                name: entry.key,
                summary: example["summary"]?.string,
                value: exampleValue(example, at: examplePlace),
                serializedValue: example["serializedValue"]?.string,
                externalValue: example["externalValue"]?.string
            ))
        }
        return examples
    }

    /// `dataValue` (3.2), else `value`. A value that is only a `$ref` to another
    /// example is followed, as GitHub's file writes some that way.
    private mutating func exampleValue(_ example: OpenAPIValue, at place: OpenAPIPlace) -> OpenAPIValue? {
        var example = example
        var place = place
        var seen: Set<OpenAPIPlace> = [place]
        while true {
            guard let value = example["dataValue"] ?? example["value"] else { return nil }
            guard let object = value.object, object.count == 1, let reference = object["$ref"]?.string,
                  reference.hasPrefix("#/components/examples/")
            else { return value }
            let target = OpenAPIPlace(file: place.file, pointer: reference.dropFirst().removingPercentEncoding ?? String(reference.dropFirst()))
            guard seen.insert(target).inserted, let found = files[target.file].value.value(at: target.pointer),
                  let (next, nextPlace) = resolve(found, at: target), next.object != nil
            else {
                note(place, "the example's value \(reference) can't be followed")
                return value
            }
            example = next
            place = nextPlace
        }
    }

    // MARK: Servers and security

    /// Nil when there are none here, so the level above counts.
    private mutating func servers(_ value: OpenAPIValue?, at place: OpenAPIPlace) -> [OpenAPIServer]? {
        guard let array = value?.array, !array.isEmpty else { return nil }
        return array.enumerated().compactMap { index, element in
            guard let url = element["url"]?.string else {
                note(place.appending(String(index)), "a server needs a «url»")
                return nil
            }
            var resolved = url
            if let variables = element["variables"]?.object {
                for variable in variables {
                    let value = variable.value["default"].flatMap(OpenAPIDocument.text) ?? ""
                    resolved = resolved.replacingOccurrences(of: "{\(variable.key)}", with: value)
                }
            }
            return OpenAPIServer(url: url, resolvedURL: resolved, basePath: Self.basePath(of: resolved), description: element["description"]?.string)
        }
    }

    static func basePath(of url: String) -> String {
        var path: String
        if let schemeEnd = url.range(of: "://") {
            let afterScheme = url[schemeEnd.upperBound...]
            path = afterScheme.firstIndex(of: "/").map { String(afterScheme[$0...]) } ?? ""
        } else if url.hasPrefix("//") {
            let afterHost = url.dropFirst(2)
            path = afterHost.firstIndex(of: "/").map { String(afterHost[$0...]) } ?? ""
        } else {
            path = url.hasPrefix("/") ? url : "/" + url
        }
        if let end = path.firstIndex(where: { $0 == "?" || $0 == "#" }) { path = String(path[..<end]) }
        while path.hasSuffix("/") { path.removeLast() }
        return path
    }

    func requirements(_ value: OpenAPIValue) -> [OpenAPISecurityRequirement] {
        (value.array ?? []).compactMap { element in
            guard let object = element.object else { return nil }
            return OpenAPISecurityRequirement(entries: object.map { entry in
                OpenAPISecurityRequirement.Entry(scheme: entry.key, scopes: entry.value.array?.compactMap(\.string) ?? [])
            })
        }
    }

    private mutating func securitySchemes(_ value: OpenAPIValue?, at place: OpenAPIPlace) -> [OpenAPISecurityScheme] {
        guard let map = value?.object else { return [] }
        var schemes: [OpenAPISecurityScheme] = []
        for entry in map {
            guard let (scheme, schemePlace) = resolve(entry.value, at: place.appending(entry.key)) else { continue }
            guard let type = scheme["type"]?.string else {
                note(schemePlace, "a security scheme needs a «type»")
                continue
            }
            schemes.append(OpenAPISecurityScheme(
                name: entry.key,
                type: type,
                scheme: scheme["scheme"]?.string,
                location: scheme["in"]?.string,
                parameterName: scheme["name"]?.string
            ))
        }
        return schemes
    }
}
