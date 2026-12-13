import Foundation
import SwiftUI

struct CommunitySpaceTimesView: View {
    let venue: CommunityVenue
    private let onBook: (@MainActor (CommunityVenue, String, [CommunityVenueSlot]) -> Void)?
    @State private var drafts: CommunitySlotDrafts
    @State private var selectionMessage: String?
    #if DEBUG
    @State private var installedPreviewSelection = false
    #endif
    private let manager: ReservationManager?
    @State private var pendingRoute: CommunityRoute?
    init(venue: CommunityVenue, manager: ReservationManager? = nil, route: CommunityRoute? = nil, onBook: (@MainActor (CommunityVenue, String, [CommunityVenueSlot]) -> Void)? = nil) {
        self.venue = venue
        self.manager = manager
        _pendingRoute = State(initialValue: route)
        self.onBook = onBook
        _drafts = State(initialValue: CommunitySlotDrafts(venueID: venue.id))
    }
    @Environment(\.communityRefreshID) private var globalRefreshID
    @State private var localRefreshID = 0
    @State private var snapshot: Snapshot?
    @State private var chosenDate: String?
    @State private var onlyAvailable = false
    @State private var notice: String?

    private struct Request: Equatable {
        let venue: CommunityVenue
        let global, local: Int
    }
    private struct Snapshot {
        enum Content { case ready([CommunityVenueDay], Date), failed }
        let request: Request
        let content: Content
    }
    private var request: Request { Request(venue: venue, global: globalRefreshID, local: localRefreshID) }

    var body: some View {
        Group {
            if !venue.isOpen {
                messagePanel("这个场地暂未开放", "可返回场地列表选择其他空间。", symbol: "lock")
            } else if let snapshot, snapshot.request == request {
                switch snapshot.content {
                case let .ready(days, checked):
                    TimelineView(.periodic(from: .now, by: 30)) { context in
                        schedule(days, now: context.date, checked: checked)
                            .onChange(of: context.date) { reconcile(days, now: context.date) }
                    }
                case .failed:
                    messagePanel("暂时读不到时段", "确认已连接校园网，或打开学校场地页查看。", symbol: "wifi.exclamationmark", retry: true)
                }
            } else {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("正在读取学校的预约时段…").foregroundStyle(.secondary)
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .task(id: request) {
            let key = request
            if drafts.venueID != venue.id { drafts = .init(venueID: venue.id); chosenDate = nil; selectionMessage = nil }
            guard venue.isOpen else { reconcile([], now: .now); return }
            if AppRuntime.isIsolated {
                #if DEBUG
                let now = Date()
                let days = CommunitySpaceDemo.days(for: venue, now: now)
                reconcile(days, now: now)
                let sample = ProcessInfo.processInfo.environment["SZU_PANEL_PREVIEW_COMMUNITY_SELECTION"]
                if !installedPreviewSelection, ["1", "4"].contains(sample ?? ""), let day = days.dropFirst().first {
                    installedPreviewSelection = true
                    chosenDate = day.date
                    let available = day.slots.filter { $0.canBook(for: venue, at: now) }
                    let picks = sample == "4" ? Array(available.prefix(4)) : [available.first, available.dropFirst(2).first].compactMap { $0 }
                    for slot in picks {
                        _ = drafts.toggle(slot, day: day, venue: venue, now: now)
                    }
                }
                snapshot = Snapshot(request: key, content: .ready(days, now))
                #endif
                return
            }
            do {
                let days = try await CommunityVenueService.days(for: venue)
                try Task.checkCancellation()
                reconcile(days, now: .now)
                snapshot = Snapshot(request: key, content: .ready(days, .now))
            } catch {
                if !Task.isCancelled { snapshot = Snapshot(request: key, content: .failed) }
            }
        }
        .alert("社区空间预约", isPresented: Binding(get: { notice != nil }, set: { if !$0 { notice = nil } })) {
            Button("好", role: .cancel) { notice = nil }
        } message: { Text(notice ?? "") }
    }

    @ViewBuilder private func schedule(_ days: [CommunityVenueDay], now: Date, checked: Date) -> some View {
        let today = CommunityScheduleClock.iso(now)
        let visible = days.filter { $0.date >= today }
        let preferred = visible.first { $0.date == chosenDate }
            ?? visible.first { day in day.slots.contains { $0.canBook(for: venue, at: now) } } ?? visible.first
        if let day = preferred {
            let slots = day.slots.filter { $0.isUpcoming(for: venue, at: now) }
            let count = slots.filter(\.isFree).count
            let shown = slots.filter { !onlyAvailable || $0.isFree }
            VStack(alignment: .leading, spacing: 0) {
                VStack(alignment: .leading, spacing: 9) {
                    HStack {
                        Text("预约日期").font(.headline)
                        Spacer()
                        Button { localRefreshID += 1 } label: { Label("刷新", systemImage: "arrow.clockwise") }
                            .buttonStyle(.borderless).help("重新读取场地时段").accessibilityLabel("刷新场地时段")
                    }
                    dateSelector(visible, selected: day, now: now)
                }.padding(.horizontal, 18).padding(.vertical, 12)
                Divider()
                HStack(alignment: .firstTextBaseline) {
                    Text("选择时段").font(.headline)
                    Text("\(count) 个可约").font(.callout).foregroundStyle(.secondary)
                    Spacer()
                    Toggle("只看可约", isOn: $onlyAvailable).toggleStyle(.checkbox).controlSize(.small)
                }.padding(.horizontal, 18).padding(.top, 12)
                if venue.isInterview {
                    Text("面试间须提前 2 小时预约，并在学校页面上传面试凭证。")
                        .font(.callout).foregroundStyle(.secondary).padding(.horizontal, 18).padding(.top, 5)
                }
                if shown.isEmpty {
                    VStack(spacing: 8) {
                        Image(systemName: "calendar.badge.minus").font(.title2).foregroundStyle(.secondary)
                        Text("当天没有可选时段").font(.headline)
                        Text("可切换上方日期查看其他时段。").font(.callout).foregroundStyle(.secondary)
                        if onlyAvailable, !slots.isEmpty {
                            Button("查看已占用时段") { onlyAvailable = false }
                        }
                    }.frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 16) {
                            ForEach(0..<3, id: \.self) { period in
                                let grouped = shown.filter { CommunityScheduleClock.period($0.startsAt) == period }
                                if !grouped.isEmpty {
                                    VStack(alignment: .leading, spacing: 7) {
                                        Text(["上午", "下午", "晚上"][period]).font(.subheadline.weight(.semibold)).foregroundStyle(.secondary)
                                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 132), spacing: 8)], alignment: .leading, spacing: 8) {
                                            ForEach(grouped, id: \.index) { slot in slotTile(slot, day: day, now: now) }
                                        }
                                    }
                                }
                            }
                        }.padding(.horizontal, 18).padding(.top, 10).padding(.bottom, 14)
                    }.accessibilityLabel("预约时段")
                }
                Divider()
                selectionBar(day: day, allDays: days, checked: checked, now: now)
            }
        } else {
            messagePanel("学校未提供近期时段", "可以重新查询，或在学校页面了解场地开放安排。", symbol: "calendar", retry: true)
        }
    }

    private func dateSelector(_ days: [CommunityVenueDay], selected: CommunityVenueDay, now: Date) -> some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal) {
                HStack(spacing: 7) {
                    ForEach(days, id: \.date) { day in
                        let active = day.date == selected.date
                        let date = CommunityScheduleClock.dateLabel(day.date, now: now)
                        Button { chosenDate = day.date; selectionMessage = nil } label: {
                            HStack(spacing: 6) {
                                if active { Image(systemName: "checkmark").font(.caption.weight(.bold)) }
                                Text(date).font(.callout.weight(active ? .semibold : .regular))
                                let quantity = drafts.selected(on: day.date).count
                                if quantity > 0 {
                                    Text("\(quantity)").font(.caption2.monospacedDigit().bold())
                                        .padding(.horizontal, 4).padding(.vertical, 1)
                                        .background(.primary.opacity(0.13), in: Capsule())
                                }
                            }
                            .padding(.horizontal, 10).padding(.vertical, 7)
                            .foregroundStyle(active ? Color.white : Color.primary)
                            .background(active ? Color(nsColor: .selectedContentBackgroundColor) : Color(nsColor: .controlBackgroundColor),
                                        in: RoundedRectangle(cornerRadius: 7))
                            .overlay { RoundedRectangle(cornerRadius: 7).strokeBorder(active ? Color.clear : Color(nsColor: .separatorColor)) }
                        }.buttonStyle(.plain).id(day.date)
                            .accessibilityLabel(day.date + "，已选\(drafts.selected(on: day.date).count)段").accessibilityAddTraits(active ? .isSelected : [])
                            .accessibilityIdentifier("community.date.\(day.date)")
                    }
                }
            }
            .scrollIndicators(.hidden)
            .onChange(of: selected.date, initial: true) { proxy.scrollTo(selected.date) }
        }
    }

    @ViewBuilder private func slotTile(_ slot: CommunityVenueSlot, day: CommunityVenueDay, now: Date) -> some View {
        let enabled = slot.canBook(for: venue, at: now)
        let selected = drafts.selected(on: day.date).contains { $0.index == slot.index }
        if enabled {
            Button {
                guard snapshot?.request == request else { return }
                chosenDate = day.date
                switch drafts.toggle(slot, day: day, venue: venue, now: Date()) {
                case .selected, .removed: selectionMessage = nil
                case .limitReached: selectionMessage = "当天最多选 \(venue.dailySlotLimit) 段。先取消一段，即可更换。"
                case .unavailable: selectionMessage = "这个时段已不可选，请刷新后重新选择。"
                }
            } label: {
                VStack(alignment: .leading, spacing: 4) {
                    Text(slot.label).font(.body.monospacedDigit().weight(.semibold))
                    HStack {
                        Text(selected ? "已选" : "可选").font(.callout.weight(selected ? .semibold : .regular))
                        Spacer()
                        Image(systemName: selected ? "checkmark.circle.fill" : "plus.circle").font(.callout)
                    }.foregroundStyle(selected ? Color.white : Color.accentColor)
                }.padding(.horizontal, 10).padding(.vertical, 8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .foregroundStyle(selected ? Color.white : Color.primary)
                    .background {
                        if selected { RoundedRectangle(cornerRadius: 9).fill(Color(nsColor: .selectedContentBackgroundColor)) }
                    }.contentShape(Rectangle())
            }.buttonStyle(CommunityTileStyle(tinted: true))
                .accessibilityLabel("\(day.date) \(slot.label)，" + (selected ? "已选" : "可选"))
                .accessibilityHint(selected ? "取消选择" : "添加到当天的预约")
                .accessibilityAddTraits(selected ? .isSelected : [])
                .accessibilityIdentifier("community.slot.\(venue.id).\(day.date).\(slot.index)")
        } else {
            VStack(alignment: .leading, spacing: 4) {
                Text(slot.label).font(.body.monospacedDigit())
                Label(slot.status.title, systemImage: slot.status == .reserved ? "person.crop.circle" : "minus.circle")
                    .font(.callout)
            }
            .foregroundStyle(.secondary).padding(.horizontal, 10).padding(.vertical, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.quaternary.opacity(0.55), in: RoundedRectangle(cornerRadius: 9))
            .accessibilityElement(children: .combine)
        }
    }

    private func reconcile(_ days: [CommunityVenueDay], now: Date) {
        if let requested = pendingRoute {
            pendingRoute = nil
            chosenDate = requested.day.date
            if let day = days.first(where: { $0.date == requested.day.date }),
               venue.id == requested.venue.id, venue.name == requested.venue.name,
               !requested.slots.isEmpty, requested.slots.count <= venue.dailySlotLimit,
               requested.slots.allSatisfy({ day.slots.contains($0) && $0.canBook(for: venue, at: now) }) {
                for slot in requested.slots { _ = drafts.toggle(slot, day: day, venue: venue, now: now) }
            } else {
                selectionMessage = "所选时段已变化，请重新选择。"
            }
        }
        let removed = drafts.reconcile(days: days, venue: venue, now: now)
        if removed > 0 { selectionMessage = "学校可约情况已变，已移除 \(removed) 段。请核对剩余选择。" }
    }

    private func selectionBar(day: CommunityVenueDay, allDays: [CommunityVenueDay], checked: Date, now: Date) -> some View {
        let chosen = drafts.selected(on: day.date)
        let labels = chosen.map(\.label).joined(separator: "、")
        return VStack(alignment: .leading, spacing: 6) {
            if let conflict = chosen.compactMap({ manager?.scheduleConflict(start: $0.startsAt, end: $0.startsAt.addingTimeInterval(1800)) }).first {
                Label(conflict, systemImage: "calendar.badge.exclamationmark").font(.callout).foregroundStyle(.orange)
            }
            if let selectionMessage {
                Label(selectionMessage, systemImage: "info.circle").font(.callout).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    Text("已选 \(chosen.count) 段 · 共 \(Self.duration(chosen.count))")
                        .font(.headline).monospacedDigit()
                        .accessibilityIdentifier("community.selectionSummary")
                    Text("每段 30 分钟，每人每日最多 \(venue.dailySlotLimit) 段")
                        .font(.caption).foregroundStyle(.secondary)
                        .help("这是学校规定的日上限。本人已有预约占用的名额以学校核定为准。")
                }
                Spacer(minLength: 6)
                Button("清空") { drafts.clear(on: day.date); selectionMessage = nil }
                    .buttonStyle(.borderless).disabled(chosen.isEmpty)
                    .accessibilityLabel("清空当天选择").accessibilityIdentifier("community.clearCurrentDay")
                Button("预约所选时段") {
                    guard snapshot?.request == request else { return }
                    let currentTime = Date()
                    guard let selected = drafts.confirmed(on: day, venue: venue, now: currentTime) else {
                        reconcile(allDays, now: currentTime)
                        selectionMessage = "有时段已失效，请核对后再办理。"
                        return
                    }
                    if let onBook { onBook(venue, day.date, selected); return }
                    if AppRuntime.isIsolated {
                        notice = "离线演示 · \(venue.name)\n\(day.date) · \(selected.map(\.label).joined(separator: "、"))\n共 \(Self.duration(selected.count))，未向学校提交。"
                    } else {
                        CommunityPortal.book(venue: venue, date: day.date, slots: selected)
                    }
                }.buttonStyle(.borderedProminent).disabled(chosen.isEmpty)
                    .accessibilityIdentifier("community.bookSelected")
            }
            Text(labels.isEmpty ? "可选连续或分开的时段。已有预约占用的名额以学校核定为准。" : labels)
                .font(.callout).monospacedDigit().foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Text((AppRuntime.isIsolated ? "离线演示" : "\(CommunityScheduleClock.time(checked)) 更新" + (now.timeIntervalSince(checked) > 300 ? "，建议刷新" : "")) +
                 " · 本次只办理 " + day.date + "，换日保留已选")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }.padding(.horizontal, 18).padding(.vertical, 9)
    }

    private static func duration(_ count: Int) -> String {
        switch count {
        case 2: "1 小时"
        case 3: "1 小时 30 分钟"
        case 4: "2 小时"
        default: "\(count * 30) 分钟"
        }
    }

    private func messagePanel(_ title: String, _ detail: String, symbol: String, retry: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Label(title, systemImage: symbol).font(.headline)
            Text(detail).font(.body).foregroundStyle(.secondary)
            if let selectionMessage { Text(selectionMessage).font(.callout).foregroundStyle(.secondary) }
            HStack {
                if retry { Button("重新查询") { localRefreshID += 1 } }
                Button("学校场地页") { if !AppRuntime.isIsolated { CommunityPortal.open(.venue(venue.id)) } }
                    .disabled(AppRuntime.isIsolated)
            }
        }.padding(18).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}

enum CommunityScheduleClock {
    static var calendar: Calendar {
        var result = Calendar(identifier: .gregorian)
        result.timeZone = TimeZone(identifier: "Asia/Shanghai")!
        return result
    }
    static func iso(_ date: Date) -> String {
        let c = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", c.year!, c.month!, c.day!)
    }
    static func time(_ date: Date) -> String {
        let c = calendar.dateComponents([.hour, .minute], from: date)
        return String(format: "%02d:%02d", c.hour!, c.minute!)
    }
    static func period(_ date: Date) -> Int {
        let hour = calendar.component(.hour, from: date)
        return hour < 12 ? 0 : hour < 18 ? 1 : 2
    }
    static func dateLabel(_ isoDate: String, now: Date) -> String {
        let parts = isoDate.split(separator: "-").compactMap { Int($0) }
        guard parts.count == 3, let date = calendar.date(from: .init(year: parts[0], month: parts[1], day: parts[2])) else { return isoDate }
        let short = "\(parts[1])/\(parts[2])"
        let offset = calendar.dateComponents([.day], from: calendar.startOfDay(for: now), to: date).day
        let relative = (offset == 0 ? "今天" : offset == 1 ? "明天" : ["周日","周一","周二","周三","周四","周五","周六"][calendar.component(.weekday, from: date)-1])
        return relative + " " + short
    }
}

#if DEBUG
/// Dynamic dates keep offline previews useful after midnight. These examples never leave the process.
enum CommunitySpaceDemo {
    static var venues: [CommunityVenue] {
        CommunitySpaceCatalog.all.map { room in
            .init(id: room.venueID, name: room.name, campus: "粤海", community: room.community, typeName: room.kind.rawValue, isOpen: true, samePersonMaxReservationPerDay: 4)
        }
    }
    static func days(for venue: CommunityVenue, now: Date = .now) -> [CommunityVenueDay] {
        let cal = CommunityScheduleClock.calendar
        return (0..<3).map { delta in
            let day = cal.date(byAdding: .day, value: delta, to: cal.startOfDay(for: now))!
            let slots: [CommunityVenueSlot] = (16...43).map { index in
                let start = day.addingTimeInterval(Double(index * 30 - (venue.isInterview ? 10 : 0)) * 60)
                // Today's demo is occupied. Tomorrow has a mix of bookable and closed slots.
                let code = delta == 0 ? 0 : index % 9 == 0 ? -1 : [0, 3].contains(index % 5) ? 0 : 1
                return CommunityVenueSlot(index: index,
                    label: CommunityScheduleClock.time(start) + "–" + CommunityScheduleClock.time(start.addingTimeInterval(1800)),
                    status: CommunitySlotStatus(schoolValue: code), startsAt: start)
            }
            return CommunityVenueDay(date: CommunityScheduleClock.iso(day), slots: slots)
        }
    }
}
#endif
