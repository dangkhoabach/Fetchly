import Foundation
import GRDB
import Testing
@testable import FetchlyCore

/// Google Drive and Mega themselves, asked only with
/// `RUN_SHARE_LINK_LIVE_TESTS=1`. The links are public files that gdown,
/// mega.py and MEGAcmd keep online for their own tests.
private let liveTestsEnabled = ProcessInfo.processInfo.environment["RUN_SHARE_LINK_LIVE_TESTS"] == "1"

@Suite(.serialized, .enabled(if: liveTestsEnabled))
struct ShareLinkLiveTests {
    private static let driveFolder = "https://drive.google.com/drive/folders/15uNXeRBIhVvZJIhL4yTw4IsStMhUaaxl"
    private static let megaFile = "https://mega.nz/#!hYVmXKqL!r0d0-WRnFwulR_shhuEDwrY1Vo103-am1MyUy8oV6Ps"
    private static let megaFolder = "https://mega.nz/folder/bxomFKwL#3V1dUJFzL98t1GqXX29IXg"

    private let outputDir = FileManager.default.temporaryDirectory
        .appendingPathComponent("fetchly-share-\(UUID().uuidString)", isDirectory: true)

    private func file(_ link: String) async throws -> FileLinkInfo {
        let kind = await LinkResolver.resolve(link, userAgent: "Fetchly/test (Macintosh; macOS)", timeout: .seconds(30))
        guard case .file(let info) = kind else {
            Issue.record("expected a file for \(link), got \(kind)")
            throw CancellationError()
        }
        return info
    }

    /// Downloads the link with the HTTP engine and gives the finished file.
    private func download(_ link: FileLinkInfo) async throws -> URL {
        let repo = try DownloadRepository(dbQueue: AppDatabase(inMemory: DatabaseQueue()).dbQueue)
        let request = StartDownloadRequest(
            url: link.url, title: link.fileName, formatSelector: "", outputDir: outputDir.path, outputFormat: "", fileName: link.fileName
        )
        let id = try repo.insertQueued(request: request, kind: .http, engine: "http")
        var settings = HTTPTransfer.Settings()
        settings.userAgent = "Fetchly/test (Macintosh; macOS)"
        settings.connections = 4
        settings.minimumSplit = 128 << 10
        let engine = HTTPEngine(store: repo, settings: settings)
        try await engine.start(DownloadJob(id: id, request: request, workDir: outputDir))
        for await event in engine.events {
            switch event {
            case .progress: continue
            case .completed(_, let path): return URL(fileURLWithPath: path)
            default:
                Issue.record("expected completion of \(link.url), got \(event)")
                throw CancellationError()
            }
        }
        throw CancellationError()
    }

    @Test func aDriveFileIsFoundBehindItsSharePageAndDownloads() async throws {
        defer { try? FileManager.default.removeItem(at: outputDir) }
        let link = "https://drive.google.com/file/d/1cKSdgtWrPgvEsBGmjWALOH33taGyVXKb/view?usp=sharing"
        let info = try await file(link)
        #expect(info.url == link, "the download keeps the share link")
        #expect(info.fileName == "spam.txt" && info.size == 5 && info.canResume)

        let saved = try await download(info)
        #expect(saved.lastPathComponent == "spam.txt")
        #expect(try Data(contentsOf: saved).count == 5)
    }

    /// Too large for Google's virus scan: its page asks before it sends the file.
    @Test func aLargeDriveFileSkipsTheVirusScanQuestion() async throws {
        let info = try await file("https://drive.google.com/uc?id=1l_5RK28JRL19wpT22B-DY9We3TVXnnQQ")
        #expect(info.fileName == "fcn8s_from_caffe.npz" && info.size == 498_881_336 && info.canResume)
        // The address of the question page, as copied from the browser.
        let page = try await file("https://drive.usercontent.google.com/download?id=1l_5RK28JRL19wpT22B-DY9We3TVXnnQQ")
        #expect(page.fileName == "fcn8s_from_caffe.npz" && page.size == 498_881_336 && page.canResume)
    }

    @Test func aGoogleDocDownloadsAsAWordFile() async throws {
        defer { try? FileManager.default.removeItem(at: outputDir) }
        let info = try await file("https://docs.google.com/document/d/1TFYNzuZJTgNGzGmjraZ58ZVOh9_YoKeBnU-opWgXQL4/edit")
        #expect(info.fileName == "gdown.docx")

        let saved = try await download(info)
        // A .docx is a zip.
        #expect(try Data(contentsOf: saved).prefix(2) == Data("PK".utf8))
    }

    @Test func aDriveFolderListsItsFilesWithTheirFolders() async throws {
        let first = try await file(Self.driveFolder)
        let files = [first] + first.otherFiles
        #expect(files.count > 100)
        #expect(files.contains { $0.fileName == "spam.txt" && $0.folder == "gdown" })
        #expect(files.contains { $0.fileName == "gdown.docx" && $0.url.contains("docs.google.com/document/") })
        #expect(files.contains { $0.folder?.hasPrefix("gdown/files_100") == true })
        #expect(files.allSatisfy { $0.folder?.hasPrefix("gdown") == true })
    }

    @Test func aMegaFileIsNamedAndDecrypted() async throws {
        defer { try? FileManager.default.removeItem(at: outputDir) }
        let info = try await file(Self.megaFile)
        #expect(info.url == Self.megaFile)
        #expect(info.fileName == "ment4.png" && info.size == 16097)

        let saved = try await download(info)
        let data = try Data(contentsOf: saved)
        #expect(data.count == 16097)
        #expect(data.prefix(8) == Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]), "a PNG once decrypted")
    }

    @Test func aMegaFolderListsItsFilesAndOneDownloads() async throws {
        defer { try? FileManager.default.removeItem(at: outputDir) }
        let info = try await file(Self.megaFolder)
        #expect(info.fileName == "1280px-01_mega_logo.svg.png" && info.size == 26566 && info.folder == "images")
        #expect(info.url.hasPrefix(Self.megaFolder + "/file/"))
        #expect(info.otherFiles.isEmpty)

        let data = try Data(contentsOf: try await download(info))
        #expect(data.count == 26566)
        #expect(data.prefix(8) == Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]))
    }

    /// Large enough for several connections, each decrypting its own part.
    @Test func aMegaFileInPartsDecryptsToTheWholeFile() async throws {
        defer { try? FileManager.default.removeItem(at: outputDir) }
        let info = try await file("https://mega.nz/folder/D0w0nYiY#egvjqP5R-anbBdsJg8QRVg")
        #expect(info.fileName == "Bienvenido a MEGA.pdf" && info.size == 1_058_615 && info.folder == "pdfs")

        let data = try Data(contentsOf: try await download(info))
        #expect(data.count == 1_058_615)
        #expect(data.prefix(5) == Data("%PDF-".utf8))
        #expect(String(decoding: data.suffix(16), as: UTF8.self).contains("%%EOF"))
    }

    @Test func aMegaFileThatWasRemovedSaysSo() async {
        let kind = await LinkResolver.resolve(
            "https://mega.nz/file/utYjgSTQ#OM4U3V5v_W4N5edSo0wolg1D5H0fwSrLD3oLnLuS9pc", userAgent: "Fetchly/test (Macintosh; macOS)"
        )
        #expect(kind == .unavailable("Mega no longer has this file or folder."))
    }
}
