import AppKit

/// 菜单栏图标：深大校徽（模板图像，跟随系统深浅色），非在线态在右侧叠一个状态小标。
///
/// 校徽矢量来自 `Resources/SZUEmblem.pdf`（学校官方标识的原始路径，非重绘）。
enum SZUMenuBarIcon {
    static func emblem(for state: CampusNetworkSnapshot.State) -> NSImage? {
        guard let url = Bundle.main.url(forResource: "SZUEmblem", withExtension: "pdf"),
              let emblem = NSImage(contentsOf: url) else { return nil }

        let showsBadge = !state.isOnline
        let size = NSSize(width: showsBadge ? 27 : 18, height: 18)
        let image = NSImage(size: size, flipped: false) { _ in
            emblem.draw(
                in: NSRect(x: 0, y: 0, width: 18, height: 18),
                from: .zero,
                operation: .sourceOver,
                fraction: 1
            )
            if showsBadge,
               let symbol = NSImage(systemSymbolName: badgeSymbol(for: state), accessibilityDescription: nil) {
                symbol.draw(in: NSRect(x: 19, y: 0, width: 8, height: 8))
            }
            return true
        }
        image.isTemplate = true
        image.accessibilityDescription = accessibleText(for: state)
        return image
    }

    private static func badgeSymbol(for state: CampusNetworkSnapshot.State) -> String {
        switch state {
        case .online: return "graduationcap.fill"
        case .authenticating: return "arrow.triangle.2.circlepath"
        case .offline: return "exclamationmark.triangle.fill"
        case .paused, .waiting: return "pause.circle.fill"
        case .attention: return "exclamationmark.circle.fill"
        case .unknown: return "ellipsis.circle"
        }
    }

    private static func accessibleText(for state: CampusNetworkSnapshot.State) -> String {
        "深圳大学校徽，校园网\(state.displayName)"
    }
}
