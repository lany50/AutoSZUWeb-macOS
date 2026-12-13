import AppKit
import SwiftUI

/// Two destinations on every window size: choose a room, then use the full content area for its timetable.
struct CommunitySpacesView: View {
    var manager: ReservationManager? = nil
    @State private var route: CommunityRoute?
    init(manager: ReservationManager? = nil, route: CommunityRoute? = nil) {
        self.manager = manager
        _selection = State(initialValue: route?.venue.id)
        _route = State(initialValue: route)
    }
    @Environment(\.communityRefreshID) private var refreshID
    @State private var community: String?
    @State private var kind: String?
    @State private var query = ""
    @State private var selection: Int?
    @State private var openError: String?
    @State private var directory: [CommunityVenue]?
    @State private var loading = false
    @State private var failed = false
    @State private var retryID = UUID()
    @State private var showsRoomInfo = false

    private struct LoadID: Equatable { let refresh: Int; let retry: UUID }
    private var rows: [CommunityDirectoryRow] {
        directory?.map(CommunityDirectoryRow.init) ?? CommunitySpaceCatalog.all.map(CommunityDirectoryRow.init)
    }
    private func ordered<T: Hashable>(_ values: [T]) -> [T] {
        var seen: Set<T> = []
        return values.filter { seen.insert($0).inserted }
    }
    private var communities: [String] { ordered(rows.map { $0.group.community }) }
    private var kinds: [String] { ordered(rows.map(\.typeName)) }
    private var results: [CommunityDirectoryRow] {
        CommunityDirectoryRow.results(in: rows, community: community, kind: kind, query: query)
    }
    private var groups: [CommunityDirectoryRow.Group] { ordered(results.map(\.group)) }
    private var selected: CommunityDirectoryRow? { rows.first { $0.id == selection } }

    var body: some View {
        Group {
            if let selected { timetablePage(selected) }
            else { directoryPage }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task(id: LoadID(refresh: refreshID, retry: retryID)) { await loadDirectory() }
        .onChange(of: rows.map(\.id)) {
            if let selection, !rows.contains(where: { $0.id == selection }) { self.selection = nil }
        }
        .alert("未能打开预约入口", isPresented: Binding(get: { openError != nil }, set: { if !$0 { openError = nil } })) {
            Button("好", role: .cancel) { openError = nil }
        } message: { Text(openError ?? "") }
    }

    private var directoryPage: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 13) {
                HStack {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("学生事务服务中心").font(.subheadline).foregroundStyle(.secondary)
                        Text("选择场地").font(.title.weight(.semibold))
                    }
                    Spacer()
                    officialActions
                }
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 12) { searchBox.frame(minWidth: 185); filters.fixedSize() }
                    VStack(alignment: .leading, spacing: 9) { searchBox; filters }
                }
            }.padding(.horizontal, 18).padding(.vertical, 14)
            Divider()
            if results.isEmpty {
                VStack(spacing: 10) {
                    Image(systemName: "magnifyingglass").font(.title2).foregroundStyle(.secondary)
                    Text("没有符合条件的场地").font(.headline)
                    Button("清除筛选和搜索") { query = ""; community = nil; kind = nil }
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 21) {
                        ForEach(groups, id: \.self) { group in
                            VStack(alignment: .leading, spacing: 9) {
                                HStack(alignment: .firstTextBaseline) {
                                    Text(group.community).font(.headline)
                                    Text(group.campus).font(.callout).foregroundStyle(.secondary)
                                }.accessibilityElement(children: .combine)
                                LazyVGrid(columns: [GridItem(.adaptive(minimum: 185), spacing: 9)], alignment: .leading, spacing: 9) {
                                    ForEach(results.filter { $0.group == group }) { room in roomButton(room) }
                                }
                            }
                        }
                    }.padding(18).frame(maxWidth: .infinity, alignment: .leading)
                }.accessibilityLabel("社区场地")
            }
            Divider()
            HStack(spacing: 7) {
                if loading { ProgressView().controlSize(.mini) }
                Text(statusLabel).font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 4)
                Text("\(results.count) 处场地").font(.caption).foregroundStyle(.secondary)
                if failed { Button("重试") { retryID = UUID() }.controlSize(.small) }
            }.padding(.horizontal, 18).padding(.vertical, 8)
        }
    }

    private var searchBox: some View {
        HStack(spacing: 7) {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
            TextField("搜索场地、社区或设备", text: $query)
                .textFieldStyle(.plain).accessibilityLabel("搜索场地、社区或设备")
            if !query.isEmpty {
                Button { query = "" } label: { Image(systemName: "xmark.circle.fill") }
                    .buttonStyle(.plain).foregroundStyle(.secondary).accessibilityLabel("清空搜索")
            }
        }.padding(.horizontal, 9).padding(.vertical, 7).szuGlass(RoundedRectangle(cornerRadius: 7))
    }

    private var filters: some View {
        HStack(spacing: 8) {
            Picker("社区", selection: $community) {
                Text("全部社区").tag(String?.none)
                ForEach(communities, id: \.self) { Text($0).tag(Optional($0)) }
            }.labelsHidden().accessibilityLabel("筛选社区")
            Picker("类型", selection: $kind) {
                Text("全部类型").tag(String?.none)
                ForEach(kinds, id: \.self) { Text($0).tag(Optional($0)) }
            }.labelsHidden().accessibilityLabel("筛选类型")
        }.fixedSize()
    }

    private func roomButton(_ room: CommunityDirectoryRow) -> some View {
        Button {
            showsRoomInfo = false
            selection = room.id
        } label: {
            HStack(spacing: 10) {
                Image(systemName: room.symbol)
                    .font(.system(size: 15, weight: .medium)).foregroundStyle(.tint)
                    .frame(width: 32, height: 32)
                    .background(Color.accentColor.opacity(0.09), in: RoundedRectangle(cornerRadius: 8))
                VStack(alignment: .leading, spacing: 3) {
                    Text(room.shortName).font(.body.weight(.semibold)).fixedSize(horizontal: false, vertical: true)
                    if room.venue?.isOpen == false { Text("未开放").font(.caption).foregroundStyle(.secondary) }
                    else if let piano = room.pianoLabel { Text(piano).font(.caption).foregroundStyle(.secondary) }
                }
                Spacer(minLength: 2)
                Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            }.frame(minHeight: 36).padding(10).contentShape(Rectangle())
        }
        .buttonStyle(CommunityTileStyle())
        .accessibilityLabel(room.name).accessibilityHint("查看可约时段")
        .accessibilityIdentifier("community.venue.\(room.id)")
    }

    private func timetablePage(_ room: CommunityDirectoryRow) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 11) {
                HStack {
                    Button {
                        showsRoomInfo = false
                        route = nil
                        selection = nil
                    } label: { Label("返回场地", systemImage: "chevron.left") }
                    .buttonStyle(.borderless).keyboardShortcut(.cancelAction)
                    .accessibilityIdentifier("community.back")
                    Spacer()
                    officialActions
                }
                HStack(alignment: .center, spacing: 10) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(room.shortName).font(.title.weight(.semibold)).fixedSize(horizontal: false, vertical: true)
                        Text(([room.group.campus, room.group.community] + [room.pianoLabel].compactMap { $0 }).joined(separator: " · "))
                            .font(.subheadline).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer()
                    Button { showsRoomInfo.toggle() } label: {
                        Image(systemName: "info.circle").font(.title3)
                    }.buttonStyle(.borderless).help("场地说明").accessibilityLabel("场地说明")
                        .popover(isPresented: $showsRoomInfo) { roomInfo(room) }
                }
            }.padding(.horizontal, 18).padding(.vertical, 12)
            Divider()
            if let venue = room.venue {
                CommunitySpaceTimesView(venue: venue, manager: manager, route: route).id(venue.id)
            } else {
                VStack(alignment: .leading, spacing: 10) {
                    Label(loading ? "正在连接学校服务…" : "实时余量暂不可用", systemImage: "clock")
                        .font(.headline)
                    Text("这是已核对的场地名单，重连后可以选择日期和时段。")
                        .font(.body).foregroundStyle(.secondary)
                    HStack {
                        Button("重新连接") { retryID = UUID() }.disabled(loading)
                        Button("学校场地列表") { openOfficialList() }
                    }
                }.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading).padding(18)
            }
        }
    }

    private func roomInfo(_ room: CommunityDirectoryRow) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            Text(room.name).font(.headline)
            Text(room.group.campus + " · " + room.group.community).font(.callout)
            if let info = room.venue?.venueDescription, !info.isEmpty { Text(verbatim: info).font(.callout) }
            if room.name == "时光社区共享琴房1（有钢琴）" {
                Text("每人每日可约 4 个半小时时段，同一时段限 1 个舱。开始后 15 分钟未到场计爽约。自然月内爽约 3 次，学校会限制之后 30 天的使用日期。").font(.callout)
            }
            Button("查看学校使用须知") {
                if !AppRuntime.isIsolated { CommunityPortal.open(.venue(room.id)) }
            }.disabled(AppRuntime.isIsolated)
        }.padding(16).frame(width: 270).fixedSize(horizontal: false, vertical: true)
    }

    private var officialActions: some View {
        HStack(spacing: 10) {
            Button("预约记录") { if !AppRuntime.isIsolated { CommunityPortal.open(.history) } }
            Menu {
                Button("学校预约列表", action: openOfficialList)
                Button("打开企业微信", action: openWeCom)
            } label: { Image(systemName: "ellipsis.circle") }
                .menuStyle(.borderlessButton).fixedSize().accessibilityLabel("更多预约入口")
        }.controlSize(.small).disabled(AppRuntime.isIsolated)
    }

    private var statusLabel: String {
        if AppRuntime.isIsolated { return "演示目录 · 未连接学校服务" }
        if loading { return "正在更新场地…" }
        if failed { return directory == nil ? "离线目录 · \(CommunitySpaceCatalog.verifiedOn)" : "更新失败 · 上次的场地目录" }
        return directory == nil ? "内置目录 · \(CommunitySpaceCatalog.verifiedOn)" : "学校实时目录"
    }

    @MainActor private func loadDirectory() async {
        if AppRuntime.isIsolated {
            #if DEBUG
            directory = CommunitySpaceDemo.venues
            if ProcessInfo.processInfo.environment["SZU_PANEL_PREVIEW_DETAIL"] == "1" {
                selection = directory?.first?.id
            }
            #endif
            return
        }
        loading = true
        failed = false
        do {
            let fresh = try await CommunityVenueService.directory()
            try Task.checkCancellation()
            directory = fresh
            if let community, !communities.contains(community) { self.community = nil }
            if let kind, !kinds.contains(kind) { self.kind = nil }
        } catch {
            if Task.isCancelled { return }
            failed = true
        }
        loading = false
    }

    private func openOfficialList() { if !AppRuntime.isIsolated { CommunityPortal.open(.list) } }

    private func openWeCom() {
        guard !AppRuntime.isIsolated else { return }
        let workspace = NSWorkspace.shared
        guard let url = workspace.urlForApplication(withBundleIdentifier: "com.tencent.WeWorkMac") else {
            openError = "企业微信工作台 → 学生事务服务中心（内网）→ 静音仓预约。也可从手机企业微信进入。"
            return
        }
        Task { @MainActor in
            do { _ = try await workspace.openApplication(at: url, configuration: .init()) }
            catch { openError = "请手动打开企业微信，再从工作台进入学生事务服务中心。" }
        }
    }
}

/// A button with a visible boundary on both appearances. Hover/press feedback belongs to the full tile.
struct CommunityTileStyle: ButtonStyle {
    var tinted = false
    func makeBody(configuration: Configuration) -> some View {
        CommunityTileSurface(configuration: configuration, tinted: tinted)
    }
    private struct CommunityTileSurface: View {
        let configuration: ButtonStyle.Configuration
        let tinted: Bool
        @State private var hovering = false
        var body: some View {
            let emphasis = hovering || configuration.isPressed
            configuration.label
                .background {
                    RoundedRectangle(cornerRadius: 9).fill(Color(nsColor: .controlBackgroundColor))
                        .overlay { RoundedRectangle(cornerRadius: 9).fill(Color.accentColor.opacity(emphasis ? 0.14 : tinted ? 0.045 : 0)) }
                }
                .overlay {
                    RoundedRectangle(cornerRadius: 9)
                        .strokeBorder(emphasis || tinted ? Color.accentColor.opacity(emphasis ? 0.82 : 0.48) :
                                        Color(nsColor: .separatorColor).opacity(0.7), lineWidth: emphasis ? 1.5 : 1)
                        .allowsHitTesting(false)
                }
                .contentShape(RoundedRectangle(cornerRadius: 9))
                .onHover { hovering = $0 }
        }
    }
}
