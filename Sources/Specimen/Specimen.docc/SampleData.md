# Sample data

Build a value that fits a schema: the same on every call, or new on every call.

## The same value every time

``OpenAPIDocument/sample(_:options:)`` gives the same value for the same schema. Use it for snapshot tests and for answers that shouldn't change between runs.

```swift
let schema = route.operation.responses[0].content[0].schema!
let order = document.sample(schema, options: OpenAPISampleOptions(pathParameters: route.pathParameters))
print(order.jsonText(pretty: true))
```

It takes, in order: `const`, the schema's `example`, its first `examples`, its `default`, the first of its `enum`. Otherwise it builds a value from the type: a string by its `format` (`user@example.com`, `2026-01-15T09:30:00Z`) or the property's name, `0` moved inside `minimum` and `maximum`, `true`, one item per array (or `minItems`), every property of an object.

A string with a `pattern` keeps that value when it fits, and is otherwise built from the pattern: `^[A-Z]{2}[0-9]{4}$` gives `AA0000`. Patterns that use lookarounds, backreferences, `\b`, `\p{…}` or flags keep the usual value. An object with `minProperties` gets keys made from its `patternProperties`, then `property1`, `property2`… when `additionalProperties` allows them.

`allOf` is merged, `oneOf` and `anyOf` take their first alternative, and a discriminator property gets the name that picks it. A schema that contains itself stops at its second level.

## New values every time

``OpenAPIDocument/randomSample(_:options:using:)`` gives new values on every call, from a random number generator you pass. Numbers fall inside their bounds, arrays have one to five items, `enum`, `oneOf` and `anyOf` pick at random. In an object that looks like a person, `name`, `email` and `username` go together.

```swift
var generator = SystemRandomNumberGenerator()
let order = document.randomSample(schema, using: &generator)
```

To get the same values again, in a test or a demo, pass a generator with a seed. The standard library has none; this one is short and gives the same numbers on every platform:

```swift
/// SplitMix64: the same numbers for the same seed.
struct SeededGenerator: RandomNumberGenerator {
    var state: UInt64

    init(seed: UInt64) { state = seed }

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

var seeded = SeededGenerator(seed: 42)
let first = document.randomSample(schema, using: &seeded)
```

## Options

``OpenAPISampleOptions`` sets:

- ``OpenAPISampleOptions/direction``: a response (the default) leaves out `writeOnly` properties, a request body leaves out `readOnly` ones. Pass `.request` to build a request body.
- ``OpenAPISampleOptions/pathParameters``: a top-level property with a parameter's name takes its value, turned into the property's type. `id` takes the one parameter left whose name ends in `id`, such as `petId`.
- ``OpenAPISampleOptions/maxDepth`` and ``OpenAPISampleOptions/maxValues``: deeper or later objects and arrays come out empty, so a large schema can't grow without end.
- ``OpenAPISampleOptions/sharedTime``: an ``OpenAPISampleTime`` that the `pattern` checks of many samples share, such as all those of one file. Once it runs out, strings take their usual value; ``OpenAPISampleTime/ranOut`` says whether that happened, and ``OpenAPISampleTime/end()`` stops the checks at once, as when a task is cancelled.

```swift
let body = document.sample(schema, options: OpenAPISampleOptions(direction: .request))
```

## Not yet

Sample data doesn't follow `propertyNames` or `dependentSchemas`.
