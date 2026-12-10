import AppKit
import SwiftUI

/// Shared colors and controls for the menu extra and desktop workspace.
enum SZUTheme {
    // Opaque supporting labels keep their contrast on both the window and control backgrounds.
    // Native secondaryLabelColor becomes visibly weaker again when the window loses focus.
    static let supportingText = Color(nsColor: NSColor(name: nil) { appearance in
        let dark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        return NSColor(srgbRed: dark ? 0.84 : 0.26, green: dark ? 0.85 : 0.28,
                       blue: dark ? 0.87 : 0.31, alpha: 1)
    })
    static let heading = Font.system(size: 22, weight: .bold)
    static let itemTitle = Font.system(size: 17, weight: .semibold)
    static let reading = Font.system(size: 15)
    static let supporting = Font.system(size: 13)
    static let cardRadius: CGFloat = 10
    static let tileRadius: CGFloat = 10
    static let panelWidth: CGFloat = 384
    static let maxPanelHeight: CGFloat = 612
    static let contentPadding: CGFloat = 12

    static var usesLiquidGlass: Bool {
        if #available(macOS 26.0, *) { return true }
        return false
    }

    static var accent: Color { .accentColor }

    static func success(_ opacity: Double = 1) -> Color { Color(nsColor: .systemGreen).opacity(opacity) }
    static func warning(_ opacity: Double = 1) -> Color { Color(nsColor: .systemOrange).opacity(opacity) }
    static func danger(_ opacity: Double = 1) -> Color { Color(nsColor: .systemRed).opacity(opacity) }
    static func neutral(_ opacity: Double = 1) -> Color { supportingText.opacity(opacity) }
}

/// Status always has a word and a symbol, including when the user distinguishes no colors.
struct ReservationStatusTag: View {
    let title: String
    let available: Bool
    @Environment(\.colorScheme) private var scheme
    var body: some View {
        Label(title, systemImage: available ? "checkmark.circle.fill" : "minus.circle")
            .font(SZUTheme.supporting.weight(.semibold))
            .foregroundStyle(available
                ? (scheme == .dark ? Color(red: 0.75, green: 0.95, blue: 0.81) : Color(red: 0.04, green: 0.31, blue: 0.18))
                : SZUTheme.supportingText)
            .padding(.horizontal, 8).padding(.vertical, 3)
            .background {
                Capsule().fill(Color(nsColor: .controlBackgroundColor))
                    .overlay { Capsule().fill((available ? Color.green : Color.gray).opacity(0.13)) }
            }
    }
}

// MARK: - Glass surface

extension View {
    /// Keep content on readable, system-colored surfaces on every supported macOS.
    func szuGlass<S: InsettableShape>(_ shape: S, tint: Color? = nil) -> some View {
        self
            .background {
                shape.fill(Color(nsColor: .controlBackgroundColor))
                    .overlay { if let tint { shape.fill(tint) } }
            }
            .overlay(shape.strokeBorder(Color(nsColor: .separatorColor).opacity(0.55), lineWidth: 0.5).allowsHitTesting(false))
    }

    /// Primary action button style.
    @ViewBuilder
    func szuProminentButton() -> some View {
        if #available(macOS 26.0, *) {
            self.buttonStyle(.glassProminent)
        } else {
            self.buttonStyle(.borderedProminent)
        }
    }

    /// Secondary action button style.
    @ViewBuilder
    func szuGlassButton() -> some View {
        if #available(macOS 26.0, *) {
            self.buttonStyle(.glass)
        } else {
            self.buttonStyle(.bordered)
        }
    }
}

struct SZUCard<Content: View>: View {
    var padding: CGFloat = 12
    var tint: Color? = nil
    @ViewBuilder var content: Content

    var body: some View {
        content
            .padding(padding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .szuGlass(RoundedRectangle(cornerRadius: SZUTheme.cardRadius, style: .continuous), tint: tint)
    }
}

/// Small selectable capsule used for 校区 / 日期 / 时段 / 人数 filters.
struct SZUChip: View {
    let title: String
    var subtitle: String? = nil
    let isSelected: Bool
    var isEnabled: Bool = true
    let action: () -> Void

    @State private var isHovering = false

    var body: some View {
        Button(action: action) {
            VStack(spacing: 1) {
                Text(title)
                    .font(.callout.weight(isSelected ? .semibold : .regular))
                    .lineLimit(1)
                if let subtitle {
                    Text(subtitle)
                        .font(SZUTheme.supporting)
                        .foregroundStyle(isSelected ? Color.white.opacity(0.9) : SZUTheme.supportingText)
                        .lineLimit(1)
                }
            }
            .padding(.horizontal, 9)
            .padding(.vertical, subtitle == nil ? 4 : 3)
            .frame(minHeight: 24)
            .foregroundStyle(isSelected ? Color.white : Color.primary)
            .szuGlass(Capsule(), tint: chipTint)
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isSelected ? [.isSelected] : [])
        .disabled(!isEnabled)
        .onHover { isHovering = $0 }
        .opacity(isEnabled ? 1 : 0.45)
        .animation(.snappy(duration: 0.16), value: isSelected)
    }

    private var chipTint: Color? {
        if isSelected { return Color(nsColor: .selectedContentBackgroundColor) }
        return isHovering ? Color(nsColor: .labelColor).opacity(0.10) : Color.white.opacity(0.06)
    }
}

/// Compact icon button used in toolbars.
struct SZUIconButton: View {
    let systemImage: String
    var help: String = ""
    var isActive: Bool = false
    let action: () -> Void

    @State private var isHovering = false

    var body: some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundStyle(foreground)
                .frame(width: 28, height: 28)
                .contentShape(Circle())
                .modifier(SZUIconGlass(isActive: isActive || isHovering))
        }
        .buttonStyle(.plain)
        .onHover { isHovering = $0 }
        .help(help)
        .accessibilityLabel(help)
    }

    private var foreground: Color {
        if isActive { return Color.accentColor }
        return isHovering ? Color.primary : Color.secondary
    }
}

private struct SZUIconGlass: ViewModifier {
    let isActive: Bool

    func body(content: Content) -> some View {
        if #available(macOS 26.0, *) {
            content.glassEffect(.regular.interactive(), in: .circle)
        } else {
            content
                .background(
                    isActive ? Color(nsColor: .quaternaryLabelColor).opacity(0.6) : Color.clear,
                    in: Circle()
                )
        }
    }
}

/// Login / network state pill.
struct SZUStatusPill: View {
    enum Tone {
        case ok
        case warning
        case error
        case idle

        var color: Color {
            switch self {
            case .ok: return SZUTheme.success()
            case .warning: return SZUTheme.warning()
            case .error: return SZUTheme.danger()
            case .idle: return SZUTheme.neutral()
            }
        }
    }

    let text: String
    let tone: Tone
    var systemImage: String? = nil

    var body: some View {
        HStack(spacing: 4) {
            if let systemImage {
                Image(systemName: systemImage).font(.system(size: 12, weight: .semibold))
            } else {
                Circle().fill(tone.color).frame(width: 6, height: 6)
            }
            Text(text)
                .font(SZUTheme.supporting.weight(.semibold))
                .lineLimit(1)
                .fixedSize()
        }
        .foregroundStyle(SZUTheme.supportingText)
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
        .szuGlass(Capsule())
    }
}

/// Single-line inline notice with an optional action.
struct SZUNoticeBar: View {
    let text: String
    var tone: SZUStatusPill.Tone = .warning
    var systemImage: String = "exclamationmark.triangle.fill"
    var actionTitle: String? = nil
    var action: (() -> Void)? = nil

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: systemImage)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(tone.color)
            Text(text)
                .font(SZUTheme.supporting)
                .foregroundStyle(.primary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 4)
            if let actionTitle, let action {
                Button(actionTitle, action: action)
                    .controlSize(.small)
                    .szuGlassButton()
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .szuGlass(
            RoundedRectangle(cornerRadius: 12, style: .continuous),
            tint: tone.color.opacity(0.16)
        )
    }
}

/// Footer with the last-sync timestamp and a refresh control.
struct SZUFooterBar: View {
    let updatedAt: Date?
    let isLoading: Bool
    let onRefresh: () -> Void

    var body: some View {
        HStack(spacing: 6) {
            Text(footerText)
                .font(SZUTheme.supporting)
                .foregroundStyle(SZUTheme.supportingText)
                .monospacedDigit()
            Spacer()
            if isLoading {
                ProgressView().controlSize(.mini)
            }
            Button(action: onRefresh) {
                Label("刷新", systemImage: "arrow.clockwise")
                    .font(SZUTheme.supporting.weight(.semibold))
                    .labelStyle(.titleAndIcon)
                    .foregroundStyle(.primary)
            }
            .controlSize(.small)
            .buttonStyle(.bordered)
            .disabled(isLoading)
        }
        .padding(.horizontal, SZUTheme.contentPadding)
        .padding(.vertical, 8)
        .background(.bar)
    }

    private var footerText: String {
        guard let updatedAt else { return "尚未同步" }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.dateFormat = "HH:mm"
        return "更新于 \(formatter.string(from: updatedAt))"
    }
}

/// Empty / error placeholder kept intentionally short so the popover stays compact.
struct SZUEmptyState: View {
    let systemImage: String
    let title: String
    var message: String? = nil
    var primaryTitle: String? = nil
    var primaryAction: (() -> Void)? = nil
    var secondaryTitle: String? = nil
    var secondaryAction: (() -> Void)? = nil
    var tint: Color = .secondary

    var body: some View {
        VStack(spacing: 8) {
            Image(systemName: systemImage)
                .font(.system(size: 22, weight: .regular))
                .foregroundStyle(tint)
            Text(title)
                .font(.subheadline.weight(.semibold))
            if let message, !message.isEmpty {
                Text(message)
                    .font(SZUTheme.supporting)
                    .foregroundStyle(SZUTheme.supportingText)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: 8) {
                if let primaryTitle, let primaryAction {
                    Button(primaryTitle, action: primaryAction)
                        .controlSize(.small)
                        .szuProminentButton()
                }
                if let secondaryTitle, let secondaryAction {
                    Button(secondaryTitle, action: secondaryAction)
                        .controlSize(.small)
                        .szuGlassButton()
                }
            }
            .padding(.top, 2)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 24)
        .padding(.horizontal, 10)
        .szuGlass(RoundedRectangle(cornerRadius: SZUTheme.cardRadius, style: .continuous))
    }
}

/// Small tile used for a bookable slot / court, rendered as tinted glass.
struct SZUSlotTile: View {
    let title: String
    var subtitle: String? = nil
    var isAvailable: Bool
    var tint: Color = SZUTheme.success(0.22)
    var minHeight: CGFloat = 30
    var alignLeading: Bool = false
    let action: () -> Void

    @State private var isHovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Text(title)
                    .font(SZUTheme.reading.weight(.semibold))
                    .monospacedDigit()
                    .lineLimit(1)
                    .minimumScaleFactor(0.95)
                if !alignLeading, let subtitle {
                    Spacer(minLength: 2)
                    Text(subtitle)
                        .font(SZUTheme.supporting)
                        .lineLimit(1)
                        .foregroundStyle(SZUTheme.supportingText)
                } else if alignLeading, let subtitle {
                    Spacer(minLength: 2)
                    Text(subtitle)
                        .font(SZUTheme.supporting)
                        .foregroundStyle(SZUTheme.supportingText)
                        .lineLimit(1)
                }
            }
            .padding(.horizontal, 8)
            .frame(maxWidth: .infinity, minHeight: minHeight)
            .foregroundStyle(isAvailable ? Color.primary : SZUTheme.supportingText)
            .szuGlass(
                RoundedRectangle(cornerRadius: SZUTheme.tileRadius, style: .continuous),
                tint: isAvailable ? tint.opacity(isHovering ? 1.25 : 1) : Color(nsColor: .quaternaryLabelColor).opacity(0.25)
            )
            .contentShape(RoundedRectangle(cornerRadius: SZUTheme.tileRadius, style: .continuous))
        }
        .buttonStyle(.plain)
        .disabled(!isAvailable)
        .onHover { isHovering = $0 }
        .animation(.snappy(duration: 0.14), value: isHovering)
    }
}
