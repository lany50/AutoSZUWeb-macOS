import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct AgendaView: View {
    let session: AssistantSession
    @Bindable private var schedule: Timetable
    @State private var date = Date()
    @State private var status: String?
    @State private var loading = false
    @State private var confirmRemoval: Source?
    @State private var pendingImport: Import?
    @State private var showSummary = false
    private var manager: ReservationManager { session.manager }
    private var clock: Calendar { CommunityScheduleClock.calendar }

    private enum Source: String, Identifiable {
        case courses = "课表", companion = "同行人忙闲", rooms = "教室开放表", bus = "校车时刻表"
        var id: Self { self }
    }
    private struct Import: Identifiable {
        var id: Source
        let entries: [AgendaEntry]
    }

    init(session: AssistantSession) {
        self.session = session
        _schedule = Bindable(session.manager.agenda)
    }

    var body: some View {
        VStack(spacing: 0) {
            controls.padding(16)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 17) {
                    if loading { ProgressView("正在读取…").controlSize(.small) }
                    if let status { Text(status).foregroundStyle(.secondary).textSelection(.enabled) }
                    if schedule.courses.isEmpty {
                        Label("导入本学期的 ICS 课表，空档会自动避开课程和已同步的预约。", systemImage: "calendar.badge.plus")
                            .foregroundStyle(.secondary).font(SZUTheme.supporting)
                    }
                    if !manager.staleReservationSources.isEmpty || manager.settings.backgroundMode == .networkOnly {
                        Label("部分预约未同步，请核对学校记录。", systemImage: "exclamationmark.circle").foregroundStyle(.orange)
                    }
                    TimelineView(.everyMinute) { context in
                        dayView(context.date)
                    }
                    Divider()
                    classrooms
                    campusServices
                    Divider()
                    DisclosureGroup("已同步预约统计", isExpanded: $showSummary) {
                        ReservationStats(items: manager.myReservationsState.payload ?? [])
                    }
                }.padding(18).frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .environment(\.timeZone, clock.timeZone)
        .onChange(of: session.agendaRevision) { date = .now }
        .onReceive(NotificationCenter.default.publisher(for: .NSCalendarDayChanged)) { _ in
            if clock.startOfDay(for: date) == clock.startOfDay(for: Date()).addingTimeInterval(-86400) { date = .now }
        }
        .alert(item: $confirmRemoval) { target in
            Alert(title: Text("移除本机\(target.rawValue)？"), message: Text("保留原文件。"),
                  primaryButton: .destructive(Text("移除")) { schedule.replace([], rooms: target == .rooms, bus: target == .bus); status = nil },
                  secondaryButton: .cancel(Text("取消")))
        }
        .confirmationDialog("导入日程", isPresented: Binding(get: { pendingImport != nil }, set: { if !$0 { pendingImport = nil } }),
                            titleVisibility: .visible, presenting: pendingImport) { draft in
            Button("导入 \(draft.entries.count) 条\(draft.id.rawValue)") {
                schedule.replace(draft.entries, rooms: draft.id == .rooms, bus: draft.id == .bus)
                status = "已导入 \(draft.entries.count) 条\(draft.id.rawValue)"
                pendingImport = nil
            }
            Button("取消", role: .cancel) { pendingImport = nil }
        } message: { draft in
            Text("仅在这台 Mac 保存，替换原有的\(draft.id.rawValue)。无截止日期的重复课程从首节起导入一年。")
        }
    }

    private var controls: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(CommunityScheduleClock.dateLabel(CommunityScheduleClock.iso(date), now: .now))
                    .font(SZUTheme.heading).monospacedDigit()
                Spacer()
                Menu {
                    Button("导入课表 ICS…") { load(.courses) }
                    Button("加入同行人的 ICS…") { load(.companion) }
                    Button("导入校车时刻表 ICS…") { load(.bus) }
                    Button("导入教室开放表 CSV…") { load(.rooms) }
                    if !schedule.courses.isEmpty || !schedule.classrooms.isEmpty || !schedule.buses.isEmpty {
                        Divider()
                        if !schedule.courses.isEmpty { Button("移除课表…", role: .destructive) { confirmRemoval = .courses } }
                        if !schedule.buses.isEmpty { Button("移除校车时刻表…", role: .destructive) { confirmRemoval = .bus } }
                        if !schedule.classrooms.isEmpty { Button("移除教室开放表…", role: .destructive) { confirmRemoval = .rooms } }
                    }
                } label: { Label("导入与管理", systemImage: "square.and.arrow.down") }
                    .fixedSize().disabled(loading || AppRuntime.isIsolated)
            }
            WrappingFlowLayout(horizontalSpacing: 14, verticalSpacing: 8) {
                HStack(spacing: 5) {
                    Button { shift(-1) } label: { Image(systemName: "chevron.left") }.accessibilityLabel("前一天")
                    DatePicker("日期", selection: $date, displayedComponents: .date).labelsHidden()
                    Button { shift(1) } label: { Image(systemName: "chevron.right") }.accessibilityLabel("后一天")
                    Button("今天") { date = .now }
                }
                Picker("预留路程", selection: $schedule.buffer) {
                    ForEach([0, 5, 10, 15, 20, 30], id: \.self) { Text("\($0) 分钟").tag($0) }
                }.fixedSize()
            }
        }
    }

    private func shift(_ days: Int) { date = clock.date(byAdding: .day, value: days, to: date) ?? date }

    @ViewBuilder private func dayView(_ now: Date) -> some View {
        let start = clock.startOfDay(for: date)
        let end = start.addingTimeInterval(86400)
        let events = (schedule.courses + manager.scheduledBookings).filter { $0.overlaps(start, end) }.sorted { $0.start < $1.start }
        let peers = schedule.companions.flatMap { $0 }.filter { $0.overlaps(start, end) }
        let gaps = Timetable.gaps(on: date, after: now, entries: events + peers, buffer: schedule.buffer)
        VStack(alignment: .leading, spacing: 12) {
            Text("课程与预约").font(.headline)
            if events.isEmpty { Text("这天还没有已知安排").foregroundStyle(.secondary) }
            ForEach(events.indices, id: \.self) { index in
                let event = events[index]
                let active = event.start <= now && event.end > now
                HStack(alignment: .top, spacing: 12) {
                    Text(event.times).monospacedDigit().font(.body.weight(.medium))
                    RoundedRectangle(cornerRadius: 2).fill(active ? Color.green : Color.accentColor).frame(width: 3, height: 32)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(event.title).font(SZUTheme.itemTitle)
                        if !event.location.isEmpty { Text(event.location).foregroundStyle(.secondary) }
                    }
                    Spacer()
                }.opacity(event.end < now ? 0.65 : 1)
            }
            Divider()
            HStack {
                Text(peers.isEmpty ? "空闲时间" : "共同空闲时间").font(.headline)
                Spacer()
                if !schedule.companions.isEmpty {
                    Button("移除 \(schedule.companions.count) 位同行人") { schedule.companions = []; status = nil }
                }
            }
            Text("08:00–22:00 · 至少 30 分钟 · 已预留路程").font(.callout).foregroundStyle(.secondary)
            if gaps.isEmpty { Text("没有剩余的完整空档").foregroundStyle(.secondary) }
            ForEach(gaps, id: \.start) { gap in
                HStack {
                    Text("\(CommunityScheduleClock.time(gap.start))–\(CommunityScheduleClock.time(gap.end))")
                        .monospacedDigit().font(.body.weight(.semibold))
                    Text("\(Int(gap.duration / 60)) 分钟").foregroundStyle(.secondary)
                    Spacer()
                    Button("找空位") {
                        manager.finder.prepare(day: start, from: Int(ceil(gap.start.timeIntervalSince(start) / 60)),
                                               until: Int(gap.end.timeIntervalSince(start) / 60))
                        session.open(.finder)
                    }
                }.padding(12).background(Color.accentColor.opacity(0.075), in: RoundedRectangle(cornerRadius: 10))
            }
        }
    }

    private var classrooms: some View {
        let rooms = schedule.classrooms.filter { clock.isDate($0.start, inSameDayAs: date) && $0.end > .now }
        return DisclosureGroup("空教室 · 本地开放表") {
            VStack(alignment: .leading, spacing: 9) {
                Text("仅供参考。这里只显示本地开放表，教室占用和借用审批请以学校为准。")
                Link("教室使用规定", destination: URL(string: "https://jwb.szu.edu.cn/info/1359/2017.htm")!)
                if schedule.classrooms.isEmpty {
                    Text("CSV 示例（UTF-8）\n日期,开始,结束,校区,教室\n2026-12-14,14:00,16:00,粤海,教学楼101").textSelection(.enabled)
                } else if rooms.isEmpty { Text("当天没有可显示的开放记录") }
                ForEach(rooms, id: \.self) { room in
                    Text("\(room.times)　\(room.location) · \(room.title)")
                }
            }.font(.callout).foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading).padding(.top, 7)
        }
    }

    @ViewBuilder private var campusServices: some View {
        let buses = schedule.buses.filter { clock.isDate($0.start, inSameDayAs: date) }
        DisclosureGroup("校车时刻表 · 本地日程") {
            VStack(alignment: .leading, spacing: 7) {
                if schedule.buses.isEmpty {
                    Text("在「导入与管理」选择校车 ICS 文件。发车时间取自事件开始时间，地点取自上车点。")
                } else if buses.isEmpty { Text("这天没有导入的班次") }
                ForEach(buses, id: \.self) { entry in
                    Text("\(CommunityScheduleClock.time(entry.start))　\(entry.title) · \(entry.location)")
                }
                Text("班次变更请核对后勤公告。")
            }.frame(maxWidth: .infinity, alignment: .leading).font(.callout).foregroundStyle(.secondary).padding(.top, 8)
        }
        WrappingFlowLayout(horizontalSpacing: 16, verticalSpacing: 8) {
            Button("荔园小巴") { session.open(.shuttle) }.buttonStyle(.link)
            Link("校园地图", destination: URL(string: "https://www.szu.edu.cn/xxgk/xydt.htm")!)
            Link("校历", destination: URL(string: "https://www.szu.edu.cn/xxgk/xl.htm")!)
            Link("丽湖交通", destination: URL(string: "https://lihu.szu.edu.cn/zjly/qwxq.htm")!)
            Link("后勤公告", destination: URL(string: "https://hqb.szu.edu.cn/bgtz/tzgg.htm")!)
        }
    }

    private func load(_ source: Source) {
        guard !AppRuntime.isIsolated, !loading else { return }
        let panel = NSOpenPanel()
        panel.allowedContentTypes = source == .rooms ? [.commaSeparatedText, .plainText] : [UTType(filenameExtension: "ics") ?? .data]
        panel.message = source == .companion ? "仅临时使用开始和结束时间，退出后清除" : "选择\(source.rawValue)文件"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        loading = true
        status = nil
        let rooms = source == .rooms
        Task {
            defer { loading = false }
            do {
                let items = try await Task.detached(priority: .userInitiated) { try TimetableReader.read(url, classrooms: rooms) }.value
                if source == .companion {
                    schedule.companions.append(items.map { .init(title: "", location: "", start: $0.start, end: $0.end) })
                    status = "已临时加入同行人忙闲时间，查找空位时会避开冲突。退出后清除。"
                } else { pendingImport = Import(id: source, entries: items) }
            } catch { status = error.localizedDescription }
        }
    }
}

private struct ReservationStats: View {
    let items: [MyReservationItem]
    var body: some View {
        let done = items.filter { $0.status == .completed }
        let minutes = done.reduce(0) { total, item in
            guard let a = item.startDate, let b = item.endDate else { return total }
            return total + Int(b.timeIntervalSince(a) / 60)
        }
        let sports = done.filter { $0.system == .sports }
        VStack(alignment: .leading, spacing: 8) {
            Text("已结束 \(done.count) 场 · 共 \(minutes) 分钟 · 运动 \(sports.count) 场").font(.headline)
            if let location = Dictionary(grouping: done, by: \.location).max(by: { $0.value.count < $1.value.count }),
               !location.key.isEmpty { Text("最常去的场地　" + location.key) }
            ForEach(sports.prefix(12), id: \.rowID) { item in
                Text("\(item.dateText) · \(item.title) · \(item.priceText ?? "未提供价格")")
            }
            Text("仅统计学校本次返回的已结束记录。场地标价不代表实际扣款。").font(.callout).foregroundStyle(.secondary)
        }.frame(maxWidth: .infinity, alignment: .leading).padding(.top, 8)
    }
}
