import Foundation
import Observation
import ServiceManagement

/// Wraps macOS `SMAppService.mainApp` for native Launch at Login support (macOS 13+).
@MainActor
@Observable
public final class LaunchAtLoginManager {
    public private(set) var isEnabled: Bool = false
    public private(set) var statusNote: String? = nil

    public init() {
        refreshStatus()
    }

    public func refreshStatus() {
        guard !AppRuntime.isIsolated, Bundle.main.bundleIdentifier != nil else {
            isEnabled = false
            return
        }
        let status = SMAppService.mainApp.status
        switch status {
        case .enabled:
            isEnabled = true
            statusNote = nil
        case .requiresApproval:
            isEnabled = false
            statusNote = "需在「系统设置 → 登录项」中允许"
        case .notRegistered, .notFound:
            isEnabled = false
            statusNote = nil
        @unknown default:
            isEnabled = false
            statusNote = nil
        }
    }

    public func setEnabled(_ enable: Bool) {
        guard !AppRuntime.isIsolated, Bundle.main.bundleIdentifier != nil else { return }
        do {
            if enable {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
            refreshStatus()
        } catch {
            statusNote = enable ? "开启失败，请将应用放入「应用程序」后再试" : "关闭失败"
            refreshStatus()
        }
    }
}
