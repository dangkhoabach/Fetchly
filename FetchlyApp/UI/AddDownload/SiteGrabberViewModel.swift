import FetchlyCore
import Foundation
import Observation

/// Reads a site's pages and lists the files they link to, for the Add
/// sheet's "Grab a site" tab.
@Observable
@MainActor
final class SiteGrabberViewModel {
    var address = ""
    var depth = 1
    var sameSite = true
    /// The kinds shown and downloaded; pages and other files are off at first.
    var kinds: Set<SiteFile.Kind> = [.images, .documents, .media, .archives]
    var outputDir = AppSettings.ensureOutputDir()
    var chosen: Set<URL> = []
    private(set) var files: [SiteFile] = []
    private(set) var progress: SiteGrabProgress?
    private(set) var scanning = false
    private(set) var scanned = false
    private(set) var starting = false
    var errorMessage: String?
    private var scanTask: Task<Void, Never>?

    var shown: [SiteFile] { files.filter { kinds.contains($0.kind) } }
    var chosenShown: [SiteFile] { shown.filter { chosen.contains($0.url) } }

    func count(_ kind: SiteFile.Kind) -> Int { files.count(where: { $0.kind == kind }) }

    func scan() {
        let text = address.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: text), ["http", "https"].contains(url.scheme?.lowercased()), url.host != nil else {
            errorMessage = t("siteGrab.invalidAddress")
            return
        }
        errorMessage = nil
        files = []
        chosen = []
        progress = nil
        scanning = true
        scanned = false
        let options = SiteGrabOptions(depth: depth, sameSite: sameSite, userAgent: AppServices.userAgent)
        scanTask = Task {
            let found = await SiteGrabber().scan(url, options: options) { progress in
                Task { @MainActor in self.progress = progress }
            }
            files = found
            chosen = Set(found.map(\.url))
            scanning = false
            scanned = true
            if found.isEmpty { errorMessage = t("siteGrab.nothingFound") }
        }
    }

    /// Stops reading pages; what was found so far stays in the list.
    func stop() {
        scanTask?.cancel()
    }

    func chooseAll(_ on: Bool) {
        let urls = shown.map(\.url)
        if on { chosen.formUnion(urls) } else { chosen.subtract(urls) }
    }

    /// Starts the chosen files, each in its site folder under the chosen
    /// folder. Files downloaded before are skipped. True when any started.
    func download() async -> Bool {
        starting = true
        defer { starting = false }
        let base = outputDir.isEmpty ? AppSettings.ensureOutputDir() : outputDir
        var started = 0
        for file in chosenShown {
            let link = file.url.absoluteString
            if (try? AppServices.downloadRepo.duplicate(of: link)) != nil { continue }
            let request = StartDownloadRequest(
                url: link, title: file.name, formatSelector: "",
                outputDir: (base as NSString).appendingPathComponent(file.folder), outputFormat: "", fileName: file.name
            )
            do {
                _ = try await AppServices.downloadManager.start(request, kind: .http)
                started += 1
            } catch {
                errorMessage = "\(t("home.downloadStartError")): \(error)"
                return started > 0
            }
        }
        if started == 0 { errorMessage = t("siteGrab.allKnown") }
        return started > 0
    }
}
