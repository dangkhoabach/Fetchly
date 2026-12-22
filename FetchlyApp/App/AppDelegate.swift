import AppKit
import CoreSpotlight
import FetchlyCore

/// Minimal AppKit glue for the 2 behaviors SwiftUI Scenes don't expose (copied
/// from SignalBar): keep running after the last window closes,
/// and reopen on Dock click.
final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationWillFinishLaunching(_ notification: Notification) {
        LegacyBundleName.moveIfNeeded()
        // yt-dlp needs a JavaScript runtime for YouTube and looks for Deno on
        // the PATH: the one bundled with the app comes first, before any
        // yt-dlp starts.
        if let bin = Bundle.main.resourceURL?.appendingPathComponent("bin").path {
            setenv("PATH", bin + ":" + (ProcessInfo.processInfo.environment["PATH"] ?? "/usr/bin:/bin"), 1)
        }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        // The copy at the new path is starting; this one only waits to quit.
        guard !LegacyBundleName.isRelaunching else { return }
        // Opened at login: straight to the menu bar, the way closing the
        // window leaves it.
        if LoginItem.openedAtLogin() {
            DispatchQueue.main.async {
                NSApp.hide(nil)
                NSApp.setActivationPolicy(.accessory)
            }
        }
        MenuBarStatsViewModel.shared.start()
        StatusBarController.shared.start()
        BackgroundServices.start()
        _ = AppUpdater.shared // starts Sparkle's check-on-launch loop
        presentDatabaseRecoveryAlertIfNeeded()
        observeSleepAndWake()
        NSApp.servicesProvider = linkService
        NSUpdateDynamicServices()
        pasteLinksAnywhere()
        BrowserBridge.start()
    }

    private let linkService = LinkService()

    /// `fetchly://` links, and `.webloc` or text files dropped on the Dock
    /// icon or opened with the app.
    func application(_ application: NSApplication, open urls: [URL]) {
        LinkInbox.open(urls)
    }

    /// A download chosen in Spotlight.
    func application(
        _ application: NSApplication, continue userActivity: NSUserActivity,
        restorationHandler: @escaping ([any NSUserActivityRestoring]) -> Void
    ) -> Bool {
        guard userActivity.activityType == CSSearchableItemActionType,
              let identifier = userActivity.userInfo?[CSSearchableItemActivityIdentifier] as? String
        else { return false }
        return LibrarySpotlight.open(identifier: identifier)
    }

    /// ⌘V in the main window outside a text field, or in the menu bar panel,
    /// pastes the links on the clipboard into the Add sheet.
    private func pasteLinksAnywhere() {
        // Key events arrive on the main thread.
        NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            guard event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command,
                  event.charactersIgnoringModifiers == "v"
            else { return event }
            let windowNumber = event.windowNumber
            let handled = MainActor.assumeIsolated { () -> Bool in
                guard let window = NSApp.window(withWindowNumber: windowNumber) else { return false }
                if window is MenuBarPanel {
                    StatusBarController.shared.pasteLinks()
                    return true
                }
                guard !WindowPresenter.mainWindows(in: [window]).isEmpty, !(window.firstResponder is NSText)
                else { return false }
                let links = LinkInbox.links(on: .general)
                guard !links.isEmpty else { return false }
                LinkInbox.receive(links)
                return true
            }
            return handled ? nil : event
        }
    }

    /// File downloads store their progress before the Mac sleeps and open
    /// their connections again after it wakes, when the old ones are dead.
    private func observeSleepAndWake() {
        let center = NSWorkspace.shared.notificationCenter
        center.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: nil) { _ in
            Task { await AppServices.downloadManager.systemWillSleep() }
        }
        center.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: nil) { _ in
            Task { await AppServices.downloadManager.systemDidWake() }
        }
    }

    /// The database file couldn't be opened this launch and had to be
    /// replaced — say so once, so the resulting empty history reads as a
    /// recovery rather than the app silently losing everything.
    @MainActor
    private func presentDatabaseRecoveryAlertIfNeeded() {
        // Touch `shared` first: it's lazily initialized and `recovery` only
        // gets set while that initializer runs, which nothing above is
        // guaranteed to have triggered yet (both start() calls do their DB
        // work inside a Task).
        _ = AppDatabase.shared
        guard let recovery = AppDatabase.recovery else { return }

        let alert = NSAlert()
        alert.messageText = t("db.recovered.title")
        switch recovery {
        case .replacedUnopenableFile(let backupPath):
            alert.informativeText = t("db.recovered.replaced", ["path": backupPath])
        case .inMemoryFallback:
            alert.informativeText = t("db.recovered.inMemory")
        }
        alert.runModal()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    /// Without this, quitting (Cmd+Q or a kill) mid-download leaves the
    /// yt-dlp/ffmpeg child process orphaned, still writing into its work
    /// folder indefinitely. `.terminateLater` holds the quit until
    /// `shutdown()` has paused every download (at most a few seconds), then
    /// replies to let AppKit actually terminate. The paused downloads and the
    /// queue are in the database for the next launch, which continues the
    /// ones that were running unless the setting says otherwise. Sparkle
    /// quits the app through here too before it installs an update.
    ///
    /// A quit the user asked for while torrents download or share asks
    /// first; a logout, a restart and Sparkle's update don't.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        let asks = AppSettings.askBeforeQuittingTorrents() && !AppUpdater.isRelaunching && !Self.systemIsQuitting
        Task {
            if asks {
                let count = await AppServices.downloadManager.activeTorrentCount()
                if count > 0, !confirmQuit(torrents: count) {
                    sender.reply(toApplicationShouldTerminate: false)
                    return
                }
            }
            await AppServices.downloadManager.shutdown(resumeAtNextLaunch: AppSettings.resumeOnLaunch())
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    /// The quit comes from a logout, a restart or a shutdown.
    @MainActor
    private static var systemIsQuitting: Bool {
        NSAppleEventManager.shared().currentAppleEvent?.attributeDescriptor(forKeyword: kAEQuitReason) != nil
    }

    @MainActor
    private func confirmQuit(torrents count: Int) -> Bool {
        let alert = NSAlert()
        alert.messageText = t("quit.torrents.title")
        alert.informativeText = t("quit.torrents.message", ["count": "\(count)"])
        alert.addButton(withTitle: t("quit.torrents.quit"))
        alert.addButton(withTitle: t("quit.torrents.cancel"))
        alert.showsSuppressionButton = true
        alert.suppressionButton?.title = t("quit.torrents.dontAsk")
        NSApp.activate()
        let quits = alert.runModal() == .alertFirstButtonReturn
        if quits, alert.suppressionButton?.state == .on { AppSettings.setAskBeforeQuittingTorrents(false) }
        return quits
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        WindowPresenter.showMainWindow()
        // Reopen is already fully handled above (existing window is unhidden and
        // brought to front) - returning true here would also let AppKit run its
        // own default reopen handling, which for a SwiftUI WindowGroup means
        // instantiating a brand-new window since hasVisibleWindows is false
        // (the window was only orderOut'd, not closed). That produced a
        // duplicate window on every Dock-icon reopen.
        return false
    }
}
