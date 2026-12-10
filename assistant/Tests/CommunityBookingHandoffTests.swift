import WebKit
import XCTest
@testable import SZUReservationAssistant

@MainActor
final class CommunityBookingHandoffTests: XCTestCase {
    private final class Observer: NSObject, WKNavigationDelegate {
        var loaded: XCTestExpectation?
        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { loaded?.fulfill() }
    }

    // Friday. The preceding Sunday is the 6th. The interview room's timetable is offset -10 minutes.
    private let day = "2037-12-11"
    private let mid = ISO8601DateFormatter().date(from: "2037-12-10T16:00:00Z")!
    private let clock = ["07:50", "08:20", "08:50", "09:20", "09:50", "10:20", "10:50"]
    private func slot(_ index: Int, status: CommunitySlotStatus = .available) -> CommunityVenueSlot {
        .init(index: index, label: clock[index - 16] + "–" + clock[index - 15], status: status,
              startsAt: mid.addingTimeInterval(Double(index * 30 - 10) * 60))
    }
    private func draft(_ indices: [Int] = [17]) -> CommunityBookingHandoff {
        let mask = (16...21).reduce(UInt64(0)) { $0 | (1 << $1) }
        var venue = CommunityVenue(id: 7, name: "网络面试间", campus: "粤海", community: "时光",
                                   typeName: "网络面试间", isOpen: true,
                                   openingMask: mask, advanceDays: 3, offsetMinutes: -10)
        venue.samePersonMaxReservationPerDay = 4
        return CommunityBookingHandoff(venue: venue, day: day, slots: indices.map { slot($0) })
    }

    func testDateValidation() {
        XCTAssertTrue(CommunityBookingHandoff.validDay("2028-02-29"))
        XCTAssertFalse(CommunityBookingHandoff.validDay("2026-02-29"))
        XCTAssertFalse(CommunityBookingHandoff.validDay("2026-2-1"))
    }

    /// The fixture reproduces the public table, not the school backend. Its normal click handlers
    /// merge consecutive half-hours independently before rendering the summary and confirmation form.
    private func page(route: String = "#/pages/booth/szu-booth-detail?id=7",
                      week: [String] = (6...12).map { "12.\($0)" },
                      name: String = "网络面试间") async throws -> WKWebView {
        let cfg = WKWebViewConfiguration()
        cfg.websiteDataStore = .nonPersistent()
        let view = WKWebView(frame: .init(x: 0, y: 0, width: 900, height: 720), configuration: cfg)
        let observer = Observer()
        let loaded = expectation(description: "School timetable fixture")
        observer.loaded = loaded
        view.navigationDelegate = observer
        let base = "szu-booth-schedule-table-right-col-item"
        let columns = (0..<7).map { col in
            "<div class='szu-booth-schedule-table-right-col'>" + (0..<6).map { row in
                "<div id='c\(col)r\(row)' class='\(base) \(base)-available' onclick='pick(\(col),\(row))'>cell</div>"
            }.joined() + "</div>"
        }.joined()
        let html = """
        <style>.szu-booth-schedule-table-right-col {display:inline-block;} .szu-cell {min-height:18px}</style>
        <div class="szu-booth-detail"><div class="szu-booth-card-title">\(name)</div>
        <div class="szu-booth-schedule">
        <div class="szu-booth-schedule-week-arrow" onclick="weeks++"><b class="szu-booth-schedule-week-arrow-right">›</b></div>
        \(week.map { "<div class='szu-booth-schedule-date-item-top'>\($0)</div>" }.joined())
        \(clock.dropLast().map { "<div class='szu-booth-schedule-table-left-item'>\($0)</div>" }.joined())
        \(columns)</div><div id="selected"></div>
        <div class="szu-booth-detail-button"><div class="szu-button" onclick="openForm()">申请预约</div></div>
        <div class="szu-booth-detail-dialog-form" style="display:none" id="form"></div></div>
        <script>
        const clock = ['07:50','08:20','08:50','09:20','09:50','10:20','10:50'];
        const picked = new Map(); let picks=[], submitted=0, formOpens=0, weeks=0;
        const base='\(base)';
        const cell=(c,r)=>document.getElementById('c'+c+'r'+r);
        function render(form) {
           const groups=[...picked].sort(([a],[b])=>a-b).map(([col,set])=>{
              const date=document.querySelectorAll('.szu-booth-schedule-date-item-top')[col].textContent;
              const ranges=[];
              for (const i of [...set].sort((a,b)=>a-b)) {
                 if(ranges.length && ranges.at(-1)[1]===i)ranges.at(-1)[1]++;
                 else ranges.push([i,i+1]);
              }
              const prefix='<div class="szu-cell-prefix"><span class="szu-cell-prefix-text">'+date+'</span></div>';
              const tags=ranges.map(([s,e])=>'<span class="'+(form?'time-period-tag':'szu-booth-detail-selected-period')+'">'+clock[s]+' - '+clock[e]+'</span>').join('');
              return '<div class="szu-cell '+(form?'time-slot':'')+'">'+prefix+'<div class="szu-cell-content">'+tags+'</div></div>';
           }).join('');
           if(form){document.querySelector('#form').innerHTML=groups+'<button onclick="submitted++">确认</button>';}
           else document.querySelector('#selected').innerHTML=groups;
        }
        function pick(col,row) {
           picks.push(col+':'+row);
           const set=picked.get(col)||new Set();set.add(row);picked.set(col,set);
           cell(col,row).className=base+' '+base+'-selected';render(false);
        }
        function openForm(){formOpens++;render(true);document.querySelector('#form').style.display='block';}
        </script>
        """
        let url = try XCTUnwrap(URL(string: "http://swzx.szu.edu.cn/" + route))
        view.loadSimulatedRequest(.init(url: url), responseHTML: html)
        await fulfillment(of: [loaded], timeout: 5)
        if view.url?.fragment == nil {
            _ = try await view.callAsyncJavaScript("location.hash=hash;", arguments: ["hash": String(route.dropFirst())],
                                                   in: nil, contentWorld: .page)
        }
        return view
    }

    private func step(_ flow: CommunityBookingHandoff, _ view: WKWebView,
                      previousWeek: String = "", pick: Bool = true, form: Bool = true) async throws -> String {
        try await flow.step(view, lastWeek: previousWeek, allowPick: pick, allowForm: form)
    }

    /// Verify each intermediate step cannot open the school form before the other choices arrive.
    private func fill(_ flow: CommunityBookingHandoff, in view: WKWebView) async throws {
        for i in flow.slots.indices {
            let result = try await step(flow, view)
            XCTAssertEqual(result, "clicked", "Requested half-hour \(i + 1)")
            let counts = try await view.evaluateJavaScript("[picks.length,formOpens,submitted]") as? [Int]
            XCTAssertEqual(counts, [i + 1, 0, 0])
        }
        let open = try await step(flow, view, pick: false)
        let verified = try await step(flow, view, pick: false, form: false)
        XCTAssertEqual(open, "formRequested")
        XCTAssertEqual(verified, "form")
        let counts = try await view.evaluateJavaScript("[picks.length,formOpens,submitted]") as? [Int]
        XCTAssertEqual(counts, [flow.slots.count, 1, 0])
    }

    func testSingleOffsetSlotUsesTheCorrectDateAndDoesNotSubmit() async throws {
        let view = try await page()
        try await fill(draft(), in: view)
        let cells = try await view.evaluateJavaScript("picks") as? [String]
        XCTAssertEqual(cells, ["5:1"])
    }

    func testFourAdjacentSlotsAppearAsOneTwoHourPeriod() async throws {
        let view = try await page()
        let flow = draft([16,17,18,19])
        try await fill(flow, in: view)
        let periods = try await view.evaluateJavaScript("Array.from(document.querySelectorAll('.time-period-tag'),e=>e.textContent)") as? [String]
        XCTAssertEqual(periods, ["07:50 - 09:50"])
    }

    func testFourNonconsecutiveSlotsKeepTheBreaksAndDoNotSubmit() async throws {
        let view = try await page()
        let flow = draft([16,18,19,21])
        try await fill(flow, in: view)
        let periods = try await view.evaluateJavaScript("Array.from(document.querySelectorAll('.time-period-tag'),e=>e.textContent)") as? [String]
        XCTAssertEqual(periods, ["07:50 - 08:20", "08:50 - 09:50", "10:20 - 10:50"])
        let cells = try await view.evaluateJavaScript("picks") as? [String]
        XCTAssertEqual(Set(cells ?? []), ["5:0","5:2","5:3","5:5"])
    }

    func testRecheckRequiresAllRequestedSlotsOnOneDayAndBeforeCutoff() {
        let flow = draft([16,17,21]), chosen = flow.slots
        let before = mid.addingTimeInterval(4 * 3600)
        func still(_ slots: [CommunityVenueSlot], date: String? = nil, now: Date? = nil) -> Bool {
            flow.stillAvailable(in: [.init(date: date ?? day, slots: slots)], at: now ?? before)
        }
        XCTAssertTrue(still(chosen + [slot(19)]))
        XCTAssertFalse(still(Array(chosen.dropLast())))
        XCTAssertFalse(still(chosen, date: "2037-12-12"))
        XCTAssertFalse(still([slot(16), slot(17, status:.locked), slot(21)]))
        XCTAssertFalse(still([slot(16), slot(17, status:.reserved), slot(21)]))
        let last = slot(21)
        let changed = CommunityVenueSlot(index: last.index, label: last.label, status: .available,
                                        startsAt: last.startsAt.addingTimeInterval(-600))
        XCTAssertFalse(still([slot(16),slot(17),changed]))
        XCTAssertFalse(still(chosen, now: slot(16).startsAt.addingTimeInterval(-7199)))
    }

    func testLockedMemberNeverOpensFormEvenWhenOthersAreFree() async throws {
        let flow = draft([16,17,18,19]), view = try await page()
        _ = try await view.evaluateJavaScript("cell(5,3).className=base+' '+base+'-locked'")
        var results = [String]()
        for _ in 0..<6 { results.append(try await step(flow, view)) }
        XCTAssertTrue(results.contains("unavailable"))
        XCTAssertFalse(results.contains("formRequested"))
        let counts = try await view.evaluateJavaScript("[formOpens,submitted]") as? [Int]
        XCTAssertEqual(counts,[0,0])
    }

    func testExistingForeignSelectionIsPreserved() async throws {
        let view = try await page()
        _ = try await view.evaluateJavaScript("pick(4,1)")
        let result = try await step(draft([17,19]), view)
        XCTAssertEqual(result, "changed")
        let counts = try await view.evaluateJavaScript("[picks.length,formOpens,submitted]") as? [Int]
        XCTAssertEqual(counts,[1,0,0])
    }

    func testMismatchedSelectionSummaryCannotOpenForm() async throws {
        let view = try await page(), flow = draft([16,18,19,21])
        for _ in flow.slots {
            let action = try await step(flow,view)
            XCTAssertEqual(action, "clicked")
        }
        for change in [
            "document.querySelector('#selected .szu-cell-prefix-text').textContent='12.12'",
            "document.querySelector('#selected .szu-booth-detail-selected-period').remove()"
        ] {
            _ = try await view.evaluateJavaScript("render(false);" + change)
            let result = try await step(flow,view)
            XCTAssertNotEqual(result,"formRequested")
            let counts = try await view.evaluateJavaScript("[formOpens,submitted]") as? [Int]
            XCTAssertEqual(counts,[0,0])
        }
    }

    func testVisibleFormMustContainTheWholeSetOnTheRequestedDate() async throws {
        let view = try await page(), flow = draft([16,18,19,21])
        try await fill(flow, in: view)
        let forms = [
            "document.querySelector('.time-period-tag').remove()",
            "document.querySelector('.time-period-tag').textContent='07:50 - 08:50'",
            "document.querySelector('.time-slot .szu-cell-prefix-text').textContent='12.12'",
            """
            let other=document.querySelector('.time-slot').cloneNode(true);
            other.querySelector('.szu-cell-prefix-text').textContent='12.12';
            other.querySelectorAll('.time-period-tag').forEach(x=>x.remove());
            other.querySelector('.szu-cell-content').append(document.querySelector('.time-period-tag'));
            document.querySelector('#form').append(other);
            """,
            "document.querySelector('#form').insertAdjacentHTML('beforeend','<div class=\"szu-cell time-slot\"><div class=\"szu-cell-prefix\"><span class=\"szu-cell-prefix-text\">12.12</span></div><span class=\"time-period-tag\">10:20 - 10:50</span></div>')"
        ]
        for edit in forms {
            _ = try await view.evaluateJavaScript("render(true);" + edit)
            let verified = try await step(flow, view, pick:false, form:false)
            XCTAssertEqual(verified, "changed", edit)
        }
        let counts = try await view.evaluateJavaScript("[formOpens,submitted]") as? [Int]
        XCTAssertEqual(counts,[1,0])
    }

    func testCrossWeekMovesOnlyOnceAndCannotSelectTheWrongDates() async throws {
        let previous = ["11.29","11.30","12.1","12.2","12.3","12.4","12.5"]
        let view = try await page(week:previous), flow = draft([16,17,18,19])
        let first = try await step(flow,view)
        let duplicate = try await step(flow,view,previousWeek:previous.joined(separator:","))
        XCTAssertEqual(first, "week:" + previous.joined(separator:","))
        XCTAssertEqual(duplicate, "pending")
        let counts = try await view.evaluateJavaScript("[weeks,picks.length,formOpens,submitted]") as? [Int]
        XCTAssertEqual(counts,[1,0,0,0])
    }
    func testOtherRoomOrRulesNeverSelectsOrOpensForm() async throws {
        let cases = [
            (try await page(route:"#/pages/booth/szu-booth-rule?id=7"), "left"),
            (try await page(route:"#/pages/booth/szu-booth-detail?id=8"), "left"),
            (try await page(name:"另一个房间"), "manual")
        ]
        for (view,expected) in cases {
            let result = try await step(draft([17,18]),view)
            XCTAssertEqual(result,expected)
            let counts = try await view.evaluateJavaScript("[picks.length,formOpens,submitted]") as? [Int]
            XCTAssertEqual(counts,[0,0,0])
        }
    }
}
