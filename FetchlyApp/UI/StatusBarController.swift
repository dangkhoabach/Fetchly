import AppKit
import Observation
import SwiftUI

/// The status item and everything hanging off it, as in the author's other
/// menu bar apps: a left click opens the panel, a right click a short menu.
///
/// AppKit rather than SwiftUI's `MenuBarExtra`, which has no right-click
/// menu and doesn't say when it opens or closes.
@MainActor
final class StatusBarController: NSObject, NSWindowDelegate {
    static let shared = StatusBarController()

    private var statusItem: NSStatusItem?
    private var panel: MenuBarPanel?
    /// When the panel last closed because it lost focus. A click on the icon
    /// while the panel is open takes the focus first and only then reaches
    /// `statusItemClicked`, which would open the panel again at once.
    private var lastClosedAt = Date.distantPast
    /// The content's height when it was measured before the panel was kept.
    private var pendingHeight: CGFloat?

    var isPanelOpen: Bool { panel?.isVisible == true }
    /// What the panel's content follows: it is only there while the panel is
    /// open, so nothing is read or drawn behind a closed one.
    let panelState = MenuBarPanelState()

    func start() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.button?.target = self
        item.button?.action = #selector(statusItemClicked)
        item.button?.sendAction(on: [.leftMouseUp, .rightMouseUp])
        item.button?.setAccessibilityTitle("Fetchly")
        item.button?.addSubview(NSHostingView(rootView: OpenWindowKeeper()))
        // A link, text or a file dropped on the icon goes to the Add sheet.
        item.button?.window?.registerForDraggedTypes([.URL, .fileURL, .string])
        item.button?.window?.delegate = dropTarget
        statusItem = item
        updateIcon()
    }

    private let dropTarget = StatusItemDropTarget()

    /// The arrow, filled while something downloads.
    private func updateIcon() {
        let downloading = withObservationTracking {
            MenuBarStatsViewModel.shared.activeDownloadCount > 0
        } onChange: { [weak self] in
            Task { @MainActor in self?.updateIcon() }
        }
        let image = NSImage(systemSymbolName: downloading ? "arrow.down.circle.fill" : "arrow.down.circle",
                            accessibilityDescription: "Fetchly")
        image?.isTemplate = true
        statusItem?.button?.image = image
    }

    // MARK: - Panel

    func togglePanel() {
        isPanelOpen ? closePanel() : openPanel()
    }

    func openPanel() {
        guard !isPanelOpen, Date().timeIntervalSince(lastClosedAt) > 0.3,
              let button = statusItem?.button, let buttonWindow = button.window else { return }
        panelState.isOpen = true
        let panel = self.panel ?? makePanel()
        // The content is new; it is measured before the panel shows.
        panel.contentView?.layoutSubtreeIfNeeded()
        let anchor = buttonWindow.convertToScreen(button.convert(button.bounds, to: nil))
        let visible = (buttonWindow.screen ?? NSScreen.main)?.visibleFrame ?? anchor
        let size = panel.frame.size
        let x = min(max(anchor.midX - size.width / 2, visible.minX + 8), visible.maxX - size.width - 8)
        panel.setFrameOrigin(NSPoint(x: x, y: anchor.minY - size.height - 6))
        panel.makeKeyAndOrderFront(nil)
        button.highlight(true)
    }

    func closePanel() {
        guard isPanelOpen else { return }
        panel?.orderOut(nil)
        panelState.isOpen = false
        panelState.isDropTarget = false
        statusItem?.button?.highlight(false)
        lastClosedAt = Date()
    }

    /// The panel as tall as what it shows, growing and shrinking from its
    /// top edge under the menu bar.
    func fitPanel(height: CGFloat) {
        // The content is first measured while `makePanel` builds the panel,
        // before it is kept here; that height is applied once it is.
        guard let panel else { return pendingHeight = height }
        guard height > 0, abs(panel.frame.height - height) > 0.5 else { return }
        var frame = panel.frame
        frame.origin.y = frame.maxY - height
        frame.size.height = height
        panel.setFrame(frame, display: true)
    }

    /// The links dropped on the icon or the panel, to the Add sheet.
    func receive(_ pasteboard: NSPasteboard) -> Bool {
        let links = LinkInbox.links(on: pasteboard)
        closePanel()
        LinkInbox.receive(links)
        return !links.isEmpty
    }

    /// The links on the clipboard, or the empty Add sheet without any.
    func pasteLinks() {
        let links = LinkInbox.links(on: .general)
        closePanel()
        if links.isEmpty { AppNavigationState.shared.openAdd() } else { LinkInbox.receive(links) }
    }

    private func makePanel() -> MenuBarPanel {
        let panel = MenuBarPanel(size: CGSize(width: MenuBarPanelView.width, height: 160), rootView: MenuBarPanelView(state: panelState))
        panel.delegate = self
        panel.onClose = { [weak self] in self?.closePanel() }
        panel.registerForDraggedTypes([.URL, .fileURL, .string])
        self.panel = panel
        if let pendingHeight {
            fitPanel(height: pendingHeight)
            self.pendingHeight = nil
        }
        return panel
    }

    // The panel hands a drag to its delegate, as the status item's does.
    @objc func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        panelState.isDropTarget = true
        return .copy
    }

    @objc func draggingExited(_ sender: (any NSDraggingInfo)?) {
        panelState.isDropTarget = false
    }

    @objc func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        receive(sender.draggingPasteboard)
    }

    /// Clicking anywhere else — another app, the desktop, Fetchly's own
    /// window — takes the focus away from the panel.
    func windowDidResignKey(_ notification: Notification) {
        closePanel()
    }

    // MARK: - Status item

    @objc private func statusItemClicked() {
        if NSApp.currentEvent?.type == .rightMouseUp {
            closePanel()
            showQuickMenu()
        } else {
            togglePanel()
        }
    }

    private func showQuickMenu() {
        let menu = NSMenu()
        func add(_ key: String, _ action: Selector, _ keyEquivalent: String = "") {
            let item = NSMenuItem(title: t(key), action: action, keyEquivalent: keyEquivalent)
            item.target = self
            menu.addItem(item)
        }
        add("menubar.show", #selector(showMainWindow))
        add("menubar.settings", #selector(showSettings), ",")
        add("menu.checkForUpdates", #selector(checkForUpdates))
        add("menubar.about", #selector(showAbout))
        menu.addItem(.separator())
        add("menubar.quitApp", #selector(quit), "q")
        // A menu set on the item opens on the next click; it's taken off
        // again so a left click keeps opening the panel.
        statusItem?.menu = menu
        statusItem?.button?.performClick(nil)
        statusItem?.menu = nil
    }

    @objc private func showMainWindow() { WindowPresenter.showMainWindow() }
    @objc private func showSettings() { WindowPresenter.showSettings() }
    @objc private func checkForUpdates() { AppUpdater.checkForUpdates() }
    @objc private func showAbout() { AboutWindow.show() }
    @objc private func quit() { NSApp.terminate(nil) }
}

/// Takes what is dropped on the status item: its window hands the drag to
/// its delegate.
@MainActor
final class StatusItemDropTarget: NSObject, NSWindowDelegate, NSDraggingDestination {
    /// The panel opens under a drag that rests on the icon, with its own
    /// place to drop.
    func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        StatusBarController.shared.openPanel()
        return .copy
    }

    func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        StatusBarController.shared.receive(sender.draggingPasteboard)
    }
}

/// Whether the panel is open, and has a drag over it.
@Observable
@MainActor
final class MenuBarPanelState {
    var isOpen = false
    var isDropTarget = false
}

/// The window under the status item. A non-activating panel: it takes the
/// keyboard without bringing Fetchly forward, so the app the user was in
/// stays the active one, and it shows over full-screen apps.
final class MenuBarPanel: NSPanel {
    var onClose: (() -> Void)?

    init<Content: View>(size: CGSize, rootView: Content) {
        super.init(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.titled, .fullSizeContentView, .nonactivatingPanel],
            backing: .buffered,
            defer: true
        )
        titleVisibility = .hidden
        titlebarAppearsTransparent = true
        for button in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
            standardWindowButton(button)?.isHidden = true
        }
        isMovable = false
        isReleasedWhenClosed = false
        hidesOnDeactivate = false
        becomesKeyOnlyIfNeeded = false
        level = .popUpMenu
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient, .ignoresCycle]
        animationBehavior = .utilityWindow

        let hosting = NSHostingView(rootView: rootView)
        // The panel keeps a hidden title bar for the system's rounded corners
        // and shadow; SwiftUI would otherwise inset the content by its height.
        hosting.safeAreaRegions = []
        // The panel's height follows the content through
        // `StatusBarController.fitPanel`; sizing itself, the hosting view held
        // the window at its first height, so the panel could grow but never
        // shrink.
        hosting.sizingOptions = []
        // In a plain view: as the window's own content view it takes part in
        // the window's constraints, and changing the panel's height while they
        // are worked out raises an exception.
        let content = NSView()
        contentView = content
        hosting.frame = content.bounds
        hosting.autoresizingMask = [.width, .height]
        content.addSubview(hosting)
    }

    override var canBecomeKey: Bool { true }

    /// Esc.
    override func cancelOperation(_ sender: Any?) {
        onClose?()
    }
}
