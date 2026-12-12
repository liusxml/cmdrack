// swift-tools-version: 6.2
import PackageDescription

let strictSettings: [SwiftSetting] = [
    .enableUpcomingFeature("InternalImportsByDefault"),
    .enableUpcomingFeature("MemberImportVisibility"),
    .strictMemorySafety(),
    .treatAllWarnings(as: .error),
]

let package = Package(
    name: "CmdRackKit",
    defaultLocalization: "en",
    platforms: [
        .macOS(.v26)
    ],
    products: [
        .library(name: "RackCore", targets: ["RackCore"]),
        .executable(name: "cmdrack", targets: ["cmdrack"]),
    ],
    dependencies: [
        .package(url: "https://github.com/swiftlang/swift-subprocess.git", from: "1.0.3"),
        .package(url: "https://github.com/groue/GRDB.swift.git", from: "7.12.1"),
        .package(url: "https://github.com/apple/swift-argument-parser.git", from: "1.8.2"),
        .package(url: "https://github.com/modelcontextprotocol/swift-sdk.git", from: "1.0.0-rc.1"),
    ],
    targets: [
        .target(
            name: "RackCore",
            dependencies: [
                .product(name: "Subprocess", package: "swift-subprocess"),
                .product(name: "GRDB", package: "GRDB.swift"),
            ],
            resources: [
                .process("Resources")
            ],
            swiftSettings: strictSettings
        ),
        .executableTarget(
            name: "cmdrack",
            dependencies: [
                "RackCore",
                .product(name: "ArgumentParser", package: "swift-argument-parser"),
                .product(name: "MCP", package: "swift-sdk"),
            ],
            swiftSettings: strictSettings
        ),
        .testTarget(
            name: "RackCoreTests",
            dependencies: [
                "RackCore",
                .product(name: "GRDB", package: "GRDB.swift"),
            ],
            resources: [
                .copy("Fixtures")
            ],
            swiftSettings: strictSettings
        ),
        .testTarget(
            name: "CmdRackCLITests",
            dependencies: ["RackCore"],
            swiftSettings: strictSettings
        ),
    ]
)
