// swift-tools-version: 6.2

import PackageDescription

let package = Package(
    name: "swift-filelock",
    platforms: [
        .macOS(.v13),
        .iOS(.v16),
        .tvOS(.v16),
        .watchOS(.v9),
        .visionOS(.v1),
    ],
    products: [
        .library(name: "FileLock", targets: ["FileLock"])
    ],
    targets: [
        .target(name: "FileLock"),
        .testTarget(name: "FileLockTests", dependencies: ["FileLock"]),
    ]
)
