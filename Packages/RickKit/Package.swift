// swift-tools-version: 6.2
import PackageDescription
let package = Package(
    name: "RickKit",
    platforms: [.macOS("27.0")],
    products: [.library(name: "RCore", targets: ["RCore"]), .library(name: "RHome", targets: ["RHome"]), .library(name: "RChat", targets: ["RChat"]), .library(name: "RStore", targets: ["RStore"]), .library(name: "RTools", targets: ["RTools"]), .library(name: "RModels", targets: ["RModels"]), .library(name: "REngine", targets: ["REngine"]), .library(name: "RCLI", targets: ["RCLI"]), .library(name: "RAgents", targets: ["RAgents"])],
    dependencies: [
        .package(url: "https://github.com/groue/GRDB.swift.git", from: "7.0.0")
    ],
    targets: [
        .target(name: "RHome"),
        .target(name: "RCore", dependencies: ["RHome"]),
        .target(name: "RChat", dependencies: ["RHome", "RCore"]),
        .target(name: "RTools", dependencies: ["RHome", "RChat"]),
        .target(name: "RModels", dependencies: ["RHome", "RChat", "RTools"]),
        .target(name: "RStore", dependencies: ["RHome", "RChat", .product(name: "GRDB", package: "GRDB.swift")]),
        .target(name: "RAgents", dependencies: ["RHome", "RChat"]),
        .target(name: "REngine", dependencies: ["RHome", "RChat", "RCore", "RStore", "RTools", "RAgents"]),
        .target(name: "RCLI", dependencies: ["REngine", "RHome", "RChat", "RAgents", "RTools"]),
        .testTarget(name: "RHomeTests", dependencies: ["RHome"]),
        .testTarget(name: "RCoreTests", dependencies: ["RCore"]),
        .testTarget(name: "RChatTests", dependencies: ["RChat", "RHome", "RStore"]),
        .testTarget(name: "RToolsTests", dependencies: ["RTools", "RChat", "RHome"]),
        .testTarget(name: "RModelsTests", dependencies: ["RModels", "RChat", "RHome", "RTools"]),
        .testTarget(name: "RStoreTests", dependencies: ["RStore", "RChat"]),
        .testTarget(name: "RAgentsTests", dependencies: ["RAgents", "RChat", "RHome"]),
        .testTarget(name: "REngineTests", dependencies: ["REngine", "RCLI", "RChat", "RCore", "RHome", "RStore", "RTools", "RAgents"])
    ]
)
