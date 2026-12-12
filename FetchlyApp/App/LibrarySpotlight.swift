import CoreSpotlight
import FetchlyCore
import Foundation
import os
import UniformTypeIdentifiers

/// Finished downloads in Spotlight, findable by their title, the site they
/// came from and the file's name. Choosing one opens it in the Library.
/// Follows the database, so a download that finishes, moves or is removed
/// changes the index at once.
@MainActor
enum LibrarySpotlight {
    static let domain = "library"
    private static let prefix = "download-"
    /// What is in the index now, by row id; nil until the first sync.
    private static var indexed: [Int64: Download]?
    private static var observing: Task<Void, Never>?

    static func start() {
        guard observing == nil else { return }
        observing = Task {
            for await list in AppServices.downloadRepo.listUpdates() {
                sync(list)
            }
        }
    }

    /// Also called when the setting changes.
    static func sync(_ list: [Download] = DownloadListStore.shared.all) {
        guard AppSettings.spotlightLibrary() else {
            // Once: what was indexed before goes.
            if indexed != [:] { then { try await $0.deleteSearchableItems(withDomainIdentifiers: [domain]) } }
            indexed = [:]
            return
        }
        var wanted: [Int64: Download] = [:]
        for download in list where download.status == .completed && download.outputPath != nil {
            if let id = download.id { wanted[id] = download }
        }
        guard let known = indexed else {
            // The first time: anything left from before, such as a row
            // removed while the app was closed, goes.
            indexed = wanted
            let items = wanted.values.map(item)
            then { index in
                try await index.deleteSearchableItems(withDomainIdentifiers: [domain])
                try await index.indexSearchableItems(items)
            }
            return
        }
        let changed = wanted.values.filter { known[$0.id ?? 0] != $0 }.map(item)
        let removed = known.keys.filter { wanted[$0] == nil }.map { prefix + "\($0)" }
        indexed = wanted
        guard !changed.isEmpty || !removed.isEmpty else { return }
        then { index in
            if !changed.isEmpty { try await index.indexSearchableItems(changed) }
            if !removed.isEmpty { try await index.deleteSearchableItems(withIdentifiers: removed) }
        }
    }

    private static var last: Task<Void, Never>?
    private static let log = Logger(subsystem: "com.dangkhoabach.dkb-downloader", category: "spotlight")

    /// Changes to the index, one after another in the order asked.
    private static func then(_ change: @escaping @MainActor (CSSearchableIndex) async throws -> Void) {
        let previous = last
        last = Task {
            await previous?.value
            do {
                try await change(CSSearchableIndex.default())
            } catch {
                log.error("Spotlight index change failed: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    /// The row a Spotlight result names, shown in the transfer list.
    static func open(identifier: String) -> Bool {
        guard identifier.hasPrefix(prefix), let id = Int64(identifier.dropFirst(prefix.count)) else { return false }
        let navigation = AppNavigationState.shared
        navigation.selectedSection = .transfers(.all)
        navigation.pendingTransferSelection = id
        WindowPresenter.showMainWindow()
        return true
    }

    private static func item(_ download: Download) -> CSSearchableItem {
        let file = URL(fileURLWithPath: download.outputPath ?? download.outputDir)
        let type = UTType(filenameExtension: file.pathExtension) ?? (file.hasDirectoryPath ? .folder : .data)
        let attributes = CSSearchableItemAttributeSet(contentType: type)
        attributes.title = download.title
        attributes.displayName = download.title
        attributes.contentURL = file
        let site = URL(string: download.url)?.host
        attributes.contentDescription = [site, file.lastPathComponent].compactMap { $0 }.joined(separator: " · ")
        attributes.keywords = [site, file.lastPathComponent, download.url].compactMap { $0 }
        attributes.addedDate = download.completedAt ?? download.createdAt
        attributes.contentModificationDate = download.completedAt
        return CSSearchableItem(
            uniqueIdentifier: prefix + "\(download.id ?? 0)", domainIdentifier: domain, attributeSet: attributes
        )
    }
}
