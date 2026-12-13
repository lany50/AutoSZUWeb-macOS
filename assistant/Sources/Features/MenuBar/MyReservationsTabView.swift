import AppKit
import SwiftUI

struct MyReservationsTabView: View {
    @Bindable var manager: ReservationManager
    let onOpenPortal: (ReservationPortalTarget) -> Void
    let onRequestLibraryLogin: () -> Void
    let onRequestSportsLogin: () -> Void
    let onPayOrder: (String) -> Void
    let onOpenCommunityRecords: () -> Void
    var focusRowID: String? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            stateBanner
            if manager.settings.remindersEnabled, let message = manager.notificationManager.issueMessage {
                Label(message, systemImage: "bell.badge")
                    .font(SZUTheme.supporting).foregroundStyle(SZUTheme.supportingText)
                    .fixedSize(horizontal: false, vertical: true).padding(12)
            }
            if let items = manager.myReservationsState.payload, !items.isEmpty {
                TimelineView(.everyMinute) { context in
                    orderList(items, now: context.date)
                }
            } else if manager.myReservationsState.isLoading {
                ProgressView("正在读取预约…").frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if manager.myReservationsState.errorKind != nil || !manager.staleReservationSources.isEmpty {
                ContentUnavailableView("预约记录未完整载入", systemImage: "calendar.badge.exclamationmark",
                    description: Text("请查看上方提示。恢复连接或登录后可以重新加载。"))
            } else {
                ContentUnavailableView("暂无预约", systemImage: "calendar", description: Text("预约成功后，可以在这里支付、查看时间或管理到场提醒。"))
            }
            Divider()
            HStack(spacing: 8) {
                Image(systemName: "building.2").foregroundStyle(.secondary).accessibilityHidden(true)
                Text("打开学校记录核对社区账号后，已同步的社区预约也会显示在这里。")
                    .font(SZUTheme.supporting).foregroundStyle(SZUTheme.supportingText).fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 4)
                Button("查看记录", action: onOpenCommunityRecords)
                    .controlSize(.regular)
                    .disabled(AppRuntime.isIsolated)
                    .accessibilityLabel("在学校页面查看学生社区空间预约记录")
            }.padding(.horizontal, 14).padding(.vertical, 8)
        }
    }

    private func orderList(_ items: [MyReservationItem], now: Date) -> some View {
        let groups = Dictionary(grouping: items) { $0.section(at: now) }
        return ScrollViewReader { proxy in
            List {
                ForEach(ReservationSection.allCases) { section in
                    if let rows = groups[section] {
                        Section {
                            ForEach(rows, id: \.rowID) { item in row(item, now: now).id(item.rowID) }
                        } header: {
                            Text("\(section.rawValue)（\(rows.count)）")
                                .font(SZUTheme.itemTitle).foregroundStyle(.primary).textCase(nil)
                        }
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
        .font(.callout).controlSize(.regular).padding(12)
    }

    private func row(_ item: MyReservationItem, now: Date) -> some View {
        let stale = manager.staleReservationSources.contains(item.system)
        let current = item.section(at: now) == .upcoming
        let reminder = manager.notificationManager.reminderSummary(for: item, at: now)
        let showReminder = current && ((item.startDate ?? .distantPast) > now ||
            (manager.settings.endReminderEnabled && (item.endDate ?? .distantPast) > now.addingTimeInterval(600)))
        return ViewThatFits(in: .horizontal) {
            HStack(alignment: .top, spacing: 14) {
                info(item, stale: stale, now: now, reminder: showReminder ? reminder.text : nil)
                    .fixedSize(horizontal: true, vertical: true)
                Spacer(minLength: 8)
                rowActions(item, stale: stale, current: current, scheduled: showReminder ? reminder.scheduled : nil)
            }
            VStack(alignment: .leading, spacing: 9) {
                info(item, stale: stale, now: now, reminder: showReminder ? reminder.text : nil)
                rowActions(item, stale: stale, current: current, scheduled: showReminder ? reminder.scheduled : nil)
            }
        }
        .controlSize(.regular)
        .padding(.vertical, 8)
    }

    private func statusLabel(_ item: MyReservationItem, now: Date) -> String {
        if [.active, .upcoming].contains(item.status) {
            if let end = item.endDate, end <= now { return "时段已结束" }
            if let start = item.startDate, start <= now, let end = item.endDate {
                return "进行中 · 还剩 \(Int(ceil(end.timeIntervalSince(now) / 60))) 分钟"
            }
        }
        return item.status.rawValue
    }

    private func info(_ item: MyReservationItem, stale: Bool, now: Date, reminder: String?) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Label(item.title, systemImage: item.system.symbol)
                .font(SZUTheme.itemTitle)
            Text([item.dateText, item.timeRange].filter { !$0.isEmpty }.joined(separator: "  "))
                .font(SZUTheme.reading.weight(.semibold)).monospacedDigit()
            if !item.location.isEmpty { Text(item.location).font(SZUTheme.reading) }
            Text(([item.system.rawValue, statusLabel(item, now: now)]
                  + [item.priceText, stale ? "上次同步" : nil].compactMap { $0 }).joined(separator: " · "))
                .font(SZUTheme.supporting).foregroundStyle(SZUTheme.supportingText)
            if let age = item.paymentAge(at: now), let time = item.submittedAt {
                Text("\(CommunityScheduleClock.iso(time)) \(CommunityScheduleClock.time(time)) · \(age)")
                    .font(SZUTheme.supporting).foregroundStyle(SZUTheme.supportingText).monospacedDigit()
            }
            if let reminder, manager.reminderEnabled(for: item), !item.isMockData {
                Text(stale || manager.myReservationsState.isLoading ? "提醒待核对 · \(reminder)" : reminder)
                    .font(SZUTheme.supporting).foregroundStyle(SZUTheme.supportingText)
            }
        }
    }

    private func rowActions(_ item: MyReservationItem, stale: Bool, current: Bool, scheduled: Bool?) -> some View {
        HStack(spacing: 8) {
            if item.status == .pendingPayment, let id = item.paymentOrderID {
                Button("支付") { onPayOrder(id) }.disabled(!manager.canPaySportsOrder(item))
                    .buttonStyle(.borderedProminent)
                    .help(item.isMockData ? "示例订单不会发起支付" : "核对这笔订单并打开学校支付页")
                    .accessibilityLabel("支付\(item.title)，\(item.dateText) \(item.timeRange)")
            }
            if let scheduled {
                let enabled = manager.reminderEnabled(for: item)
                let pending = stale || manager.myReservationsState.isLoading
                let reminderHelp = !manager.settings.remindersEnabled ? "在设置中开启到场提醒" :
                    pending ? (enabled ? "学校记录待核对，点击可关闭此条提醒" : "开启此条提醒偏好，学校核实预约后才安排新通知") :
                    (enabled ? "关闭此预约的提醒" : "开启此预约的提醒")
                Button {
                    Task { await manager.setItemReminder(!enabled, for: item) }
                } label: {
                    Image(systemName: !enabled ? "bell.slash" : scheduled && !pending ? "bell.fill" : "bell")
                }
                .help(reminderHelp)
                .accessibilityLabel(reminderHelp)
                .disabled(!manager.settings.remindersEnabled || item.isMockData)
            }
            Button {
                if item.system == .community { onOpenCommunityRecords(); return }
                onOpenPortal(ReservationPortalTarget(systemTitle: "\(item.system.rawValue) · 我的预约",
                    url: item.officialURL, selectionSummary: "\(item.title) · \(item.dateText) \(item.timeRange)",
                    isMockTarget: item.isMockData))
            } label: { Label("官网", systemImage: "arrow.up.right.square") }
            .accessibilityLabel("在学校官网查看\(item.title)")
            if item.status != .unverified && item.status != .pendingPayment {
                Menu {
                    Button("再约一次") { manager.repeatBooking(item, nextWeek: false) }
                    Button("下周同一时间") { manager.repeatBooking(item, nextWeek: true) }
                        .disabled(item.startDate == nil || item.endDate == nil)
                    if current {
                        Divider()
                        Link("校园地图", destination: URL(string: "https://www.szu.edu.cn/xxgk/xydt.htm")!)
                        Button("加入日历") { manager.addToCalendar(item) }
                            .disabled(stale || manager.myReservationsState.isLoading || item.isMockData ||
                                      item.startDate == nil || item.endDate == nil)
                        ShareLink(item: item.shareText) { Label("分享时间和地点", systemImage: "square.and.arrow.up") }
                            .disabled(stale || manager.myReservationsState.isLoading || item.isMockData)
                    }
                } label: { Label("更多", systemImage: "ellipsis.circle") }
                .fixedSize()
                .accessibilityLabel("\(item.title)的更多操作")
            }
        }
    }
}
