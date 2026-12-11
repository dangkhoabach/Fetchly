import CryptoKit
import Foundation

struct GithubRelease: Decodable {
    let tagName: String
    enum CodingKeys: String, CodingKey { case tagName = "tag_name" }
}

enum YtdlpUpdaterError: Error, Equatable {
    case checksumMissing
    case checksumMismatch
    case unpackFailed
}

/// Checks GitHub for a newer yt-dlp release than the one currently in use
/// and, if found, downloads it into the app data dir — independent of this
/// app's own release cycle.
///
/// It installs yt-dlp's folder build (`yt-dlp_macos.zip`) when the release
/// has one: the single-file build unpacks itself on every start, and macOS
/// checks the unpacked libraries each time, about 5 seconds per run against
/// 0.2 for the folder build. `bin/yt-dlp` is then a link into
/// `bin/yt-dlp-<version>/`, swapped in one step, so the path the app runs
/// never changes and a running yt-dlp keeps its own folder until the next
/// launch removes it.
public struct YtdlpUpdater: Sendable {
    let ytdlpURL: URL
    let binDirectory: URL

    static let folderAsset = "yt-dlp_macos.zip"
    static let fileAsset = "yt-dlp_macos"
    /// The executable inside the folder build.
    static let folderExecutable = "yt-dlp_macos"

    public init(ytdlpURL: URL, binDirectory: URL) {
        self.ytdlpURL = ytdlpURL
        self.binDirectory = binDirectory
    }

    private var binPath: URL { binDirectory.appendingPathComponent("yt-dlp") }

    /// Returns the new version string when it just updated, or `nil` when
    /// the version stays (already up to date, or only moved to the folder
    /// build of the same version).
    public func updateIfNeeded(urlSession: URLSession = .shared) async throws -> String? {
        removeUnusedFolders()
        let currentVersion = try await YtdlpClient.run(ytdlpURL, ["--version"])
            .stdout.trimmingCharacters(in: .whitespacesAndNewlines)

        let releaseURL = URL(string: "https://api.github.com/repos/yt-dlp/yt-dlp/releases/latest")!
        let (releaseData, _) = try await urlSession.data(from: releaseURL)
        let release = try JSONDecoder().decode(GithubRelease.self, from: releaseData)

        let newVersion = release.tagName != currentVersion
        guard newVersion || installedFolder() == nil else { return nil }

        let base = "https://github.com/yt-dlp/yt-dlp/releases/download/\(release.tagName)/"
        let (checksumsData, _) = try await urlSession.data(from: URL(string: base + "SHA2-256SUMS")!)
        let checksums = String(decoding: checksumsData, as: UTF8.self)

        try FileManager.default.createDirectory(at: binDirectory, withIntermediateDirectories: true)
        if let expected = Self.checksum(of: Self.folderAsset, in: checksums) {
            try await installFolder(
                from: URL(string: base + Self.folderAsset)!, sha256: expected, tag: release.tagName, urlSession: urlSession
            )
        } else if newVersion, let expected = Self.checksum(of: Self.fileAsset, in: checksums) {
            // A release without the folder build: the single file, as before.
            try await installFile(from: URL(string: base + Self.fileAsset)!, sha256: expected, urlSession: urlSession)
        } else if newVersion {
            throw YtdlpUpdaterError.checksumMissing
        }
        return newVersion ? release.tagName : nil
    }

    // MARK: - Installing

    private func installFolder(from url: URL, sha256 expected: String, tag: String, urlSession: URLSession) async throws {
        let zip = try await download(url, sha256: expected, urlSession: urlSession)
        defer { try? FileManager.default.removeItem(at: zip) }

        let staging = binDirectory.appendingPathComponent(".yt-dlp-unpack-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: staging) }
        do {
            _ = try await YtdlpClient.run(
                URL(fileURLWithPath: "/usr/bin/ditto"), ["-x", "-k", zip.path, staging.path], timeout: .seconds(120)
            )
        } catch {
            throw YtdlpUpdaterError.unpackFailed
        }
        guard FileManager.default.isExecutableFile(atPath: staging.appendingPathComponent(Self.folderExecutable).path) else {
            throw YtdlpUpdaterError.unpackFailed
        }

        let name = "yt-dlp-\(tag)"
        let folder = binDirectory.appendingPathComponent(name, isDirectory: true)
        // Left by an install that stopped before the link moved; nothing runs from it.
        if installedFolder() != name { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.moveItem(at: staging, to: folder)

        let link = binDirectory.appendingPathComponent("yt-dlp.tmp-\(UUID().uuidString)")
        try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: "\(name)/\(Self.folderExecutable)")
        try swapIn(link)
    }

    private func installFile(from url: URL, sha256 expected: String, urlSession: URLSession) async throws {
        let file = try await download(url, sha256: expected, urlSession: urlSession)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path)
        try swapIn(file)
    }

    /// Downloads into the bin folder and checks the SHA-256 before anything
    /// is used.
    private func download(_ url: URL, sha256 expected: String, urlSession: URLSession) async throws -> URL {
        let (temporary, _) = try await urlSession.download(from: url)
        let destination = binDirectory.appendingPathComponent("yt-dlp.download-\(UUID().uuidString)")
        try FileManager.default.moveItem(at: temporary, to: destination)
        guard try Self.sha256(of: destination) == expected else {
            try? FileManager.default.removeItem(at: destination)
            throw YtdlpUpdaterError.checksumMismatch
        }
        return destination
    }

    /// Puts `item` at `bin/yt-dlp` in one step: rename(2) replaces a file or
    /// a link atomically, so nothing ever finds the path missing.
    private func swapIn(_ item: URL) throws {
        guard rename(item.path, binPath.path) == 0 else {
            let code = POSIXErrorCode(rawValue: errno) ?? .EIO
            try? FileManager.default.removeItem(at: item)
            throw POSIXError(code)
        }
    }

    // MARK: - The folder build on disk

    /// The `yt-dlp-<version>` folder `bin/yt-dlp` links into, if it does.
    func installedFolder() -> String? {
        guard let destination = try? FileManager.default.destinationOfSymbolicLink(atPath: binPath.path) else { return nil }
        let parts = destination.split(separator: "/")
        guard parts.count == 2, parts[1] == Self.folderExecutable, parts[0].hasPrefix("yt-dlp-"),
              FileManager.default.isExecutableFile(atPath: binPath.path)
        else { return nil }
        return String(parts[0])
    }

    /// Folder builds no longer linked, and leftovers of stopped installs.
    /// Runs before anything of this launch has started yt-dlp from them.
    private func removeUnusedFolders() {
        let current = installedFolder()
        let names = (try? FileManager.default.contentsOfDirectory(atPath: binDirectory.path)) ?? []
        let leftovers = ["yt-dlp-", ".yt-dlp-unpack-", "yt-dlp.tmp-", "yt-dlp.download-"]
        for name in names where name != current && leftovers.contains(where: { name.hasPrefix($0) }) {
            try? FileManager.default.removeItem(at: binDirectory.appendingPathComponent(name))
        }
    }

    // MARK: - Checksums

    /// The hash on the line for exactly `asset` ("<hash>  <name>").
    static func checksum(of asset: String, in sums: String) -> String? {
        for line in sums.split(whereSeparator: \.isNewline) {
            let fields = line.split(separator: " ")
            if fields.count == 2, fields[1] == asset || fields[1] == "*" + asset {
                return fields[0].lowercased()
            }
        }
        return nil
    }

    static func sha256(of file: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        var hasher = SHA256()
        while let chunk = try handle.read(upToCount: 1 << 20), !chunk.isEmpty {
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}
