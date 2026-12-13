import AppKit
import SwiftUI

/// A desktop-level companion to the menu extra. It observes existing data in
/// this process and never starts a session, sync, network probe or payment.
@MainActor
final class DesktopAgenda: NSObject {
    static let shared = DesktopAgenda()
    static let preferenceKey = "desktop.showAgenda.v1"
    private static let originKey = "desktop.agenda.origin.v1"
    static let size = NSSize(width: 340, height: 214)
    private var panel: DesktopPanel?
    private var defaults: UserDefaults?
    var isVisible: Bool { panel?.isVisible == true }

    func setVisible(_ visible: Bool, session: AssistantSession) {
        guard !AppRuntime.isIsolated else { return }
        guard visible else {
            NotificationCenter.default.removeObserver(self, name: NSApplication.didChangeScreenParametersNotification, object: nil)
            panel?.close()
            panel = nil
            defaults = nil
            return
        }
        guard panel == nil else { return }
        defaults = session.defaults
        let frame = NSRect(origin: .zero, size: Self.size)
        let window = DesktopPanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel],
                                  backing: .buffered, defer: false)
        window.title = "深大助手 · 今日日程"
        window.isReleasedWhenClosed = false
        window.backgroundColor = .clear
        window.isOpaque = false
        window.hasShadow = true
        window.hidesOnDeactivate = false
        window.isFloatingPanel = false
        window.isExcludedFromWindowsMenu = true
        window.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle]
        window.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.desktopIconWindow)) + 1)
        let host = DesktopAgendaHost(rootView: DesktopAgendaCard(session: session))
        host.sizingOptions = []
        host.frame = frame
        host.didMove = { [weak self] origin in self?.place(at: origin, save: true) }
        window.contentView = host
        panel = window
        let saved = defaults?.array(forKey: Self.originKey) as? [Double]
        let origin = saved.flatMap { $0.count == 2 ? NSPoint(x: $0[0], y: $0[1]) : nil }
        place(at: origin, save: false)
        NotificationCenter.default.addObserver(self, selector: #selector(screensChanged(_:)),
                                               name: NSApplication.didChangeScreenParametersNotification, object: nil)
        window.orderFrontRegardless()
    }

    @objc private func screensChanged(_ notification: Notification) { place(at: panel?.frame.origin, save: false) }

    private func place(at origin: NSPoint?, save: Bool) {
        guard let panel, let point = Self.fittedOrigin(origin, screens: NSScreen.screens.map(\.visibleFrame)) else { return }
        panel.setFrameOrigin(point)
        if save { defaults?.set([Double(point.x), Double(point.y)], forKey: Self.originKey) }
    }

    /// Pick the display with the largest overlap. If a monitor was unplugged,
    /// the card must remain reachable on the primary display.
    static func fittedOrigin(_ point: NSPoint?, screens: [NSRect]) -> NSPoint? {
        guard let primary = screens.first else { return nil }
        var target = primary
        var position = NSPoint(x: primary.minX + 24, y: primary.maxY - size.height - 24)
        if let point, point.x.isFinite, point.y.isFinite {
            let proposed = NSRect(origin: point, size: size)
            var maxArea = CGFloat.zero
            for screen in screens {
                let overlap = screen.intersection(proposed)
                guard !overlap.isNull, overlap.width * overlap.height > maxArea else { continue }
                maxArea = overlap.width * overlap.height
                position = point
                target = screen
            }
        }
        return NSPoint(x: max(target.minX, min(position.x, target.maxX - size.width)),
                       y: max(target.minY, min(position.y, target.maxY - size.height)))
    }
}

private final class DesktopPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

/// Treat the entire surface as one target. A drag never opens a window.
private final class DesktopAgendaHost: NSHostingView<DesktopAgendaCard> {
    var didMove: ((NSPoint) -> Void)?
    private var press: (mouse: NSPoint, origin: NSPoint)?
    private var dragged = false

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { super.hitTest(point) == nil ? nil : self }
    override var mouseDownCanMoveWindow: Bool { false }

    override func mouseDown(with event: NSEvent) {
        guard let window else { return }
        press = (NSEvent.mouseLocation, window.frame.origin)
        dragged = false
    }

    override func mouseDragged(with event: NSEvent) {
        guard let press else { return }
        let mouse = NSEvent.mouseLocation
        let dx = mouse.x - press.mouse.x, dy = mouse.y - press.mouse.y
        guard dragged || hypot(dx, dy) >= 4 else { return }
        dragged = true
        window?.setFrameOrigin(NSPoint(x: press.origin.x + dx, y: press.origin.y + dy))
    }

    override func mouseUp(with event: NSEvent) {
        guard press != nil, let window else { return }
        press = nil
        if dragged { didMove?(window.frame.origin) }
        else { rootView.session.open(.agenda) }
    }
}

@MainActor
struct DesktopAgendaSummary {
    struct Row: Equatable {
        let label: String
        let title: String
        let detail: String
    }

    let course: Row
    let booking: Row
    let needsSync: Bool

    init(courses: [AgendaEntry], orders: DataLoadState<[MyReservationItem]>,
         staleSources: Set<ReservationSystemKind>, mode: BackgroundMode, now: Date) {
        let calendar = CommunityScheduleClock.calendar
        let today = courses.filter { calendar.isDate($0.start, inSameDayAs: now) }
        if let next = today.filter({ $0.end > now }).min(by: { $0.start < $1.start }) {
            course = Row(label: (next.start <= now ? "正在上课" : "下一节课") + " · 今天共 \(today.count) 节",
                         title: next.title, detail: Self.detail(next.times, next.location))
        } else {
            let title = courses.isEmpty ? "尚未导入课表" : (today.isEmpty ? "今天没有课" : "今天的课已结束")
            course = Row(label: "今日课程", title: title, detail: today.isEmpty ? "" : "共 \(today.count) 节")
        }

        let paused = mode == .networkOnly
        let aged = orders.lastUpdatedAt.map { now.timeIntervalSince($0) > ReservationManager.defaultStaleAge } ?? false
        let incomplete: Bool
        switch orders {
        case .failed, .stale: incomplete = true
        default: incomplete = false
        }
        needsSync = paused || incomplete || aged || !staleSources.isEmpty
        if let next = MenuBarPopoverView.nextReservation(in: orders.payload ?? [], now: now) {
            let status = paused ? " · 同步暂停" : (needsSync ? " · 上次同步" : "")
            let time = CommunityScheduleClock.dateLabel(next.dateText, now: now) + "  " + next.timeRange
            booking = Row(label: "下一场预约" + status, title: next.title, detail: Self.detail(time, next.location))
        } else {
            let title: String
            if paused { title = "仅校园网，预约同步已暂停" }
            else if needsSync { title = "预约记录待更新" }
            else if orders.payload == nil { title = orders.isLoading ? "正在同步预约…" : "预约尚未同步" }
            else { title = "暂无即将开始的预约" }
            booking = Row(label: "下一场预约", title: title, detail: "")
        }
    }

    private static func detail(_ time: String, _ location: String) -> String {
        location.isEmpty ? time : time + " · " + location
    }
}

struct DesktopAgendaCard: View {
    let session: AssistantSession

    var body: some View {
        TimelineView(.everyMinute) { context in
            let now = context.date
            let manager = session.manager
            let data = DesktopAgendaSummary(courses: manager.agenda.courses, orders: manager.myReservationsState,
                                            staleSources: manager.staleReservationSources,
                                            mode: manager.settings.backgroundMode, now: now)
            let network = session.network
            let stale = network.snapshot.isStale(at: now)
            VStack(alignment: .leading, spacing: 9) {
                HStack(spacing: 6) {
                    Text(CommunityScheduleClock.dateLabel(CommunityScheduleClock.iso(now), now: now))
                        .font(.system(size: 16, weight: .bold))
                    Spacer()
                    Image(systemName: stale ? "wifi.exclamationmark" : "wifi")
                    Text(stale ? "网络状态已过期" : network.statusTitle).lineLimit(1)
                }
                .font(.system(size: 12, weight: .medium))
                row(data.course, icon: "book.closed.fill", color: .teal)
                Divider()
                row(data.booking, icon: "calendar", color: data.needsSync ? .orange : .blue)
            }
            .padding(.horizontal, 18)
            .frame(width: DesktopAgenda.size.width, height: DesktopAgenda.size.height)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 22))
            .overlay(RoundedRectangle(cornerRadius: 22).strokeBorder(.white.opacity(0.22)))
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.isButton)
            .accessibilityHint("打开日程")
            .accessibilityAction { session.open(.agenda) }
        }
    }

    private func row(_ item: DesktopAgendaSummary.Row, icon: String, color: Color) -> some View {
        HStack(spacing: 12) {
            Image(systemName: icon)
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(color)
                .frame(width: 34, height: 34)
                .background(color.opacity(0.12), in: RoundedRectangle(cornerRadius: 10))
            VStack(alignment: .leading, spacing: 2) {
                Text(item.label).font(.system(size: 12, weight: .medium)).foregroundStyle(SZUTheme.supportingText)
                Text(item.title).font(SZUTheme.itemTitle)
                if !item.detail.isEmpty {
                    Text(item.detail).font(SZUTheme.supporting).monospacedDigit().foregroundStyle(SZUTheme.supportingText)
                }
            }
            .lineLimit(1)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(height: 62)
    }
}
