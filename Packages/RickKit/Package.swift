// swift-tools-version: 6.2
import PackageDescription
let package = Package(
    name: "RickKit",
    defaultLocalization: "en",
    platforms: [.macOS("27.0")],
    products: [.library(name: "RCore", targets: ["RCore"]), .library(name: "RHome", targets: ["RHome"]), .library(name: "RChat", targets: ["RChat"]), .library(name: "RComputer", targets: ["RComputer"]), .library(name: "RComputerNative", targets: ["RComputerNative"]), .library(name: "RMCP", targets: ["RMCP"]), .library(name: "RStore", targets: ["RStore"]), .library(name: "RTools", targets: ["RTools"]), .library(name: "RModels", targets: ["RModels"]), .library(name: "REngine", targets: ["REngine"]), .library(name: "RCLI", targets: ["RCLI"]), .library(name: "RAgents", targets: ["RAgents"]), .library(name: "RMeetings", targets: ["RMeetings"]), .library(name: "RSources", targets: ["RSources"]), .library(name: "RApps", targets: ["RApps"]), .library(name: "RTelegram", targets: ["RTelegram"]), .library(name: "REngineWire", targets: ["REngineWire"]), .library(name: "RPower", targets: ["RPower"])],
    dependencies: [
        .package(url: "https://github.com/groue/GRDB.swift.git", from: "7.0.0")
    ],
    targets: [
        .target(name: "RHome"),
        .target(name: "RTelegram", dependencies: ["RHome"]),
        .target(name: "REngineWire", dependencies: ["RTelegram"]),
        .target(name: "RPower"),
        .target(name: "RCore", dependencies: ["RHome"], resources: [.process("Localizable.xcstrings")]),
        .target(name: "RChat", dependencies: ["RHome", "RCore", "RTelegram"], resources: [.process("Localizable.xcstrings")]),
        .target(name: "RMCP", dependencies: ["RHome", "RCore", "RChat"], resources: [.process("Localizable.xcstrings")]),
        .target(name: "RComputer", dependencies: ["RHome", "RCore", "RChat", "RMCP"], resources: [.process("Localizable.xcstrings"), .copy("Resources/driver-tools.json")]),
        .target(name: "CRickComputer"),
        .target(name: "RComputerNative", dependencies: ["RComputer", "RChat", "RHome", "CRickComputer"]),
        .target(name: "RTools", dependencies: ["RHome", "RTelegram", "RChat", "RComputer", "RMCP"]),
        .target(name: "RModels", dependencies: ["RHome", "RChat", "RTools"], resources: [.process("Localizable.xcstrings")]),
        .target(name: "RStore", dependencies: ["RHome", "RChat", .product(name: "GRDB", package: "GRDB.swift")], resources: [.process("Localizable.xcstrings")]),
        .target(name: "RAgents", dependencies: ["RHome", "RCore", "RChat"]),
        .target(name: "RMeetings", dependencies: ["RHome", "RStore", .product(name: "GRDB", package: "GRDB.swift")]),
        .target(name: "RSources", dependencies: ["RHome", .product(name: "GRDB", package: "GRDB.swift")]),
        .target(name: "RApps", dependencies: ["RHome", "RCore", "RTools", "RComputer"], resources: [.copy("AppMaps"), .copy("Playbooks")]),
        .target(name: "REngine", dependencies: ["REngineWire", "RPower", "RHome", "RChat", "RCore", "RStore", "RTools", "RAgents", "RMCP"]),
        .target(name: "RCLI", dependencies: ["REngine", "RHome", "RChat", "RAgents", "RTools", "RMCP"]),
        .target(name: "RTestSupport", path: "Tests/RTestSupport"),
        .testTarget(name: "RHomeTests", dependencies: ["RHome"]),
        .testTarget(name: "RCoreTests", dependencies: ["RCore"]),
        .testTarget(name: "RChatTests", dependencies: ["RTestSupport", "RChat", "RCore", "RHome", "RStore"]),
        .testTarget(name: "RComputerTests", dependencies: ["RTestSupport", "RComputer", "RChat", "RMCP", "RHome", "RStore"]),
        .testTarget(name: "RMCPTests", dependencies: ["RTestSupport", "RMCP", "RChat", "RHome"], resources: [.copy("examples")]),
        .testTarget(name: "RToolsTests", dependencies: ["RTestSupport", "RTools", "RChat", "RHome", "RComputer", "RMCP"]),
        .testTarget(name: "RModelsTests", dependencies: ["RTestSupport", "RModels", "RChat", "RCore", "RHome", "RTools", "RComputer", "RMCP", "RApps"], resources: [.copy("evals")]),
        .testTarget(name: "RStoreTests", dependencies: ["RTestSupport", "RStore", "RChat", "RMCP"]),
        .testTarget(name: "RMeetingsTests", dependencies: ["RMeetings", "RHome", "RStore"]),
        .testTarget(name: "RSourcesTests", dependencies: ["RSources", "RHome"]),
        .testTarget(name: "RAppsTests", dependencies: ["RApps", "RTools", "RHome", "RChat", "RComputer"]),
        .testTarget(name: "RAgentsTests", dependencies: ["RTestSupport", "RAgents", "RChat", "RHome"]),
        .executableTarget(name: "RickSoak", dependencies: ["RCLI", "REngine", "RStore", "RChat", "RTools", "RHome"], path: "Stress/RickSoak"),
        .testTarget(name: "RStressTests", dependencies: ["RStore", "RChat", "RCore", "RHome", "RTools", "RMCP", "REngine", "RMeetings", "RSources", "RComputer", "RModels", "RAgents", "RCLI", "RApps", .product(name: "GRDB", package: "GRDB.swift")], path: "Stress/RStressTests"),
        .testTarget(name: "REngineTests", dependencies: ["REngine", "REngineWire", "RPower", "RCLI", "RChat", "RCore", "RHome", "RStore", "RTools", "RAgents", "RMCP"])
    ]
)
