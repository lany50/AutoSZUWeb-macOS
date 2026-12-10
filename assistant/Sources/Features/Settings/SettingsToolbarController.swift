import AppKit

/// A standard selectable preferences toolbar, including programmatic navigation from other windows.
@MainActor
final class SettingsToolbarController: NSObject, NSToolbarDelegate {
    static let shared = SettingsToolbarController()
    private weak var toolbar: NSToolbar?

    private func identifier(for page: SettingsNavigation.Page) -> NSToolbarItem.Identifier {
        NSToolbarItem.Identifier("SZU.preferences." + page.rawValue)
    }
    private var items: [NSToolbarItem.Identifier] { SettingsNavigation.Page.allCases.map(identifier(for:)) }

    func install(on window: NSWindow) {
        let bar = NSToolbar(identifier: "SZU.Preferences")
        bar.delegate = self
        bar.displayMode = .iconAndLabel
        bar.allowsUserCustomization = false
        window.toolbar = bar
        window.toolbarStyle = .preference
        toolbar = bar
        observePage()
    }

    private func observePage() {
        guard let toolbar else { return }
        withObservationTracking {
            toolbar.selectedItemIdentifier = identifier(for: SettingsNavigation.shared.page)
        } onChange: { [weak self] in
            Task { @MainActor in self?.observePage() }
        }
    }

    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] { items }
    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] { items }
    func toolbarSelectableItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] { items }

    func toolbar(_ toolbar: NSToolbar, itemForItemIdentifier identifier: NSToolbarItem.Identifier,
                 willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
        guard let page = SettingsNavigation.Page.allCases.first(where: { self.identifier(for: $0) == identifier }) else { return nil }
        let (label, symbol): (String, String) = switch page {
        case .general: ("通用", "gearshape")
        case .accounts: ("账号与支付", "person.crop.circle")
        case .maintenance: ("网络与数据", "network")
        }
        let item = NSToolbarItem(itemIdentifier: identifier)
        item.label = label
        item.paletteLabel = label
        item.toolTip = label
        item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: label)
        item.target = self
        item.action = #selector(selectPage(_:))
        return item
    }

    @objc private func selectPage(_ sender: NSToolbarItem) {
        if let page = SettingsNavigation.Page.allCases.first(where: { identifier(for: $0) == sender.itemIdentifier }) {
            SettingsNavigation.shared.page = page
        }
    }
}
