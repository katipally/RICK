// swift-tools-version: 6.2
import PackageDescription
let package = Package(
    name: "RickKit",
    defaultLocalization: "en",
    platforms: [.macOS("27.0")],
    products: [.library(name: "RCore", targets: ["RCore"]), .library(name: "RHome", targets: ["RHome"]), .library(name: "RChat", targets: ["RChat"]), .library(name: "RComputer", targets: ["RComputer"]), .library(name: "RMCP", targets: ["RMCP"]), .library(name: "RStore", targets: ["RStore"]), .library(name: "RTools", targets: ["RTools"]), .library(name: "RModels", targets: ["RModels"]), .library(name: "REngine", targets: ["REngine"]), .library(name: "RCLI", targets: ["RCLI"]), .library(name: "RAgents", targets: ["RAgents"]), .library(name: "RMeetings", targets: ["RMeetings"]), .library(name: "RSources", targets: ["RSources"]), .library(name: "RApps", targets: ["RApps"])],
    dependencies: [
        .package(url: "https://github.com/groue/GRDB.swift.git", from: "7.0.0")
    ],
    targets: [
        .target(name: "RHome"),
        .target(name: "RCore", dependencies: ["RHome"], resources: [.process("Localizable.xcstrings")]),
        .target(name: "RChat", dependencies: ["RHome", "RCore"], resources: [.process("Localizable.xcstrings")]),
        .target(name: "RMCP", dependencies: ["RHome", "RCore", "RChat"], resources: [.process("Localizable.xcstrings")]),
        .target(name: "RComputer", dependencies: ["RHome", "RCore", "RChat", "RMCP"], resources: [.process("Localizable.xcstrings")]),
        .target(name: "RTools", dependencies: ["RHome", "RChat", "RComputer", "RMCP"]),
        .target(name: "RModels", dependencies: ["RHome", "RChat", "RTools"], resources: [.process("Localizable.xcstrings")]),
        .target(name: "RStore", dependencies: ["RHome", "RChat", .product(name: "GRDB", package: "GRDB.swift")], resources: [.process("Localizable.xcstrings")]),
        .target(name: "RAgents", dependencies: ["RHome", "RCore", "RChat"]),
        .target(name: "RMeetings", dependencies: ["RHome", .product(name: "GRDB", package: "GRDB.swift")]),
        .target(name: "RSources", dependencies: ["RHome", .product(name: "GRDB", package: "GRDB.swift")]),
        .target(name: "RApps", dependencies: ["RHome", "RCore", "RTools", "RComputer"]),
        .target(name: "REngine",dependencies: ["RHome", "RChat", "RCore", "RStore", "RTools", "RAgents", "RMCP"]),
        .target(name: "RCLI", dependencies: ["REngine", "RHome", "RChat", "RAgents", "RTools", "RMCP"]),
        .testTarget(name: "RHomeTests", dependencies: ["RHome"]),
        .testTarget(name: "RCoreTests", dependencies: ["RCore"]),
        .testTarget(name: "RChatTests", dependencies: ["RChat", "RCore", "RHome", "RStore"]),
        .testTarget(name: "RComputerTests", dependencies: ["RComputer", "RChat", "RMCP", "RHome", "RStore"], resources: [.copy("Sources")]),
        .testTarget(name: "RMCPTests", dependencies: ["RMCP", "RChat", "RHome"], resources: [.copy("examples")]),
        .testTarget(name: "RToolsTests", dependencies: ["RTools", "RChat", "RHome", "RComputer", "RMCP"]),
        .testTarget(name: "RModelsTests", dependencies: ["RModels", "RChat", "RCore", "RHome", "RTools", "RComputer", "RMCP", "RApps"], resources: [.copy("evals")]),
        .testTarget(name: "RStoreTests", dependencies: ["RStore", "RChat", "RMCP"]),
        .testTarget(name: "RMeetingsTests", dependencies: ["RMeetings", "RHome"]),
        .testTarget(name: "RSourcesTests", dependencies: ["RSources", "RHome"]),
        .testTarget(name: "RAppsTests", dependencies: ["RApps", "RTools", "RHome", "RChat", "RComputer"]),
        .testTarget(name: "RAgentsTests", dependencies: ["RAgents", "RChat", "RHome"]),
        .testTarget(name: "REngineTests", dependencies: ["REngine", "RCLI", "RChat", "RCore", "RHome", "RStore", "RTools", "RAgents", "RMCP"])
    ]
)
