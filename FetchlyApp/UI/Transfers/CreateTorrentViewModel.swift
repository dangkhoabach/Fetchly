import AppKit
import FetchlyCore
import Foundation
import Observation
import os
import UniformTypeIdentifiers

/// Makes a .torrent file of a file or a folder, saves it and, if asked,
/// seeds it from where the files are.
@Observable
@MainActor
final class CreateTorrentViewModel {
    /// A file or a folder, typed or chosen.
    var sourcePath = ""
    var trackersText = ""
    var webSeedsText = ""
    var comment = ""
    var isPrivate = false
    /// Bytes; 0 lets libtorrent pick from the size.
    var pieceSize = 0
    var startSeeding = true
    private(set) var progress: Double?
    var errorMessage: String?
    private let stopRequested = OSAllocatedUnfairLock(initialState: false)

    static let pieceSizes = [0, 64 << 10, 256 << 10, 512 << 10, 1 << 20, 2 << 20, 4 << 20, 8 << 20, 16 << 20]
    static let torrentType = UTType(importedAs: "org.bittorrent.torrent")

    var creating: Bool { progress != nil }

    func chooseSource() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = t("createTorrent.choose")
        if !sourcePath.isEmpty { panel.directoryURL = URL(fileURLWithPath: sourcePath).deletingLastPathComponent() }
        guard panel.runModal() == .OK, let url = panel.url else { return }
        sourcePath = url.path
        errorMessage = nil
    }

    /// Asks where to save the torrent, makes it, then starts seeding when
    /// asked. True once it is saved.
    func create() async -> Bool {
        let sourcePath = (sourcePath.trimmingCharacters(in: .whitespaces) as NSString).expandingTildeInPath
        guard FileManager.default.fileExists(atPath: sourcePath) else {
            errorMessage = t("createTorrent.noSuchSource")
            return false
        }
        let trackers: [TorrentTrackerEntry]
        do {
            trackers = try TrackerList.parse(trackersText).map { TorrentTrackerEntry(url: $0.url, tier: $0.tier) }
        } catch {
            errorMessage = failureText("\(error)")
            return false
        }
        let seeds = webSeedsText.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        if let wrong = seeds.first(where: { !["http", "https"].contains(URL(string: $0)?.scheme?.lowercased()) }) {
            errorMessage = t("createTorrent.badWebSeed", ["address": wrong])
            return false
        }
        let source = URL(fileURLWithPath: sourcePath)
        let panel = NSSavePanel()
        panel.allowedContentTypes = [Self.torrentType]
        panel.nameFieldStringValue = source.lastPathComponent + ".torrent"
        panel.directoryURL = source.deletingLastPathComponent()
        guard panel.runModal() == .OK, let target = panel.url else { return false }

        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? ""
        let note = comment.trimmingCharacters(in: .whitespacesAndNewlines)
        let params = TorrentCreateParams(
            path: sourcePath, trackers: trackers, webSeeds: seeds, comment: note.isEmpty ? nil : note,
            creator: "Fetchly \(version)", isPrivate: isPrivate, pieceSize: pieceSize
        )
        errorMessage = nil
        progress = 0
        stopRequested.withLock { $0 = false }
        defer { progress = nil }
        let backend = AppServices.downloadManager.torrentBackend
        let stop = stopRequested
        let report: @Sendable (Double) -> Void = { [weak self] fraction in
            Task { @MainActor in
                if self?.progress != nil { self?.progress = fraction }
            }
        }
        let made = await Task.detached(priority: .userInitiated) { () -> Result<Data, any Error> in
            Result {
                try backend.createTorrent(params) { fraction in
                    report(fraction)
                    return !stop.withLock { $0 }
                }
            }
        }.value
        let metadata: Data
        switch made {
        case .success(let data):
            metadata = data
        case .failure(TorrentError.cancelled):
            return false
        case .failure(let error):
            errorMessage = t("createTorrent.failed", ["message": failureText("\(error)")])
            return false
        }
        do {
            try metadata.write(to: target, options: .atomic)
        } catch {
            errorMessage = t("createTorrent.failed", ["message": error.localizedDescription])
            return false
        }
        guard startSeeding else { return true }
        do {
            // Added where the files are, libtorrent finds them complete and seeds.
            let offer = try TorrentOffer(metadata: metadata, backend: backend)
            let request = LinkStarter.torrentRequest(offer, outputDir: source.deletingLastPathComponent().path)
            try await AppServices.downloadManager.start(request, kind: .torrent, torrentMetadata: metadata)
        } catch {
            errorMessage = t("createTorrent.seedFailed", ["message": failureText("\(error)")])
            return false
        }
        return true
    }

    func stop() {
        stopRequested.withLock { $0 = true }
    }
}
