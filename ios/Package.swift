// swift-tools-version:5.9
// Copyright 2026 KeyExchange
// SPDX-License-Identifier: Apache-2.0

import PackageDescription

let package = Package(
    name: "AntigravityKit",
    platforms: [.iOS(.v17), .macOS(.v14)],
    products: [
        // Protocol types, the bridge client, and the transcript model.
        .library(name: "AntigravityKit", targets: ["AntigravityKit"]),
        // The app's state: connection, sessions, and agent requests.
        .library(name: "AntigravityAppCore", targets: ["AntigravityAppCore"]),
    ],
    targets: [
        .target(
            name: "AntigravityKit",
            path: "Sources/AntigravityKit",
            swiftSettings: [.enableExperimentalFeature("StrictConcurrency")]
        ),
        .target(
            name: "AntigravityAppCore",
            dependencies: ["AntigravityKit"],
            path: "Sources/AntigravityAppCore",
            swiftSettings: [.enableExperimentalFeature("StrictConcurrency")]
        ),
        .testTarget(
            name: "AntigravityKitTests",
            dependencies: ["AntigravityKit"],
            path: "Tests/AntigravityKitTests"
        ),
        .testTarget(
            name: "AntigravityAppCoreTests",
            dependencies: ["AntigravityAppCore", "AntigravityKit"],
            path: "Tests/AntigravityAppCoreTests"
        ),
    ]
)
