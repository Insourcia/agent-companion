// swift-tools-version:6.0
import PackageDescription

let package = Package(
    name: "AgentCompanion",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "agcod", targets: ["agcod"]),
        .executable(name: "agco", targets: ["agco"]),
        .executable(name: "AgtApp", targets: ["AgtApp"]),
    ],
    dependencies: [
        .package(url: "https://github.com/groue/GRDB.swift.git", from: "7.0.0"),
        .package(url: "https://github.com/apple/swift-argument-parser.git", from: "1.5.0"),
        // App updates (EdDSA-signed feed): binary framework, embedded by scripts/build-app.sh.
        .package(url: "https://github.com/sparkle-project/Sparkle.git", from: "2.10.1"),
    ],
    targets: [
        .target(name: "AgtCore", dependencies: [.product(name: "GRDB", package: "GRDB.swift")]),
        .target(name: "AgtIngest", dependencies: ["AgtCore", .product(name: "GRDB", package: "GRDB.swift")]),
        .target(name: "AgtLive", dependencies: ["AgtCore", .product(name: "GRDB", package: "GRDB.swift")]),
        .target(name: "AgtLifecycle", dependencies: ["AgtCore", "AgtLive", .product(name: "GRDB", package: "GRDB.swift")]),
        .target(name: "AgtLLM", dependencies: ["AgtCore", .product(name: "GRDB", package: "GRDB.swift")],
                resources: ["journal", "title", "retrospective", "report", "cleanup", "duplicates", "export", "search", "search_ranking"].map {
                    .embedInCode("Resources/prompts/\($0).md")
                }),
        .target(name: "AgtBus", dependencies: ["AgtCore", .product(name: "GRDB", package: "GRDB.swift")]),
        .target(name: "AgtQuota", dependencies: ["AgtCore", .product(name: "GRDB", package: "GRDB.swift")]),
        .target(name: "AgtTools", dependencies: ["AgtCore", .product(name: "GRDB", package: "GRDB.swift")]),
        .target(name: "AgtMCPBridge", dependencies: ["AgtCore"]),
        .target(name: "AgtDest", dependencies: ["AgtCore", "AgtLLM", .product(name: "GRDB", package: "GRDB.swift")]),
        .target(name: "AgtInterop", dependencies: ["AgtCore"]),
        // The weekly recap's image (SwiftUI): kept out of `agco`, which runs in every hook and stays light.
        .target(name: "AgtRecapImage", dependencies: ["AgtCore"]),
        .executableTarget(name: "agcod", dependencies: ["AgtCore", "AgtInterop", "AgtIngest", "AgtLive", "AgtLifecycle", "AgtLLM", "AgtBus", "AgtQuota", "AgtDest", "AgtTools", "AgtMCPBridge", .product(name: "GRDB", package: "GRDB.swift")]),
        .executableTarget(name: "agco", dependencies: [
            "AgtCore", "AgtLive", "AgtLifecycle", "AgtLLM", "AgtQuota", "AgtMCPBridge", "AgtTools", .product(name: "GRDB", package: "GRDB.swift"),
            .product(name: "ArgumentParser", package: "swift-argument-parser"),
        ]),
        .executableTarget(name: "AgtApp", dependencies: ["AgtCore", "AgtLLM", "AgtQuota", "AgtRecapImage", .product(name: "GRDB", package: "GRDB.swift"),
                                                         .product(name: "Sparkle", package: "Sparkle")]),
        .testTarget(name: "AgtCoreTests", dependencies: ["AgtCore"]),
        .testTarget(name: "AgtIngestTests", dependencies: ["AgtCore", "AgtIngest"]),
        .testTarget(name: "AgtLLMTests", dependencies: ["AgtCore", "AgtLLM", "AgtIngest", .product(name: "GRDB", package: "GRDB.swift")]),
        .testTarget(name: "AgtToolsTests", dependencies: ["AgtCore", "AgtTools", "AgtQuota", .product(name: "GRDB", package: "GRDB.swift")]),
        .testTarget(name: "AgtDestTests", dependencies: ["AgtCore", "AgtDest", "AgtLLM", "AgtIngest", .product(name: "GRDB", package: "GRDB.swift")]),
        .testTarget(name: "AgtQuotaTests", dependencies: ["AgtCore", "AgtQuota", .product(name: "GRDB", package: "GRDB.swift")]),
        .testTarget(name: "AgtMCPBridgeTests", dependencies: ["AgtCore", "AgtMCPBridge"], exclude: ["fake_mcp_server.py"]),
        .testTarget(name: "AgtBusTests", dependencies: ["AgtCore", "AgtBus", .product(name: "GRDB", package: "GRDB.swift")]),
        .testTarget(name: "AgtInteropTests", dependencies: ["AgtCore", "AgtInterop"]),
        .testTarget(name: "AgtRecapImageTests", dependencies: ["AgtCore", "AgtRecapImage"]),
        .testTarget(name: "AgtLiveTests", dependencies: ["AgtCore", "AgtLive"]),
        .testTarget(name: "agcoTests", dependencies: ["agco", "AgtCore", .product(name: "ArgumentParser", package: "swift-argument-parser")]),
        .testTarget(name: "AgtLifecycleTests", dependencies: ["AgtCore", "AgtLive", "AgtLifecycle", "AgtIngest", .product(name: "GRDB", package: "GRDB.swift")]),
    ],
    swiftLanguageModes: [.v5]
)
