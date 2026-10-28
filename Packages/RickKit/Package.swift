// swift-tools-version: 6.2
import PackageDescription
let package = Package(
    name: "RickKit",
    platforms: [.macOS("27.0")],
    products: [.library(name: "RHome", targets: ["RHome"]), .library(name: "RChat", targets: ["RChat"]), .library(name: "RStore", targets: ["RStore"])],
    dependencies: [.package(url: "https://github.com/groue/GRDB.swift.git", from: "7.0.0")],
    targets: [
        .target(name: "RHome"),
        .target(name: "RChat", dependencies: ["RHome"]),
        .target(name: "RStore", dependencies: ["RHome", "RChat", .product(name: "GRDB", package: "GRDB.swift")]),
        .testTarget(name: "RHomeTests", dependencies: ["RHome"]),
        .testTarget(name: "RChatTests", dependencies: ["RChat", "RHome"]),
        .testTarget(name: "RStoreTests", dependencies: ["RStore", "RChat"])
    ]
)
