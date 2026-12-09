# ``Specimen``

Read OpenAPI and Swagger files, find the operation a request is for, build sample data from the schemas, and check requests against the file.

## Overview

Specimen reads OpenAPI 3.0, 3.1 and 3.2 files, and Swagger 2.0 ones in OpenAPI 3.0 form. It is made for mock servers, test tools and API clients. It needs only Foundation and Yams, and runs on macOS, iOS and Linux.

The four steps, in the order a mock server takes them:

1. **Read** the file once with ``OpenAPIDocument/read(contentsOf:options:)``.
2. **Route** each request to its operation with ``OpenAPIRouter``.
3. **Check** the request against the operation with ``OpenAPIDocument/check(_:for:limit:)``.
4. **Answer** with the file's example, or with data built from the schema by ``OpenAPIDocument/sample(_:options:)``.

Start with <doc:GettingStarted>.

## Topics

### Essentials

- <doc:GettingStarted>
- ``OpenAPIDocument``
- ``OpenAPIRouter``

### Reading a file

- <doc:ReadingDocuments>
- ``OpenAPIReadOptions``
- ``OpenAPIError``
- ``OpenAPIIssue``
- ``OpenAPIFile``
- ``OpenAPISchemaDialect``

### What a document holds

- ``OpenAPIOperation``
- ``OpenAPIParameter``
- ``OpenAPIRequestBody``
- ``OpenAPIResponse``
- ``OpenAPIHeader``
- ``OpenAPIMediaType``
- ``OpenAPIEncoding``
- ``OpenAPIExample``
- ``OpenAPIServer``
- ``OpenAPISecurityScheme``
- ``OpenAPISecurityRequirement``

### Values and schemas

- ``OpenAPIValue``
- ``OrderedObject``
- ``OpenAPISchema``
- ``OpenAPIPlace``

### Sample data

- <doc:SampleData>
- ``OpenAPISampleOptions``
- ``OpenAPISampleTime``

### Checking requests

- <doc:CheckingRequests>
- ``OpenAPIRequest``
- ``OpenAPIViolation``
- ``OpenAPIDocument/unmetSecurity(_:for:)``
