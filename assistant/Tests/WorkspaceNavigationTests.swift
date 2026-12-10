import AppKit
import XCTest
@testable import SZUReservationAssistant

@MainActor
final class WorkspaceNavigationTests: XCTestCase {
    func testWorkspaceReusesWindowRestoresTabAndAllowsRealResizing() throws {
        // The test host supplies mock providers plus disposable defaults, credentials and cache.
        let session = try XCTUnwrap(SZUAppDelegate.session)
        XCTAssertTrue(AppRuntime.isIsolated)
        let window = PinnedWindowController.shared.present(session: session, show: false)
        defer { window.close() }
        let split = try XCTUnwrap(window.contentViewController as? NSSplitViewController)
        XCTAssertEqual(split.splitViewItems.count, 2)
        let originalSize = window.frame
        defer { window.setFrame(originalSize, display: false) }
        window.setContentSize(NSSize(width: 610, height: 650))
        split.view.layoutSubtreeIfNeeded()
        let compact = split.splitViewItems[1].viewController.view.bounds.width
        window.setContentSize(NSSize(width: 1080, height: 650))
        split.view.layoutSubtreeIfNeeded()
        XCTAssertGreaterThan(split.splitViewItems[1].viewController.view.bounds.width - compact, 280)

        // Spell out the existing shortcuts so reordering the sidebar cannot silently reassign them.
        let destinations: [MenuBarTab] = [.library, .sports, .myReservations, .campusNetwork, .communitySpaces]
        for (index, tab) in destinations.enumerated() {
            let key = String(index + 1)
            let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command,
                timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: key,
                charactersIgnoringModifiers: key, isARepeat: false, keyCode: 0))
            XCTAssertTrue(window.performKeyEquivalent(with: event))
            XCTAssertEqual(session.tab, tab)
        }
        window.close()
        let reopened = PinnedWindowController.shared.present(session: session, show: false)
        XCTAssertTrue(reopened === window)
        XCTAssertEqual(reopened.title, "学生社区空间")
        let nextSession = AssistantSession(manager: session.manager, defaults: session.defaults, network: session.network)
        XCTAssertEqual(nextSession.tab, .communitySpaces)
    }
}
