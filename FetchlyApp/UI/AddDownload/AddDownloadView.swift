import AppKit
import FetchlyCore
import SwiftUI
import UniformTypeIdentifiers

/// Sizes on the Add sheet's cards, in binary units as yt-dlp shows them.
func formatSize(_ bytes: Int64?) -> String {
    guard let bytes, bytes > 0 else { return "—" }
    let mb = Double(bytes) / (1024 * 1024)
    return mb > 1024 ? String(format: "%.2f GB", mb / 1024) : String(format: "%.1f MB", mb)
}

private func formatDuration(_ seconds: Double?) -> String {
    guard let seconds, seconds > 0 else { return "—" }
    let m = Int(seconds) / 60
    let s = Int(seconds) % 60
    return "\(m):\(String(format: "%02d", s))"
}

/// The Add sheet: one link, several links, or the files of a site, with
/// Close and the tab's main action at the bottom. Everything in it is
/// dropped when it closes; a download that starts closes it on the list.
struct AddDownloadView: View {
    @State private var viewModel = AddDownloadViewModel()
    @State private var siteGrabber = SiteGrabberViewModel()
    @Bindable private var navigation = AppNavigationState.shared
    @FocusState private var linkFieldFocused: Bool
    @State private var recentLinks: [UrlHistoryEntry] = []

    /// Recent links offered under an empty link field.
    private static let recentShown = 6

    var body: some View {
        VStack(spacing: 0) {
            Picker(t("nav.home"), selection: $navigation.addTab) {
                Text(t("add.tabLink")).tag(AddTab.link)
                Text(t("add.tabBatch")).tag(AddTab.batch)
                Text(t("add.tabSite")).tag(AddTab.site)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()
            .padding(12)
            Divider()
            ScrollView {
                if navigation.addTab == .site {
                    SiteGrabberView(viewModel: siteGrabber)
                } else {
                    linkAndBatch.padding(20)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            Divider()
            footer
        }
        .frame(width: 680, height: 600)
        .confirmationDialog(
            duplicateTitle, isPresented: Binding(
                get: { viewModel.duplicate != nil },
                set: { if !$0 { Task { await viewModel.resolveDuplicate(downloadAgain: false) } } }
            ), titleVisibility: .visible
        ) {
            switch viewModel.duplicate {
            case .downloaded(_, _, let path):
                Button(t("home.duplicateOpen")) {
                    NSWorkspace.shared.open(URL(fileURLWithPath: path))
                    Task { await viewModel.resolveDuplicate(downloadAgain: false) }
                }
            case .inQueue:
                Button(t("home.duplicateShowQueue")) {
                    navigation.showDownloads()
                    Task { await viewModel.resolveDuplicate(downloadAgain: false) }
                }
            case nil:
                EmptyView()
            }
            if viewModel.startAfterDuplicate != nil {
                Button(t("home.duplicateDownloadAgain")) { Task { await viewModel.resolveDuplicate(downloadAgain: true) } }
            }
            Button(t("home.duplicateSkip"), role: .cancel) { Task { await viewModel.resolveDuplicate(downloadAgain: false) } }
        } message: {
            switch viewModel.duplicate {
            case .downloaded(_, let title, _), .inQueue(_, let title): Text(verbatim: title)
            case nil: EmptyView()
            }
        }
        .task(id: navigation.pendingFetchUrl) {
            if let pending = navigation.pendingFetchUrl {
                viewModel.handlePendingFetch(pending)
            }
        }
        .task(id: navigation.pendingBatchText) {
            if let text = navigation.pendingBatchText {
                viewModel.handlePendingBatch(text)
            }
        }
        // New text is a new batch: the results of the last one go, and with
        // them Show Downloads, so it can be started.
        .onChange(of: viewModel.batchText) {
            if !viewModel.batchRunning { viewModel.batchItems = [] }
        }
        .onChange(of: navigation.linkFieldFocusTick) {
            navigation.addTab = .link
            linkFieldFocused = true
        }
        // Mirrors the old Tauri app's page-level `onDrop`: dragging a link
        // in (e.g. from Safari's address bar) fills the URL field and kicks
        // off Fetch Info in one action, instead of requiring copy-paste.
        // Tries `.url` first (what a browser address-bar drag provides),
        // falling back to plain text — matching the old `text/uri-list` then
        // `text/plain` fallback.
        .onDrop(of: [.url, .plainText], isTargeted: nil, perform: handleDrop)
        // "Copy a link in the browser, switch back here" is the common path,
        // so offer it when the sheet opens and when the app comes forward.
        .onAppear {
            viewModel.suggestClipboardURL()
            recentLinks = Array(((try? AppServices.urlHistoryRepo.list()) ?? []).prefix(Self.recentShown))
            if navigation.addTab == .link { linkFieldFocused = true }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            viewModel.suggestClipboardURL()
        }
        // A fetch or a scan left running would go on with nothing to show it.
        .onDisappear {
            viewModel.cancelFetch()
            siteGrabber.stop()
        }
    }

    private var linkAndBatch: some View {
        VStack(alignment: .leading, spacing: 16) {
            if let errorMessage = viewModel.errorMessage {
                Text(errorMessage)
                    .foregroundStyle(.red)
                    .font(.callout)
                if viewModel.plainFileOffer != nil {
                    Button(t("home.downloadAsFile")) { Task { await viewModel.downloadPlainFile() } }
                        .buttonStyle(.bordered)
                }
            }

            // Before the URL field on purpose: a folder macOS won't let
            // the app write to fails every download at the very end.
            OutputDirWarningView()

            if navigation.addTab == .batch {
                batchSection
            } else {
                fetchSection
                if viewModel.loading, let note = viewModel.loadingNote {
                    Text(note)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                warningsSection
                if let link = viewModel.fileLink {
                    fileSection(link)
                } else if let torrent = viewModel.torrent {
                    TorrentCard(offer: torrent, viewModel: viewModel)
                } else if let info = viewModel.info {
                    infoSection(info)
                } else if !viewModel.loading, viewModel.errorMessage == nil {
                    recentSection
                }
            }
        }
    }

    /// Links fetched before, to fetch again with one click.
    @ViewBuilder
    private var recentSection: some View {
        if !recentLinks.isEmpty {
            VStack(alignment: .leading, spacing: 2) {
                Text(t("library.tabRecent"))
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .padding(.bottom, 4)
                ForEach(recentLinks) { entry in
                    Button {
                        viewModel.url = entry.url
                        viewModel.startFetch()
                    } label: {
                        HStack(spacing: 10) {
                            Image(systemName: "clock.arrow.circlepath").foregroundStyle(.secondary)
                            VStack(alignment: .leading, spacing: 1) {
                                Text(verbatim: entry.title).lineLimit(1)
                                Text(verbatim: entry.url)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                            }
                            Spacer(minLength: 0)
                        }
                        .padding(.vertical, 5)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    private var footer: some View {
        HStack {
            Spacer()
            Button(t("add.close")) { navigation.showAddDownload = false }
                .keyboardShortcut(.cancelAction)
            primaryButton
        }
        .controlSize(.large)
        .padding(12)
    }

    /// The tab's main action; none while a link has nothing to download yet,
    /// where the field's own Fetch button leads.
    @ViewBuilder
    private var primaryButton: some View {
        switch navigation.addTab {
        case .link:
            if viewModel.fileLink != nil {
                primary(t("home.download"), busy: viewModel.starting, disabled: viewModel.starting) {
                    await viewModel.downloadFile()
                }
            } else if viewModel.torrent != nil {
                primary(t("home.download"), busy: viewModel.starting, disabled: viewModel.starting || viewModel.torrentWantedSize == 0) {
                    await viewModel.downloadTorrent()
                }
            } else if viewModel.info != nil {
                primary(t("home.download"), busy: viewModel.starting, disabled: viewModel.starting || viewModel.selectedFormatId == nil) {
                    await viewModel.download()
                }
            }
        case .batch:
            if !viewModel.batchRunning, !viewModel.batchItems.isEmpty {
                Button(t("add.showDownloads")) { navigation.showDownloads() }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
            } else {
                primary(
                    t("home.batchSubmit"), busy: viewModel.batchRunning,
                    disabled: viewModel.batchRunning || (viewModel.batchLinks ?? []).isEmpty
                ) {
                    await viewModel.submitBatch()
                }
            }
        case .site:
            primary(
                t("siteGrab.download", ["count": "\(siteGrabber.chosenShown.count)"]), busy: siteGrabber.starting,
                disabled: siteGrabber.scanning || siteGrabber.starting || siteGrabber.chosenShown.isEmpty
            ) {
                if await siteGrabber.download() { navigation.showDownloads() }
            }
        }
    }

    private func primary(_ title: String, busy: Bool, disabled: Bool, action: @escaping @MainActor () async -> Void) -> some View {
        Button {
            Task { await action() }
        } label: {
            if busy {
                ProgressView().controlSize(.small)
            } else {
                Text(title)
            }
        }
        .buttonStyle(.borderedProminent)
        .keyboardShortcut(.defaultAction)
        .disabled(disabled)
    }

    private func handleDrop(_ providers: [NSItemProvider]) -> Bool {
        guard let provider = providers.first else { return false }
        if provider.canLoadObject(ofClass: URL.self) {
            _ = provider.loadObject(ofClass: URL.self) { url, _ in
                guard let url else { return }
                Task { @MainActor in
                    viewModel.url = url.absoluteString
                    viewModel.startFetch()
                }
            }
            return true
        }
        if provider.canLoadObject(ofClass: NSString.self) {
            _ = provider.loadObject(ofClass: NSString.self) { text, _ in
                guard let text = text as? String, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
                Task { @MainActor in
                    viewModel.url = text.trimmingCharacters(in: .whitespacesAndNewlines)
                    viewModel.startFetch()
                }
            }
            return true
        }
        return false
    }

    /// yt-dlp's own warnings from the last successful fetch. Deliberately
    /// understated — orange, not red, and never blocking — because the fetch
    /// did work; this is "here's why the result might be worse than you
    /// expect", not a failure. Selectable since the warnings tend to carry a
    /// URL explaining what to install.
    @ViewBuilder
    private var warningsSection: some View {
        if !viewModel.fetchWarnings.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                Text(t("home.ytdlpWarning"))
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.orange)
                ForEach(viewModel.fetchWarnings, id: \.self) { warning in
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                        Text(warning)
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(10)
            .background(.orange.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
        }
    }

    private var fetchSection: some View {
        HStack {
            TextField(t("home.urlPlaceholder"), text: $viewModel.url)
                .textFieldStyle(.roundedBorder)
                .controlSize(.large)
                .focused($linkFieldFocused)
                .onSubmit { viewModel.startFetch() }
            fetchInfoButton
        }
    }

    /// Only one `.borderedProminent` action on screen at a time, per Apple
    /// HIG: once info's loaded, Download (below) is the screen's primary
    /// action, so this steps back to `.bordered` instead of the two of them
    /// competing as equally "primary" blue buttons. `.buttonStyle` takes a
    /// concrete style type, so the two cases need separate `Button`s rather
    /// than one ternary on the modifier.
    @ViewBuilder
    private var fetchInfoButton: some View {
        if viewModel.loading {
            // Spinner *and* a way out: a stalled extraction otherwise left
            // this spinning with nothing to press until the 90s timeout.
            // Cancel kills the yt-dlp process, not just the Swift task.
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Button(t("home.fetchCancel")) { viewModel.cancelFetch() }
                    .buttonStyle(.bordered)
                    .controlSize(.large)
            }
        } else {
            let isDisabled = viewModel.url.trimmingCharacters(in: .whitespaces).isEmpty
            if viewModel.info == nil, viewModel.fileLink == nil, viewModel.torrent == nil {
                Button(t("home.fetchInfo")) { viewModel.startFetch() }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                    .disabled(isDisabled)
            } else {
                Button(t("home.fetchInfo")) { viewModel.startFetch() }
                    .buttonStyle(.bordered)
                    .controlSize(.large)
                    .disabled(isDisabled)
            }
        }
    }

    private var duplicateTitle: String {
        switch viewModel.duplicate {
        case .downloaded: t("home.duplicateDownloaded")
        default: t("home.duplicateInQueue")
        }
    }

    /// A file link: what the server said about it, with the name, folder
    /// and an optional checksum to change before it starts.
    private func fileSection(_ link: FileLinkInfo) -> some View {
        VStack(alignment: .leading, spacing: 20) {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 12) {
                    Image(nsImage: NSWorkspace.shared.icon(for: fileType(of: viewModel.fileName)))
                        .resizable()
                        .frame(width: 48, height: 48)
                    VStack(alignment: .leading, spacing: 4) {
                        TextField(t("home.fileName"), text: $viewModel.fileName)
                            .textFieldStyle(.roundedBorder)
                            .font(.headline)
                        Text([fileType(of: viewModel.fileName).localizedDescription ?? link.contentType, formatSize(link.size)]
                            .compactMap { $0 }.joined(separator: " · "))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                Divider()
                LabeledContent(t("home.fileFolder")) {
                    HStack {
                        Text(verbatim: (viewModel.fileOutputDir as NSString).abbreviatingWithTildeInPath)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .foregroundStyle(.secondary)
                        Button(t("settings.browse")) {
                            if let picked = OutputDirWarningView.pickOutputDir(current: viewModel.fileOutputDir) {
                                viewModel.fileOutputDir = picked
                            }
                        }
                    }
                }
                // The space left once Settings' minimum is kept free.
                if let size = link.size, let free = DownloadManager.volumeFreeSpace(viewModel.fileOutputDir),
                   case let room = free - (AppSettings.minimumFreeBytes() ?? 0), size > room {
                    Label(
                        room > 0
                            ? t("home.fileNoRoom", ["size": formatSize(size), "free": formatSize(room)])
                            : t("home.fileNoRoomAtAll"),
                        systemImage: "externaldrive.badge.exclamationmark"
                    )
                    .font(.caption)
                    .foregroundStyle(.orange)
                }
                LabeledContent(t("home.fileResumable")) {
                    Label(
                        link.canResume ? t("home.fileResumable.yes") : t("home.fileResumable.no"),
                        systemImage: link.canResume ? "checkmark.circle" : "exclamationmark.triangle"
                    )
                    .foregroundStyle(link.canResume ? Color.secondary : Color.orange)
                }
                LabeledContent(t("home.fileChecksum")) {
                    TextField(t("home.fileChecksum"), text: $viewModel.fileChecksum, prompt: Text(t("home.fileChecksumPrompt")))
                        .textFieldStyle(.roundedBorder)
                        .labelsHidden()
                }
                if !link.mirrors.isEmpty {
                    LabeledContent(t("home.fileMirrors")) {
                        Text(t("home.fileMirrorsCount", ["count": "\(link.mirrors.count)"])).foregroundStyle(.secondary)
                    }
                }
                if !link.otherFiles.isEmpty {
                    Label(
                        t(
                            link.folder == nil ? "home.fileMetalinkMore" : "home.fileFolderMore",
                            ["count": "\(link.otherFiles.count)", "folder": String(link.folder?.split(separator: "/").first ?? "")]
                        ),
                        systemImage: "doc.on.doc"
                    )
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
            }
            .padding(12)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10))
        }
    }

    private func fileType(of name: String) -> UTType {
        UTType(filenameExtension: (name as NSString).pathExtension) ?? .data
    }

    @ViewBuilder
    private func infoSection(_ info: VideoInfo) -> some View {
        let videoFormats = info.formats.filter(\.hasVideo).sorted { ($0.height ?? 0) > ($1.height ?? 0) }
        let imageFormats = info.formats.filter { !$0.hasVideo && !$0.hasAudio }
            .sorted { ($0.filesize ?? 0) > ($1.filesize ?? 0) }
        let audioFormats = info.formats.filter { $0.hasAudio && !$0.hasVideo }
            .sorted { ($0.tbr ?? 0) > ($1.tbr ?? 0) }

        VStack(alignment: .leading, spacing: 20) {
            // An explicit `.regularMaterial` fill (still a system material,
            // not a hand-painted color — Liquid Glass on macOS 26+ applies
            // to it the same as any other system surface) instead of a bare
            // `GroupBox`: GroupBox's own automatic border reads as
            // essentially invisible against this app's dark background,
            // leaving the thumbnail/title looking like it's floating with
            // no card at all. The audio-only toggle now lives in the same
            // card (below a `Divider`) instead of sitting alone in its own
            // unbounded row.
            VStack(alignment: .leading, spacing: 12) {
                HStack(alignment: .top, spacing: 12) {
                    if let thumbnail = info.thumbnail, let thumbnailURL = URL(string: thumbnail) {
                        AsyncImage(url: thumbnailURL) { image in
                            image.resizable().aspectRatio(contentMode: .fill)
                        } placeholder: {
                            Color.gray.opacity(0.2)
                        }
                        .frame(width: 160, height: 96)
                        .clipShape(RoundedRectangle(cornerRadius: 6))
                    }
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text(info.title).font(.headline)
                            if let platform = viewModel.platform {
                                Text(platform)
                                    .font(.caption)
                                    .padding(.horizontal, 6).padding(.vertical, 2)
                                    .background(.secondary.opacity(0.15), in: Capsule())
                            }
                        }
                        Text(formatDuration(info.duration)).font(.caption).foregroundStyle(.secondary)
                        Spacer(minLength: 0)
                    }
                    Spacer(minLength: 0)
                }

                if !videoFormats.isEmpty, !audioFormats.isEmpty || info.chapterCount > 0 {
                    Divider()
                    // Only with an audio track to pick on its own: without
                    // one the list would be empty and nothing could start.
                    if !audioFormats.isEmpty {
                        Toggle(isOn: Binding(get: { viewModel.audioOnly }, set: { viewModel.setAudioOnly($0) })) {
                            Label(t("home.audioOnly"), systemImage: "music.note")
                        }
                        .toggleStyle(.switch)
                    }

                    // Only offered when the video actually has chapters —
                    // yt-dlp would simply produce nothing extra otherwise,
                    // which reads as the toggle being broken.
                    if info.chapterCount > 0 {
                        Toggle(isOn: $viewModel.splitChapters) {
                            Label(
                                t("home.splitChapters", ["count": String(info.chapterCount)]),
                                systemImage: "scissors"
                            )
                        }
                        .toggleStyle(.switch)
                    }
                }
            }
            .padding(12)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10))

            if viewModel.audioOnly, !audioFormats.isEmpty {
                formatTable(audioFormats, icon: "music.note")
            }

            if !viewModel.audioOnly, !videoFormats.isEmpty {
                if videoFormats.contains(where: { !$0.hasAudio }) {
                    Text(t("home.noAudioHint"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                formatTable(videoFormats, icon: "video")
            }

            if videoFormats.isEmpty, !imageFormats.isEmpty {
                formatTable(imageFormats, icon: "photo")
            }

        }
    }

    /// Hand-built rows, not a SwiftUI `Table` — a real `Table` always draws
    /// its own header row, and the reference screenshot from the old Tauri
    /// app has no header at all: just a radio dot, icon, and columns lined
    /// up with fixed-width frames, thin dividers between rows, and a single
    /// rounded card around the whole thing. That look isn't reachable with
    /// `Table`'s public API, so this reproduces it directly.
    private func formatTable(_ formats: [VideoFormat], icon: String) -> some View {
        ScrollView {
            VStack(spacing: 0) {
                ForEach(Array(formats.enumerated()), id: \.element.id) { index, format in
                    formatRow(format, icon: icon, isEven: index.isMultiple(of: 2))
                    if index < formats.count - 1 {
                        Divider().opacity(0.5)
                    }
                }
            }
        }
        .frame(height: min(CGFloat(formats.count) * 44 + 2, 320))
        .background(Color.black.opacity(0.12))
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(.separator))
    }

    private func formatRow(_ format: VideoFormat, icon: String, isEven: Bool) -> some View {
        Button {
            viewModel.selectedFormatId = format.id
        } label: {
            HStack(spacing: 14) {
                radioIndicator(selected: format.id == viewModel.selectedFormatId)
                Image(systemName: icon).foregroundStyle(.secondary).frame(width: 16)
                Text(qualityLabel(format))
                    .font(.system(size: 15, weight: .semibold))
                    .frame(width: 64, alignment: .leading)
                Text(format.fps.map { "\(Int($0))fps" } ?? "—")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .frame(width: 56, alignment: .leading)
                Text(codecLabel(format))
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .frame(minWidth: 90, alignment: .leading)
                Text(format.hasAudio ? t("home.hasAudio") : t("home.noAudio"))
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .frame(width: 90, alignment: .leading)
                Spacer(minLength: 0)
                Text(formatSize(format.filesize))
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 13)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .background(isEven ? Color.clear : Color.white.opacity(0.03))
    }

    private func radioIndicator(selected: Bool) -> some View {
        ZStack {
            Circle()
                .strokeBorder(selected ? Color.accentColor : Color.secondary.opacity(0.6), lineWidth: 1.5)
                .frame(width: 14, height: 14)
            if selected {
                Circle().fill(Color.accentColor).frame(width: 7, height: 7)
            }
        }
    }

    private func qualityLabel(_ format: VideoFormat) -> String {
        if let height = format.height { return "\(height)p" }
        if let tbr = format.tbr { return "\(Int(tbr))kbps" }
        return format.ext.uppercased()
    }

    /// The codec, or the file type when there is none or it isn't known.
    private func codecLabel(_ format: VideoFormat) -> String {
        let codec = format.hasVideo ? format.vcodec : format.hasAudio ? format.acodec : ""
        return codec.isEmpty ? format.ext.uppercased() : codec
    }

    /// How many links the text stands for once ranges are expanded, with
    /// the first few, so a range can be checked before anything starts.
    @ViewBuilder
    private var batchPreview: some View {
        if let links = viewModel.batchLinks {
            if !links.isEmpty, viewModel.batchItems.isEmpty, viewModel.batchText.contains("[") {
                VStack(alignment: .leading, spacing: 2) {
                    Text(t("home.batchCount", ["count": "\(links.count)"])).font(.caption.weight(.semibold))
                    ForEach(links.prefix(3), id: \.self) { Text(verbatim: $0) }
                    if links.count > 4 { Text(verbatim: "…") }
                    if links.count > 3, let last = links.last { Text(verbatim: last) }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
            }
        } else {
            Text(t("home.batchTooMany", ["max": "\(BatchPattern.maxLinks)"]))
                .font(.caption)
                .foregroundStyle(.orange)
        }
    }

    private var batchSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            ZStack(alignment: .topLeading) {
                // A bare `TextEditor` has no top inset of its own — the
                // caret (and first line typed) sits flush against the box's
                // top edge with no breathing room. `.padding(.top, 8)` here
                // gives it the same clearance the placeholder below already
                // has, instead of only inset-ing the placeholder.
                TextEditor(text: $viewModel.batchText)
                    .padding(.top, 8)
                if viewModel.batchText.isEmpty {
                    Text(t("home.batchPlaceholder"))
                        .foregroundStyle(.secondary)
                        .padding(.top, 8).padding(.leading, 5)
                        .allowsHitTesting(false)
                }
            }
            .frame(minHeight: 120)
            .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(.separator))

            batchPreview

            Toggle(isOn: Binding(get: { viewModel.audioOnly }, set: { viewModel.audioOnly = $0 })) {
                Label(t("home.audioOnly"), systemImage: "music.note")
            }
            .toggleStyle(.switch)

            if !viewModel.batchItems.isEmpty {
                // A real `List`, height-capped since it's embedded inside
                // this screen's own `ScrollView` rather than filling the
                // window — same native row chrome as the other screens'
                // lists without fighting the outer scroll view for the
                // gesture.
                List(viewModel.batchItems) { item in
                    HStack {
                        switch item.status {
                        case .pending: Circle().strokeBorder().frame(width: 10, height: 10)
                        case .working: ProgressView().controlSize(.small)
                        case .done: Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                        case .skipped: Image(systemName: "arrow.uturn.right.circle").foregroundStyle(.secondary)
                        case .error: Image(systemName: "xmark.circle.fill").foregroundStyle(.red)
                        }
                        if item.status == .skipped {
                            // The note alone wouldn't say which link was left out.
                            Text(verbatim: item.url).lineLimit(1).truncationMode(.middle)
                            Text(item.message ?? "").foregroundStyle(.secondary).lineLimit(1)
                        } else {
                            Text(item.message ?? item.url).lineLimit(1).truncationMode(.tail)
                        }
                    }
                }
                .listStyle(.inset)
                .frame(height: min(CGFloat(viewModel.batchItems.count) * 28 + 16, 280))
            }
        }
    }
}
