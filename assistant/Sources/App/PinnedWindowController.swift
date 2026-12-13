import AppKit
import SwiftUI

/// The full workspace lives in one standard macOS window. The menu extra only routes to it.
@MainActor
final class PinnedWindowController: NSObject, NSWindowDelegate, NSToolbarDelegate {
    static let shared = PinnedWindowController()
    private(set) var window: NSWindow?
    private var split: NSSplitViewController?
    private var session: AssistantSession?

    @discardableResult
    func present(session: AssistantSession, show: Bool = true) -> NSWindow {
        session.workspaceVisible = true
        if let window {
            window.title = session.tab.rawValue
            if show { activate(window) }
            return window
        }
        self.session = session
        let sidebarHost = NSHostingController(rootView: AssistantSidebar(session: session))
        let contentHost = NSHostingController(rootView: AssistantWorkspace(session: session))
        sidebarHost.sizingOptions = []
        contentHost.sizingOptions = []

        let split = NSSplitViewController()
        split.splitView.isVertical = true
        split.splitView.dividerStyle = .thin
        let sidebar = NSSplitViewItem(sidebarWithViewController: sidebarHost)
        sidebar.minimumThickness = 155
        sidebar.maximumThickness = 215
        sidebar.preferredThicknessFraction = 0.18
        sidebar.canCollapse = true
        split.addSplitViewItem(sidebar)
        let detail = NSSplitViewItem(viewController: contentHost)
        detail.minimumThickness = 360
        split.addSplitViewItem(detail)
        self.split = split

        let window = WorkspaceWindow(contentRect: NSRect(x: 0, y: 0, width: 980, height: 650),
                                     styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                                     backing: .buffered, defer: false)
        window.session = session
        window.contentViewController = split
        window.title = session.tab.rawValue
        window.subtitle = "深大助手"
        window.setContentSize(NSSize(width: 980, height: 650))
        window.contentMinSize = NSSize(width: 515, height: 435)
        window.isReleasedWhenClosed = false
        window.tabbingMode = .disallowed
        window.collectionBehavior = [.fullScreenPrimary, .managed]
        let toolbar = NSToolbar(identifier: "SZU.Workspace.Toolbar")
        toolbar.delegate = self
        toolbar.displayMode = .iconOnly
        window.toolbar = toolbar
        window.toolbarStyle = .unified
        window.delegate = self
        split.splitView.setPosition(176, ofDividerAt: 0)
        if AppRuntime.isIsolated {
            window.center()
        } else {
            // Autosave uses a new name: historic 408-point popover frames do not fit this window.
            let name = NSWindow.FrameAutosaveName("SZU.Assistant.Workspace")
            if !window.setFrameUsingName(name) { window.center() }
            window.setFrameAutosaveName(name)
        }
        self.window = window
        observeDestination()
        if show { activate(window) }
        return window
    }

    private func observeDestination() {
        guard let session, let window else { return }
        withObservationTracking {
            window.title = session.tab.rawValue
        } onChange: { [weak self] in
            Task { @MainActor in self?.observeDestination() }
        }
    }

    private func activate(_ window: NSWindow) {
        if window.isMiniaturized { window.deminiaturize(nil) }
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func windowWillClose(_ notification: Notification) {
        session?.workspaceVisible = false
    }
    func windowDidMiniaturize(_ notification: Notification) {
        session?.workspaceVisible = false
    }
    func windowDidDeminiaturize(_ notification: Notification) {
        session?.workspaceVisible = true
    }

    private static let sidebarID = NSToolbarItem.Identifier("SZU.sidebar")
    private static let refreshID = NSToolbarItem.Identifier("SZU.refresh")
    private static let settingsID = NSToolbarItem.Identifier("SZU.settings")
    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [Self.sidebarID, .sidebarTrackingSeparator, .flexibleSpace, Self.refreshID, Self.settingsID]
    }
    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        toolbarDefaultItemIdentifiers(toolbar)
    }
    func toolbar(_ toolbar: NSToolbar, itemForItemIdentifier identifier: NSToolbarItem.Identifier,
                 willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
        if identifier == .sidebarTrackingSeparator, let split {
            return NSTrackingSeparatorToolbarItem(identifier: identifier, splitView: split.splitView, dividerIndex: 0)
        }
        let item = NSToolbarItem(itemIdentifier: identifier)
        let label: String
        let icon: String
        switch identifier {
        case Self.sidebarID: (label, icon) = ("显示或隐藏侧边栏", "sidebar.left"); item.action = #selector(toggleSidebar)
        case Self.refreshID: (label, icon) = ("刷新当前页（⌘R）", "arrow.clockwise"); item.action = #selector(refresh)
        case Self.settingsID: (label, icon) = ("设置（⌘,）", "gearshape"); item.action = #selector(settings)
        default: return nil
        }
        item.label = label
        item.toolTip = label
        item.image = NSImage(systemSymbolName: icon, accessibilityDescription: label)
        item.target = self
        return item
    }
    @objc private func toggleSidebar() { split?.toggleSidebar(nil) }
    @objc private func refresh() { session?.refreshCurrentTab() }
    @objc private func settings() { SettingsWindowOpener.open() }
}

@MainActor
private final class WorkspaceWindow: NSWindow {
    weak var session: AssistantSession?
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let modifiers = event.modifierFlags.intersection([.command, .control, .option, .shift])
        if modifiers == [.command], attachedSheet == nil, let key = event.charactersIgnoringModifiers?.lowercased(), let session {
            if let index = Int(key), (1...MenuBarTab.allCases.count).contains(index) {
                session.tab = MenuBarTab.allCases[index - 1]; return true
            }
            switch key {
            case "r": session.refreshCurrentTab(); return true
            case ",": SettingsWindowOpener.open(); return true
            case "w": performClose(nil); return true
            default: break
            }
        }
        return super.performKeyEquivalent(with: event)
    }
}

@MainActor
enum SettingsWindowOpener {
    static weak var session: AssistantSession?
    private static var window: NSWindow?

    @discardableResult
    static func open(show: Bool = true) -> NSWindow? {
        guard let session else { return nil }
        let window: NSWindow
        if let existing = Self.window { window = existing }
        else {
            let content = NSHostingController(rootView: SettingsWindowView(manager: session.manager))
            window = NSWindow(contentViewController: content)
            window.styleMask = [.titled, .closable, .miniaturizable]
            window.title = "深大助手设置"
            SettingsToolbarController.shared.install(on: window)
            window.isReleasedWhenClosed = false
            window.tabbingMode = .disallowed
            window.center()
            Self.window = window
        }
        if show {
            if window.isMiniaturized { window.deminiaturize(nil) }
            window.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
        }
        return window
    }
}
