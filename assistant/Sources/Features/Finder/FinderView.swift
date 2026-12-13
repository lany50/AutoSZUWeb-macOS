import SwiftUI

struct FinderView: View {
    let session: AssistantSession
    @Bindable private var store: SpaceFinderStore
    @State private var favoritesPrompt = false
    @State private var favoriteName = ""
    @State private var notices = false
    @State private var reminder = Date()
    @State private var timeline = true
    @State private var phrase = ""
    @State private var showingPhrase = false

    init(session: AssistantSession) {
        self.session = session
        _store = Bindable(session.manager.finder)
    }

    var body: some View {
        GeometryReader { proxy in
            let wide = proxy.size.width >= 700
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    titleBar
                    if showingPhrase { phraseField }
                    filters
                    actions
                    if let message = store.message { Text(message).font(.callout).foregroundStyle(.secondary) }
                    Divider()
                    if store.searching {
                        ProgressView("正在核对空闲时段…").frame(maxWidth: .infinity).padding()
                    } else if let checked = store.checked {
                        results(checked, wide: wide)
                    } else {
                        Label("选择一段有空的时间，查找能连续使用的图书馆和社区空间。已知的课表和预约冲突会自动排除。", systemImage: "clock")
                            .font(SZUTheme.supporting).foregroundStyle(SZUTheme.supportingText)
                    }
                }.padding(16).frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .environment(\.timeZone, CommunityScheduleClock.calendar.timeZone)
        .task(id: store.requestID) {
            store.expire(at: .now)
            store.refilter(manager: session.manager)
            if store.needsSearch { await store.search(manager: session.manager) }
        }
        .onChange(of: session.manager.scheduledBookings) { store.refilter(manager: session.manager) }
        .onChange(of: session.manager.settings.requireFullDuration) { store.refilter(manager: session.manager) }
        .onChange(of: session.manager.settings.defaultBookingMinutes) { store.refilter(manager: session.manager) }
        .alert("收藏查找条件", isPresented: $favoritesPrompt) {
            TextField("例如，明晚练琴", text: $favoriteName)
            Button("取消", role: .cancel) {}
            Button("收藏") { store.saveFavorite(favoriteName) }
                .disabled(favoriteName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        } message: { Text("保存相对日期。收藏明天的条件，下次使用仍会查明天。") }
    }

    private var titleBar: some View {
        HStack(spacing: 10) {
            Text("找空位").font(SZUTheme.heading)
            Spacer(minLength: 4)
            Button { showingPhrase.toggle() } label: {
                Label("一句话填入", systemImage: "text.magnifyingglass")
            }
                .help("用一句话填入查找条件").accessibilityLabel("用一句话填入条件")
            Menu {
                Button("收藏当前条件…") {
                    favoriteName = store.query.purpose == .any ? store.query.room : store.query.purpose.rawValue
                    favoritesPrompt = true
                }.disabled(!store.query.valid)
                if !store.favorites.isEmpty {
                    Divider()
                    ForEach(store.favorites) { favorite in
                        Button(favorite.name) { store.applyFavorite(favorite.id) }
                    }
                    Menu("删除收藏") {
                        ForEach(store.favorites) { favorite in
                            Button(favorite.name, role: .destructive) { store.deleteFavorite(favorite.id) }
                        }
                    }
                }
            } label: { Label("收藏", systemImage: "star") }.fixedSize()
        }.controlSize(.regular)
    }

    private var phraseField: some View {
        HStack {
            TextField("明天下午找个能待两小时的静音舱", text: $phrase)
                .textFieldStyle(.roundedBorder).onSubmit(fillPhrase)
            Button("填入条件", action: fillPhrase).disabled(phrase.isEmpty)
        }
    }

    private func fillPhrase() {
        guard let query = store.query.parsing(phrase) else {
            store.message = "请用「明天 14:00-17:00 讨论 90分钟」这样的格式。"
            return
        }
        store.query = query
        store.message = "已更新能识别的条件，请核对后查找。"
    }

    private func timePicker(_ title: String, minute: Binding<Int>) -> some View {
        DatePicker(title, selection: Binding(get: { store.query.at(minute.wrappedValue) }, set: { value in
            let parts = CommunityScheduleClock.calendar.dateComponents([.hour, .minute], from: value)
            let minutes = (parts.hour ?? 0) * 60 + (parts.minute ?? 0)
            minute.wrappedValue = minutes == 0 && title == "至" ? 1440 : minutes
        }), displayedComponents: .hourAndMinute).datePickerStyle(.field).fixedSize()
    }

    private var filters: some View {
        VStack(alignment: .leading, spacing: 11) {
            WrappingFlowLayout(horizontalSpacing: 12) {
                Picker("校区", selection: $store.query.campus) {
                    ForEach(Campus.allCases) { Text($0.displayName).tag($0) }
                }.fixedSize()
                Picker("用途", selection: $store.query.purpose) {
                    ForEach(FinderPurpose.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }.fixedSize()
                Picker("人数", selection: $store.query.party) {
                    Text("不限").tag(LibraryCapacityGroup?.none)
                    ForEach(LibraryCapacityGroup.allCases) { Text($0.rawValue).tag(Optional($0)) }
                }.fixedSize()
            }
            WrappingFlowLayout(horizontalSpacing: 12) {
                DatePicker("日期", selection: Binding(get: { store.query.day }, set: {
                    store.query.day = CommunityScheduleClock.calendar.startOfDay(for: $0)
                }), in: CommunityScheduleClock.calendar.startOfDay(for: Date())..., displayedComponents: .date)
                    .fixedSize()
                HStack(spacing: 6) {
                    timePicker("从", minute: $store.query.from)
                    timePicker("至", minute: $store.query.until)
                }
                Picker("至少", selection: $store.query.minutes) {
                    ForEach(Array(Set([30, 60, 90, 120, 150, 180, store.query.minutes])).sorted(), id: \.self) {
                        Text("\($0) 分钟").tag($0)
                    }
                }.fixedSize()
            }
            TextField("场地名称、楼层或社区（选填）", text: $store.query.room)
                .textFieldStyle(.roundedBorder).onSubmit(run)
            if let hint = store.query.hint {
                Text(hint).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            if session.manager.settings.requireFullDuration && store.query.purpose.library &&
                session.manager.settings.defaultBookingMinutes > store.query.minutes {
                Text("「完整时长」已开启，图书馆至少需要 \(session.manager.settings.defaultBookingMinutes) 分钟。")
                    .font(.callout).foregroundStyle(.secondary)
            }
        }.controlSize(.regular)
    }

    private func run() {
        Task { await store.search(manager: session.manager) }
    }

    private var actions: some View {
        HStack {
            Button { run() } label: {
                Label(store.checked == nil ? "查找空位" : "重新查找", systemImage: "magnifyingglass")
            }.buttonStyle(.borderedProminent).controlSize(.large)
                .disabled(!store.query.valid || store.searching).accessibilityIdentifier("finder.search")
            Button {
                reminder = min(Date().addingTimeInterval(3600), store.query.at(store.query.until - store.query.minutes - 1))
                notices = true
            } label: {
                Label(store.watches.isEmpty ? "空位提醒" : "空位提醒（\(store.watches.count)）", systemImage: "bell")
            }.popover(isPresented: $notices) { watchPanel }
        }
    }

    private var watchPanel: some View {
        let full = session.manager.settings.backgroundMode == .full
        return VStack(alignment: .leading, spacing: 12) {
            Text("空位提醒").font(SZUTheme.itemTitle)
            Text(store.query.date + " · " + store.query.summary).font(.callout)
            Text(full ? "助手运行时每 10 分钟左右查一次。有空位只提醒一次，预约成功或过期后停止。不会自动下单。" :
                  "节能或仅校园网模式下暂停查询。可在设置中改回完整模式，或设一次性提醒。")
                .foregroundStyle(.secondary)
            Button("有空位时提醒我") {
                notices = false
                Task { await store.subscribe(manager: session.manager) }
            }.disabled(!store.query.valid || !full)
            Divider()
            DatePicker("提醒时间", selection: $reminder, displayedComponents: [.date, .hourAndMinute])
            Button("到时提醒我来查") {
                let date = reminder
                notices = false
                Task { await store.subscribe(manager: session.manager, at: date) }
            }.disabled(!store.query.valid)
            if !store.watches.isEmpty {
                Divider()
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        ForEach(store.watches) { watch in
                            HStack {
                                Button {
                                    notices = false
                                    store.openNotice(watch.id)
                                } label: {
                                    VStack(alignment: .leading, spacing: 4) {
                                        Text(watch.stateText).font(.headline)
                                        Text(watch.query.date + " · " + watch.query.summary)
                                            .font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.leading)
                                    }
                                }.buttonStyle(.plain)
                                Spacer()
                                Button("移除") { store.stop(watch.id) }
                            }
                        }
                    }
                }.frame(height: min(185, CGFloat(store.watches.count * 82)))
            }
        }.padding(16).frame(width: 355).fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder private func results(_ checked: Date, wide: Bool) -> some View {
        HStack {
            Text("\(store.rooms.count) 处匹配").font(SZUTheme.itemTitle)
            Text(AppRuntime.isIsolated ? "离线演示" : "\(CommunityScheduleClock.time(checked)) 核对")
                .foregroundStyle(.secondary)
            Spacer()
            if wide {
                Picker("视图", selection: $timeline) {
                    Text("列表").tag(false)
                    Text("时间轴").tag(true)
                }.labelsHidden().pickerStyle(.segmented).frame(width: 145)
            }
        }
        ForEach(store.issues, id: \.self) { Label($0, systemImage: "exclamationmark.circle").font(.callout) }
        if store.rooms.isEmpty {
            Text(store.issues.isEmpty ? "没有符合条件的连续时段。可缩短时长、放宽时间范围或换一天。" :
                    "已查到的场地里没有匹配项，部分余量还无法确认。")
                .foregroundStyle(.secondary)
        } else {
            Text(wide && timeline
                 ? "已排除已知冲突。可在浅色区拖选时段，深色区为当前选择。点「查看」核对。"
                 : "已排除已知冲突。点时间可换时段，点「查看」核对。")
                .font(SZUTheme.supporting).foregroundStyle(SZUTheme.supportingText)
            LazyVStack(alignment: .leading, spacing: 10) {
                ForEach(store.rooms) { room in
                    FinderRow(room: room, query: store.query, timeline: wide && timeline) { interval in
                        open(room, interval: interval, checked: checked)
                    }
                    Divider()
                }
            }.id(checked)
        }
    }

    private func open(_ room: FinderRoom, interval: FinderInterval, checked: Date) {
        let query = store.query
        guard Date().timeIntervalSince(checked) < 300, query.at(interval.start) > .now else {
            session.manager.inform("正在重新核对余量，请再选一次")
            run()
            return
        }
        if let clash = session.manager.scheduleConflict(start: query.at(interval.start), end: query.at(interval.end)) {
            store.message = clash
            return
        }
        switch room.source {
        case .library(let cabin):
            guard session.manager.meetsDuration(start: FinderInterval.time(interval.start), end: FinderInterval.time(interval.end)) else {
                store.message = "完整时长偏好已变更，请重新查找。"
                return
            }
            session.showLibrary(campus: query.campus, date: query.day, cabinID: cabin.id,
                                start: FinderInterval.time(interval.start), end: FinderInterval.time(interval.end))
        case .community(let venue, let day):
            let slots = FinderRoom.slots(in: day, for: interval, query: query)
            guard !slots.isEmpty, slots.allSatisfy({ $0.canBook(for: venue, at: .now) }) else {
                store.message = "时段已失效，请重新查找。"
                return
            }
            session.showCommunity(venue: venue, day: day, slots: slots)
        }
    }
}

private struct FinderRow: View {
    let room: FinderRoom
    let query: FinderQuery
    let timeline: Bool
    let open: (FinderInterval) -> Void
    @State private var selected: FinderInterval?

    var body: some View {
        let value = selected.flatMap { room.choices.contains($0) ? $0 : nil } ?? room.choices[0]
        VStack(alignment: .leading, spacing: 8) {
            ViewThatFits(in: .horizontal) {
                HStack { title.fixedSize(); Spacer(minLength: 10); controls(value) }
                VStack(alignment: .leading, spacing: 5) { title; controls(value) }
            }
            if timeline { timeBar(value) }
        }.padding(.vertical, 3)
    }

    private var title: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(room.name).font(SZUTheme.reading.weight(.semibold))
            Text(room.location).font(SZUTheme.supporting).foregroundStyle(SZUTheme.supportingText)
        }
    }

    private func controls(_ value: FinderInterval) -> some View {
        HStack {
            Menu {
                ForEach(Array(Set(room.choices.map(\.start))).sorted(), id: \.self) { minute in
                    Menu(FinderInterval.time(minute) + " 开始") {
                        ForEach(room.choices.filter { $0.start == minute }, id: \.self) { choice in
                            Button(choice.label) { selected = choice }
                        }
                    }
                }
            } label: { Text(value.label).monospacedDigit() }.fixedSize()
            Button("查看") { open(value) }.controlSize(.regular)
                .accessibilityLabel("查看\(room.name) \(value.label)")
        }
    }

    private func timeBar(_ value: FinderInterval) -> some View {
        let total = CGFloat(max(1, query.until - query.from))
        let spans = LibrarySlotBuilder.mergeIntervals(room.choices.map {
            LibraryTimeWindow(startMinutes: $0.start, endMinutes: $0.end)
        })
        return VStack(spacing: 4) {
            GeometryReader { geometry in
                let width = geometry.size.width
                ZStack(alignment: .leading) {
                    RoundedRectangle(cornerRadius: 4).fill(.quaternary)
                    ForEach(spans.indices, id: \.self) { index in
                        let span = spans[index]
                        RoundedRectangle(cornerRadius: 4).fill(Color.accentColor.opacity(0.25))
                            .frame(width: width * CGFloat(span.endMinutes - span.startMinutes) / total)
                            .offset(x: width * CGFloat(span.startMinutes - query.from) / total)
                    }
                    RoundedRectangle(cornerRadius: 4).fill(Color.accentColor)
                        .frame(width: width * CGFloat(value.end - value.start) / total)
                        .offset(x: width * CGFloat(value.start - query.from) / total)
                }.contentShape(Rectangle()).gesture(DragGesture(minimumDistance: 0).onChanged { drag in
                    let start = query.from + Int((drag.startLocation.x / max(width, 1) * total).rounded())
                    let end = query.from + Int((drag.location.x / max(width, 1) * total).rounded())
                    if let range = room.snap(from: start, to: end) { selected = range }
                })
            }.frame(height: 22)
            HStack {
                Text(FinderInterval.time(query.from))
                Spacer()
                Text(FinderInterval.time((query.until + query.from) / 2))
                Spacer()
                Text(FinderInterval.time(query.until))
            }.font(.caption).monospacedDigit().foregroundStyle(.secondary)
        }.accessibilityElement(children: .ignore).accessibilityLabel("当前选择 \(value.label)，也可以用上方时间菜单更换")
    }
}

extension FinderWatch {
    var stateText: String {
        if notified { return "已发送空位提醒" }
        if let remindAt { return "\(CommunityScheduleClock.iso(remindAt)) \(CommunityScheduleClock.time(remindAt)) 提醒来查" }
        if failedChecks > 0 { return "部分余量待核对，稍后重查" }
        if let lastChecked { return "\(CommunityScheduleClock.time(lastChecked)) 已查询" }
        return "等待查询"
    }
}

extension FinderQuery {
    var hint: String? {
        guard valid else { return "请扩大时间范围，或缩短所需时长。" }
        if party == .double || party == .quad { return "社区未提供具体人数，只查有对应人数标注的图书馆空间。" }
        switch purpose {
        case .interview: return "仅查网络面试间。须提前 2 小时并在学校页面上传面试凭证。"
        case .meeting: return "仅查共享会议室。请在学校使用须知中核实人数和用途。"
        case .music: return "仅查共享琴房。需要钢琴时，可在上方填写「有钢琴」。"
        case .recite: return "仅查图书馆静音舱。能否出声请以场地须知为准。"
        default: return nil
        }
    }
}
