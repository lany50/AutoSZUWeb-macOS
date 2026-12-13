import SwiftUI

enum LibraryTimePickerHelper {
    static func startOptions(in slot: LibraryTimeSlot, minDuration: Int = 30) -> [String] {
        guard let a = LibrarySlotBuilder.parseHHMM(slot.startTime), let b = LibrarySlotBuilder.parseHHMM(slot.endTime),
              b - a >= max(15, minDuration) else { return [] }
        return stride(from: a, through: b - max(15, minDuration), by: 30).map(LibrarySlotBuilder.formatHHMM)
    }

    static func endOptions(for startText: String, in slot: LibraryTimeSlot, minDuration: Int = 30, maxDuration: Int = 180,
                           requested: Int = 120) -> [String] {
        guard let a = LibrarySlotBuilder.parseHHMM(startText), let b = LibrarySlotBuilder.parseHHMM(slot.endTime) else { return [] }
        let first = a + max(15, minDuration), last = min(b, a + maxDuration)
        guard last >= first else { return [] }
        let preferred = min(max(first, a + requested), last)
        return Set(Array(stride(from: first, through: last, by: 30)) + [preferred, last]).sorted().map(LibrarySlotBuilder.formatHHMM)
    }

    static func defaultEnd(for startText: String, in slot: LibraryTimeSlot, minDuration: Int = 30, maxDuration: Int = 180,
                           requested: Int = 120) -> String {
        guard let a = LibrarySlotBuilder.parseHHMM(startText), let b = LibrarySlotBuilder.parseHHMM(slot.endTime) else { return slot.endTime }
        return LibrarySlotBuilder.formatHHMM(min(b, a + min(maxDuration, max(minDuration, requested))))
    }
}

/// On compact windows, the selection becomes a detail page with a single scroll area.
/// Larger windows can retain the list when both columns have enough reading width.
enum ReservationLayout { static let splitThreshold: CGFloat = 748 }

struct AvailabilityWorkspace<Results: View, Detail: View>: View {
    let hasSelection: Bool
    var back: (() -> Void)? = nil
    @ViewBuilder let results: () -> Results
    @ViewBuilder let detail: () -> Detail
    var body: some View {
        GeometryReader { geometry in
            if !hasSelection {
                results().frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if geometry.size.width >= ReservationLayout.splitThreshold {
                HStack(spacing: 0) {
                    results().frame(maxWidth: .infinity, maxHeight: .infinity)
                    Divider()
                    detailScroll.frame(width: min(465, max(342, geometry.size.width * 0.46)))
                }
            } else {
                VStack(alignment: .leading, spacing: 0) {
                    if let back {
                        Button(action: back) {
                            Label("返回场地列表", systemImage: "chevron.backward")
                        }
                        .controlSize(.regular)
                        .padding(.horizontal, 18).padding(.vertical, 8)
                        Divider()
                    }
                    detailScroll
                }
            }
        }
    }
    private var detailScroll: some View {
        ScrollView {
            detail().padding(18).frame(maxWidth: .infinity, alignment: .leading)
        }.frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

struct AvailabilityResultsHeader: View {
    let title: String
    let count: Int
    let selectEnabled: Bool
    @Binding var onlyAvailable: Bool
    let select: () -> Void

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 10) { heading; Spacer(minLength: 8); controls }
            VStack(alignment: .leading, spacing: 7) { heading; controls }
        }
        .controlSize(.regular).padding(.horizontal, 16).padding(.vertical, 9)
    }
    private var heading: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text(title).font(SZUTheme.itemTitle)
            Text(String(count)).font(SZUTheme.reading).monospacedDigit().foregroundStyle(SZUTheme.supportingText)
        }.fixedSize()
    }
    private var controls: some View {
        HStack(spacing: 12) {
            Toggle("仅可约", isOn: $onlyAvailable).toggleStyle(.checkbox)
            Button("选第一个可约", action: select).disabled(!selectEnabled)
        }.fixedSize()
    }
}

struct BookingDetailPlaceholder: View {
    let title: String
    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            Image(systemName: "sidebar.trailing").font(.title2).foregroundStyle(.secondary)
            Text("预约详情").font(.headline)
            Text(title).font(SZUTheme.reading).foregroundStyle(SZUTheme.supportingText)
        }.padding(.vertical, 8)
    }
}

struct AvailabilityStatus<Payload: Sendable>: View {
    let state: DataLoadState<Payload>
    let retry: () -> Void
    let login: () -> Void
    @ViewBuilder var body: some View {
        switch state {
        case .idle, .loading:
            HStack { ProgressView().controlSize(.small); Text("正在更新可约信息…").foregroundStyle(.secondary) }
                .font(.callout)
        case .stale(_, _, _, let reason):
            status(reason + "，刷新后可预约", action: "刷新", handler: retry)
        case .failed(let kind, let message, let cached, _):
            status(message + (cached == nil ? "" : " · 上次结果仅供查看"), action: kind == .authExpired ? "登录" : "重试",
                   handler: kind == .authExpired ? login : retry)
        case .loaded(_, _, let source):
            if source.isMock { Label("演示数据 · 不会提交真实预约", systemImage: "testtube.2").font(SZUTheme.supporting).foregroundStyle(SZUTheme.supportingText) }
        }
    }
    private func status(_ text: String, action: String, handler: @escaping () -> Void) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Image(systemName: "exclamationmark.circle").foregroundStyle(.orange)
            Text(text).font(.callout).fixedSize(horizontal: false, vertical: true)
            Spacer()
            Button(action, action: handler).controlSize(.small)
        }
    }
}

struct LibraryBookingDetail: View {
    let selection: LibraryBookingSelection
    let minutes: Int
    let enabled: Bool
    let submitting: Bool
    let submit: (LibraryBookingRequest) -> Void
    let manager: ReservationManager
    let official: () -> Void
    let close: () -> Void
    @Binding var draft: LibraryTimeDraft?

    init(selection: LibraryBookingSelection, draft: Binding<LibraryTimeDraft?>, minutes: Int, enabled: Bool, submitting: Bool,
         manager: ReservationManager, submit: @escaping (LibraryBookingRequest) -> Void, official: @escaping () -> Void, close: @escaping () -> Void) {
        self.selection = selection; _draft = draft; self.minutes = minutes; self.enabled = enabled; self.submitting = submitting
        self.manager = manager; self.submit = submit; self.official = official; self.close = close
    }

    private var startChoices: [String] {
        var values = LibraryTimePickerHelper.startOptions(in: selection.slot, minDuration: selection.cabin.minResvMinutes)
        if let draft, draft.selectionID == selection.id, draft.start >= selection.slot.startTime,
           let a = LibrarySlotBuilder.parseHHMM(draft.start), let b = LibrarySlotBuilder.parseHHMM(selection.slot.endTime),
           b - a >= selection.cabin.minResvMinutes, !values.contains(draft.start) { values.append(draft.start) }
        return values.sorted()
    }
    private var start: String {
        if let draft, draft.selectionID == selection.id,
           startChoices.contains(draft.start) {
            return draft.start
        }
        return selection.slot.startTime
    }
    private var endChoices: [String] {
        let cabin = selection.cabin, slot = selection.slot
        var values = LibraryTimePickerHelper.endOptions(for: start, in: slot, minDuration: cabin.minResvMinutes,
                                                        maxDuration: cabin.maxResvMinutes, requested: minutes)
        if let draft, draft.selectionID == selection.id, draft.start == start, draft.end <= slot.endTime,
           let a = LibrarySlotBuilder.parseHHMM(start), let b = LibrarySlotBuilder.parseHHMM(draft.end),
           b - a >= cabin.minResvMinutes, b - a <= cabin.maxResvMinutes, !values.contains(draft.end) {
            values.append(draft.end)
        }
        return values.sorted()
    }
    private func initialEnd(_ value: String) -> String {
        LibraryTimePickerHelper.defaultEnd(for: value, in: selection.slot, minDuration: selection.cabin.minResvMinutes,
                                          maxDuration: selection.cabin.maxResvMinutes, requested: minutes)
    }

    var body: some View {
        let cabin = selection.cabin, slot = selection.slot
        let options = endChoices
        let storedEnd = draft.flatMap { $0.selectionID == selection.id && $0.start == start && options.contains($0.end) ? $0.end : nil }
        let end = storedEnd ?? initialEnd(start)
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("图书馆预约").font(SZUTheme.supporting.weight(.semibold)).foregroundStyle(SZUTheme.supportingText)
                Spacer()
                Button(action: close) { Label("关闭详情", systemImage: "xmark").labelStyle(.iconOnly) }.buttonStyle(.borderless)
                    .accessibilityLabel("关闭预约详情").keyboardShortcut(.cancelAction)
            }
            Text(cabin.name).font(SZUTheme.heading)
            Text("\(cabin.campus.displayName) · \(cabin.floor) · \(cabin.capacityGroup.rawValue)").font(SZUTheme.reading)
            Text("\(SZUDateFormatting.ymdString(from: selection.date))  ·  \(slot.rangeText)").font(SZUTheme.reading.weight(.semibold)).monospacedDigit()
            if slot.status == .available, (cabin.minimumParticipants ?? 1) <= 1 {
                HStack {
                    Picker("开始", selection: Binding(get: { start }, set: { value in
                        draft = .init(selectionID: selection.id, start: value, end: initialEnd(value))
                    })) {
                        ForEach(startChoices, id: \.self) { Text($0) }
                    }
                    Picker("结束", selection: Binding(get: { end }, set: { value in
                        draft = .init(selectionID: selection.id, start: start, end: value)
                    })) { ForEach(options, id: \.self) { Text($0) } }
                }.controlSize(.regular)
                if let warning = manager.conflict(day: selection.date, start: start, end: end) {
                    Label(warning, systemImage: "calendar.badge.exclamationmark").font(.callout).foregroundStyle(.orange)
                }
                let full = manager.meetsDuration(start: start, end: end)
                if !full {
                    Text("已要求完整时长，请选择至少 \(minutes) 分钟，或在设置中关闭此限制。").font(.callout).foregroundStyle(.secondary)
                }
                if let id = Int(cabin.id) {
                    let request = LibraryBookingRequest(devId: id, cabinName: cabin.name, floor: cabin.floor,
                        date: selection.date, startTime: start, endTime: end)
                    let key = manager.receiptKey(for: request)
                    if manager.isBookingProtected(key), !submitting {
                        PendingReceiptActions(confirmed: manager.receiptWasConfirmed(key), check: { Task { await manager.checkPendingReceipt(key) } }, allowNew: { manager.allowNewBooking(afterChecking: key) })
                    } else {
                        Button(submitting ? "正在处理…" : "预约 \(start)–\(end)") { submit(request) }
                            .buttonStyle(.borderedProminent).controlSize(.large).disabled(!enabled || !full || !options.contains(end))
                    }
                }
            } else if let n = cabin.minimumParticipants, n > 1 {
                Text("此空间至少需要 \(n) 人，请在官网添加同行人。").font(.callout)
            } else {
                Text(slot.note ?? slot.status.displayName).font(.callout)
            }
            Button("在官网查看", action: official).buttonStyle(.link)
        }
    }
}

struct PendingReceiptActions: View {
    let confirmed: Bool
    let check: () -> Void
    let allowNew: () -> Void
    @State private var confirm = false

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            Text(confirmed ? "学校此前已确认这个时段的预约。重新核对只读取预约记录。" : "上次提交未收到回执。重新核对只读取学校记录。").font(.callout)
            Button("重新核对此时段", action: check).buttonStyle(.borderedProminent)
            Button("已在官网核对，解除重复提交保护…") { confirm = true }.buttonStyle(.link)
        }
        .alert("已确认学校没有这笔预约？", isPresented: $confirm) {
            Button("保留保护", role: .cancel) {}
            Button("允许重新预约", action: allowNew)
        } message: {
            Text("解除后需要再次点击预约才会提交。如果官网仍未更新，请稍后核对。")
        }
    }
}
