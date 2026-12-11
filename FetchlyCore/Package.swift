// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "FetchlyCore",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "FetchlyCore", targets: ["FetchlyCore"])
    ],
    dependencies: [
        .package(url: "https://github.com/groue/GRDB.swift.git", from: "7.0.0")
    ],
    targets: [
        .target(name: "FetchlyCore", dependencies: [.product(name: "GRDB", package: "GRDB.swift")]),
        .testTarget(name: "FetchlyCoreTests", dependencies: ["FetchlyCore"]),
    ]
)
