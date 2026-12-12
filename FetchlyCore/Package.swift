// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "FetchlyCore",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "FetchlyCore", targets: ["FetchlyCore"]),
        // libtorrent, for the app's torrent service only: the app itself
        // reaches it through FetchlyCore's ServiceTorrentBackend.
        .library(name: "FetchlyTorrent", targets: ["FetchlyTorrent"]),
    ],
    dependencies: [
        .package(url: "https://github.com/groue/GRDB.swift.git", from: "7.0.0")
    ],
    targets: [
        // libtorrent behind a C header, built by scripts/build-libtorrent.sh.
        .binaryTarget(name: "CLibtorrentShim", path: "Binaries/CLibtorrentShim.xcframework"),
        // What the app and its torrent service share: the torrent types and
        // the requests between them. Small, so the service stays small.
        .target(name: "FetchlyTorrentProtocol"),
        // FTP and FTPS through the libcurl macOS ships.
        .target(name: "CCurlShim", linkerSettings: [.linkedLibrary("curl")]),
        .target(
            name: "FetchlyCore",
            dependencies: [.product(name: "GRDB", package: "GRDB.swift"), "FetchlyTorrentProtocol", "CCurlShim"]
        ),
        .target(name: "FetchlyTorrent", dependencies: ["FetchlyTorrentProtocol", "CLibtorrentShim"]),
        .testTarget(name: "FetchlyCoreTests", dependencies: ["FetchlyCore", "FetchlyTorrent"]),
    ]
)
