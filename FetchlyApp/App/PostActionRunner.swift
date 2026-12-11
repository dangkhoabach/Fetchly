import AppKit
import FetchlyCore

/// Runs what the finished file's category asks for, in order: extract,
/// delete the archive, convert, run a Shortcut, then open or show the
/// result. A step that fails is reported and the rest still run.
@MainActor
enum PostActionRunner {
    static func run(downloadId: Int64, outputPath: String) {
        guard let row = DownloadListStore.shared.all.first(where: { $0.id == downloadId })
            ?? (try? AppServices.downloadRepo.list())?.first(where: { $0.id == downloadId })
        else { return }
        var finished = row
        finished.outputPath = outputPath
        let rules = OrganizationStore.shared.rules
        let actions = rules.settings(for: rules.category(of: finished)).actions
        guard !actions.isEmpty else { return }

        Task {
            var shown = URL(fileURLWithPath: outputPath)
            var failures: [String] = []
            if actions.extract, PostProcessor.canExtract(outputPath) {
                do {
                    shown = try await PostProcessor.extract(outputPath)
                    // With the archive gone, the Library row points at what came
                    // out of it and stays among the archives.
                    if actions.deleteArchive,
                       (try? FileManager.default.trashItem(at: URL(fileURLWithPath: outputPath), resultingItemURL: nil)) != nil {
                        try? AppServices.downloadRepo.setOutputPath(id: downloadId, outputPath: shown.path)
                        if row.category == nil { try? AppServices.downloadRepo.setCategory(id: downloadId, .archive) }
                    }
                } catch {
                    failures.append(error.localizedDescription)
                }
            }
            if let preset = actions.convert {
                do {
                    shown = try await PostProcessor.convert(outputPath, to: preset, ffmpeg: AppServices.ffmpegURL)
                } catch {
                    failures.append(error.localizedDescription)
                }
            }
            if let shortcut = actions.shortcut?.trimmingCharacters(in: .whitespaces), !shortcut.isEmpty {
                do {
                    try await PostProcessor.runShortcut(shortcut, input: shown.path)
                } catch {
                    failures.append(error.localizedDescription)
                }
            }
            if actions.reveal { NSWorkspace.shared.activateFileViewerSelecting([shown]) }
            if actions.open { NSWorkspace.shared.open(shown) }
            if !failures.isEmpty, AppSettings.notificationsEnabled() {
                await NotificationManager.shared.notify(
                    title: t("notification.postActionFailed.title"),
                    body: "\(row.title): \(failures.joined(separator: " · "))", route: "library"
                )
            }
        }
    }
}
