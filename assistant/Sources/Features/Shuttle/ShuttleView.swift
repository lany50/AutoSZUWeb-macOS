import SwiftUI

struct ShuttleView: View {
    @Bindable var store: ShuttleStore
    @State private var pickingOrigin = false
    @State private var pickingDestination = false
    @Environment(\.colorScheme) private var scheme
    private var wine: Color {
        scheme == .dark ? Color(red: 1, green: 0.61, blue: 0.73) : Color(red: 0.55, green: 0.12, blue: 0.26)
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Picker("荔园小巴", selection: $store.mapOpen) {
                    Text("等车").tag(false)
                    Text("学校地图").tag(true)
                }.labelsHidden().pickerStyle(.segmented).frame(maxWidth: 210)
                Spacer()
                if !store.mapOpen {
                    Picker("校区", selection: Binding(get: { store.campus }, set: store.selectCampus)) {
                        ForEach(Campus.allCases) { Text($0.displayName).tag($0) }
                    }.labelsHidden().fixedSize().disabled(locked)
                }
            }.padding(.horizontal, 16).padding(.vertical, 12)
            Divider()
            if store.mapOpen {
                ShuttleMapView()
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 17) {
                        route
                        if let alert = store.alert {
                            Label(alert, systemImage: "bell.badge.fill").foregroundStyle(wine).font(.headline)
                        }
                        let buses = store.candidates
                        vehicle(buses.first)
                        watchControls
                        if let message = store.message {
                            Label(message, systemImage: "info.circle")
                                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        }
                        if buses.count > 1 {
                            Divider()
                            Text("同方向的其他车辆").font(.headline)
                            ForEach(Array(buses.dropFirst())) { bus in
                                HStack {
                                    Text(bus.vehicle.name).fontWeight(.semibold)
                                    if let next = bus.next { Text("下一站 \(next)").foregroundStyle(.secondary) }
                                    Spacer()
                                    Text(bus.distanceText).monospacedDigit()
                                }
                            }
                        }
                        Divider()
                        if !store.trip.isEmpty {
                            Label("乘车路线", systemImage: "arrow.turn.down.right").font(.headline)
                            Text(([store.originName] + store.trip.map(\.name)).joined(separator: "  →  "))
                                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        }
                        Text("学校可能隐藏静止车辆。折返处无法区分的站点，请到学校地图查看。")
                            .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        Link("在浏览器中打开荔园小巴", destination: ShuttleMapOrigin.home).disabled(AppRuntime.isIsolated)
                    }.frame(maxWidth: .infinity, alignment: .leading).padding(18)
                }
            }
        }
    }

    private var locked: Bool { store.waiting || store.authorizing }

    private var route: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 9) {
                stationPicker(origin: true)
                Button {
                    store.select(from: store.destinationName, to: store.originName, preferred: store.direction.reverse)
                } label: {
                    Image(systemName: "arrow.left.arrow.right.circle.fill").font(.system(size: 23))
                }.buttonStyle(.plain).foregroundStyle(wine).help("交换上车站和目的地")
                    .accessibilityLabel("交换上车站和目的地").disabled(store.trip.isEmpty || locked)
                stationPicker(origin: false)
            }
            if !store.trip.isEmpty {
                HStack {
                    Label(store.directionText, systemImage: store.direction == .clockwise ? "arrow.clockwise" : "arrow.counterclockwise")
                        .foregroundStyle(wine).font(.system(size: 14, weight: .semibold)).fixedSize(horizontal: false, vertical: true)
                    Spacer()
                    Button("换方向") {
                        store.select(from: store.originName, to: store.destinationName, preferred: store.direction.reverse)
                    }.buttonStyle(.borderless).fixedSize().disabled(locked)
                }
            }
        }
    }

    private func stationPicker(origin: Bool) -> some View {
        let name = origin ? store.originName : store.destinationName
        let shown = origin ? $pickingOrigin : $pickingDestination
        let caption = origin ? "上车站" : "目的地"
        let changeable = !locked && !store.stops.isEmpty
        return VStack(alignment: .leading, spacing: 5) {
            Text(caption).font(.callout).foregroundStyle(.secondary)
            Button {
                if changeable { shown.wrappedValue = true }
            } label: {
                HStack(spacing: 5) {
                    Text(name.isEmpty ? "选择站点" : name)
                        .font(.system(size: 21, weight: .semibold)).lineLimit(1).minimumScaleFactor(0.68)
                    if changeable { Image(systemName: "chevron.down").font(.callout).foregroundStyle(.secondary) }
                }.contentShape(Rectangle())
            }
            .buttonStyle(.plain).allowsHitTesting(changeable).accessibilityLabel(caption + name)
            .popover(isPresented: shown, arrowEdge: .bottom) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("选择" + caption).font(.headline).padding(.vertical, 5)
                    ForEach(store.stops) { stop in
                        let other = origin ? store.destinationName : store.originName
                        Button {
                            shown.wrappedValue = false
                            store.select(from: origin ? stop.name : other, to: origin ? other : stop.name)
                        } label: {
                            HStack {
                                Text(stop.name)
                                Spacer()
                                if name == stop.name { Image(systemName: "checkmark").foregroundStyle(wine) }
                            }.frame(height: 22).contentShape(Rectangle())
                        }.buttonStyle(.plain).disabled(other == stop.name || locked)
                    }
                }.frame(width: 156).padding(12)
            }
        }.frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder private func vehicle(_ bus: ShuttleCandidate?) -> some View {
        VStack(alignment: .leading, spacing: 11) {
            if let bus {
                HStack {
                    Label(bus.vehicle.name, systemImage: "bus.fill").font(.headline).foregroundStyle(wine)
                    Spacer()
                    if AppRuntime.isIsolated { Text("模拟数据").font(.callout) }
                    else {
                        let age = max(0, Int(store.now.timeIntervalSince(bus.vehicle.updatedAt)))
                        Text("定位于 \(age) 秒前").font(.callout).monospacedDigit().foregroundStyle(.secondary)
                    }
                }
                ViewThatFits(in: .horizontal) {
                    HStack(alignment: .firstTextBaseline, spacing: 12) { metrics(bus) }.fixedSize()
                    VStack(alignment: .leading, spacing: 4) { metrics(bus) }
                }
                if !bus.atStop {
                    ShuttleApproachStrip(stops: bus.passing, boarding: store.originName,
                                         remaining: bus.distance, threshold: store.threshold,
                                         vehicleName: bus.vehicle.name, waiting: store.waiting)
                }
            } else {
                Label(store.emptyText, systemImage: "bus").font(.headline).fixedSize(horizontal: false, vertical: true)
                if !store.trip.isEmpty {
                    Text(store.waiting ? "正在等这一方向的新定位，有车靠近时会提醒你。" : "可以先开启提醒，等来车进入提醒范围。")
                        .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                HStack {
                    if store.loading { ProgressView().controlSize(.small) }
                    Button("刷新") { store.refresh() }.disabled(store.loading)
                    Button("看学校地图") { store.mapOpen = true }
                }.buttonStyle(.borderless)
            }
        }
        .padding(16).frame(maxWidth: .infinity, alignment: .leading)
        .background(wine.opacity(scheme == .dark ? 0.10 : 0.055), in: RoundedRectangle(cornerRadius: 15))
    }

    @ViewBuilder private func metrics(_ bus: ShuttleCandidate) -> some View {
        Text(bus.distanceText).font(.system(size: 30, weight: .bold)).monospacedDigit()
        if bus.atStop { Text("请以现场为准").foregroundStyle(.secondary) }
        else {
            let next = bus.next.map { " · 下一站\($0)" } ?? ""
            let waiting = bus.vehicle.moving == false ? " · 停留中" : ""
            Text("距\(store.originName)" + next + waiting).foregroundStyle(.secondary).font(.system(size: 14))
        }
    }

    private var watchControls: some View {
        VStack(alignment: .leading, spacing: 10) {
            WrappingFlowLayout(horizontalSpacing: 14, verticalSpacing: 10) {
                Picker("提前提醒", selection: Binding(get: { store.threshold }, set: store.chooseThreshold)) {
                    ForEach(ShuttleStore.intervals, id: \.self) { Text("\($0) 米").tag($0) }
                }.fixedSize().disabled(locked)
                if store.waiting {
                    Button("停止等车") { store.stop() }.controlSize(.large)
                } else {
                    Button {
                        Task { await store.begin() }
                    } label: {
                        Label(store.authorizing ? "检查权限…" : "开始等车", systemImage: "bell.fill")
                            .fontWeight(.semibold)
                    }.buttonStyle(.borderedProminent).tint(Color(red: 0.55, green: 0.12, blue: 0.26)).controlSize(.large)
                        .disabled(store.trip.isEmpty || store.authorizing || AppRuntime.isIsolated)
                }
            }
            if let watch = store.watch {
                Label("正在等车，最晚到 \(CommunityScheduleClock.time(watch.expires)) · 可关闭窗口", systemImage: "bell.badge")
                    .font(.system(size: 14, weight: .semibold)).foregroundStyle(wine)
            }
            Text("按小巴到上车站的线路距离提醒一次，最多等 30 分钟。请保持 Mac 唤醒和助手运行。定位超过 30 秒、方向不明或车辆停留时暂停判断。")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }
}
