import AppKit
import SwiftUI

private struct CommunityRefreshIDKey: EnvironmentKey {
    static let defaultValue = 0
}

extension EnvironmentValues {
    var communityRefreshID: Int {
        get { self[CommunityRefreshIDKey.self] }
        set { self[CommunityRefreshIDKey.self] = newValue }
    }
}

enum MenuBarTab: String, CaseIterable, Identifiable {
    case library = "图书馆"
    case sports = "体育场馆"
    case myReservations = "我的预约"
    case campusNetwork = "校园网"
    // Raw values are persisted, and case order preserves the ⌘1–⌘5 shortcuts.
    case communitySpaces = "学生社区空间"
    var id: Self { self }
    var symbol: String {
        switch self {
        case .library: "books.vertical"
        case .sports: "figure.badminton"
        case .myReservations: "calendar"
        case .campusNetwork: "wifi"
        case .communitySpaces: "building.2"
        }
    }
}

/// Shares the destination and data lifetime between the menu extra and the main window.
@MainActor @Observable
final class AssistantSession {
    let manager: ReservationManager
    let network: CampusNetworkController
    let defaults: UserDefaults
    var tab: MenuBarTab {
        didSet { defaults.set(tab.rawValue, forKey: "workspace.lastTab") }
    }
    private var startup: Task<Void, Never>?
    private(set) var ordersRouteRevision = 0
    private(set) var communityRefreshID = 0
    private(set) var focusedOrderRowID: String?

    init(manager: ReservationManager, defaults: UserDefaults, network: CampusNetworkController) {
        self.manager = manager
        self.defaults = defaults
        self.network = network
        self.tab = defaults.string(forKey: "workspace.lastTab").flatMap(MenuBarTab.init(rawValue:)) ?? .library
    }

    func startOnce() async {
        if let startup { await startup.value; return }
        let task = Task { @MainActor in
            if AppRuntime.isIsolated { await manager.refreshAll() }
            else { await manager.bootstrap() }
        }
        startup = task
        await task.value
    }

    func open(_ destination: MenuBarTab? = nil, rowID: String? = nil) {
        if let destination {
            if destination == .myReservations {
                focusedOrderRowID = rowID
                ordersRouteRevision += 1
            }
            tab = destination
        }
        PinnedWindowController.shared.present(session: self)
    }

    func refreshCurrentTab() {
        Task {
            switch tab {
            case .library: await manager.refreshLibrary()
            case .sports: await manager.refreshSports()
            case .myReservations: await manager.refreshMyReservations()
            case .campusNetwork: network.refreshStatus()
            case .communitySpaces: communityRefreshID += 1
            }
        }
    }

    func portal(_ target: ReservationPortalTarget) {
        guard !AppRuntime.isIsolated else { return }
        LoginCoordinator.openPortal(manager: manager, target: target)
    }

    func pay(_ id: String) {
        guard !AppRuntime.isIsolated else { return }
        LoginCoordinator.presentSportsPayment(manager: manager, orderID: id) { [weak self] in self?.open(.myReservations) }
    }

    func loginLibrary() { if !AppRuntime.isIsolated { LoginCoordinator.presentLibrary(manager: manager) } }
    func loginSports() { if !AppRuntime.isIsolated { LoginCoordinator.presentSports(manager: manager) } }
    func checkFunding() { if !AppRuntime.isIsolated { LoginCoordinator.checkSportsFunding(manager: manager) } }
    func secondFactor() { if !AppRuntime.isIsolated { LoginCoordinator.presentSMSLogin(manager: manager) } }
}

struct AssistantSidebar: View {
    @Environment(\.colorScheme) private var scheme
    // Explicit sRGB text remains legible when the native sidebar is inactive or uses vibrancy.
    private var titleColor: Color { scheme == .dark ? Color(white: 0.92) : Color(white: 0.13) }
    private var sectionColor: Color { scheme == .dark ? Color(white: 0.73) : Color(white: 0.34) }
    @Bindable var session: AssistantSession

    var body: some View {
        List(selection: Binding<MenuBarTab?>(get: { session.tab }, set: { if let tab = $0 { session.tab = tab } })) {
            Section {
                sidebarRow(.library)
                sidebarRow(.sports)
                sidebarRow(.communitySpaces)
                sidebarRow(.myReservations)
            } header: { Text("预约").font(SZUTheme.supporting.weight(.semibold)).foregroundStyle(sectionColor) }
            Section { sidebarRow(.campusNetwork) } header: { Text("网络").font(SZUTheme.supporting.weight(.semibold)).foregroundStyle(sectionColor) }
        }
        .listStyle(.inset)
        .scrollContentBackground(.hidden)
        .background(Color(nsColor: .windowBackgroundColor))
        .accessibilityLabel("栏目")
    }

    private func sidebarRow(_ tab: MenuBarTab) -> some View {
        Label {
            Text(tab.rawValue).font(SZUTheme.reading.weight(tab == session.tab ? .semibold : .regular)).foregroundStyle(titleColor)
        } icon: { Image(systemName: tab.symbol).foregroundStyle(.tint) }
            .padding(.vertical, 3)
            .listRowSeparator(.hidden)
            .tag(tab)
            .accessibilityIdentifier("sidebar.\(String(describing: tab))")
    }
}

struct AssistantWorkspace: View {
    @Bindable var session: AssistantSession
    private var manager: ReservationManager { session.manager }

    var body: some View {
        content
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .overlay(alignment: .bottom) {
                if let toast = manager.bookingToast {
                    BookingToastView(toast: toast, onDismiss: manager.dismissToast) { url in
                        session.portal(ReservationPortalTarget(systemTitle: "预约结果", url: url, selectionSummary: toast.title, isMockTarget: false))
                    }
                    .frame(maxWidth: 500).padding()
                }
            }
            .onChange(of: manager.requestPaymentSelection) {
                if manager.consumePaymentSelection() { session.open(.myReservations) }
            }
            .onChange(of: manager.autoPaymentOrderID) {
                if let id = manager.consumeAutoPaymentOrderID() { session.pay(id) }
            }
    }

    @ViewBuilder private var content: some View {
        switch session.tab {
        case .library:
            LibraryTabView(manager: manager, onOpenPortal: session.portal, onRequestLibraryLogin: session.loginLibrary)
        case .sports:
            SportsTabView(manager: manager, onOpenPortal: session.portal, onRequestSportsLogin: session.loginSports,
                          onCheckSportsFunding: session.checkFunding, onPayUnpaidOrder: { session.pay($0.id) },
                          onRequestSMSLogin: session.secondFactor)
        case .myReservations:
            MyReservationsTabView(manager: manager, onOpenPortal: session.portal, onRequestLibraryLogin: session.loginLibrary,
                                  onRequestSportsLogin: session.loginSports, onPayOrder: session.pay,
                                  onOpenCommunityRecords: { if !AppRuntime.isIsolated { CommunityPortal.open(.history) } },
                                  focusRowID: session.focusedOrderRowID)
                .id(session.ordersRouteRevision)
        case .campusNetwork:
            CampusNetworkTabView(network: session.network)
        case .communitySpaces:
            CommunitySpacesView()
                .environment(\.communityRefreshID, session.communityRefreshID)
        }
    }
}

/// A quick glance and real navigation buttons only. Booking always takes place in the workspace.
struct MenuBarPopoverView: View {
    @ObservedObject private var updates = SoftwareUpdates.shared
    @Bindable var session: AssistantSession
    @Environment(\.dismiss) private var dismiss

    private var manager: ReservationManager { session.manager }
    private var next: MyReservationItem? { Self.nextReservation(in: manager.myReservationsState.payload ?? []) }

    static func nextReservation(in items: [MyReservationItem], now: Date = Date()) -> MyReservationItem? {
        items.compactMap { item -> (Date, MyReservationItem)? in
            guard item.status == .upcoming,
                  let start = item.startDate,
                  start >= now else { return nil }
            return (start, item)
        }.min { $0.0 < $1.0 }?.1
    }

    private var nextSummary: String {
        if let next { return "\(next.dateText)  \(next.timeRange)" }
        switch manager.myReservationsState {
        case .idle, .loading: return "正在同步预约…"
        case .failed: return "预约未能同步"
        case .stale: return "部分记录未能同步"
        case .loaded: return "暂无即将开始的预约"
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 13) {
            HStack {
                Text("深大助手").font(SZUTheme.heading)
                Spacer()
                Button {
                    dismiss(); updates.check()
                } label: {
                    if let version = updates.availableVersion {
                        Label("更新至 \(version)", systemImage: "arrow.down.circle.fill")
                    } else {
                        Label("检查更新…", systemImage: "arrow.down.circle")
                    }
                }
                .font(.callout)
                .buttonStyle(.borderless)
                .accessibilityLabel("检查软件更新")
                .help("检查软件更新…")
                .disabled(!updates.canCheck)
                Button { dismiss(); SettingsWindowOpener.open() } label: { Image(systemName: "gearshape") }
                    .buttonStyle(.borderless).help("设置（⌘,）").accessibilityLabel("设置")
                    .keyboardShortcut(",", modifiers: .command)
            }
            Divider()
            summaryButton("下一条预约", value: nextSummary, symbol: "calendar", destination: .myReservations,
                          detail: next.map { [$0.title, $0.location].filter { !$0.isEmpty }.joined(separator: " · ") }, rowID: next?.rowID)
                .keyboardShortcut("3", modifiers: .command)
                .help("查看图书馆和体育场馆的预约")
            let count = max(manager.unpaidSportsOrders.count, manager.myReservationsState.payload?.filter { $0.status == .pendingPayment }.count ?? 0)
            summaryButton("待支付订单", value: count > 0 ? "\(count) 笔待处理" : paymentSummary,
                          symbol: "creditcard", destination: .myReservations)
            summaryButton("校园网", value: networkSummary, symbol: "wifi", destination: .campusNetwork)
                .keyboardShortcut("4", modifiers: .command)
            Divider()
            HStack {
                shortcut(.library, title: "约图书馆", key: "1")
                shortcut(.sports, title: "约体育场馆", key: "2")
            }
            shortcut(.communitySpaces, title: "约学生社区空间", key: "5")
                .help("查看琴房、网络面试间、共享会议室和心晴小屋（⌘5）")
            Button {
                dismiss(); session.open()
            } label: {
                HStack { Text("打开主窗口"); Spacer(); Image(systemName: "macwindow") }
                    .foregroundStyle(.primary)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.borderless).keyboardShortcut("o", modifiers: .command)
        }
        .padding(16)
        .frame(width: 374)
        .accessibilityIdentifier("quickLook")
        .task {
            await session.startOnce()
            if let last = manager.myReservationsState.lastUpdatedAt, Date().timeIntervalSince(last) > 180 {
                await manager.refreshMyReservations()
            }
        }
    }

    private var networkSummary: String {
        session.network.statusTitle
    }

    private var paymentSummary: String {
        switch manager.myReservationsState {
        case .idle, .loading: "同步中"
        case .stale, .failed: "状态待核对"
        case .loaded: "无待支付"
        }
    }

    private func summaryButton(_ label: String, value: String, symbol: String, destination: MenuBarTab, detail: String? = nil, rowID: String? = nil) -> some View {
        Button {
            dismiss(); session.open(destination, rowID: rowID)
        } label: {
            HStack(alignment: .firstTextBaseline, spacing: 9) {
                Image(systemName: symbol).foregroundStyle(.secondary).frame(width: 18)
                VStack(alignment: .leading, spacing: 3) {
                    Text(label).font(SZUTheme.supporting).foregroundStyle(SZUTheme.supportingText)
                    Text(value).font(SZUTheme.itemTitle)
                    if let detail, !detail.isEmpty { Text(detail).font(SZUTheme.supporting).foregroundStyle(SZUTheme.supportingText).lineLimit(2).fixedSize(horizontal: false, vertical: true) }
                }
                Spacer()
                Image(systemName: "chevron.right").imageScale(.small).foregroundStyle(SZUTheme.supportingText)
            }
            .contentShape(Rectangle())
        }.buttonStyle(.plain)
    }

    private func shortcut(_ tab: MenuBarTab, title: String, key: KeyEquivalent) -> some View {
        Button { dismiss(); session.open(tab) } label: {
            Label(title, systemImage: tab.symbol).frame(maxWidth: .infinity)
        }
        .keyboardShortcut(key, modifiers: .command)
    }
}
