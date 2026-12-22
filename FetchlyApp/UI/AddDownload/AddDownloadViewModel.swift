import AppKit
import FetchlyCore
import Foundation
import Observation

struct BatchItem: Identifiable {
    enum Status { case pending, working, done, skipped, error }

    let id = UUID()
    var url: String
    var status: Status = .pending
    var message: String?
}

/// The Add sheet's logic. Ports `home-state.tsx` + `pages/Home.tsx`'s logic 1:1 onto
/// `AppServices.ytdlpClient`/`downloadManager` — same field names/flow, no
/// React/Tauri IPC in between since both now live in the same process.
@Observable
@MainActor
final class AddDownloadViewModel {
    var url = ""
    var loading = false
    var info: VideoInfo?
    /// The URL `info`/`selectedFormatId` actually describe — not necessarily
    /// what's in the text field by the time Download is pressed, since the
    /// user can keep editing it after a fetch. Downloading the typed URL with
    /// the previous video's format id would fetch the wrong video (or fail on
    /// a format id that doesn't exist there).
    private var fetchedUrl: String?
    var platform: String?
    var selectedFormatId: String?
    /// The batch tab's switch; a single link has the sound as a choice.
    var audioOnly = false
    /// The folder picked for this video; nil saves it with others of its kind.
    var mediaOutputDir: String?
    /// Whether this video gets its subtitles; starts as Settings says.
    var subtitles = false
    /// Per-download rather than a setting: whether chapters are worth having
    /// as separate files depends on the video in front of you, not on a
    /// standing preference.
    var splitChapters = false
    var starting = false
    var errorMessage: String?
    /// What yt-dlp complained about during the last fetch that still succeeded.
    /// Shown rather than swallowed because this is how a degraded extraction
    /// announces itself — "some formats may be missing" — and without it a
    /// site change looks like the app silently getting worse.
    private(set) var fetchWarnings: [String] = []

    /// A link the server sent as a file: the File card replaces the format list.
    private(set) var fileLink: FileLinkInfo?
    var fileName = ""
    var fileOutputDir = ""
    var fileChecksum = ""
    /// A torrent or magnet link: the Torrent card shows what it holds.
    private(set) var torrent: TorrentOffer?
    var torrentOutputDir = ""
    /// One per file, in the torrent's order: 0 skips it, 4 is normal, 7 high.
    var torrentPriorities: [UInt8] = []
    var torrentSequential = false
    /// What the spinner waits for, when it takes longer than a moment.
    private(set) var loadingNote: String?

    /// The link the card on screen is about. With other text in the field,
    /// Fetch comes back.
    private(set) var foundLink: String?
    var showsFound: Bool {
        foundLink != nil && foundLink == url.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// yt-dlp couldn't read the page; this link can still be fetched as it is.
    private(set) var plainFileOffer: String?
    /// The page the link came from, when the app that sent it said; kept
    /// with the downloaded file.
    private var referrer: String?

    /// An earlier download of the link about to start, and the start that
    /// waits for the user's answer; nil when it can't start again.
    private(set) var duplicate: DownloadRepository.Duplicate?
    private(set) var startAfterDuplicate: (() async -> Void)?

    var batchText = ""
    var batchItems: [BatchItem] = []
    var batchRunning = false

    private let ytdlpClient = AppServices.ytdlpClient
    private let downloadManager = AppServices.downloadManager
    private let urlHistoryRepo = AppServices.urlHistoryRepo

    /// Owned here rather than spawned ad-hoc at each call site so the UI has
    /// something to cancel. Cancelling it kills the yt-dlp process too, not
    /// just the Swift task — see `YtdlpClient.run`.
    private var fetchTask: Task<Void, Never>?

    /// Only recognizes unambiguous, YouTube-only playlist links (a bare
    /// `/playlist?list=...` or `list=` without an accompanying `v=`) —
    /// mirrors `Home.tsx::isPlaylistUrl` exactly, including its reasoning: a
    /// `watch?v=X&list=Y` link's intent is almost always "this one video".
    private func isPlaylistUrl(_ rawUrl: String) -> Bool {
        guard let components = URLComponents(string: rawUrl), let host = components.host?.lowercased() else {
            return false
        }
        guard host == "youtube.com" || host.hasSuffix(".youtube.com") else { return false }
        let items = components.queryItems ?? []
        let hasList = items.contains { $0.name == "list" }
        let hasV = items.contains { $0.name == "v" }
        return hasList && !hasV
    }

    /// The last clipboard value offered, so returning to the app repeatedly
    /// doesn't keep re-filling a field the user deliberately cleared.
    private var lastClipboardSuggestion: String?

    /// Fills the URL field from the clipboard when the app comes forward —
    /// the usual flow is "copy a link in the browser, switch here".
    ///
    /// Deliberately conservative: it never fetches on its own (that stays an
    /// explicit press), never overwrites something already typed, and only
    /// acts on a full http(s) or ftp(s) link, so ordinary copied text
    /// doesn't land in the field.
    func suggestClipboardURL() {
        guard AppSettings.clipboardSuggestions() else { return }
        guard url.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        guard let raw = NSPasteboard.general.string(forType: .string) else { return }

        let candidate = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard candidate != lastClipboardSuggestion,
              let components = URLComponents(string: candidate),
              let scheme = components.scheme?.lowercased(), ["http", "https", "ftp", "ftps"].contains(scheme),
              let host = components.host, !host.isEmpty
        else { return }

        lastClipboardSuggestion = candidate
        url = candidate
    }

    /// Entry point for every "go fetch this" action in the UI. Replaces any
    /// fetch already in flight, so a second Fetch press doesn't leave the
    /// first yt-dlp process running unattended.
    func startFetch(overrideUrl: String? = nil, referrer: String? = nil) {
        self.referrer = referrer
        fetchTask?.cancel()
        fetchTask = Task { [weak self] in
            await self?.fetchInfo(overrideUrl: overrideUrl)
        }
    }

    /// Cancelling the task terminates the child process. `loading` is
    /// cleared here, right away, rather than by the cancelled task's own
    /// `defer`: that task deliberately leaves `loading` alone once cancelled
    /// (see `fetchInfo`), and the spinner should vanish on the click, not
    /// whenever the killed process gets around to exiting.
    func cancelFetch() {
        fetchTask?.cancel()
        fetchTask = nil
        loading = false
    }

    func fetchInfo(overrideUrl: String? = nil) async {
        let trimmed = (overrideUrl ?? url).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        guard isFetchableURL(trimmed) else {
            errorMessage = t("error.invalidUrl")
            return
        }
        errorMessage = nil

        if isPlaylistUrl(trimmed) {
            await expandPlaylist(trimmed)
            return
        }

        loading = true
        info = nil
        fetchedUrl = nil
        foundLink = nil
        mediaOutputDir = nil
        fileLink = nil
        torrent = nil
        loadingNote = nil
        plainFileOffer = nil
        platform = LinkResolver.platform(of: trimmed)
        selectedFormatId = nil
        fetchWarnings = []
        // Only the fetch that is still current may clear `loading`. When
        // `startFetch` replaces this one, the new task has already set
        // `loading = true` by the time this task's killed process exits and
        // this `defer` runs — unconditionally clearing it here would hide
        // the spinner (and re-enable Fetch) while the replacement is still
        // in flight. A cancelled task's flag is cleared by `cancelFetch`
        // instead.
        defer {
            if !Task.isCancelled {
                loading = false
                loadingNote = nil
            }
        }

        // A file goes straight to the File card; a page goes on to yt-dlp.
        switch await LinkResolver.resolve(
            trimmed, userAgent: AppServices.userAgent, credentials: KeychainHTTPCredentials(),
            hostRules: OrganizationStore.shared.hostRules
        ) {
        case .torrent:
            guard !Task.isCancelled else { return }
            await loadTorrent(trimmed)
            return
        case .file(let link):
            guard !Task.isCancelled else { return }
            foundLink = trimmed
            showFileCard(link)
            return
        case .unavailable(let reason):
            guard !Task.isCancelled else { return }
            errorMessage = failureText(reason)
            return
        case .media:
            guard !Task.isCancelled else { return }
        }

        do {
            let fetched = try await ytdlpClient.fetchVideoInfo(
                url: trimmed, cookiesBrowser: AppSettings.cookiesBrowser(), cookiesFile: AppSettings.cookiesFile()
            )
            // Cancelled after the process had already finished: the result is
            // for a URL nobody is waiting on any more.
            guard !Task.isCancelled else { return }
            let result = fetched.info
            info = result
            fetchWarnings = fetched.warnings
            fetchedUrl = trimmed
            try? urlHistoryRepo.upsert(url: trimmed, title: result.title)
            foundLink = trimmed
            subtitles = AppSettings.embedMetadata()
            selectedFormatId = Self.defaultFormatId(for: result)
        } catch {
            // A cancelled fetch surfaces as the killed process's non-zero
            // exit; that's the user's own doing, not something to report.
            guard !Task.isCancelled else { return }
            errorMessage = errorText(for: error, fallbackKey: "home.fetchError")
            if "\(error)".contains("Unsupported URL") { plainFileOffer = trimmed }
        }
    }

    private func showFileCard(_ link: FileLinkInfo) {
        fileLink = link
        fileName = link.fileName
        let organization = OrganizationStore.shared
        fileOutputDir = organization.outputDir(
            for: organization.rules.classify(fileName: link.fileName, url: link.url, contentType: link.contentType)
        )
        fileChecksum = link.checksum ?? ""
        try? urlHistoryRepo.upsert(url: link.url, title: link.fileName)
    }

    /// A magnet link's details come from its peers, which can take a while;
    /// one already in the queue is shown there instead, since libtorrent
    /// holds a torrent only once.
    private func loadTorrent(_ link: String) async {
        if let hash = AppServices.downloadManager.torrentBackend.infoHash(ofMagnet: link),
           let found = try? AppServices.downloadRepo.duplicate(ofTorrent: hash), case .inQueue = found {
            duplicate = found
            startAfterDuplicate = nil
            return
        }
        if link.lowercased().hasPrefix("magnet:") { loadingNote = t("home.torrentFetchingDetails") }
        do {
            let offer = try await LinkStarter.loadTorrent(link)
            guard !Task.isCancelled else { return }
            foundLink = link
            showTorrentCard(offer, link: link)
        } catch {
            guard !Task.isCancelled, !(error is CancellationError) else { return }
            errorMessage = failureText("\(t("home.torrentLoadError")): \(error)")
        }
    }

    private func showTorrentCard(_ offer: TorrentOffer, link: String) {
        torrent = offer
        torrentPriorities = offer.info.files.map { $0.isPad ? 0 : 4 }
        torrentSequential = false
        torrentOutputDir = LinkStarter.torrentDir(offer)
        // A local .torrent file's path isn't worth remembering.
        if !link.lowercased().hasPrefix("file:") { try? urlHistoryRepo.upsert(url: link, title: offer.info.name) }
    }

    /// The bytes of the files that are not skipped.
    var torrentWantedSize: Int64 {
        guard let torrent else { return 0 }
        return zip(torrent.info.files, torrentPriorities).reduce(0) { $0 + ($1.0.isPad || $1.1 == 0 ? 0 : $1.0.size) }
    }

    func downloadTorrent() async {
        guard let offer = torrent else { return }
        guard torrentWantedSize > 0 else {
            errorMessage = t("home.torrentNothingChosen")
            return
        }
        errorMessage = nil
        // Every file at the normal priority needs no list.
        let everything = zip(offer.info.files, torrentPriorities).allSatisfy { $0.isPad || $1 == 4 }
        let request = LinkStarter.torrentRequest(
            offer, outputDir: torrentOutputDir.isEmpty ? nil : torrentOutputDir,
            priorities: everything ? nil : torrentPriorities, sequential: torrentSequential, referrer: referrer
        )
        await startChecked(request, kind: .torrent, torrent: offer)
    }

    /// Downloads the link yt-dlp couldn't read as it is, named by the server.
    func downloadPlainFile() async {
        guard let url = plainFileOffer else { return }
        let request = StartDownloadRequest(
            url: url, title: URL(string: url)?.lastPathComponent ?? url, formatSelector: "",
            outputDir: LinkStarter.outputDir(fileName: nil, url: url), outputFormat: "", referrer: referrer
        )
        await startChecked(request, kind: .http)
    }

    func downloadFile() async {
        guard let link = fileLink else { return }
        let name = fileName.trimmingCharacters(in: .whitespacesAndNewlines)
        let checksumText = fileChecksum.trimmingCharacters(in: .whitespacesAndNewlines)
        guard checksumText.isEmpty || Checksum(checksumText) != nil else {
            errorMessage = t("home.checksumInvalid")
            return
        }
        errorMessage = nil
        let folder = fileOutputDir.isEmpty ? AppSettings.ensureOutputDir() : fileOutputDir
        let request = StartDownloadRequest(
            url: link.url, title: name.isEmpty ? link.fileName : name, formatSelector: "",
            outputDir: LinkStarter.folder(of: link, in: folder), outputFormat: "",
            fileName: name.isEmpty ? nil : name, referrer: referrer, checksum: checksumText.isEmpty ? nil : checksumText,
            mirrors: link.mirrors.isEmpty ? nil : link.mirrors
        )
        // The other files of a Metalink go to the same folder, those of a
        // shared folder into its layout below it.
        for other in link.otherFiles {
            _ = try? await downloadManager.start(LinkStarter.fileRequest(other, outputDir: folder), kind: .http)
        }
        await startChecked(request, kind: .http)
    }

    /// Starts the download, or first asks when the same link (the same
    /// torrent, under any link) is already in the queue or was downloaded
    /// before.
    private func startChecked(_ request: StartDownloadRequest, kind: DownloadKind, torrent: TorrentOffer? = nil) async {
        let start = { [weak self] in
            guard let self else { return }
            await self.start(request, kind: kind, torrentMetadata: torrent?.metadata)
        }
        let repo = AppServices.downloadRepo
        let found = if let torrent {
            try? repo.duplicate(ofTorrent: torrent.info.infoHash)
        } else {
            try? repo.duplicate(of: request.url)
        }
        if let found {
            duplicate = found
            // libtorrent holds a torrent once, and with its files still there
            // another download would only check them and seed.
            startAfterDuplicate = torrent == nil ? start : nil
            return
        }
        await start()
    }

    private func start(_ request: StartDownloadRequest, kind: DownloadKind, torrentMetadata: Data? = nil) async {
        starting = true
        defer { starting = false }
        do {
            try await downloadManager.start(request, kind: kind, torrentMetadata: torrentMetadata)
            AppNavigationState.shared.showDownloads()
        } catch {
            errorMessage = "\(t("home.downloadStartError")): \(error)"
        }
    }

    /// The user's answer to the duplicate question.
    func resolveDuplicate(downloadAgain: Bool) async {
        let start = startAfterDuplicate
        duplicate = nil
        startAfterDuplicate = nil
        if downloadAgain { await start?() }
    }

    /// Timeouts get their own message: the underlying error carries no stderr
    /// to show (a stalled connection prints nothing), so the generic
    /// "couldn't fetch: <error>" form would read as an empty failure.
    private func errorText(for error: Error, fallbackKey: String) -> String {
        if case YtdlpError.timedOut = error {
            return t("home.fetchTimeout")
        }
        return "\(t(fallbackKey)): \(error)"
    }

    private func expandPlaylist(_ playlistUrl: String) async {
        loading = true
        // Same rule as `fetchInfo`: a replaced or cancelled expansion leaves
        // `loading` to whoever took over.
        defer { if !Task.isCancelled { loading = false } }
        do {
            let entries = try await ytdlpClient.expandPlaylist(url: playlistUrl)
            guard !Task.isCancelled else { return }
            guard !entries.isEmpty else {
                errorMessage = t("home.playlistEmpty")
                return
            }
            AppNavigationState.shared.addTab = .batch
            batchItems = []
            batchText = entries.map(\.url).joined(separator: "\n")
        } catch {
            guard !Task.isCancelled else { return }
            errorMessage = errorText(for: error, fallbackKey: "home.playlistExpandError")
        }
    }

    /// The first choice offered, or a photo post's largest picture.
    private static func defaultFormatId(for info: VideoInfo) -> String? {
        info.qualityChoices.first?.id
            ?? info.formats.filter { !$0.hasVideo && !$0.hasAudio }.max { ($0.filesize ?? 0) < ($1.filesize ?? 0) }?.formatId
    }

    private var selectedFormat: VideoFormat? { info?.formats.first { $0.formatId == selectedFormatId } }
    var selectsAudio: Bool { selectedFormat.map { !$0.hasVideo && $0.hasAudio } ?? false }

    /// Where the video goes: the folder picked, or the one of its kind.
    var mediaFolder: String {
        mediaOutputDir ?? LinkStarter.outputDir(fileName: nil, url: fetchedUrl ?? "", isMedia: true, audioOnly: selectsAudio)
    }

    /// The languages of Settings the video has subtitles in.
    var offeredSubtitles: [String] {
        guard let info, selectedFormat?.hasVideo == true else { return [] }
        return info.subtitles(matching: AppSettings.subtitleLanguages())
    }

    /// What pressing Download fetches, when it is known.
    var downloadSize: Int64? {
        if let fileLink {
            let sizes = [fileLink.size] + fileLink.otherFiles.map(\.size)
            return sizes.contains(nil) ? nil : sizes.compactMap { $0 }.reduce(0, +)
        }
        if torrent != nil { return torrentWantedSize }
        return selectedFormatId.flatMap { info?.downloadSize(formatId: $0) }
    }

    func download() async {
        guard let info, let fetchedUrl else { return }
        errorMessage = nil

        guard let format = info.formats.first(where: { $0.formatId == selectedFormatId }) else {
            errorMessage = t("home.noFormatSelected")
            return
        }

        // A format with no video track is already a complete standalone
        // asset on its own — an audio-only track, or (neither video nor
        // audio) a photo post — no audio to merge in either way.
        let selector: String
        if !format.hasVideo {
            selector = format.formatId
        } else if format.hasAudio {
            selector = format.formatId
        } else {
            selector = "\(format.formatId)+bestaudio/best"
        }

        let request = StartDownloadRequest(
            url: fetchedUrl,
            title: info.title,
            formatSelector: selector,
            outputDir: mediaFolder,
            outputFormat: AppSettings.outputFormat(),
            embedMetadata: AppSettings.embedMetadata(),
            audioOnly: !format.hasVideo && format.hasAudio,
            cookiesBrowser: AppSettings.cookiesBrowser(),
            rateLimit: AppSettings.rateLimit(),
            subtitleLanguages: AppSettings.subtitleLanguages(),
            embedSubtitles: offeredSubtitles.isEmpty ? nil : subtitles,
            cookiesFile: AppSettings.cookiesFile(),
            // The toggle is only shown when the video has chapters; the
            // property itself keeps its last value across fetches, so a
            // "split" left on for an earlier video must not silently ride
            // along into one whose toggle the user never saw.
            splitChapters: splitChapters && info.chapterCount > 0
        )
        await startChecked(request, kind: .media)
    }

    /// How many metadata fetches run at once in batch mode. Each one is a
    /// yt-dlp process doing its own network round-trip (~10s against YouTube
    /// here), so fetching them one after another made a 20-link batch take
    /// minutes. 4 keeps the wall-clock down without firing a whole batch at
    /// the site at once.
    private static let maxConcurrentBatchFetches = 4

    /// The links the batch text stands for, ranges expanded; nil when that
    /// is more than `BatchPattern.maxLinks`.
    var batchLinks: [String]? { BatchPattern.links(in: batchText) }

    func submitBatch() async {
        guard let urls = batchLinks, !urls.isEmpty else { return }

        batchRunning = true
        batchItems = urls.map { BatchItem(url: $0) }
        defer { batchRunning = false }

        let cookiesBrowser = AppSettings.cookiesBrowser()
        let cookiesFile = AppSettings.cookiesFile()
        let hostRules = OrganizationStore.shared.hostRules

        for index in urls.indices where !isFetchableURL(urls[index]) {
            batchItems[index].status = .error
            batchItems[index].message = t("error.invalidUrl")
        }
        // Links already in the queue or downloaded are left out, not asked
        // about one by one.
        for index in urls.indices where batchItems[index].status == .pending {
            if let found = try? AppServices.downloadRepo.duplicate(of: urls[index]) {
                batchItems[index].status = .skipped
                batchItems[index].message = Self.duplicateNote(found)
            }
        }
        let pending = urls.indices.filter { batchItems[$0].status == .pending }

        // Captured locally so the task-group children don't touch this
        // (main-actor-isolated) view model; `YtdlpClient` is a Sendable value.
        let client = ytdlpClient
        var cursor = 0
        while cursor < pending.count {
            let chunk = Array(pending[cursor..<min(cursor + Self.maxConcurrentBatchFetches, pending.count)])
            cursor += chunk.count

            for index in chunk { batchItems[index].status = .working }

            let fetched = await withTaskGroup(of: (Int, LinkStarter.Lookup).self) { group in
                for index in chunk {
                    let itemUrl = urls[index]
                    group.addTask {
                        // Batch rows have their own per-item status line and
                        // no room for a paragraph of yt-dlp prose, so the
                        // warnings are dropped; the single-video path is
                        // where they're surfaced.
                        let lookup = await LinkStarter.lookup(
                            itemUrl, hostRules: hostRules, client: client, cookiesBrowser: cookiesBrowser, cookiesFile: cookiesFile
                        )
                        return (index, lookup)
                    }
                }
                var results: [(Int, LinkStarter.Lookup)] = []
                for await result in group { results.append(result) }
                // Results arrive in completion order; queue the downloads in
                // the order the user typed them instead.
                return results.sorted { $0.0 < $1.0 }
            }

            for (index, lookup) in fetched {
                let itemUrl = urls[index]
                do {
                    switch lookup {
                    case .failed(let message):
                        batchItems[index].status = .error
                        batchItems[index].message = failureText(message)
                        continue
                    case .torrent:
                        // Every file of it; a magnet link waits for its peers.
                        let offer = try await LinkStarter.loadTorrent(itemUrl)
                        if let found = try? AppServices.downloadRepo.duplicate(ofTorrent: offer.info.infoHash) {
                            batchItems[index].status = .skipped
                            batchItems[index].message = Self.duplicateNote(found)
                            continue
                        }
                        try await downloadManager.start(
                            LinkStarter.torrentRequest(offer), kind: .torrent, torrentMetadata: offer.metadata
                        )
                        batchItems[index].message = offer.info.name
                    case .file(let link):
                        for file in [link] + link.otherFiles {
                            try await downloadManager.start(LinkStarter.fileRequest(file), kind: .http)
                        }
                        batchItems[index].message = link.fileName
                    case .media(let info):
                        try? urlHistoryRepo.upsert(url: itemUrl, title: info.title)
                        try await downloadManager.start(LinkStarter.mediaRequest(itemUrl, info, audioOnly: audioOnly))
                        batchItems[index].message = info.title
                    }
                    batchItems[index].status = .done
                } catch {
                    batchItems[index].status = .error
                    batchItems[index].message = failureText("\(error)")
                }
            }
        }
    }

    private static func duplicateNote(_ duplicate: DownloadRepository.Duplicate) -> String {
        switch duplicate {
        case .inQueue: t("home.batchSkippedInQueue")
        case .downloaded: t("home.batchSkippedDownloaded")
        }
    }

    /// Mirrors `Home.tsx`'s `useEffect` on `pendingFetchUrl` — called from
    /// the view whenever `AppNavigationState.shared.pendingFetchUrl` changes.
    func handlePendingFetch(_ pendingUrl: String) {
        let navigation = AppNavigationState.shared
        navigation.addTab = .link
        url = pendingUrl
        startFetch(overrideUrl: pendingUrl, referrer: navigation.pendingReferrer)
        navigation.pendingFetchUrl = nil
        navigation.pendingReferrer = nil
    }

    /// Several links from outside the app wait in the batch box for the
    /// user to start them.
    func handlePendingBatch(_ text: String) {
        AppNavigationState.shared.addTab = .batch
        batchItems = []
        batchText = text
        AppNavigationState.shared.pendingBatchText = nil
    }
}
