import AppKit
import SwiftUI
import WebKit

extension CommunityPortal {
    /// Start the school's booking form. The only submission occurs when the person confirms on that form.
    static func book(venue: CommunityVenue, date: String, slots: [CommunityVenueSlot]) {
        guard !AppRuntime.isIsolated else { return }
        let handoff = CommunityBookingHandoff(venue: venue, day: date, slots: slots)
        guard handoff.isValid(at: Date()) else {
            let alert = NSAlert()
            alert.messageText = "请重新核对所选时段"
            alert.informativeText = "请刷新场地的空闲时段，再选择要一起预约的时段。"
            alert.runModal()
            return
        }
        present(.venue(venue.id), booking: handoff)
    }
}

@MainActor
final class CommunityBookingHandoff: ObservableObject {
    let venue: CommunityVenue
    let day: String
    let slots: [CommunityVenueSlot]
    private var clickedIndices = Set<Int>()
    enum Phase: Equatable {
        case entering, rules, locating, form, selected, unavailable, manual, changed
        var message: String {
            switch self {
            case .entering: "正在打开学校预约页。"
            case .rules: "请在下方阅读使用须知，勾选同意后点「查看详情」。随后会自动选好时段。"
            case .locating: "正在核对学校时间表中的日期和时段…"
            case .form: "请核对学校表单里的信息，确认无误后再提交。"
            case .selected: "学校已选中你勾选的全部时段。点页面里的「申请预约」填写信息。"
            case .unavailable: "所选时段中有不可预约的时间，未提交。请返回时段表刷新后重选。"
            case .manual: "未能从学校页面核对整组时段。请按上面的日期和时间在学校页面手动选择。"
            case .changed: "学校页面已有其他选择。请核对后自行继续。"
            }
        }
    }
    @Published private(set) var phase: Phase = .entering
    private var task: Task<Void, Never>?
    private weak var lastView: WKWebView?
    init(venue: CommunityVenue, day: String, slots: [CommunityVenueSlot]) {
        self.venue = venue; self.day = day; self.slots = slots.sorted { $0.index < $1.index }
    }
    func isValid(at now: Date) -> Bool {
        venue.id > 0 && Self.validDay(day) && !slots.isEmpty && slots.count <= venue.dailySlotLimit &&
        Set(slots.map(\.index)).count == slots.count && slots.allSatisfy { $0.canBook(for: venue, at: now) }
    }

    /// The school's confirmation form merges adjacent halves into one displayed time range.
    /// Keep the original indices for interaction and compute ranges separately for verification.
    var ranges: [String] {
        var groups: [[CommunityVenueSlot]] = []
        for slot in slots {
            if let last = groups.last?.last, slot.index == last.index + 1 {
                groups[groups.count - 1].append(slot)
            } else { groups.append([slot]) }
        }
        return groups.compactMap { group in
            guard let first = group.first?.label.components(separatedBy: "–").first,
                  let last = group.last?.label.components(separatedBy: "–").last else { return nil }
            return first + "–" + last
        }
    }
    static func validDay(_ value: String) -> Bool {
        guard value.count == 10, value.range(of: #"^\d{4}-\d{2}-\d{2}$"#, options: .regularExpression) != nil else { return false }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = .init(identifier: .gregorian)
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter.date(from: value).map { formatter.string(from: $0) == value } ?? false
    }
    func cancel() {
        task?.cancel()
        task = nil
        lastView = nil
        clickedIndices.removeAll()
    }
    /// The controller calls this on a matched identity and the appropriate official page, including SPA updates.
    func pageReady(_ view: WKWebView) {
        guard let url = view.url, CommunityPortalPolicy.permits(url), url.host == "swzx.szu.edu.cn",
              ["", "/"].contains(url.path) else { cancel(); return }
        let fragment = url.fragment ?? ""
        guard fragment == "/pages/booth/szu-booth-detail?id=\(venue.id)" else {
            cancel()
            if fragment == "/pages/booth/szu-booth-rule?id=\(venue.id)" { phase = .rules }
            return
        }
        if lastView === view && task != nil { return }
        cancel()
        lastView = view
        phase = .locating
        task = Task { [weak self, weak view] in
            guard let self, let view else { return }
            // Login and reading the rules can take minutes. Recheck the same day, native slot index
            // and actual start time before touching the school grid.
            do {
                let dates = try await CommunityVenueService.days(for: self.venue)
                try Task.checkCancellation()
                guard self.stillAvailable(in: dates, at: Date()) else { self.phase = .unavailable; return }
            } catch { if !Task.isCancelled { self.phase = .manual }; return }
            var lastWeek = ""
            var formRequested = false
            var blockedCount = 0
            for _ in 0..<65 {
                guard !Task.isCancelled, self.isValid(at: Date()) else {
                    if !Task.isCancelled { self.phase = .unavailable }
                    return
                }
                let result: String
                do {
                    result = try await self.step(view, lastWeek: lastWeek, allowPick: true, allowForm: !formRequested)
                } catch { if !Task.isCancelled { self.phase = .manual }; return }
                guard !Task.isCancelled else { return }
                switch result {
                case "loading": blockedCount = 0
                case "pending": break
                case "clicked": blockedCount = 0
                case "formRequested": formRequested = true
                case "form": self.phase = .form; return
                case "selected": self.phase = .selected; return
                case "changed": self.phase = .changed; return
                case "unavailable":
                    // The school's week headers and its occupancy response arrive separately.
                    blockedCount += 1
                    if blockedCount >= 6 { self.phase = .unavailable; return }
                case let r where r.hasPrefix("week:"): lastWeek = String(r.dropFirst(5))
                case "left": return
                default: self.phase = .manual; return
                }
                do { try await Task.sleep(for: .milliseconds(350)) } catch { return }
            }
            self.phase = formRequested ? .selected : .manual
        }
    }
    func stillAvailable(in days: [CommunityVenueDay], at now: Date) -> Bool {
        guard isValid(at: now), let date = days.first(where: { $0.date == day }) else { return false }
        return slots.allSatisfy { wanted in
            date.slots.contains {
                $0.index == wanted.index && $0.startsAt == wanted.startsAt && $0.label == wanted.label && $0.canBook(for: venue, at: now)
            }
        }
    }
    func step(_ view: WKWebView, lastWeek: String, allowPick: Bool, allowForm: Bool) async throws -> String {
        guard !slots.isEmpty, slots.count <= venue.dailySlotLimit, Set(slots.map(\.index)).count == slots.count,
              let mask = venue.openingMask else { return "manual" }
        let indices = (0..<48).filter { mask & (1 << $0) != 0 }
        let rowIndices = slots.compactMap { indices.firstIndex(of: $0.index) }
        guard rowIndices.count == slots.count else { return "manual" }
        let result = try await view.callAsyncJavaScript(Self.script, arguments: [
            "venueID": venue.id, "venueName": venue.name, "day": day, "labels": slots.map(\.label),
            "indices": slots.map(\.index), "rowIndices": rowIndices, "rowCount": indices.count, "ranges": ranges,
            "clicked": Array(clickedIndices), "lastWeek": lastWeek, "allowPick": allowPick, "allowForm": allowForm
        ], in: nil, contentWorld: .defaultClient) as? String ?? "manual"
        if result.hasPrefix("clicked:"), let index = Int(result.dropFirst(8)), slots.contains(where: { $0.index == index }) {
            clickedIndices.insert(index)
            return "clicked"
        }
        return result
    }

    // Operate only the public timetable and the school's button that opens the confirmation dialog.
    // Never agree to the rules, fill private information, send a request or press the confirmation in the dialog.
    static let script = #"""
    if (window !== window.top || !['http:', 'https:'].includes(location.protocol) ||
        location.hostname !== 'swzx.szu.edu.cn' || location.port || location.username || location.password ||
        location.pathname !== '/' || location.hash !== '#/pages/booth/szu-booth-detail?id='+venueID) return 'left';
    const text = el => (el?.textContent || '').trim();
    const times = s => (s.match(/\d{2}:\d{2}/g) || []).join('|');
    const visible = el => { if (!el) return false; const r=el.getBoundingClientRect(), s=getComputedStyle(el);
      return r.width > 0 && r.height > 0 && s.display !== 'none' && s.visibility !== 'hidden'; };
    const roots = [...document.querySelectorAll('.szu-booth-detail')].filter(visible);
    if (roots.length !== 1) return 'loading';
    const root = roots[0], identity = text(root.querySelector('.szu-booth-card-title'));
    if (!identity) return 'loading';
    if (identity !== venueName) return 'manual';
    const dateLabel = String(Number(day.slice(5,7))) + '.' + String(Number(day.slice(8,10)));
    const periodsMatch = items => {
      const a = items.map(el=>times(text(el))).sort(), b = ranges.map(times).sort();
      return a.length === b.length && a.every((x,i)=>x===b[i]);
    };
    const forms = [...document.querySelectorAll('.szu-booth-detail-dialog-form')].filter(visible);
    if (forms.length > 1) return 'changed';
    if (forms.length) {
       const form = forms[0], dates = [...form.querySelectorAll('.time-slot')];
       return dates.length === 1 && text(dates[0].querySelector(':scope > .szu-cell-prefix .szu-cell-prefix-text')) === dateLabel &&
         periodsMatch([...form.querySelectorAll('.time-period-tag')]) ? 'form' : 'changed';
    }
    // A previously loaded school popup may cover the timetable. Let its owner handle it.
    if ([...document.querySelectorAll('uni-loading,.uni-toast .uni-loading')].some(visible)) return 'loading';
    const schedule = root.querySelector('.szu-booth-schedule');
    if (!schedule) return 'loading';
    const days = [...schedule.querySelectorAll('.szu-booth-schedule-date-item-top')].map(text);
    const cols = [...schedule.querySelectorAll('.szu-booth-schedule-table-right-col')];
    if (days.length !== 7 || cols.length !== days.length || days.some(x=>!x)) return 'loading';
    const target = new Date(day+'T00:00:00Z'), wd = target.getUTCDay(), ms = 86400000;
    const week = n=>Array.from({length:7},(_,i)=>{
      const d = new Date(+target+(i-wd+n*7)*ms);return (d.getUTCMonth()+1)+'.'+d.getUTCDate();
    }).join(',');
    const signature = days.join(',');
    if (signature !== week(0)) {
       if (signature === lastWeek) return 'pending';
       const behind = [1,2,3,4,5].some(n=>week(-n) === signature);
       if (!behind) return 'manual';
       const arrow=schedule.querySelector('.szu-booth-schedule-week-arrow-right')?.closest('.szu-booth-schedule-week-arrow');
       if (!arrow || !allowPick) return 'manual';
       arrow.click(); return 'week:'+signature;
    }
    const left = [...schedule.querySelectorAll('.szu-booth-schedule-table-left-item')];
    const rows = [...cols[wd].querySelectorAll('.szu-booth-schedule-table-right-col-item')];
    if (left.length !== rowCount || rows.length !== rowCount || rowIndices.some(i=>!rows[i])) return 'loading';
    if (rowIndices.some((r,i)=>times(text(left[r])).split('|')[0] !== times(labels[i]).split('|')[0])) return 'manual';
    const cells=rowIndices.map(i=>rows[i]), base='szu-booth-schedule-table-right-col-item-';
    const selected = [...schedule.querySelectorAll('.'+base+'selected')];
    if (selected.some(el=>!cells.includes(el))) return 'changed';
    const summary = [...root.querySelectorAll('.szu-booth-detail-selected-period')];
    if (summary.some(el=>text(el.closest('.szu-cell')?.querySelector(':scope > .szu-cell-prefix .szu-cell-prefix-text'))!==dateLabel)) return 'changed';
    const missing=cells.map((cell,i)=>({cell,i})).filter(({cell})=>!selected.includes(cell));
    // Never prepare a partial request when any of the remaining slots is unavailable.
    if (missing.some(({cell})=>!cell.classList.contains(base+'available') || cell.classList.contains(base+'unselectable'))) return 'unavailable';
    if (missing.length) {
       const {cell,i} = missing[0];
       if (!allowPick || clicked.includes(indices[i])) return 'pending';
       cell.click(); return 'clicked:'+indices[i];
    }
    if (!summary.length) return 'pending';
    if (!periodsMatch(summary)) return 'changed';
    const actions = [...root.querySelectorAll('.szu-booth-detail-button .szu-button')].filter(visible);
    if (actions.length !== 1 || text(actions[0]) !== '申请预约') return 'selected';
    if (!allowForm) return 'pending';
    actions[0].scrollIntoView({block:'center'});
    actions[0].click(); return 'formRequested';
    """#
}

struct CommunityBookingBanner: View {
    @ObservedObject var handoff: CommunityBookingHandoff
    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(handoff.venue.name).font(.headline)
            Text("\(handoff.day) · \(handoff.slots.count) 个时段 · \(handoff.slots.count * 30) 分钟").font(.headline).monospacedDigit()
            Text(handoff.ranges.joined(separator: "、")).font(.body.weight(.medium)).monospacedDigit()
                .fixedSize(horizontal: false, vertical: true)
            Text(handoff.phase.message).font(.callout).fixedSize(horizontal: false, vertical: true)
        }.padding(.horizontal, 14).padding(.vertical, 10)
         .frame(maxWidth: .infinity, alignment: .leading)
         .background(Color.accentColor.opacity(0.09))
    }
}
