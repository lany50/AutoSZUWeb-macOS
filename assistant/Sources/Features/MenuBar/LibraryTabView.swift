import AppKit
import SwiftUI

struct LibraryTabView: View {
    @Bindable var manager: ReservationManager
    let onOpenPortal: (ReservationPortalTarget) -> Void
    let onRequestLibraryLogin: () -> Void
    private var dates: [Date] {
        let calendar = CommunityScheduleClock.calendar
        let choices = (0..<3).compactMap { calendar.date(byAdding: .day, value: $0, to: calendar.startOfDay(for: Date())) }
        return choices.contains(manager.selectedLibraryDate) ? choices : choices + [manager.selectedLibraryDate]
    }

    var body: some View {
        let snapshot = manager.libraryState.payload
        let rows = snapshot.map { LibraryBookingSelection.results(in: $0, category: manager.selectedLibraryCategoryId,
            capacity: manager.libraryBrowsing.capacity, period: manager.libraryBrowsing.period, onlyAvailable: manager.libraryBrowsing.onlyAvailable) } ?? []
        let grouped = Dictionary(grouping: rows, by: { $0.cabin.id })
        let selected = rows.first { $0.id == manager.libraryBrowsing.selectedID }
        let first = rows.first {
            let window = manager.defaultWindow(for: $0.slot, cabin: $0.cabin)
            return $0.slot.status == .available && manager.meetsDuration(start: window.start, end: window.end) &&
                manager.conflict(day: $0.date, start: window.start, end: window.end) == nil
        }
        GeometryReader { geometry in
            VStack(alignment: .leading, spacing: 0) {
                if selected == nil || geometry.size.width >= ReservationLayout.splitThreshold {
                    VStack(alignment: .leading, spacing: 9) {
                        WrappingFlowLayout(horizontalSpacing: 14) {
                            Picker("校区", selection: Binding(get: { manager.selectedLibraryCampus }, set: {
                                manager.selectedLibraryCampus = $0; manager.selectedLibraryCategoryId = nil; manager.libraryBrowsing.capacity = nil; reload()
                            })) { ForEach(Campus.allCases) { Text($0.displayName).tag($0) } }.fixedSize()
                            Picker("日期", selection: Binding(get: { manager.selectedLibraryDate }, set: {
                                manager.selectedLibraryDate = $0; reload()
                            })) { ForEach(dates, id: \.self) { Text(SZUDateFormatting.shortDateLabel(for: $0)).tag($0) } }.fixedSize()
                            Picker("时间", selection: $manager.libraryBrowsing.period) { ForEach(LibraryDayPeriod.allCases) { Text($0.rawValue).tag($0) } }.fixedSize()
                            Button { manager.libraryBrowsing.expanded.toggle() } label: {
                                Label("更多筛选", systemImage: manager.libraryBrowsing.expanded ? "chevron.up" : "line.3.horizontal.decrease")
                            }.buttonStyle(.borderless)
                        }
                        if manager.libraryBrowsing.expanded || manager.libraryBrowsing.capacity != nil || manager.selectedLibraryCategoryId != nil {
                            WrappingFlowLayout(horizontalSpacing: 14) {
                                Picker("空间", selection: Binding(get: { manager.selectedLibraryCategoryId }, set: {
                                    manager.selectedLibraryCategoryId = $0; reload()
                                })) {
                                    Text("全部空间").tag(Int?.none)
                                    ForEach(snapshot?.categories ?? []) { Text($0.name).tag(Optional($0.id)) }
                                }.fixedSize()
                                Picker("人数", selection: $manager.libraryBrowsing.capacity) {
                                    Text("全部人数").tag(LibraryCapacityGroup?.none)
                                    ForEach(LibraryCapacityGroup.allCases) { Text($0.rawValue).tag(Optional($0)) }
                                }.fixedSize()
                            }
                        }
                        AvailabilityStatus(state: manager.libraryState, retry: reload, login: onRequestLibraryLogin)
                    }.controlSize(.regular).padding(.horizontal, 16).padding(.vertical, 12)
                } else {
                    AvailabilityStatus(state: manager.libraryState, retry: reload, login: onRequestLibraryLogin).padding(.horizontal, 16)
                }

                Divider()
                AvailabilityWorkspace(hasSelection: selected != nil, back: { manager.libraryBrowsing.selectedID = nil }) {
                    VStack(alignment: .leading, spacing: 0) {
                        AvailabilityResultsHeader(title: "时段", count: rows.count,
                            selectEnabled: first != nil && manager.libraryCanSubmit,
                            onlyAvailable: $manager.libraryBrowsing.onlyAvailable) {
                            manager.libraryBrowsing.selectedID = first?.id
                        }
                        if rows.isEmpty {
                            empty(snapshot != nil)
                        } else {
                            ScrollViewReader { proxy in
                                List(selection: $manager.libraryBrowsing.selectedID) {
                                    ForEach(snapshot?.cabins ?? []) { cabin in
                                        if let items = grouped[cabin.id] {
                                            Section {
                                                ForEach(items) { slotRow($0) }
                                            } header: {
                                                HStack(alignment: .firstTextBaseline, spacing: 8) {
                                                    Text(cabin.name).font(SZUTheme.itemTitle).foregroundStyle(.primary)
                                                    Text("\(cabin.floor) · \(cabin.capacityGroup.rawValue)").font(SZUTheme.supporting).foregroundStyle(SZUTheme.supportingText)
                                                }.textCase(nil).accessibilityElement(children: .combine)
                                            }
                                        }
                                    }
                                }.listStyle(.inset)
                                .onChange(of: manager.libraryBrowsing.selectedID, initial: true) { if let id = manager.libraryBrowsing.selectedID { proxy.scrollTo(id) } }
                            }
                        }
                    }
                } detail: {
                    if let selected {
                        LibraryBookingDetail(selection: selected, draft: $manager.libraryBrowsing.draft, minutes: manager.settings.defaultBookingMinutes,
                            enabled: manager.libraryCanSubmit, submitting: manager.isSubmittingLibrary, manager: manager, submit: submit,
                            official: { onOpenPortal(manager.portalTarget(for: selected.cabin, slot: selected.slot, date: selected.date)) },
                            close: { manager.libraryBrowsing.selectedID = nil }).id(selected.id)
                    } else {
                        BookingDetailPlaceholder(title: "选择一个空闲时段，调整预约的开始和结束时间。")
                    }
                }
                if manager.settings.oneTapBookingEnabled {
                    Text("一键预约已开启 · 按住 ⌥ 点时段可先查看详情").font(SZUTheme.supporting).foregroundStyle(SZUTheme.supportingText).padding(.horizontal, 16).padding(.vertical, 4)
                }
                SZUFooterBar(updatedAt: manager.libraryState.lastUpdatedAt, isLoading: manager.libraryState.isLoading, onRefresh: reload)
            }
        }
        #if DEBUG
        .task(id: first?.id) {
            if AppRuntime.isIsolated, ProcessInfo.processInfo.environment["SZU_PANEL_PREVIEW_DETAIL"] == "1",
               let first { manager.libraryBrowsing.selectedID = first.id }
        }
        #endif
        .onChange(of: manager.libraryBrowsing.period) { manager.libraryBrowsing.selectedID = nil }.onChange(of: manager.libraryBrowsing.capacity) { manager.libraryBrowsing.selectedID = nil }
    }

    private func slotRow(_ item: LibraryBookingSelection) -> some View {
        let w = manager.defaultWindow(for: item.slot, cabin: item.cabin)
        let full = manager.meetsDuration(start: w.start, end: w.end)
        let conflict = manager.conflict(day: item.date, start: w.start, end: w.end)
        let direct = full && conflict == nil && manager.settings.oneTapBookingEnabled && item.slot.status == .available &&
            (item.cabin.minimumParticipants ?? 1) <= 1 && manager.libraryCanSubmit
        return Button {
            manager.libraryBrowsing.selectedID = item.id
            if direct, !NSEvent.modifierFlags.contains(.option), let id = Int(item.cabin.id) {
                submit(.init(devId: id, cabinName: item.cabin.name, floor: item.cabin.floor,
                             date: item.date, startTime: w.start, endTime: w.end))
            }
        } label: {
            HStack(spacing: 10) {
                Text(direct ? "\(w.start)–\(w.end)" : item.slot.rangeText).font(SZUTheme.reading.weight(.semibold)).monospacedDigit()
                Spacer(minLength: 4)
                if item.slot.status == .available && (!full || conflict != nil) {
                    Text(full ? "时间冲突" : "时长不足").font(.callout).foregroundStyle(.orange)
                } else {
                ReservationStatusTag(title: direct ? "单击预约 · 空闲至 " + item.slot.endTime : item.slot.note ?? item.slot.status.displayName,
                                     available: item.slot.status == .available)
                }
            }.padding(.vertical, 6).contentShape(Rectangle())
        }.buttonStyle(.plain).accessibilityLabel("\(item.cabin.name)，\(item.slot.rangeText)，\(item.slot.status.displayName)")
        .tag(item.id).id(item.id)
    }

    private func empty(_ loaded: Bool) -> some View {
        VStack(spacing: 9) {
            Image(systemName: loaded ? "calendar.badge.minus" : "books.vertical").font(.title2)
            Text(loaded ? "当前条件下没有时段" : "暂无可显示的时段").font(.headline)
            if loaded { Text("试试其他日期、人数，或关闭「仅可约」。").font(SZUTheme.reading) }
            else if !manager.libraryState.isLoading {
                Button("在官网查看") {
                    onOpenPortal(.init(systemTitle: "图书馆预约", url: LibraryCabin.officialEntryURL, selectionSummary: "图书馆预约", isMockTarget: false))
                }
            }
        }.foregroundStyle(SZUTheme.supportingText).frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func reload() { manager.libraryBrowsing.selectedID = nil; Task { await manager.refreshLibrary() } }
    private func submit(_ request: LibraryBookingRequest) {
        Task {
            do { _ = try await manager.submitLibraryBooking(request); manager.libraryBrowsing.selectedID = nil }
            catch { manager.presentBookingError(error) }
        }
    }
}
