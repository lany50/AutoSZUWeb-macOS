import SwiftUI

/// Bottom-anchored result banner for one-tap booking.
struct BookingToastView: View {
    let toast: BookingToast
    let onDismiss: () -> Void
    let onOpen: (URL) -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 9) {
            Image(systemName: iconName)
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(tint)
                .padding(.top, 1)

            VStack(alignment: .leading, spacing: 2) {
                Text(toast.title)
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(2)
                if let detail = toast.detail, !detail.isEmpty {
                    Text(detail)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            Spacer(minLength: 4)

            if let url = toast.followUpURL {
                Button(toast.kind == .failure ? "查看官网" : "查看") { onOpen(url) }
                    .controlSize(.small)
                    .szuGlassButton()
            }

            Button {
                onDismiss()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 9, weight: .bold))
                    .foregroundStyle(.secondary)
                    .padding(3)
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .szuGlass(
            RoundedRectangle(cornerRadius: 14, style: .continuous),
            tint: tint.opacity(0.18)
        )
        .shadow(color: .black.opacity(0.18), radius: 14, y: 4)
    }

    private var iconName: String {
        switch toast.kind {
        case .success: return "checkmark.circle.fill"
        case .failure: return "exclamationmark.triangle.fill"
        case .info: return "info.circle.fill"
        }
    }

    private var tint: Color {
        switch toast.kind {
        case .success: return Color(nsColor: .systemGreen)
        case .failure: return Color(nsColor: .systemRed)
        case .info: return Color(nsColor: .systemBlue)
        }
    }
}
