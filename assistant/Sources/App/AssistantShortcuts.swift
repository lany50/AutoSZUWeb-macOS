import AppIntents
import Carbon.HIToolbox
import Foundation

/// Shortcuts only navigate to a workspace. No reservation or payment
/// operations and no order data are exposed through the system index.
struct FindCampusSpaceIntent: AppIntent {
    static let title: LocalizedStringResource = "找空位"
    static let description = IntentDescription("打开深大助手的空位查找页面。")
    static let openAppWhenRun = true
    @available(macOS 26.0, *)
    static var supportedModes: IntentModes { .foreground }

    @MainActor
    func perform() async throws -> some IntentResult {
        if !AppRuntime.isIsolated { SZUAppDelegate.session?.open(.finder) }
        return .result()
    }
}

struct ShowTodayReservationsIntent: AppIntent {
    static let title: LocalizedStringResource = "查看今日预约"
    static let description = IntentDescription("打开深大助手，查看今天的预约安排。")
    static let openAppWhenRun = true
    @available(macOS 26.0, *)
    static var supportedModes: IntentModes { .foreground }

    @MainActor
    func perform() async throws -> some IntentResult {
        if !AppRuntime.isIsolated { SZUAppDelegate.session?.open(.agenda) }
        return .result()
    }
}

struct AssistantAppShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(intent: FindCampusSpaceIntent(), phrases: ["用\(.applicationName)找空位"],
                    shortTitle: "找空位", systemImageName: "magnifyingglass")
        AppShortcut(intent: ShowTodayReservationsIntent(), phrases: ["用\(.applicationName)查看今日预约"],
                    shortTitle: "查看今日预约", systemImageName: "calendar")
    }
}

@MainActor
final class AssistantShortcuts {
    static let shared = AssistantShortcuts()
    private var handler: EventHandlerRef?
    private var hotkey: EventHotKeyRef?
    private init() {}

    /// The Carbon application event target receives just the registered key.
    /// No event tap, keyboard monitoring or Accessibility permission is needed.
    @discardableResult
    func configureHotkey(enabled: Bool) -> Bool {
        guard !AppRuntime.isIsolated else { return !enabled }
        if !enabled {
            if let hotkey, UnregisterEventHotKey(hotkey) != noErr { return false }
            hotkey = nil
            if let handler { RemoveEventHandler(handler) }
            handler = nil
            return true
        }
        guard hotkey == nil else { return true }
        let target = GetApplicationEventTarget()
        var type = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        let status = InstallEventHandler(target, { _, event, _ in
            var identifier = EventHotKeyID()
            guard let event,
                  GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                                    nil, MemoryLayout<EventHotKeyID>.size, nil, &identifier) == noErr,
                  identifier.signature == 0x535A5546, identifier.id == 1
            else { return OSStatus(eventNotHandledErr) }
            Task { @MainActor in
                guard AssistantShortcuts.shared.hotkey != nil else { return }
                SZUAppDelegate.session?.open(.finder)
            }
            return noErr
        }, 1, &type, nil, &handler)
        guard status == noErr else { return false }
        let identifier = EventHotKeyID(signature: 0x535A5546, id: 1) // SZUF
        let result = RegisterEventHotKey(UInt32(kVK_ANSI_F), UInt32(cmdKey | optionKey), identifier, target, 0, &hotkey)
        if result != noErr {
            configureHotkey(enabled: false)
            return false
        }
        return true
    }
}
