// swift-tools-version:5.9
//
// Kovlet for Swift. Published to https://github.com/kovlethq/kovlet-swift
// from the Kovlet monorepo (bindings/swift). Do not edit in kovlet-swift:
// change bindings/swift/Package.swift.template and republish.
//
// native-v0.2.0 and e34ab509c46ba30a4bc8142ea91188d3ab9f1c84e1df818558bca9ee7abd917f are filled in when publishing (see
// docs/NATIVE_PACKAGES.md, "Swift: Publishing"). The checksum is the output of
// `swift package compute-checksum KovletFFIC.xcframework.zip`.

import PackageDescription

let package = Package(
    name: "Kovlet",
    platforms: [.iOS(.v15), .macOS(.v12)],
    products: [
        .library(name: "Kovlet", targets: ["Kovlet"]),
    ],
    targets: [
        .binaryTarget(
            name: "KovletFFIC",
            url: "https://github.com/kovlethq/kovlet-swift/releases/download/native-v0.2.0/KovletFFIC.xcframework.zip",
            checksum: "e34ab509c46ba30a4bc8142ea91188d3ab9f1c84e1df818558bca9ee7abd917f"
        ),
        .target(
            name: "KovletFFI",
            dependencies: ["KovletFFIC"],
            path: "Sources/KovletFFI",
            linkerSettings: [
                .linkedLibrary("sqlite3"),
                .linkedFramework("Security"),
            ]
        ),
        .target(name: "Kovlet", dependencies: ["KovletFFI"], path: "Sources/Kovlet"),
    ]
)
