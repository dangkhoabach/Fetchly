import AppKit
import FetchlyCore
import SwiftUI

/// Ports `pages/Settings.tsx`. Plain `@AppStorage`, no view model — every key
/// matches what `AppSettings`'s read-only helpers (Add sheet/Watch/download flow)
/// already look up, so a change here takes effect on the very next fetch/
/// download without any extra wiring.
///
/// Lives as its own sidebar tab in `ContentView` (not a separate `Settings {}`
/// scene/window) so the app menu's Cmd+, and the menu bar tray's "Settings…"
/// item both land on this exact same view instead of two different surfaces.
struct SettingsView: View {
    @AppStorage("dkb-downloader:outputDir") private var outputDir = ""
    @AppStorage("dkb-downloader:outputFormat") private var outputFormat = "mp4"
    @AppStorage("dkb-downloader:theme") private var theme = "system"
    @AppStorage("dkb-downloader:notificationsEnabled") private var notificationsEnabled = true
    @AppStorage("dkb-downloader:embedMetadata") private var embedMetadata = false
    @AppStorage("dkb-downloader:cookiesBrowser") private var cookiesBrowser = "none"
    @AppStorage("dkb-downloader:cookiesFile") private var cookiesFile = ""
    @AppStorage("dkb-downloader:maxConcurrentDownloads") private var maxConcurrentDownloads = 3
    @AppStorage("dkb-downloader:clipboardSuggestions") private var clipboardSuggestions = true
    @State private var speedLimit = AppSettings.speedLimitBytes()
    @AppStorage("dkb-downloader:subtitleLanguages") private var subtitleLanguages = "en,vi"
    @AppStorage("dkb-downloader:httpConnections") private var httpConnections = 0
    @AppStorage("dkb-downloader:perHostConnections") private var perHostConnections = 8
    @AppStorage("dkb-downloader:resumeOnLaunch") private var resumeOnLaunch = true
    @AppStorage("dkb-downloader:preventSleep") private var preventSleep = true
    @AppStorage("dkb-downloader:spotlightLibrary") private var spotlightLibrary = true

    @State private var ytdlpVersion: String?
    @State private var checkingYtdlpUpdate = false
    @State private var ytdlpUpdateMessage: String?
    @State private var automaticUpdateChecks = AppUpdater.automaticallyChecksForUpdates

    var body: some View {
        Form {
            Section(t("settings.section.output")) {
                HStack {
                    LabeledContent(t("settings.outputDir")) {
                        Text(verbatim: outputDir).foregroundStyle(Theme.tertiary).lineLimit(1).truncationMode(.middle)
                    }
                    Button(t("settings.browse")) {
                        if let picked = OutputDirWarningView.pickOutputDir(current: outputDir) { outputDir = picked }
                    }
                }
                OutputDirWarningView()
                Toggle(t("settings.spotlight"), isOn: $spotlightLibrary)
                    .onChange(of: spotlightLibrary) { _, _ in LibrarySpotlight.sync() }
                Text(t("settings.spotlightHint")).font(.caption).foregroundStyle(Theme.tertiary)
            }

            Section(t("settings.section.appearance")) {
                // Its choices say what it is, and with a name beside them they
                // don't fit the smallest window.
                Picker(t("settings.theme"), selection: $theme) {
                    Text(t("settings.theme.light")).tag("light")
                    Text(t("settings.theme.dark")).tag("dark")
                    Text(t("settings.theme.system")).tag("system")
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()

                RowPicker(t("settings.language"), selection: Binding(
                    get: { LocalizationCenter.shared.locale },
                    set: { LocalizationCenter.shared.locale = $0 }
                )) {
                    Text("VI").tag(AppLocale.vi)
                    Text("EN").tag(AppLocale.en)
                }
                .pickerStyle(.segmented)
            }

            Section(t("settings.section.downloads")) {
                RowPicker(t("settings.maxConcurrent"), selection: $maxConcurrentDownloads) {
                    ForEach([1, 2, 3, 5, 10], id: \.self) { count in
                        Text("\(count)").tag(count)
                    }
                }
                // Takes effect on the running manager straight away: raising
                // it admits whatever is already waiting, lowering it only
                // applies to downloads that haven't started yet.
                .onChange(of: maxConcurrentDownloads) { _, value in
                    Task { await AppServices.downloadManager.setMaxConcurrent(value) }
                }
                Text(t("settings.maxConcurrentHint")).font(.caption).foregroundStyle(Theme.tertiary)
                Toggle(t("settings.clipboardSuggestions"), isOn: $clipboardSuggestions)
                Text(t("settings.clipboardSuggestionsHint")).font(.caption).foregroundStyle(Theme.tertiary)
                LimitPicker(
                    t("settings.rateLimit"), .megabytesPerSecond, [1, 2, 5, 10, 20, 50], none: t("settings.rateLimit.unlimited"),
                    selection: $speedLimit
                )
                .onChange(of: speedLimit) { _, value in
                    AppSettings.setSpeedLimitBytes(value)
                    QueuePolicyController.shared.evaluate()
                }
                Text(t("settings.rateLimitHint")).font(.caption).foregroundStyle(Theme.tertiary)
                RowPicker(t("settings.connections"), selection: $httpConnections) {
                    Text(t("settings.connections.automatic")).tag(0)
                    ForEach([1, 2, 3, 4, 6, 8, 12, 16], id: \.self) { Text("\($0)").tag($0) }
                }
                .onChange(of: httpConnections) { _, _ in
                    Task { await AppServices.downloadManager.setHTTPConnections(AppSettings.httpConnections()) }
                }
                RowPicker(t("settings.perHostConnections"), selection: $perHostConnections) {
                    ForEach([1, 2, 4, 6, 8, 12, 16], id: \.self) { Text("\($0)").tag($0) }
                }
                .onChange(of: perHostConnections) { _, value in
                    Task { await AppServices.downloadManager.setPerHostConnections(value) }
                }
                Text(t("settings.connectionsHint")).font(.caption).foregroundStyle(Theme.tertiary)
                Toggle(t("settings.resumeOnLaunch"), isOn: $resumeOnLaunch)
                Toggle(t("settings.preventSleep"), isOn: $preventSleep)
                    .onChange(of: preventSleep) { _, _ in DownloadListStore.shared.updateSleepActivity() }
                RowPicker(t("settings.outputFormat"), selection: $outputFormat) {
                    Text("MP4").tag("mp4")
                    Text("MKV").tag("mkv")
                }
                Text(t("settings.outputFormatHint")).font(.caption).foregroundStyle(Theme.tertiary)
                Toggle(t("settings.embedMetadata"), isOn: $embedMetadata)
                Text(t("settings.embedMetadataHint")).font(.caption).foregroundStyle(Theme.tertiary)
                // Only has an effect with embedding on — that's what pulls
                // subtitles in to begin with.
                LabeledContent(t("settings.subtitleLanguages")) {
                    TextField(t("settings.subtitleLanguages"), text: $subtitleLanguages)
                        .labelsHidden()
                        .accessibilityLabel(t("settings.subtitleLanguages"))
                        .multilineTextAlignment(.trailing)
                        .frame(maxWidth: 200)
                }
                .disabled(!embedMetadata)
                Text(t("settings.subtitleLanguagesHint")).font(.caption).foregroundStyle(Theme.tertiary)
                // An exported file wins over the browser picker (yt-dlp
                // refuses both at once), so the picker is disabled rather
                // than left looking as though it still applies.
                RowPicker(t("settings.cookiesBrowser"), selection: $cookiesBrowser) {
                    Text(t("settings.cookiesBrowser.none")).tag("none")
                    Text(t("settings.cookiesBrowser.safari")).tag("safari")
                    Text(t("settings.cookiesBrowser.chrome")).tag("chrome")
                    Text(t("settings.cookiesBrowser.firefox")).tag("firefox")
                    Text(t("settings.cookiesBrowser.edge")).tag("edge")
                    Text(t("settings.cookiesBrowser.brave")).tag("brave")
                }
                .disabled(!cookiesFile.isEmpty)
                Text(t("settings.cookiesBrowserHint")).font(.caption).foregroundStyle(Theme.tertiary)

                HStack {
                    Text(t("settings.cookiesFile"))
                    Spacer()
                    Text(cookiesFile.isEmpty ? t("settings.cookiesFile.none") : (cookiesFile as NSString).lastPathComponent)
                        .foregroundStyle(Theme.tertiary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Button(t("settings.cookiesFile.choose")) { browseCookiesFile() }
                    if !cookiesFile.isEmpty {
                        Button(t("settings.cookiesFile.clear")) { cookiesFile = "" }
                    }
                }
                // A path saved earlier can stop resolving — the file was
                // moved, or it lived in a folder that's since gone. Silently
                // ignoring it (which is what AppSettings does) would look
                // like the setting simply stopped working.
                if !cookiesFile.isEmpty, !FileManager.default.fileExists(atPath: cookiesFile) {
                    Text(t("settings.cookiesFileMissing")).font(.caption).foregroundStyle(Theme.warning)
                } else {
                    Text(t("settings.cookiesFileHint")).font(.caption).foregroundStyle(Theme.tertiary)
                }
            }

            ScheduleSection()
            ConditionsSection()
            CategoriesSection()
            ServerRulesSection()
            BrowsersSection()
            TorrentsSection()

            Section(t("settings.section.ytdlp")) {
                HStack {
                    Text(t("settings.ytdlpVersion", ["version": ytdlpVersion ?? "…"]))
                    Spacer()
                    if checkingYtdlpUpdate {
                        ProgressView().controlSize(.small)
                    } else {
                        Button(t("settings.checkYtdlpUpdate")) { Task { await checkYtdlpUpdate() } }
                    }
                }
                if let ytdlpUpdateMessage {
                    Text(ytdlpUpdateMessage).font(.caption).foregroundStyle(Theme.tertiary)
                }
            }

            Section(t("settings.section.updates")) {
                Toggle(t("settings.autoUpdateChecks"), isOn: Binding(
                    get: { automaticUpdateChecks },
                    set: {
                        automaticUpdateChecks = $0
                        AppUpdater.automaticallyChecksForUpdates = $0
                    }
                ))
                Text(t("settings.autoUpdateChecksHint")).font(.caption).foregroundStyle(Theme.tertiary)
                HStack {
                    Spacer()
                    Button(t("settings.checkAppUpdateNow")) { AppUpdater.checkForUpdates() }
                }
            }

            Section(t("settings.notifications")) {
                Toggle(t("settings.notifications"), isOn: $notificationsEnabled)
                    .onChange(of: notificationsEnabled) { _, enabled in
                        guard enabled else { return }
                        Task {
                            await NotificationManager.shared.requestAuthorization()
                            await NotificationManager.shared.notify(
                                title: t("app.name"), body: t("settings.notificationsHint"), route: nil
                            )
                        }
                    }
                Text(t("settings.notificationsHint")).font(.caption).foregroundStyle(Theme.tertiary)
                HStack {
                    Spacer()
                    Button(t("settings.openSettings")) { NotificationManager.openSystemNotificationSettings() }
                }
            }
        }
        .cardForm()
        .onAppear {
            if outputDir.isEmpty { outputDir = AppSettings.ensureOutputDir() }
            // Sparkle's first-launch prompt can change this after the view was built.
            automaticUpdateChecks = AppUpdater.automaticallyChecksForUpdates
        }
        .task { ytdlpVersion = await queryYtdlpVersion() }
    }

    private func queryYtdlpVersion() async -> String {
        guard let runner = try? ProcessRunner(executableURL: AppServices.ytdlpURL, arguments: ["--version"]) else {
            return "?"
        }
        var stdout = ""
        for await event in runner.events {
            if case .stdoutLine(let line) = event { stdout += line }
        }
        return stdout.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func checkYtdlpUpdate() async {
        checkingYtdlpUpdate = true
        defer { checkingYtdlpUpdate = false }
        do {
            if let newVersion = try await AppServices.ytdlpUpdater.updateIfNeeded() {
                ytdlpVersion = newVersion
                ytdlpUpdateMessage = t("settings.ytdlpUpdateDownloaded", ["version": newVersion])
            } else {
                ytdlpUpdateMessage = t("settings.ytdlpUpToDate")
            }
        } catch {
            ytdlpUpdateMessage = t("settings.ytdlpUpdateError")
        }
    }

    /// Any file, not just one named cookies.txt — browser extensions export
    /// these under all sorts of names, and the format is what matters.
    private func browseCookiesFile() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.allowsMultipleSelection = false
        if !cookiesFile.isEmpty {
            panel.directoryURL = URL(fileURLWithPath: cookiesFile).deletingLastPathComponent()
        }
        guard panel.runModal() == .OK, let url = panel.url else { return }
        cookiesFile = url.path
    }
}
