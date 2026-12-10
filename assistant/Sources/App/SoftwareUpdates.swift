import AppKit
import Combine
import Sparkle
import SwiftUI

/// Sparkle owns the schedule, preferences, signature verification and atomic installation.
@MainActor
final class SoftwareUpdates: NSObject, ObservableObject, @preconcurrency SPUStandardUserDriverDelegate {
    static let shared = SoftwareUpdates()
    @Published private(set) var canCheck = false
    @Published private(set) var automaticChecks = false
    @Published private(set) var automaticInstallation = false
    @Published private(set) var allowsAutomaticInstallation = false
    @Published private(set) var availableVersion: String?

    private var controller: SPUStandardUpdaterController?
    private var observers = Set<AnyCancellable>()

    func start() {
        // Prevent the framework from reading or writing user defaults or scheduling a request
        // while the app runs as a test host or offline preview.
        guard !AppRuntime.isIsolated, controller == nil else { return }
        let driver = SPUStandardUpdaterController(startingUpdater: false, updaterDelegate: nil, userDriverDelegate: self)
        controller = driver
        driver.startUpdater()
        let updater = driver.updater
        // Sparkle can also change these preferences through its own installation and consent UI.
        updater.publisher(for: \.canCheckForUpdates).sink { [weak self] in self?.canCheck = $0 }.store(in: &observers)
        updater.publisher(for: \.automaticallyChecksForUpdates).sink { [weak self] in self?.automaticChecks = $0 }.store(in: &observers)
        updater.publisher(for: \.automaticallyDownloadsUpdates).sink { [weak self] in self?.automaticInstallation = $0 }.store(in: &observers)
        updater.publisher(for: \.allowsAutomaticUpdates).sink { [weak self] in self?.allowsAutomaticInstallation = $0 }.store(in: &observers)
    }

    func check() {
        guard canCheck, let controller else { return }
        NSApp.activate(ignoringOtherApps: true)
        controller.checkForUpdates(nil)
    }

    func setAutomaticChecks(_ enabled: Bool) { controller?.updater.automaticallyChecksForUpdates = enabled }

    func setAutomaticInstallation(_ enabled: Bool) {
        if allowsAutomaticInstallation { controller?.updater.automaticallyDownloadsUpdates = enabled }
    }

    // In a dockless app, background checks can offer an update in the menu extra without
    // pulling an alert in front of the user's current app. Sparkle presents manual checks.
    var supportsGentleScheduledUpdateReminders: Bool { true }

    func standardUserDriverShouldHandleShowingScheduledUpdate(_ update: SUAppcastItem, andInImmediateFocus immediateFocus: Bool) -> Bool {
        false
    }

    func standardUserDriverWillHandleShowingUpdate(_ handleShowingUpdate: Bool, forUpdate update: SUAppcastItem, state: SPUUserUpdateState) {
        if !handleShowingUpdate { availableVersion = update.displayVersionString }
    }

    func standardUserDriverDidReceiveUserAttention(forUpdate update: SUAppcastItem) { availableVersion = nil }
    func standardUserDriverWillFinishUpdateSession() { availableVersion = nil }
}

struct SoftwareUpdateSettings: View {
    @ObservedObject private var updates = SoftwareUpdates.shared

    var body: some View {
        Section("软件更新") {
            LabeledContent("当前版本") {
                Text(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "—")
                Button(updates.availableVersion.map { "查看 \($0) 更新…" } ?? "检查更新…") { updates.check() }
                    .disabled(!updates.canCheck)
            }
            Toggle("每天自动检查更新", isOn: Binding(get: { updates.automaticChecks }, set: updates.setAutomaticChecks))
            Toggle("自动下载并安装更新", isOn: Binding(get: { updates.automaticInstallation }, set: updates.setAutomaticInstallation))
                .disabled(!updates.automaticChecks || !updates.allowsAutomaticInstallation)
            Text("检查更新时会连接 GitHub。开启自动安装后，新版本可在退出时安装。")
                .font(.caption).foregroundStyle(.secondary)
        }
        .disabled(AppRuntime.isIsolated)
    }
}
