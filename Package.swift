// swift-tools-version: 6.2
import PackageDescription

// Specimen reads OpenAPI 3.0, 3.1 and 3.2 files, and Swagger 2.0 ones in
// 3.0 form, keeping their order, and follows their references, also across
// files. It builds sample data from their schemas, the same every time or
// new on every call. Foundation and Yams only, messages in English, so it
// builds on Linux too.
let package = Package(
    name: "Specimen",
    platforms: [.macOS(.v13), .iOS(.v16)],
    products: [
        .library(name: "Specimen", targets: ["Specimen"]),
    ],
    dependencies: [
        // MIT. Tested with 6.2.2 and with 6.3.0, the latest stable on 3/12/2026.
        .package(url: "https://github.com/jpsim/Yams.git", from: "6.2.2"),
    ],
    targets: [
        .target(name: "Specimen", dependencies: [.product(name: "Yams", package: "Yams")]),
        .testTarget(name: "SpecimenTests", dependencies: ["Specimen"], resources: [.copy("Fixtures")]),
    ]
)
