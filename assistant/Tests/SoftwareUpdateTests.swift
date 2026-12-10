import XCTest
@testable import SZUReservationAssistant

@MainActor
final class SoftwareUpdateTests: XCTestCase {
    func testBundledUpdatePolicyRequiresSignaturesAndDefaultsToManualInstallation() throws {
        let info = try XCTUnwrap(Bundle.main.infoDictionary)
        XCTAssertEqual(info["SUFeedURL"] as? String,
                       "https://github.com/lany50/AutoSZUWeb-macOS/releases/latest/download/appcast.xml")
        XCTAssertEqual(try XCTUnwrap(Data(base64Encoded: try XCTUnwrap(info["SUPublicEDKey"] as? String))).count, 32)
        XCTAssertEqual(info["SURequireSignedFeed"] as? Bool, true)
        XCTAssertEqual(info["SUVerifyUpdateBeforeExtraction"] as? Bool, true)
        XCTAssertEqual(info["SUSignedFeedFailureExpirationInterval"] as? Int, 0)
        XCTAssertEqual(info["SUEnableAutomaticChecks"] as? Bool, true)
        XCTAssertEqual(info["SUScheduledCheckInterval"] as? Int, 86400)
        XCTAssertEqual(info["SUAutomaticallyUpdate"] as? Bool, false)
    }

    func testIsolatedAppCannotStartOrChangeUserUpdatePreferences() {
        XCTAssertTrue(AppRuntime.isIsolated)
        let updates = SoftwareUpdates.shared
        updates.start()
        updates.setAutomaticChecks(true)
        updates.setAutomaticInstallation(true)
        updates.check()
        XCTAssertFalse(updates.canCheck)
        XCTAssertFalse(updates.automaticChecks)
        XCTAssertFalse(updates.automaticInstallation)
        XCTAssertNil(updates.availableVersion)
    }
}
