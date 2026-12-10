import AppKit
import SwiftUI

@MainActor
final class SZUAppDelegate: NSObject, NSApplicationDelegate {
    static var session: AssistantSession?

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    // An explicit second open from Finder should reveal the workspace of this menu-bar app.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        guard !AppRuntime.isIsolated, let session = Self.session else { return true }
        #if DEBUG
        if ProcessInfo.processInfo.environment["SZU_COMMUNITY_ACCOUNT_CHECK"] == "1" { return true }
        #endif
        if let window = sender.windows.first(where: { $0.isVisible && $0.canBecomeMain && !$0.isMiniaturized }) {
            window.makeKeyAndOrderFront(nil)
        } else { PinnedWindowController.shared.present(session: session) }
        return false
    }

    func applicationWillTerminate(_ notification: Notification) {
        if AppRuntime.isIsolated { IsolatedStorage.cleanUp() }
        else {
            #if DEBUG
            if ProcessInfo.processInfo.environment["SZU_COMMUNITY_ACCOUNT_CHECK"] == "1" { return }
            #endif
            CampusNetworkController.shared.shutdown()
        }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        guard let session = Self.session else { return }
        if AppRuntime.isIsolated {
            #if DEBUG
            if let surface = ProcessInfo.processInfo.environment["SZU_PANEL_PREVIEW"] {
                Task { await WorkspacePreview.present(surface, session: session) }
            }
            #endif
            return
        }

        #if DEBUG
        // Explicit local acceptance check. The XCTest and preview isolates above still take precedence.
        if ProcessInfo.processInfo.environment["SZU_COMMUNITY_ACCOUNT_CHECK"] == "1" {
            CommunityPortal.open(.list)
            return
        }
        #endif

        if let id = Bundle.main.bundleIdentifier,
           NSRunningApplication.runningApplications(withBundleIdentifier: id).contains(where: {
               $0.processIdentifier != ProcessInfo.processInfo.processIdentifier
           }) { NSApp.terminate(nil); return }

        SoftwareUpdates.shared.start()
        session.network.start()
        Task { await session.startOnce() }
    }
}

@main
struct SZUReservationAssistantApp: App {
    @NSApplicationDelegateAdaptor(SZUAppDelegate.self) private var appDelegate
    @State private var session: AssistantSession
    @State private var showsMenuItem: Bool

    init() {
        let isolated = AppRuntime.isIsolated
        let defaults: UserDefaults
        let cache: CacheManager
        let auth: AuthenticationManager
        if isolated {
            let namespace = "szu.workspace-isolated." + UUID().uuidString
            // A fresh suite and directory, never the user's default suite or secret file.
            defaults = UserDefaults(suiteName: namespace)!
            let temp = FileManager.default.temporaryDirectory.appendingPathComponent(namespace, isDirectory: true)
            cache = CacheManager(directoryURL: temp.appendingPathComponent("cache"))
            auth = AuthenticationManager(localStore: LocalSecretStore(directory: temp), defaults: defaults)
            IsolatedStorage.namespace = namespace
            IsolatedStorage.directory = temp
        } else {
            defaults = .standard
            cache = CacheManager()
            auth = AuthenticationManager()
        }
        let settings = SettingsStore(defaults: defaults)
        let monitor = NetworkMonitor()
        let library: any LibraryProviderProtocol
        let sports: any SportsProviderProtocol
        if isolated {
            library = MockLibraryProvider()
            sports = MockSportsProvider()
            settings.autoLoginEnabled = false
            settings.autoRefreshMinutes = 0
            settings.remindersEnabled = false
        } else {
            library = LiveLibraryProvider(
                tokenReader: { await MainActor.run { auth.readLibraryToken() } },
                accNoReader: { await MainActor.run { auth.readLibraryAccNo() } },
                accNoSaver: { number in await MainActor.run { auth.saveLibraryAccNo(number) } },
                useOffCampusProxyResolver: { await MainActor.run { settings.useOffCampusLibraryProxy || monitor.campusStatus == .offCampusOnly } }
            )
            sports = LiveSportsProvider(identityReader: { await MainActor.run { auth.readSportsIdentity() } })
        }

        let manager = ReservationManager(libraryProvider: library, sportsProvider: sports, settings: settings,
                                         networkMonitor: monitor, authManager: auth, cacheManager: cache)
        let session = AssistantSession(manager: manager, defaults: defaults,
                                       network: isolated ? CampusNetworkController.isolated() : .shared)
        _session = State(initialValue: session)
        _showsMenuItem = State(initialValue: !isolated)
        SZUAppDelegate.session = session
        SettingsWindowOpener.session = session
    }

    var body: some Scene {
        MenuBarExtra(isInserted: $showsMenuItem) {
            MenuBarPopoverView(session: session)
        } label: {
            if let emblem = SZUMenuBarIcon.emblem(for: session.network.snapshot.state) {
                Image(nsImage: emblem)
            } else {
                Image(systemName: "graduationcap").accessibilityLabel("深大助手")
            }
        }.menuBarExtraStyle(.window)
    }
}

@MainActor
private enum IsolatedStorage {
    static var namespace: String?
    static var directory: URL?

    static func cleanUp() {
        if let namespace { UserDefaults.standard.removePersistentDomain(forName: namespace) }
        if let directory { try? FileManager.default.removeItem(at: directory) }
    }
}

#if DEBUG
/// A Debug-only fixture renderer. No portal, payment, network probe or helper is started.
@MainActor
private enum WorkspacePreview {
    static var window: NSWindow?

    static func present(_ surface: String, session: AssistantSession) async {
        let environment = ProcessInfo.processInfo.environment
        if let appearance = environment["SZU_PANEL_PREVIEW_APPEARANCE"] {
            NSApp.appearance = NSAppearance(named: appearance == "dark" ? .darkAqua : .aqua)
        }
        if let raw = environment["SZU_PANEL_PREVIEW_TAB"], let tab = MenuBarTab(rawValue: raw) { session.tab = tab }
        let tomorrow = Calendar.current.date(byAdding: .day, value: 1, to: Calendar.current.startOfDay(for: Date())) ?? Date()
        session.manager.selectedLibraryDate = tomorrow
        session.manager.selectedSportsDate = tomorrow
        await session.startOnce()
        let capturePath = environment["SZU_PANEL_PREVIEW_CAPTURE"]
        let show = capturePath == nil
        let window: NSWindow
        switch surface {
        case "quick":
            let host = NSHostingController(rootView: MenuBarPopoverView(session: session).background(.background))
            window = NSWindow(contentViewController: host)
            window.styleMask = [.borderless]
            window.setContentSize(host.view.fittingSize)
            window.title = "深大助手快看"
            window.center()
        case "settings":
            guard let settings = SettingsWindowOpener.open(show: false) else { return }
            window = settings
        default:
            window = PinnedWindowController.shared.present(session: session, show: false)
            if let width = environment["SZU_PANEL_PREVIEW_WIDTH"].flatMap(Double.init) {
                window.setContentSize(NSSize(width: max(515, width), height: 650))
            }
        }
        self.window = window
        if show {
            window.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }

        defer {
            window.orderOut(nil)
            NSApp.terminate(nil)
        }
        // Ordering an off-screen, non-key window permits the hosting layers to complete layout.
        window.isRestorable = false
        window.setFrameOrigin(NSPoint(x: -24000, y: -24000))
        window.orderBack(nil)
        try? await Task.sleep(for: .milliseconds(400))
        window.displayIfNeeded()
        guard let path = capturePath, let view = window.contentView?.superview else { return }
        view.layoutSubtreeIfNeeded()
        guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
        view.effectiveAppearance.performAsCurrentDrawingAppearance {
            view.cacheDisplay(in: view.bounds, to: rep)
        }
        guard let data = rep.representation(using: .png, properties: [:]) else { return }
        do {
            try data.write(to: URL(fileURLWithPath: path), options: .atomic)
        } catch {
            NSLog("无法写出预览：%@", error.localizedDescription)
        }
    }
}
#endif
