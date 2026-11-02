// swift-tools-version: 6.2
import PackageDescription
let package = Package(
    name: "RickKit",
    platforms: [.macOS("27.0"), .iOS("27.0")],
    products: [.library(name: "RCore", targets: ["RCore"]), .library(name: "RLink", targets: ["RLink"]), .library(name: "RHome", targets: ["RHome"]), .library(name: "RChat", targets: ["RChat"]), .library(name: "RStore", targets: ["RStore"]), .library(name: "RTools", targets: ["RTools"]), .library(name: "RModels", targets: ["RModels"]), .library(name: "REngine", targets: ["REngine"]), .library(name: "RCLI", targets: ["RCLI"]), .library(name: "RAgents", targets: ["RAgents"])],
    dependencies: [
        .package(url: "https://github.com/groue/GRDB.swift.git", from: "7.0.0"),
        .package(path: "../../Vendor/mlx-swift-lm"),
        .package(url: "https://github.com/ml-explore/mlx-swift", .upToNextMinor(from: "0.32.3")),
        .package(url: "https://github.com/huggingface/swift-transformers.git", .upToNextMinor(from: "1.3.5"))
    ],
    targets: [
        .target(name: "RHome"),
        .target(name: "RCore", dependencies: ["RHome"]),
        .target(name: "RLink", dependencies: ["RCore"]),
        .target(name: "RChat", dependencies: ["RHome", "RCore"]),
        .target(name: "RTools", dependencies: ["RHome", "RChat", .product(name: "GRDB", package: "GRDB.swift")]),
        .target(name: "RModels", dependencies: [
            "RHome", "RChat", "RTools",
            .product(name: "MLXLLM", package: "mlx-swift-lm"),
            .product(name: "MLXVLM", package: "mlx-swift-lm"),
            .product(name: "MLXLMCommon", package: "mlx-swift-lm"),
            .product(name: "MLXFoundationModels", package: "mlx-swift-lm"),
            .product(name: "Tokenizers", package: "swift-transformers")
        ]),
        .target(name: "RStore", dependencies: ["RHome", "RChat", .product(name: "GRDB", package: "GRDB.swift")]),
        .target(name: "RAgents", dependencies: ["RHome", "RChat"]),
        .target(name: "REngine", dependencies: ["RHome", "RChat", "RCore", "RLink", "RStore", "RTools", "RAgents"]),
        .target(name: "RCLI", dependencies: ["REngine", "RHome", "RChat", "RAgents"]),
        .testTarget(name: "RHomeTests", dependencies: ["RHome"]),
        .testTarget(name: "RCoreTests", dependencies: ["RCore"]),
        .testTarget(name: "RLinkTests", dependencies: ["RLink", "RCore"]),
        .testTarget(name: "RChatTests", dependencies: ["RChat", "RHome", "RStore"]),
        .testTarget(name: "RToolsTests", dependencies: ["RTools", "RChat", "RHome"]),
        .testTarget(name: "RModelsTests", dependencies: ["RModels", "RChat", "RHome", "RTools", .product(name: "MLX", package: "mlx-swift")]),
        .testTarget(name: "RStoreTests", dependencies: ["RStore", "RChat"]),
        .testTarget(name: "RAgentsTests", dependencies: ["RAgents", "RChat", "RHome"]),
        .testTarget(name: "REngineTests", dependencies: ["REngine", "RCLI", "RChat", "RCore", "RLink", "RHome", "RStore", "RTools", "RAgents"])
    ]
)
