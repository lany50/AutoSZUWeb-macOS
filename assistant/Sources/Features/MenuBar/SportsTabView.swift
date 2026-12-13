import AppKit
import SwiftUI

struct SportsTabView: View {
    @Bindable var manager: ReservationManager
    let onOpenPortal: (ReservationPortalTarget) -> Void
    let onRequestSportsLogin: () -> Void
    let onCheckSportsFunding: () -> Void
    var onPayUnpaidOrder: (String) -> Void = { _ in }
    var onRequestSMSLogin: () -> Void = {}
    @State private var manualFunding = false
    @State private var fundingInput = ""

    private var snapshot: SportsScheduleSnapshot? { manager.sportsState.payload }
    private var dates: [Date] {
        let formatter = DateFormatter()
        formatter.timeZone = CommunityScheduleClock.calendar.timeZone
        formatter.locale = Locale(identifier: "en_US_POSIX"); formatter.dateFormat = "yyyy-MM-dd"
        let official = snapshot?.availableDates.compactMap(formatter.date(from:)) ?? []
        if !official.isEmpty { return official }
        return (0..<4).compactMap { CommunityScheduleClock.calendar.date(byAdding: .day, value: $0, to: CommunityScheduleClock.calendar.startOfDay(for: Date())) }
    }

    var body: some View {
        let rows = (snapshot?.slots ?? []).filter { slot in
            (!manager.sportsBrowsing.onlyAvailable || slot.status == .available) && (manager.selectedVenueName == "全部" || manager.selectedVenueName == slot.venueName)
        }
        let selected = rows.first { $0.id == manager.sportsBrowsing.selectedID }
        let first = rows.first { $0.status == .available }
        GeometryReader { geometry in
            VStack(alignment: .leading, spacing: 0) {
                if selected == nil || geometry.size.width >= ReservationLayout.splitThreshold {
                    VStack(alignment: .leading, spacing: 8) {
                        filters
                        AvailabilityStatus(state: manager.sportsState, retry: reload, login: onRequestSportsLogin)
                        if let note = manager.sportsConditionNote {
                            Label(note, systemImage: "info.circle").font(SZUTheme.supporting).foregroundStyle(SZUTheme.supportingText)
                        }
                        if manager.sportsState.errorKind == .authExpired {
                            Button("在官方页面完成二次验证", action: onRequestSMSLogin).buttonStyle(.link)
                        }
                    }.controlSize(.regular).padding(.horizontal, 16).padding(.vertical, 12)
                } else {
                    AvailabilityStatus(state: manager.sportsState, retry: reload, login: onRequestSportsLogin).padding(.horizontal, 16)
                }
                Divider()
                AvailabilityWorkspace(hasSelection: selected != nil, back: { manager.sportsBrowsing.selectedID = nil }) {
                    VStack(alignment: .leading, spacing: 0) {
                        AvailabilityResultsHeader(title: "场地", count: rows.count,
                            selectEnabled: first != nil && manager.sportsCanSubmit,
                            onlyAvailable: $manager.sportsBrowsing.onlyAvailable) {
                            manager.sportsBrowsing.selectedID = first?.id
                        }
                        if rows.isEmpty {
                            empty
                        } else {
                            ScrollViewReader { proxy in
                                List(selection: $manager.sportsBrowsing.selectedID) {
                                    ForEach(rows) { slot in
                                        Button {
                                            manager.sportsBrowsing.selectedID = slot.id
                                            if manager.settings.oneTapBookingEnabled, !NSEvent.modifierFlags.contains(.option),
                                               slot.canDirectBook, manager.sportsCanSubmit, manager.sportsConditionNote == nil, manager.conflict(for: slot) == nil { submit(slot) }
                                        } label: {
                                            HStack(spacing: 8) {
                                                VStack(alignment: .leading, spacing: 3) {
                                                    Text(slot.courtNumber).font(SZUTheme.itemTitle)
                                                    Text(slot.venueName).font(SZUTheme.supporting).foregroundStyle(SZUTheme.supportingText)
                                                }
                                                Spacer(minLength: 4)
                                                VStack(alignment: .trailing, spacing: 3) {
                                                    Text(slot.priceText ?? "价格待确认").font(SZUTheme.reading.weight(.semibold)).monospacedDigit()
                                                    ReservationStatusTag(title: slot.status.displayName, available: slot.status == .available)
                                                }
                                            }.padding(.vertical, 6).contentShape(Rectangle())
                                        }.buttonStyle(.plain).tag(slot.id).id(slot.id)
                                    }
                                }.listStyle(.inset)
                                .onChange(of: manager.sportsBrowsing.selectedID, initial: true) { if let id = manager.sportsBrowsing.selectedID { proxy.scrollTo(id) } }
                            }
                        }
                    }
                } detail: {
                    if let selected { detail(selected) }
                    else { BookingDetailPlaceholder(title: "选择场地后可查看费用、日期和时段。") }
                }
                if manager.settings.oneTapBookingEnabled {
                    Text(manager.sportsConditionNote == nil ? "一键预约已开启 · 按住 ⌥ 点场地可先查看详情" : "学校调整了查询条件，请先查看详情再预约。").font(SZUTheme.supporting).foregroundStyle(SZUTheme.supportingText).padding(.horizontal, 16).padding(.vertical, 4)
                }
                Divider()
                SZUFooterBar(updatedAt: manager.sportsState.lastUpdatedAt, isLoading: manager.sportsState.isLoading, onRefresh: reload)
            }
        }
        .alert("手动校对体育经费", isPresented: $manualFunding) {
            TextField("余额（元）", text: $fundingInput)
            Button("取消", role: .cancel) {}
            Button("保存") { manager.settings.updateSportsFunding(amount: fundingInput, rawText: fundingInput, source: .manual) }
                .disabled(SportsFundingSnapshot.normalizeAmount(fundingInput) == nil)
        }
        #if DEBUG
        .task(id: first?.id) {
            if AppRuntime.isIsolated, ProcessInfo.processInfo.environment["SZU_PANEL_PREVIEW_DETAIL"] == "1",
               let first { manager.sportsBrowsing.selectedID = first.id }
        }
        #endif
        .onChange(of: manager.selectedVenueName) { manager.sportsBrowsing.selectedID = nil }
    }

    private var filters: some View {
        WrappingFlowLayout(horizontalSpacing: 14, verticalSpacing: 8) {
            Picker("校区", selection: Binding(get: { manager.selectedSportsCampus }, set: {
                manager.selectedSportsCampus = $0; manager.selectedSportType = "全部"; resetTime()
            })) { ForEach(Campus.allCases) { Text($0.displayName).tag($0) } }.fixedSize()
            Picker("日期", selection: Binding(get: { manager.selectedSportsDate }, set: {
                manager.selectedSportsDate = $0; resetTime()
            })) { ForEach(dates, id: \.self) { Text(SZUDateFormatting.shortDateLabel(for: $0)).tag($0) } }.fixedSize()
            Picker("场次", selection: Binding(get: { manager.selectedSportsBookingMode }, set: {
                manager.selectedSportsBookingMode = $0; resetTime()
            })) { ForEach(SportsBookingMode.allCases) { Text($0.displayName).tag($0) } }.fixedSize()
            if let snapshot {
                if !snapshot.sportTypes.isEmpty {
                    Picker("项目", selection: Binding(get: { manager.selectedSportType }, set: {
                        manager.selectedSportType = $0; resetTime()
                    })) { ForEach(snapshot.sportTypes, id: \.self) { Text($0) } }.fixedSize()
                }
                if !snapshot.timeSlots.isEmpty {
                    Picker("时段", selection: Binding(get: { manager.selectedSportsTimeRange }, set: {
                        manager.selectedSportsTimeRange = $0; manager.selectedVenueName = "全部"; reload()
                    })) {
                        if manager.selectedSportsTimeRange == nil { Text("无可约时段").tag(String?.none) }
                        ForEach(snapshot.timeSlots) { time in
                            Text(time.code + (time.isDisabled ? "（不可约）" : "")).tag(Optional(time.code)).disabled(time.isDisabled)
                        }
                    }.fixedSize()
                }
                if snapshot.venues.count > 1 {
                    Picker("场馆", selection: $manager.selectedVenueName) {
                        Text("全部场馆").tag("全部")
                        ForEach(snapshot.venues, id: \.self) { Text($0) }
                    }.fixedSize()
                }
            }
            balanceControl
            let favorite = manager.sportsFavorite
            let saved = manager.shortcuts.sports.contains(favorite)
            Button { manager.shortcuts.toggle(favorite) } label: {
                Label(saved ? "取消收藏" : "收藏条件", systemImage: saved ? "star.fill" : "star")
            }.buttonStyle(.borderless).disabled(snapshot == nil || manager.isRefreshingSports)
        }
    }

    private var balanceControl: some View {
        let funding = manager.settings.sportsFunding.flatMap { $0.source == .ehallVenueAccount ? nil : $0 }
        return Button {
            manager.sportsBrowsing.showBalances.toggle()
        } label: {
            Label(funding.map { "体育经费 ¥\($0.amount)" } ?? "经费与余额", systemImage: "creditcard")
        }
        .fixedSize().buttonStyle(.bordered)
        .popover(isPresented: $manager.sportsBrowsing.showBalances) {
            VStack(alignment: .leading, spacing: 12) {
                LabeledContent("体育经费", value: funding.map { "¥\($0.amount)" } ?? "未查询")
                if let funding { Text("\(funding.source.displayName) · \(funding.ageDescription)").font(SZUTheme.supporting).foregroundStyle(SZUTheme.supportingText) }
                LabeledContent("场馆退款余额", value: snapshot?.refundBalanceText.map { "¥\($0)" } ?? "未取得")
                Divider()
                HStack {
                    Button("从校园卡门户查询…") { manager.sportsBrowsing.showBalances = false; onCheckSportsFunding() }
                    Button("手动校对…") {
                        fundingInput = funding?.amount ?? ""
                        manager.sportsBrowsing.showBalances = false
                        manualFunding = true
                    }
                }
                HStack {
                    if manager.unpaidSportsOrders.isEmpty {
                        LabeledContent("待支付订单", value: manager.sportsPaymentSummary)
                    } else {
                        Menu("待支付订单 · \(manager.sportsPaymentSummary)") {
                            ForEach(manager.unpaidSportsOrders) { order in
                                Button("\(order.dateText) \(order.timeRange) · \(order.location) \(order.title)") {
                                    guard let id = order.paymentOrderID else { return }
                                    manager.sportsBrowsing.showBalances = false
                                    onPayUnpaidOrder(id)
                                }.disabled(!manager.canPaySportsOrder(order))
                            }
                        }
                    }
                    Button {
                        Task { await manager.refreshMyReservations() }
                    } label: {
                        Label("刷新订单", systemImage: "arrow.clockwise").labelStyle(.iconOnly)
                    }
                    .disabled(manager.isRefreshingReservations)
                    .help("刷新订单")
                }
            }.padding(16).frame(minWidth: 265).controlSize(.small)
        }
    }

    private var empty: some View {
        VStack(spacing: 8) {
            Image(systemName: "sportscourt").font(.title2)
            Text(snapshot == nil ? "暂无可显示的场地" : "当前条件下没有场地").font(.headline)
            if snapshot != nil { Text("试试其他时段、项目或日期。").font(SZUTheme.reading) }
            else if !manager.sportsState.isLoading {
                Button("在官网查看") { onOpenPortal(.init(systemTitle: "体育场馆", url: SportsVenueSlot.officialEntryURL,
                                                      selectionSummary: "体育场馆", isMockTarget: false)) }
            }
        }.foregroundStyle(SZUTheme.supportingText).frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func detail(_ slot: SportsVenueSlot) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("体育场馆预约").font(SZUTheme.supporting.weight(.semibold)).foregroundStyle(SZUTheme.supportingText)
                Spacer()
                Button { manager.sportsBrowsing.selectedID = nil } label: { Label("关闭详情", systemImage: "xmark").labelStyle(.iconOnly) }
                    .buttonStyle(.borderless).accessibilityLabel("关闭预约详情").keyboardShortcut(.cancelAction)
            }
            Text("\(slot.sportType) · \(slot.courtNumber)").font(SZUTheme.heading)
            Text("\(slot.campus.displayName) · \(slot.venueName)").font(SZUTheme.reading)
            Text("\(slot.dateText)  \(slot.timeRange)").font(SZUTheme.itemTitle).monospacedDigit()
            Text("\(slot.bookingMode.displayName) · \(slot.priceText ?? "费用以官网为准")").font(SZUTheme.reading.weight(.medium))
            if let warning = manager.conflict(for: slot) {
                Label(warning, systemImage: "calendar.badge.exclamationmark").font(.callout).foregroundStyle(.orange)
            }
            if slot.canDirectBook {
                let key = manager.receiptKey(for: slot)
                if manager.isBookingProtected(key), !manager.isSubmittingSports {
                    PendingReceiptActions(confirmed: manager.receiptWasConfirmed(key), check: { Task { await manager.checkPendingReceipt(key) } }, allowNew: { manager.allowNewBooking(afterChecking: key) })
                } else {
                    Button(manager.isSubmittingSports ? "正在处理…" : "预约此场地") { submit(slot) }
                        .buttonStyle(.borderedProminent).controlSize(.large).disabled(!manager.sportsCanSubmit)
                }
            } else {
                Text(slot.status == .available ? "请在官网完成此场地的预约。" : slot.status.displayName).foregroundStyle(.secondary)
            }
            Button("在官网查看") { onOpenPortal(manager.portalTarget(for: slot)) }.buttonStyle(.link)
        }.font(SZUTheme.reading)
    }

    private func reload() { manager.sportsBrowsing.selectedID = nil; Task { await manager.refreshSports() } }
    private func resetTime() {
        manager.selectedSportsTimeRange = nil; manager.selectedVenueName = "全部"; reload()
    }
    private func submit(_ slot: SportsVenueSlot) {
        Task {
            do { _ = try await manager.submitSportsBooking(slot: slot); manager.sportsBrowsing.selectedID = nil }
            catch { manager.presentBookingError(error) }
        }
    }
}
