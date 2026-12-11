import CryptoKit
import Foundation
import Testing
@testable import FetchlyCore

/// Intercepts every request made through the injected `URLSession` so these
/// tests never touch the real network. Routes by whether the URL ends in
/// the GitHub API releases path, an asset name, or the checksums file name.
final class MockURLProtocol: URLProtocol {
    nonisolated(unsafe) static var releaseJSON: Data = Data()
    nonisolated(unsafe) static var assetData: Data = Data()
    nonisolated(unsafe) static var zipData: Data = Data()
    nonisolated(unsafe) static var checksumsData: Data = Data()
    nonisolated(unsafe) static var requested: [String] = []

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let url = request.url!
        Self.requested.append(url.lastPathComponent)
        let data: Data
        if url.path.contains("/releases/latest") {
            data = Self.releaseJSON
        } else if url.lastPathComponent == "SHA2-256SUMS" {
            data = Self.checksumsData
        } else if url.lastPathComponent == "yt-dlp_macos.zip" {
            data = Self.zipData
        } else {
            data = Self.assetData
        }
        let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

private func mockSession() -> URLSession {
    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [MockURLProtocol.self]
    return URLSession(configuration: config)
}

/// A fake `yt-dlp` executable that just prints a fixed version string for
/// `--version`, standing in for the real binary so these tests don't depend
/// on it being installed.
private func fakeYtdlpURL(version: String) throws -> URL {
    let scriptURL = FileManager.default.temporaryDirectory.appendingPathComponent("fake-yt-dlp-\(UUID().uuidString)")
    try "#!/bin/sh\necho \"\(version)\"\n".write(to: scriptURL, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: scriptURL.path)
    return scriptURL
}

private func sha256Hex(_ data: Data) -> String {
    SHA256.hash(data: data).compactMap { String(format: "%02x", $0) }.joined()
}

/// A zip shaped like yt-dlp's folder build: the executable prints
/// `version`, next to an `_internal` folder.
private func folderBuildZip(version: String) throws -> Data {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("fake-onedir-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: root) }
    let content = root.appendingPathComponent("content")
    try FileManager.default.createDirectory(at: content.appendingPathComponent("_internal"), withIntermediateDirectories: true)
    try Data("library".utf8).write(to: content.appendingPathComponent("_internal/Python"))
    let executable = content.appendingPathComponent("yt-dlp_macos")
    try "#!/bin/sh\necho \"\(version)\"\n".write(to: executable, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path)
    let zip = root.appendingPathComponent("yt-dlp_macos.zip")
    let process = try Process.run(URL(fileURLWithPath: "/usr/bin/ditto"), arguments: ["-c", "-k", content.path, zip.path])
    process.waitUntilExit()
    return try Data(contentsOf: zip)
}

// Serialized: every test routes through `MockURLProtocol`'s shared static
// response state, so they can't run concurrently without racing each other.
@Suite(.serialized)
struct YtdlpUpdaterTests {
    private let binDir = FileManager.default.temporaryDirectory.appendingPathComponent("fetchly-bin-\(UUID().uuidString)")
    private var binPath: URL { binDir.appendingPathComponent("yt-dlp") }

    private func release(_ tag: String, zip: Data?, file: Data? = nil, badZipHash: Bool = false) {
        MockURLProtocol.requested = []
        MockURLProtocol.releaseJSON = Data(#"{"tag_name": "\#(tag)"}"#.utf8)
        MockURLProtocol.zipData = zip ?? Data()
        MockURLProtocol.assetData = file ?? Data()
        var sums = ""
        if let zip { sums += "\(badZipHash ? String(repeating: "0", count: 64) : sha256Hex(zip))  yt-dlp_macos.zip\n" }
        if let file { sums += "\(sha256Hex(file))  yt-dlp_macos\n" }
        sums += "\(sha256Hex(Data("other".utf8)))  yt-dlp_linux\n"
        MockURLProtocol.checksumsData = Data(sums.utf8)
    }

    private func linkTarget() -> String? {
        try? FileManager.default.destinationOfSymbolicLink(atPath: binPath.path)
    }

    private func entries() -> Set<String> {
        Set((try? FileManager.default.contentsOfDirectory(atPath: binDir.path)) ?? [])
    }

    private func installedVersion() async throws -> String {
        try await YtdlpClient.run(binPath, ["--version"]).stdout.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    @Test func installsTheFolderBuildBehindALink() async throws {
        defer { try? FileManager.default.removeItem(at: binDir) }
        release("2024.02.02", zip: try folderBuildZip(version: "2024.02.02"), file: Data("single".utf8))

        let updater = YtdlpUpdater(ytdlpURL: try fakeYtdlpURL(version: "2024.01.01"), binDirectory: binDir)
        let result = try await updater.updateIfNeeded(urlSession: mockSession())

        #expect(result == "2024.02.02")
        #expect(linkTarget() == "yt-dlp-2024.02.02/yt-dlp_macos")
        #expect(try await installedVersion() == "2024.02.02")
        #expect(FileManager.default.fileExists(atPath: binDir.appendingPathComponent("yt-dlp-2024.02.02/_internal/Python").path))
        #expect(entries() == ["yt-dlp", "yt-dlp-2024.02.02"], "no download or unpack folder is left")
        #expect(!MockURLProtocol.requested.contains("yt-dlp_macos"), "the single file isn't fetched")
    }

    @Test func returnsNilWhenAlreadyUpToDateWithTheFolderBuild() async throws {
        defer { try? FileManager.default.removeItem(at: binDir) }
        release("2024.02.02", zip: try folderBuildZip(version: "2024.02.02"))
        _ = try await YtdlpUpdater(ytdlpURL: try fakeYtdlpURL(version: "2024.01.01"), binDirectory: binDir)
            .updateIfNeeded(urlSession: mockSession())

        release("2024.02.02", zip: try folderBuildZip(version: "2024.02.02"))
        let result = try await YtdlpUpdater(ytdlpURL: binPath, binDirectory: binDir).updateIfNeeded(urlSession: mockSession())

        #expect(result == nil)
        #expect(MockURLProtocol.requested == ["latest"], "nothing is downloaded")
    }

    @Test func aSingleFileOfTheSameVersionMovesToTheFolderBuild() async throws {
        defer { try? FileManager.default.removeItem(at: binDir) }
        try FileManager.default.createDirectory(at: binDir, withIntermediateDirectories: true)
        try "#!/bin/sh\necho 2024.02.02\n".write(to: binPath, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: binPath.path)
        release("2024.02.02", zip: try folderBuildZip(version: "2024.02.02"))

        let result = try await YtdlpUpdater(ytdlpURL: binPath, binDirectory: binDir).updateIfNeeded(urlSession: mockSession())

        #expect(result == nil, "the version stays, so there's nothing to announce")
        #expect(linkTarget() == "yt-dlp-2024.02.02/yt-dlp_macos")
        #expect(try await installedVersion() == "2024.02.02")
    }

    @Test func theOldFolderGoesAtTheNextLaunch() async throws {
        defer { try? FileManager.default.removeItem(at: binDir) }
        release("2024.02.02", zip: try folderBuildZip(version: "2024.02.02"))
        _ = try await YtdlpUpdater(ytdlpURL: try fakeYtdlpURL(version: "2024.01.01"), binDirectory: binDir)
            .updateIfNeeded(urlSession: mockSession())

        release("2024.03.03", zip: try folderBuildZip(version: "2024.03.03"))
        let result = try await YtdlpUpdater(ytdlpURL: binPath, binDirectory: binDir).updateIfNeeded(urlSession: mockSession())
        #expect(result == "2024.03.03")
        #expect(linkTarget() == "yt-dlp-2024.03.03/yt-dlp_macos")
        #expect(entries().contains("yt-dlp-2024.02.02"), "a yt-dlp still running from it keeps its folder")

        _ = try await YtdlpUpdater(ytdlpURL: binPath, binDirectory: binDir).updateIfNeeded(urlSession: mockSession())
        #expect(entries() == ["yt-dlp", "yt-dlp-2024.03.03"])
    }

    @Test func aReleaseWithoutTheFolderBuildInstallsTheSingleFile() async throws {
        defer { try? FileManager.default.removeItem(at: binDir) }
        let assetData = Data("fake yt-dlp binary contents".utf8)
        release("2024.02.02", zip: nil, file: assetData)

        let updater = YtdlpUpdater(ytdlpURL: try fakeYtdlpURL(version: "2024.01.01"), binDirectory: binDir)
        let result = try await updater.updateIfNeeded(urlSession: mockSession())

        #expect(result == "2024.02.02")
        #expect(linkTarget() == nil)
        #expect(try Data(contentsOf: binPath) == assetData)
        let permissions = try FileManager.default.attributesOfItem(atPath: binPath.path)[.posixPermissions] as? Int
        #expect(permissions == 0o755)
        #expect(entries() == ["yt-dlp"])
    }

    @Test func throwsChecksumMismatchAndDoesNotInstallWhenHashesDiffer() async throws {
        defer { try? FileManager.default.removeItem(at: binDir) }
        release("2024.02.02", zip: try folderBuildZip(version: "2024.02.02"), badZipHash: true)

        let updater = YtdlpUpdater(ytdlpURL: try fakeYtdlpURL(version: "2024.01.01"), binDirectory: binDir)

        await #expect(throws: YtdlpUpdaterError.checksumMismatch) {
            try await updater.updateIfNeeded(urlSession: mockSession())
        }
        #expect(entries().isEmpty, "nothing is installed and nothing is left behind")
    }

    @Test func throwsChecksumMissingWhenSumsFileHasNoMatchingLine() async throws {
        defer { try? FileManager.default.removeItem(at: binDir) }
        release("2024.02.02", zip: nil)

        let updater = YtdlpUpdater(ytdlpURL: try fakeYtdlpURL(version: "2024.01.01"), binDirectory: binDir)

        await #expect(throws: YtdlpUpdaterError.checksumMissing) {
            try await updater.updateIfNeeded(urlSession: mockSession())
        }
    }

    @Test func checksumLinesMatchTheWholeName() {
        let sums = "aa  yt-dlp_macos.zip\nBB  yt-dlp_macos\ncc *yt-dlp_linux\n"
        #expect(YtdlpUpdater.checksum(of: "yt-dlp_macos", in: sums) == "bb")
        #expect(YtdlpUpdater.checksum(of: "yt-dlp_macos.zip", in: sums) == "aa")
        #expect(YtdlpUpdater.checksum(of: "yt-dlp_linux", in: sums) == "cc")
        #expect(YtdlpUpdater.checksum(of: "yt-dlp", in: sums) == nil)
    }
}
