// swift-tools-version:5.9
//
// Kovlet for Swift. Published to https://github.com/kovlethq/kovlet-swift
// from the Kovlet monorepo (bindings/swift). Do not edit in kovlet-swift:
// change bindings/swift/Package.swift.template and republish.
//
// native-v0.1.0 and ece6e8f89594c59144dc1eee8cd02c48b38b28573d08fef0e0b5ad7ee6241573 are filled in when publishing (see
// bindings/swift/README.md, "Publishing"). The checksum is the output of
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
            url: "https://github.com/kovlethq/kovlet-swift/releases/download/native-v0.1.0/KovletFFIC.xcframework.zip",
            checksum: "ece6e8f89594c59144dc1eee8cd02c48b38b28573d08fef0e0b5ad7ee6241573"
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
