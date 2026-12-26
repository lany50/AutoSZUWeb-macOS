import AppKit

/// 菜单栏图标：深大校徽（模板图像，跟随系统深浅色），非在线态在右侧叠一个状态小标。
///
/// 校徽矢量来自 `Resources/SZUEmblem.pdf`（学校官方标识的原始路径，非重绘）。
enum SZUMenuBarIcon {
    static func emblem(for state: CampusNetworkSnapshot.State, countdown: String? = nil) -> NSImage? {
        guard let url = Bundle.main.url(forResource: "SZUEmblem", withExtension: "pdf"),
              let emblem = NSImage(contentsOf: url) else { return nil }

        let showsBadge = !state.isOnline
        let iconWidth: CGFloat = showsBadge ? 27 : 18
        let caption = countdown.map { NSAttributedString(string: $0, attributes: [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .medium), .foregroundColor: NSColor.black
        ]) }
        let size = NSSize(width: iconWidth + (caption.map { ceil($0.size().width) + 4 } ?? 0), height: 18)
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
            if let caption { caption.draw(at: NSPoint(x: iconWidth + 4, y: floor((18 - caption.size().height) / 2))) }
            return true
        }
        image.isTemplate = true
        image.accessibilityDescription = accessibleText(for: state) + (countdown.map { "，预约还有" + $0 } ?? "")
        return image
    }

    private static func badgeSymbol(for state: CampusNetworkSnapshot.State) -> String {
        switch state {
        case .online: return "graduationcap.fill"
        case .authenticating: return "arrow.triangle.2.circlepath"
        case .offline: return "exclamationmark.triangle.fill"
        case .paused: return "pause.circle.fill"
        case .waiting: return "clock.fill"
        case .attention: return "exclamationmark.circle.fill"
        case .unknown: return "ellipsis.circle"
        }
    }

    private static func accessibleText(for state: CampusNetworkSnapshot.State) -> String {
        "深圳大学校徽，\(state.displayName)"
    }
}
