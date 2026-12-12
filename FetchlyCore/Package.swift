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
        // libtorrent behind a C header, built by scripts/build-libtorrent.sh.
        .binaryTarget(name: "CLibtorrentShim", path: "Binaries/CLibtorrentShim.xcframework"),
        .target(
            name: "FetchlyCore",
            dependencies: [.product(name: "GRDB", package: "GRDB.swift"), "CLibtorrentShim"]
        ),
        .testTarget(name: "FetchlyCoreTests", dependencies: ["FetchlyCore"]),
    ]
)
