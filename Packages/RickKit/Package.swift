// swift-tools-version: 6.2
import PackageDescription
let package = Package(
    name: "RickKit",
    platforms: [.macOS("27.0")],
    products: [.library(name: "RChat", targets: ["RChat"]), .library(name: "RStore", targets: ["RStore"])],
    dependencies: [.package(url: "https://github.com/groue/GRDB.swift.git", from: "7.0.0")],
    targets: [
        .target(name: "RChat"),
        .target(name: "RStore", dependencies: [.product(name: "GRDB", package: "GRDB.swift")]),
        .testTarget(name: "RChatTests", dependencies: ["RChat"]),
        .testTarget(name: "RStoreTests", dependencies: ["RStore"])
    ]
)
