import AppKit
import SwiftUI

struct MyReservationsTabView: View {
    @Bindable var manager: ReservationManager
    let onOpenPortal: (ReservationPortalTarget) -> Void
    let onRequestLibraryLogin: () -> Void
    let onRequestSportsLogin: () -> Void
    let onPayOrder: (String) -> Void
    var focusRowID: String? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            stateBanner
            if let items = manager.myReservationsState.payload, !items.isEmpty {
                let now = Date()
                ScrollViewReader { proxy in
                    List {
                        ForEach(ReservationSection.allCases) { section in
                            let rows = items.filter { $0.section(at: now) == section }
                            if !rows.isEmpty {
                                Section {
                                    ForEach(rows, id: \.rowID) { item in row(item).id(item.rowID) }
                                } header: { Text("\(section.rawValue)（\(rows.count)）") }
                            }
                        }
                    }
                    .listStyle(.inset)
                    .task(id: focusRowID.flatMap { target in items.contains { $0.rowID == target } ? target : nil }) {
                        guard let id = focusRowID, items.contains(where: { $0.rowID == id }) else { return }
                        await Task.yield()
                        proxy.scrollTo(id, anchor: .top)
                    }
                }
            } else if manager.myReservationsState.isLoading {
                ProgressView("正在读取预约…").frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if manager.myReservationsState.errorKind != nil || !manager.staleReservationSources.isEmpty {
                ContentUnavailableView("预约记录未完整载入", systemImage: "calendar.badge.exclamationmark",
                    description: Text("请查看上方提示。恢复连接或登录后可以重新加载。"))
            } else {
                ContentUnavailableView("暂无预约", systemImage: "calendar", description: Text("预约成功后，可以在这里支付、查看时间或管理到场提醒。"))
            }
        }
    }

    @ViewBuilder private var stateBanner: some View {
        switch manager.myReservationsState {
        case .stale(_, _, _, let message):
            issue(message)
        case .failed(_, let message, _, _):
            issue(message)
        default: EmptyView()
        }
    }

    private func issue(_ message: String) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Label(message, systemImage: "exclamationmark.circle").foregroundStyle(.secondary)
            HStack {
                if manager.staleReservationSources.contains(.library), !manager.authManager.libraryAuthStatus.isSignedIn {
                    Button("登录图书馆", action: onRequestLibraryLogin)
                }
                if manager.staleReservationSources.contains(.sports), !manager.authManager.sportsAuthStatus.isSignedIn {
                    Button("登录体育场馆", action: onRequestSportsLogin)
                }
                Button("重新加载") { Task { await manager.refreshMyReservations() } }
            }
        }
        .font(.callout).controlSize(.small).padding(12)
    }

    private func row(_ item: MyReservationItem) -> some View {
        let stale = manager.staleReservationSources.contains(item.system)
        return HStack(spacing: 12) {
            Image(systemName: item.system == .library ? "books.vertical" : "sportscourt")
                .foregroundStyle(.secondary).frame(width: 22).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(item.title).font(.headline)
                Text([item.dateText, item.timeRange, item.location].filter { !$0.isEmpty }.joined(separator: " · "))
                    .foregroundStyle(.secondary)
                HStack {
                    Text("\(item.system.rawValue) · \(item.status == .upcoming && item.section(at: Date()) == .history ? "时段已结束" : item.status.rawValue)")
                    if let price = item.priceText { Text(price) }
                    if stale { Text("上次同步") }
                }.font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            if item.status == .pendingPayment, let id = item.paymentOrderID {
                Button("支付") { onPayOrder(id) }.disabled(stale || item.isMockData || manager.isRefreshingReservations)
                    .buttonStyle(.borderedProminent)
                    .help(item.isMockData ? "示例订单不会发起支付" : "核对这笔订单并打开学校支付页")
                    .accessibilityLabel("支付\(item.title)，\(item.dateText) \(item.timeRange)")
            }
            if item.status == .upcoming, let start = item.startDate, start > Date().addingTimeInterval(15 * 60) {
                let enabled = manager.reminderEnabled(for: item)
                Button {
                    Task { await manager.setItemReminder(!enabled, for: item) }
                } label: { Image(systemName: enabled ? "bell.fill" : "bell.slash") }
                .help(manager.settings.remindersEnabled ? (enabled ? "关闭此预约的到场提醒" : "提前 15 分钟提醒") : "在设置中开启到场提醒")
                .accessibilityLabel(enabled ? "关闭此预约的到场提醒" : "开启此预约的到场提醒")
                .disabled(!manager.settings.remindersEnabled || item.isMockData)
            }
            Button {
                onOpenPortal(ReservationPortalTarget(systemTitle: "\(item.system.rawValue) · 我的预约",
                    url: item.officialURL, selectionSummary: "\(item.title) · \(item.dateText) \(item.timeRange)",
                    isMockTarget: item.isMockData))
            } label: { Label("官网", systemImage: "arrow.up.right.square") }
            .accessibilityLabel("在学校官网查看\(item.title)")
        }
        .controlSize(.small)
        .padding(.vertical, 5)
    }
}
