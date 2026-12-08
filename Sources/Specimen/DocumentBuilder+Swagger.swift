import Foundation

/// Swagger 2.0 in OpenAPI 3.0 form. Where the 2.0 spec is silent, this follows
/// swagger2openapi: a body with no `consumes` is JSON, and a response with no
/// `produces` is `*/*` unless its `examples` name the types.
extension DocumentBuilder {
    /// Swagger 2.0 has no `trace`.
    static let swaggerMethods = ["get", "put", "post", "delete", "options", "head", "patch"]

    struct SwaggerDefaults {
        var host: String?
        var basePath: String
        var servers: [OpenAPIServer]
        var consumes: [String]
        var produces: [String]
        var security: [OpenAPISecurityRequirement]
    }

    struct SwaggerParameter {
        let name: String
        let location: String
        let value: OpenAPIValue
        let place: OpenAPIPlace
    }

    consuming func buildSwagger() -> OpenAPIDocument {
        let root = files[0].value
        let rootPlace = OpenAPIPlace(file: 0, pointer: "")
        let info = root["info"]
        let host = swaggerHost(root["host"]?.string, at: rootPlace.appending("host"))
        let basePath = root["basePath"]?.string ?? ""
        let defaults = SwaggerDefaults(
            host: host,
            basePath: basePath,
            servers: Self.swaggerServers(host: host, basePath: basePath, schemes: Self.strings(root["schemes"]) ?? []),
            consumes: Self.strings(root["consumes"]) ?? [],
            produces: Self.strings(root["produces"]) ?? [],
            security: root["security"].map { requirements($0) } ?? []
        )
        var operations: [OpenAPIOperation] = []
        if let paths = root["paths"]?.object {
            // Extensions (`x-…`) may sit among the paths and the responses.
            for entry in paths where !entry.key.hasPrefix("x-") {
                operations += swaggerPathOperations(entry.key, entry.value, at: rootPlace.appending("paths", entry.key), defaults: defaults)
            }
        } else if root["paths"] != nil {
            note(rootPlace.appending("paths"), "«paths» should be an object")
        }
        let schemes = swaggerSecuritySchemes(root["securityDefinitions"], at: rootPlace.appending("securityDefinitions"))
        for issue in resolver.issues where noted.insert(issue).inserted { issues.append(issue) }
        return OpenAPIDocument(
            version: "2.0",
            title: info?["title"].flatMap(OpenAPIDocument.text),
            apiVersion: info?["version"].flatMap(OpenAPIDocument.text),
            servers: defaults.servers,
            operations: operations,
            securitySchemes: schemes,
            files: files,
            fileIndex: fileIndex,
            issues: issues
        )
    }

    // MARK: Servers

    private mutating func swaggerHost(_ host: String?, at place: OpenAPIPlace) -> String? {
        guard var host, !host.isEmpty else { return nil }
        if let range = host.range(of: "://") {
            note(place, "«host» should be a name and a port, with no scheme")
            host = String(host[range.upperBound...])
        }
        while host.hasSuffix("/") { host.removeLast() }
        return host.isEmpty ? nil : host
    }

    /// One server per scheme. With no scheme it is `//host/basePath`.
    static func swaggerServers(host: String?, basePath: String, schemes: [String]) -> [OpenAPIServer] {
        var path = basePath
        if !path.isEmpty, !path.hasPrefix("/") { path = "/" + path }
        while path.hasSuffix("/") { path.removeLast() }
        let urls: [String]
        if let host {
            urls = schemes.isEmpty ? ["//" + host + path] : schemes.map { $0 + "://" + host + path }
        } else {
            guard !path.isEmpty else { return [] }
            urls = [path]
        }
        return urls.map { OpenAPIServer(url: $0, resolvedURL: $0, basePath: Self.basePath(of: $0), description: nil) }
    }

    // MARK: Paths and operations

    private mutating func swaggerPathOperations(_ path: String, _ value: OpenAPIValue, at place: OpenAPIPlace,
                                                defaults: SwaggerDefaults) -> [OpenAPIOperation] {
        guard let (item, itemPlace) = resolve(value, at: place) else { return [] }
        guard let object = item.object else {
            note(itemPlace, "a path item should be an object")
            return []
        }
        let pathParameters = swaggerParameters(object["parameters"], at: itemPlace.appending("parameters"))
        var operations: [OpenAPIOperation] = []
        for entry in object where Self.swaggerMethods.contains(entry.key) {
            if let operation = swaggerOperation(entry.key.uppercased(), path: path, entry.value, at: itemPlace.appending(entry.key),
                                                pathParameters: pathParameters, defaults: defaults) {
                operations.append(operation)
            }
        }
        return operations
    }

    private mutating func swaggerParameters(_ value: OpenAPIValue?, at place: OpenAPIPlace) -> [SwaggerParameter] {
        guard let array = value?.array else { return [] }
        return array.enumerated().compactMap { index, element in
            guard let (value, place) = resolve(element, at: place.appending(String(index))) else { return nil }
            guard let name = value["name"]?.string, let location = value["in"]?.string else {
                note(place, "a parameter needs «name» and «in»")
                return nil
            }
            return SwaggerParameter(name: name, location: location, value: value, place: place)
        }
    }

    private mutating func swaggerOperation(_ method: String, path: String, _ value: OpenAPIValue, at place: OpenAPIPlace,
                                           pathParameters: [SwaggerParameter], defaults: SwaggerDefaults) -> OpenAPIOperation? {
        guard let (value, place) = resolve(value, at: place) else { return nil }
        guard let object = value.object else {
            note(place, "an operation should be an object")
            return nil
        }
        var merged = pathParameters
        for parameter in swaggerParameters(object["parameters"], at: place.appending("parameters")) {
            if let index = merged.firstIndex(where: { $0.name == parameter.name && $0.location == parameter.location }) {
                merged[index] = parameter
            } else {
                merged.append(parameter)
            }
        }
        var parameters: [OpenAPIParameter] = []
        var body: SwaggerParameter?
        var form: [SwaggerParameter] = []
        for parameter in merged {
            switch parameter.location {
            case "body":
                if body != nil {
                    note(parameter.place, "an operation has one body parameter at most: this one is left out")
                } else if !form.isEmpty {
                    note(parameter.place, "body and formData parameters can't be used together: this one is left out")
                } else {
                    body = parameter
                }
            case "formData":
                if body != nil {
                    note(parameter.place, "body and formData parameters can't be used together: this one is left out")
                } else {
                    form.append(parameter)
                }
            default:
                parameters.append(Self.swaggerParameter(parameter))
            }
        }
        // An empty list clears the document's.
        let consumes = Self.strings(object["consumes"]) ?? defaults.consumes
        let produces = Self.strings(object["produces"]) ?? defaults.produces
        var requestBody: OpenAPIRequestBody?
        if let body {
            requestBody = swaggerBody(body, consumes: consumes)
        } else if !form.isEmpty {
            requestBody = Self.swaggerForm(form, consumes: consumes)
        }
        var responses: [OpenAPIResponse] = []
        if let map = object["responses"]?.object {
            for entry in map where !entry.key.hasPrefix("x-") {
                if let response = swaggerResponse(entry.key, entry.value, at: place.appending("responses", entry.key), produces: produces) {
                    responses.append(response)
                }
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
            parameters: parameters,
            requestBody: requestBody,
            responses: responses,
            security: object["security"].map { requirements($0) } ?? defaults.security,
            servers: Self.strings(object["schemes"]).map {
                Self.swaggerServers(host: defaults.host, basePath: defaults.basePath, schemes: $0)
            } ?? defaults.servers,
            place: place
        )
    }

    // MARK: Parameters and bodies

    static func swaggerParameter(_ parameter: SwaggerParameter) -> OpenAPIParameter {
        let value = parameter.value
        var style: String?
        var explode: Bool?
        if value["type"]?.string == "array" {
            (style, explode) = Self.style(collectionFormat: value["collectionFormat"]?.string, location: parameter.location)
        }
        // Some files give a parameter a `schema`, as 3.0 does.
        let schema = value["type"] == nil && value["schema"] != nil
            ? OpenAPISchema(value: SwaggerSchema.openAPI30Form(value["schema"]!), place: parameter.place.appending("schema"))
            : OpenAPISchema(value: inlineSchema(value), place: parameter.place)
        return OpenAPIParameter(
            name: parameter.name,
            location: parameter.location,
            required: parameter.location == "path" ? true : (value["required"]?.bool ?? false),
            deprecated: false,
            schema: schema,
            style: style,
            explode: explode,
            content: [],
            example: nil,
            examples: [],
            place: parameter.place
        )
    }

    /// Swagger 2.0's default is `csv`, so an array with no `collectionFormat`
    /// is `a=1,2`, not `a=1&a=2`.
    static func style(collectionFormat: String?, location: String) -> (style: String, explode: Bool) {
        switch collectionFormat ?? "csv" {
        case "multi": ("form", true)
        case "ssv": ("spaceDelimited", false)
        case "pipes": ("pipeDelimited", false)
        case "tsv": ("tabDelimited", false)
        default: (location == "path" || location == "header" ? "simple" : "form", false)
        }
    }

    static let inlineSchemaKeys: Set<String> = [
        "type", "format", "items", "default", "maximum", "exclusiveMaximum", "minimum", "exclusiveMinimum",
        "maxLength", "minLength", "pattern", "maxItems", "minItems", "uniqueItems", "enum", "multipleOf", "x-nullable",
    ]

    /// A form field keeps its `description`, as it becomes a property of the body.
    static func inlineSchema(_ value: OpenAPIValue, keepingDescription: Bool = false) -> OpenAPIValue {
        guard let object = value.object else { return value }
        // 2.0 doesn't allow a `$ref` here, but some files write one.
        if let reference = object["$ref"] { return .object(OrderedObject([.init(key: "$ref", value: reference)])) }
        var schema = OrderedObject()
        for entry in object where inlineSchemaKeys.contains(entry.key) || (keepingDescription && entry.key == "description") {
            schema[entry.key] = entry.key == "items" ? inlineSchema(entry.value) : entry.value
        }
        return SwaggerSchema.openAPI30Form(.object(schema))
    }

    private mutating func swaggerBody(_ parameter: SwaggerParameter, consumes: [String]) -> OpenAPIRequestBody {
        let schema = parameter.value["schema"].map {
            OpenAPISchema(value: SwaggerSchema.openAPI30Form($0), place: parameter.place.appending("schema"))
        }
        if schema == nil { note(parameter.place, "a body parameter needs a «schema»") }
        return OpenAPIRequestBody(
            description: parameter.value["description"]?.string,
            required: parameter.value["required"]?.bool ?? false,
            content: (consumes.isEmpty ? ["application/json"] : consumes).map {
                OpenAPIMediaType(type: $0, schema: schema, itemSchema: nil, example: nil, examples: [], encoding: [], place: parameter.place)
            },
            place: parameter.place
        )
    }

    static func swaggerForm(_ fields: [SwaggerParameter], consumes: [String]) -> OpenAPIRequestBody {
        var properties = OrderedObject()
        var required: [OpenAPIValue] = []
        var encoding: [OpenAPIEncoding] = []
        for field in fields {
            properties[field.name] = inlineSchema(field.value, keepingDescription: true)
            if field.value["required"]?.bool == true { required.append(.string(field.name)) }
            if field.value["type"]?.string == "array" {
                let (style, explode) = style(collectionFormat: field.value["collectionFormat"]?.string, location: field.location)
                encoding.append(OpenAPIEncoding(property: field.name, contentType: nil, style: style, explode: explode))
            }
        }
        var object = OrderedObject([.init(key: "type", value: .string("object")), .init(key: "properties", value: .object(properties))])
        if !required.isEmpty { object["required"] = .array(required) }
        var types = consumes.filter(isForm)
        if types.isEmpty {
            types = [fields.contains { $0.value["type"]?.string == "file" } ? "multipart/form-data" : "application/x-www-form-urlencoded"]
        }
        let place = fields[0].place
        let schema = OpenAPISchema(value: .object(object), place: place)
        return OpenAPIRequestBody(
            description: nil,
            required: !required.isEmpty,
            content: types.map {
                OpenAPIMediaType(type: $0, schema: schema, itemSchema: nil, example: nil, examples: [], encoding: encoding, place: place)
            },
            place: place
        )
    }

    static func isForm(_ type: String) -> Bool {
        let base = type.split(separator: ";").first?.trimmingCharacters(in: .whitespaces).lowercased() ?? ""
        return base == "multipart/form-data" || base == "application/x-www-form-urlencoded"
    }

    // MARK: Responses

    private mutating func swaggerResponse(_ status: String, _ value: OpenAPIValue, at place: OpenAPIPlace,
                                          produces: [String]) -> OpenAPIResponse? {
        guard let (value, place) = resolve(value, at: place) else { return nil }
        let schema = value["schema"].map { OpenAPISchema(value: SwaggerSchema.openAPI30Form($0), place: place.appending("schema")) }
        // `examples` maps media types to an example of the body.
        let examples = value["examples"]?.object ?? OrderedObject()
        var types: [String] = []
        if schema != nil {
            types = !produces.isEmpty ? produces : (examples.isEmpty ? ["*/*"] : examples.keys)
        }
        for type in examples.keys where !types.contains(type) { types.append(type) }
        var headers: [OpenAPIHeader] = []
        for entry in value["headers"]?.object ?? OrderedObject() {
            headers.append(OpenAPIHeader(
                name: entry.key,
                required: false,
                schema: OpenAPISchema(value: Self.inlineSchema(entry.value), place: place.appending("headers", entry.key)),
                example: nil
            ))
        }
        return OpenAPIResponse(
            status: status,
            description: value["description"]?.string,
            content: types.map {
                OpenAPIMediaType(type: $0, schema: schema, itemSchema: nil, example: examples[$0], examples: [], encoding: [], place: place)
            },
            headers: headers,
            place: place
        )
    }

    // MARK: Security

    private mutating func swaggerSecuritySchemes(_ value: OpenAPIValue?, at place: OpenAPIPlace) -> [OpenAPISecurityScheme] {
        guard let map = value?.object else { return [] }
        var schemes: [OpenAPISecurityScheme] = []
        for entry in map {
            guard let (scheme, schemePlace) = resolve(entry.value, at: place.appending(entry.key)) else { continue }
            guard let type = scheme["type"]?.string else {
                note(schemePlace, "a security scheme needs a «type»")
                continue
            }
            schemes.append(type == "basic"
                ? OpenAPISecurityScheme(name: entry.key, type: "http", scheme: "basic", location: nil, parameterName: nil)
                : OpenAPISecurityScheme(name: entry.key, type: type, scheme: nil, location: scheme["in"]?.string, parameterName: scheme["name"]?.string))
        }
        return schemes
    }

    static func strings(_ value: OpenAPIValue?) -> [String]? {
        switch value {
        case .array(let array): array.compactMap(\.string)
        case .string(let string): [string]
        default: nil
        }
    }
}

enum SwaggerSchema {
    /// Changes only this schema's own keywords, not nested ones. `nullable` is
    /// an `x-nullable` written beside the `$ref` that led here, and wins.
    static func openAPI30Form(_ value: OpenAPIValue, nullable: OpenAPIValue? = nil) -> OpenAPIValue {
        guard var object = value.object else { return value }
        if nullable == nil, object["x-nullable"] == nil, object["type"] != .string("file"), object["discriminator"]?.string == nil {
            return value
        }
        var entries: [OrderedObject.Entry] = []
        for entry in object {
            switch entry.key {
            case "x-nullable":
                if object["nullable"] == nil { entries.append(.init(key: "nullable", value: entry.value)) }
            case "type" where entry.value == .string("file"):
                entries.append(.init(key: "type", value: .string("string")))
                if object["format"] == nil { entries.append(.init(key: "format", value: .string("binary"))) }
            case "discriminator":
                if let name = entry.value.string {
                    entries.append(.init(key: "discriminator", value: .object(OrderedObject([.init(key: "propertyName", value: .string(name))]))))
                } else {
                    entries.append(entry)
                }
            default:
                entries.append(entry)
            }
        }
        object = OrderedObject(entries)
        if let nullable { object["nullable"] = nullable }
        return .object(object)
    }
}
