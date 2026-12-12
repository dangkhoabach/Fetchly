import AppKit
import FetchlyCore

/// Links from outside the app (a `fetchly://` or `magnet:` link, a `.torrent`
/// file, the Services menu, a drop on the Dock icon or the menu bar icon, ⌘V
/// in the window) go to Home: one
/// link is looked up there, several fill the batch box. The user sees what
/// they are and starts the download, so nothing another app sends starts
/// by itself.
@MainActor
enum LinkInbox {
    /// Files, `fetchly://` and `magnet:` links the system opens with the app.
    static func open(_ urls: [URL]) {
        for url in urls where !url.isFileURL {
            if let request = IncomingLinks.addRequest(from: url) {
                receive([request.url], referrer: request.referrer)
            } else if url.scheme?.lowercased() == "magnet", let link = IncomingLinks.downloadLink(url.absoluteString) {
                receive([link])
            }
        }
        let fromFiles = urls.filter(\.isFileURL).flatMap(IncomingLinks.links(inFile:))
        if urls.contains(where: \.isFileURL) { receive(fromFiles) }
    }

    /// The links on a pasteboard: links and files dragged, or text.
    static func links(on pasteboard: NSPasteboard) -> [String] {
        let urls = pasteboard.readObjects(forClasses: [NSURL.self]) as? [URL] ?? []
        var links = urls.flatMap { $0.isFileURL ? IncomingLinks.links(inFile: $0) : IncomingLinks.links(in: $0.absoluteString) }
        if links.isEmpty, let text = pasteboard.string(forType: .string) {
            links = IncomingLinks.links(in: text)
        }
        return links
    }

    static func receive(_ links: [String], referrer: String? = nil) {
        guard !links.isEmpty else { return NSSound.beep() }
        let navigation = AppNavigationState.shared
        if links.count == 1 {
            navigation.pendingReferrer = referrer
            navigation.pendingFetchUrl = links[0]
        } else {
            navigation.pendingBatchText = links.joined(separator: "\n")
        }
        navigation.selectedSection = .home
        WindowPresenter.showMainWindow()
    }
}

/// "Download with Fetchly" in the Services menu of every app, also what the
/// Dock hands over when text or a link is dropped on the app's icon.
final class LinkService: NSObject {
    @MainActor @objc func downloadLinks(
        _ pasteboard: NSPasteboard, userData: String?, error: AutoreleasingUnsafeMutablePointer<NSString?>
    ) {
        LinkInbox.receive(LinkInbox.links(on: pasteboard))
    }
}
