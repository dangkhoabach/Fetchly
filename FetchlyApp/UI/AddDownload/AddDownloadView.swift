import AppKit
import FetchlyCore
import SwiftUI
import UniformTypeIdentifiers

/// The Add sheet: one link, several links, or the files of a site, with
/// Close and the tab's main action at the bottom. Everything in it is
/// dropped when it closes; a download that starts closes it on the list.
struct AddDownloadView: View {
    @State private var viewModel = AddDownloadViewModel()
    @State private var siteGrabber = SiteGrabberViewModel()
    @Bindable private var navigation = AppNavigationState.shared
    @FocusState private var linkFieldFocused: Bool
    @State private var recentLinks: [UrlHistoryEntry] = []
    @State private var showsAllFormats = false
    @State private var freeSpace: Int64?

    /// Recent links offered under an empty link field.
    private static let recentShown = 6

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text(t("add.title")).font(.system(size: 18, weight: .bold)).foregroundStyle(Theme.text)
                    .accessibilityAddTraits(.isHeader)
                Spacer()
                Picker(t("add.title"), selection: $navigation.addTab) {
                    Text(t("add.tabLink")).tag(AddTab.link)
                    Text(t("add.tabBatch")).tag(AddTab.batch)
                    Text(t("add.tabSite")).tag(AddTab.site)
                }
                .pickerStyle(.segmented)
                .controlSize(.large)
                .labelsHidden()
                .fixedSize()
            }
            .padding(.horizontal, 24)
            .padding(.top, 18)
            .padding(.bottom, 14)
            ScrollView {
                if navigation.addTab == .site {
                    SiteGrabberView(viewModel: siteGrabber)
                } else {
                    linkAndBatch
                        .padding(.horizontal, 24)
                        .padding(.top, 2)
                        .padding(.bottom, 20)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            Rectangle().fill(Theme.line).frame(height: 1)
            footer
        }
        .frame(width: 760, height: 660)
        .background(Theme.window)
        .task(id: saveFolder) { freeSpace = saveFolder.flatMap(DownloadManager.volumeFreeSpace) }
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
                    .foregroundStyle(Theme.bad)
                    .font(.callout)
                if viewModel.plainFileOffer != nil {
                    Button(t("home.downloadAsFile")) { Task { await viewModel.downloadPlainFile() } }
                        .quietButtonStyle()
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
                        .foregroundStyle(Theme.tertiary)
                }
                warningsSection
                if let link = viewModel.fileLink {
                    fileSection(link)
                } else if let torrent = viewModel.torrent {
                    TorrentCard(offer: torrent, viewModel: viewModel)
                } else if let info = viewModel.info {
                    infoSection(info)
                } else if viewModel.loading, let card = viewModel.expectedCard {
                    ResultSkeleton(card: card)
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
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(Theme.text)
                    .padding(.bottom, 6)
                ForEach(recentLinks) { entry in
                    Button {
                        viewModel.url = entry.url
                        viewModel.startFetch()
                    } label: {
                        HStack(spacing: 10) {
                            Image(systemName: "clock.arrow.circlepath").foregroundStyle(Theme.tertiary)
                            VStack(alignment: .leading, spacing: 1) {
                                Text(verbatim: entry.title).lineLimit(1)
                                Text(verbatim: entry.url)
                                    .font(.caption)
                                    .foregroundStyle(Theme.tertiary)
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

    /// Where the link on screen is saved; nil while there is none.
    private var saveFolder: String? {
        guard navigation.addTab == .link else { return nil }
        if viewModel.fileLink != nil { return viewModel.fileOutputDir }
        if viewModel.torrent != nil { return viewModel.torrentOutputDir }
        return viewModel.info != nil ? viewModel.mediaFolder : nil
    }

    private var footer: some View {
        HStack(spacing: 10) {
            Text(footerNote).font(.system(size: 12.5)).foregroundStyle(Theme.tertiary).lineLimit(1)
            Spacer()
            Button { navigation.showAddDownload = false } label: { Text(t("add.close")).padding(.horizontal, 4) }
                .quietButtonStyle()
                .keyboardShortcut(.cancelAction)
            primaryButton
        }
        .controlSize(.large)
        .padding(.horizontal, 20)
        .padding(.vertical, 14)
    }

    private var footerNote: String {
        guard saveFolder != nil else { return "" }
        let connections = AppSettings.httpConnections() ?? AppSettings.perHostConnections()
        return [
            viewModel.torrent == nil && connections > 1 ? t("add.connections", ["count": "\(connections)"]) : nil,
            freeSpace.map { t("add.free", ["size": Figures.size($0)]) },
        ].compactMap { $0 }.joined(separator: " ")
    }

    /// "Download 1.37 GB", or only "Download" when the size isn't known.
    private var downloadTitle: String {
        guard let size = viewModel.downloadSize, size > 0 else { return t("home.download") }
        return t("add.downloadSize", ["size": Figures.size(size)])
    }

    /// The tab's main action; none while a link has nothing to download yet,
    /// where the field's own Fetch button leads.
    @ViewBuilder
    private var primaryButton: some View {
        switch navigation.addTab {
        case .link:
            if viewModel.fileLink != nil {
                primary(downloadTitle, icon: "arrow.down", busy: viewModel.starting, disabled: viewModel.starting) {
                    await viewModel.downloadFile()
                }
            } else if viewModel.torrent != nil {
                primary(downloadTitle, icon: "arrow.down", busy: viewModel.starting, disabled: viewModel.starting || viewModel.torrentWantedSize == 0) {
                    await viewModel.downloadTorrent()
                }
            } else if viewModel.info != nil {
                primary(downloadTitle, icon: "arrow.down", busy: viewModel.starting, disabled: viewModel.starting || viewModel.selectedFormatId == nil) {
                    await viewModel.download()
                }
            }
        case .batch:
            if !viewModel.batchRunning, !viewModel.batchItems.isEmpty {
                Button { navigation.showDownloads() } label: { MainButtonLabel(title: t("add.showDownloads")) }
                    .mainButtonStyle()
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

    private func primary(_ title: String, icon: String? = nil, busy: Bool, disabled: Bool, action: @escaping @MainActor () async -> Void) -> some View {
        Button {
            Task { await action() }
        } label: {
            if busy {
                ProgressView().controlSize(.small)
            } else {
                MainButtonLabel(title: title, systemImage: icon)
            }
        }
        .mainButtonStyle()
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
                    .foregroundStyle(Theme.warning)
                ForEach(viewModel.fetchWarnings, id: \.self) { warning in
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(Theme.warning)
                        Text(warning)
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .font(.caption)
                    .foregroundStyle(Theme.tertiary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(10)
            .background(Theme.warningSoft, in: RoundedRectangle(cornerRadius: 12))
        }
    }

    private var fetchSection: some View {
        HStack(spacing: 12) {
            Image(systemName: "link")
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(Theme.accent)
                .accessibilityHidden(true)
            TextField(t("home.urlPlaceholder"), text: $viewModel.url)
                .textFieldStyle(.plain)
                .font(.system(size: 14))
                .focused($linkFieldFocused)
                .onSubmit { viewModel.startFetch() }
            fetchState
        }
        .padding(.leading, 16)
        .padding(.trailing, 8)
        .frame(height: 46)
        .background(Theme.card, in: RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(linkFieldFocused || viewModel.showsFound ? Theme.accent : Theme.line))
    }

    /// At the end of the field: the button that looks the link up, how that
    /// is going, or what the link turned out to be.
    @ViewBuilder
    private var fetchState: some View {
        if viewModel.loading {
            // Spinner *and* a way out: a stalled extraction otherwise left
            // this spinning with nothing to press until the 90s timeout.
            // Cancel kills the yt-dlp process, not just the Swift task.
            ProgressView().controlSize(.small)
            Button(t("home.fetchCancel")) { viewModel.cancelFetch() }.quietButtonStyle()
        } else if viewModel.showsFound {
            Chip(text: foundText, systemImage: "checkmark", color: Theme.good, background: Theme.goodSoft).padding(.trailing, 4)
        } else {
            // The main action until something is found; Download is after that.
            let isDisabled = viewModel.url.trimmingCharacters(in: .whitespaces).isEmpty
            if viewModel.info == nil, viewModel.fileLink == nil, viewModel.torrent == nil {
                Button { viewModel.startFetch() } label: { MainButtonLabel(title: t("home.fetchInfo")) }
                    .mainButtonStyle()
                    .disabled(isDisabled)
            } else {
                Button(t("home.fetchInfo")) { viewModel.startFetch() }.quietButtonStyle().disabled(isDisabled)
            }
        }
    }

    private var foundText: String {
        if let link = viewModel.fileLink { return t(link.otherFiles.isEmpty ? "add.foundFile" : "add.foundFiles") }
        if viewModel.torrent != nil { return t("add.foundTorrent") }
        guard let info = viewModel.info, info.formats.contains(where: \.hasVideo) else {
            return t(viewModel.selectsAudio ? "add.foundAudio" : "add.foundPhoto")
        }
        return t("add.foundVideo")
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
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 14) {
                IconTile(
                    systemImage: OrganizationStore.shared.rules
                        .classify(fileName: viewModel.fileName, url: link.url, contentType: link.contentType).systemImage,
                    size: 52
                )
                VStack(alignment: .leading, spacing: 5) {
                    TextField(t("home.fileName"), text: $viewModel.fileName)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 14, weight: .semibold))
                    Text([fileType(of: viewModel.fileName).localizedDescription ?? link.contentType, link.size.map { Figures.size($0) }]
                        .compactMap { $0 }.joined(separator: " · "))
                        .font(.system(size: 12.5))
                        .foregroundStyle(Theme.tertiary)
                }
            }
            VStack(spacing: 0) {
                SaveToRow(folder: viewModel.fileOutputDir) { viewModel.fileOutputDir = $0 }
                AddRow(icon: "pause.circle", title: t("home.fileResumable")) {
                    Label(
                        link.canResume ? t("home.fileResumable.yes") : t("home.fileResumable.no"),
                        systemImage: link.canResume ? "checkmark" : "exclamationmark.triangle"
                    )
                    .foregroundStyle(link.canResume ? Theme.text : Theme.warning)
                }
                AddRow(icon: "checkmark.shield", title: t("home.fileChecksum")) {
                    TextField(t("home.fileChecksum"), text: $viewModel.fileChecksum, prompt: Text(t("home.fileChecksumPrompt")))
                        .textFieldStyle(.roundedBorder)
                        .labelsHidden()
                }
                if !link.mirrors.isEmpty {
                    AddRow(icon: "server.rack", title: t("home.fileMirrors")) {
                        Text(t("home.fileMirrorsCount", ["count": "\(link.mirrors.count)"])).foregroundStyle(Theme.text)
                    }
                }
            }
            .card(radius: 14)
            RoomWarning(size: link.size, free: freeSpace)
            if !link.otherFiles.isEmpty {
                Label(
                    t(
                        link.folder == nil ? "home.fileMetalinkMore" : "home.fileFolderMore",
                        ["count": "\(link.otherFiles.count)", "folder": String(link.folder?.split(separator: "/").first ?? "")]
                    ),
                    systemImage: "doc.on.doc"
                )
                .font(.caption)
                .foregroundStyle(Theme.tertiary)
            }
        }
    }

    private func fileType(of name: String) -> UTType {
        UTType(filenameExtension: (name as NSString).pathExtension) ?? .data
    }

    /// A video, a song or a photo post: a few choices of quality, the whole
    /// list of formats one click further, and where it goes.
    private func infoSection(_ info: VideoInfo) -> some View {
        let choices = info.qualityChoices
        return VStack(alignment: .leading, spacing: 16) {
            infoHeader(info)
            if choices.isEmpty {
                formatList(info)
            } else {
                VStack(alignment: .leading, spacing: 10) {
                    Text(t("home.format.quality")).font(.system(size: 13.5, weight: .semibold)).foregroundStyle(Theme.text)
                        .accessibilityAddTraits(.isHeader)
                    HStack(spacing: 10) {
                        ForEach(choices) { choice in
                            QualityTile(choice: choice, isSelected: choice.id == viewModel.selectedFormatId) {
                                viewModel.selectedFormatId = choice.id
                            }
                        }
                    }
                    // A lone tile isn't stretched across the sheet.
                    .frame(maxWidth: choices.count < 3 ? CGFloat(choices.count) * 230 : .infinity)
                    Button { showsAllFormats.toggle() } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "chevron.right")
                                .font(.system(size: 10, weight: .bold))
                                .rotationEffect(.degrees(showsAllFormats ? 90 : 0))
                            Text(t("add.allFormats", ["count": "\(info.formats.count)"]))
                        }
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(Theme.accent)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityValue(t(showsAllFormats ? "add.expanded" : "add.collapsed"))
                    if showsAllFormats { formatList(info) }
                }
            }
            VStack(spacing: 0) {
                SaveToRow(folder: viewModel.mediaFolder) { viewModel.mediaOutputDir = $0 }
                if !viewModel.offeredSubtitles.isEmpty {
                    AddRow(icon: "captions.bubble", title: t("add.subtitles")) {
                        Text(verbatim: viewModel.offeredSubtitles.map(languageName).joined(separator: ", "))
                            .fontWeight(.semibold)
                            .foregroundStyle(viewModel.subtitles ? Theme.text : Theme.tertiary)
                            .lineLimit(1)
                        Spacer(minLength: 8)
                        rowSwitch(t("add.subtitles"), isOn: $viewModel.subtitles)
                    }
                }
                // Only offered when the video actually has chapters — yt-dlp
                // would simply produce nothing extra otherwise, which reads
                // as the toggle being broken.
                if info.chapterCount > 0 {
                    AddRow(icon: "scissors", title: t("add.chapters")) {
                        Text(t("home.splitChapters", ["count": String(info.chapterCount)])).foregroundStyle(Theme.text)
                        Spacer(minLength: 8)
                        rowSwitch(t("home.splitChapters", ["count": String(info.chapterCount)]), isOn: $viewModel.splitChapters)
                    }
                }
            }
            .card(radius: 14)
        }
    }

    private func rowSwitch(_ name: String, isOn: Binding<Bool>) -> some View {
        Toggle(name, isOn: isOn).toggleStyle(.switch).controlSize(.small).labelsHidden()
    }

    private func languageName(_ code: String) -> String {
        let locale = Locale(identifier: LocalizationCenter.shared.locale.rawValue)
        let name = locale.localizedString(forIdentifier: code) ?? code
        return name.prefix(1).capitalized(with: locale) + name.dropFirst()
    }

    private func infoHeader(_ info: VideoInfo) -> some View {
        let picture = info.thumbnail.flatMap(URL.init(string:))
        return HStack(alignment: .center, spacing: 16) {
            AsyncImage(url: picture) { phase in
                if let image = phase.image {
                    image.resizable().aspectRatio(contentMode: .fill)
                } else if picture != nil, phase.error == nil {
                    // The block of the placeholder before this card, still there.
                    SkeletonBlock(height: 99)
                } else {
                    ZStack {
                        Theme.accentSoft
                        Image(systemName: info.formats.contains(where: \.hasVideo) ? "play" : viewModel.selectsAudio ? "music.note" : "photo")
                            .font(.system(size: 26))
                            .foregroundStyle(Theme.accent)
                    }
                }
            }
            .frame(width: 176, height: 99)
            .clipShape(RoundedRectangle(cornerRadius: 14))
            .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 6) {
                Text(verbatim: info.title)
                    .font(.system(size: 18, weight: .bold))
                    .foregroundStyle(Theme.text)
                    .lineLimit(2)
                    .textSelection(.enabled)
                Text(verbatim: [
                    info.uploader, info.duration.flatMap { $0 > 0 ? TimeText.short(Int($0)) : nil }, viewModel.platform,
                ].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · "))
                    .font(.system(size: 13))
                    .foregroundStyle(Theme.tertiary)
                    .lineLimit(1)
                HStack(spacing: 8) {
                    Chip(text: t("add.formats", ["count": "\(info.formats.count)"]))
                    if !info.subtitleLanguages.isEmpty {
                        Chip(text: t("add.subtitleCount", ["count": "\(info.subtitleLanguages.count)"]))
                    }
                }
            }
            Spacer(minLength: 0)
        }
    }

    /// Every format the site has: the pictures from the largest, the sounds
    /// from the best, then a photo post's files.
    private func formatList(_ info: VideoInfo) -> some View {
        let formats = info.formats.filter(\.hasVideo).sorted { ($0.height ?? 0) > ($1.height ?? 0) }
            + info.formats.filter { $0.hasAudio && !$0.hasVideo }.sorted { ($0.tbr ?? 0) > ($1.tbr ?? 0) }
            + info.formats.filter { !$0.hasVideo && !$0.hasAudio }.sorted { ($0.filesize ?? 0) > ($1.filesize ?? 0) }
        return VStack(alignment: .leading, spacing: 8) {
            LazyVStack(spacing: 0) {
                ForEach(formats) { format in
                    formatRow(format)
                        .overlay(alignment: .top) {
                            if format.id != formats.first?.id { Rectangle().fill(Theme.line).frame(height: 1) }
                        }
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 14))
            .card(radius: 14)
            if formats.contains(where: { $0.hasVideo && !$0.hasAudio }) {
                Text(t("home.noAudioHint")).font(.caption).foregroundStyle(Theme.tertiary)
            }
        }
    }

    private func formatRow(_ format: VideoFormat) -> some View {
        let isSelected = format.id == viewModel.selectedFormatId
        return Button {
            viewModel.selectedFormatId = format.id
        } label: {
            HStack(spacing: 14) {
                RadioMark(isSelected: isSelected)
                Image(systemName: format.hasVideo ? "film" : format.hasAudio ? "music.note" : "photo").frame(width: 16)
                Text(verbatim: qualityLabel(format))
                    .fontWeight(.semibold)
                    .foregroundStyle(Theme.text)
                    .frame(width: 74, alignment: .leading)
                Text(verbatim: format.fps.map { "\(Int($0.rounded())) fps" } ?? "—").frame(width: 56, alignment: .leading)
                Text(verbatim: codecLabel(format)).frame(width: 130, alignment: .leading)
                Text(verbatim: format.ext.uppercased()).frame(width: 52, alignment: .leading)
                Text(format.hasAudio ? t("home.hasAudio") : t("home.noAudio")).frame(width: 90, alignment: .leading)
                Spacer(minLength: 0)
                Text(verbatim: format.filesize.map { Figures.size($0) } ?? "—").monospacedDigit()
            }
            .font(.system(size: 12.5))
            .foregroundStyle(Theme.tertiary)
            .lineLimit(1)
            .padding(.horizontal, 16)
            .frame(height: 36)
            .background(isSelected ? Theme.accentSoft : .clear)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private func qualityLabel(_ format: VideoFormat) -> String {
        if let height = format.height { return "\(height)p" }
        if let tbr = format.tbr { return "\(Int(tbr)) kbps" }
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
                .foregroundStyle(Theme.tertiary)
                .lineLimit(1)
                .truncationMode(.middle)
            }
        } else {
            Text(t("home.batchTooMany", ["max": "\(BatchPattern.maxLinks)"]))
                .font(.caption)
                .foregroundStyle(Theme.warning)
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
                    .scrollContentBackground(.hidden)
                    .padding(.top, 8)
                if viewModel.batchText.isEmpty {
                    Text(t("home.batchPlaceholder"))
                        .foregroundStyle(Theme.tertiary)
                        .padding(.top, 8).padding(.leading, 5)
                        .allowsHitTesting(false)
                }
            }
            .padding(.horizontal, 10)
            .frame(minHeight: 140)
            .card(radius: 14)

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
                        case .done: Image(systemName: "checkmark.circle.fill").foregroundStyle(Theme.good)
                        case .skipped: Image(systemName: "arrow.uturn.right.circle").foregroundStyle(Theme.tertiary)
                        case .error: Image(systemName: "xmark.circle.fill").foregroundStyle(Theme.bad)
                        }
                        if item.status == .skipped {
                            // The note alone wouldn't say which link was left out.
                            Text(verbatim: item.url).lineLimit(1).truncationMode(.middle)
                            Text(item.message ?? "").foregroundStyle(Theme.tertiary).lineLimit(1)
                        } else {
                            Text(item.message ?? item.url).lineLimit(1).truncationMode(.tail)
                        }
                    }
                }
                .listStyle(.inset)
                .scrollContentBackground(.hidden)
                .frame(height: min(CGFloat(viewModel.batchItems.count) * 28 + 16, 280))
                .card(radius: 14)
            }
        }
    }
}
