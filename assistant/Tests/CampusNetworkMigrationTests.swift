import Darwin
import XCTest
@testable import SZUReservationAssistant

final class CampusNetworkMigrationTests: XCTestCase {
    func testNewInstallAndUnmanagedLegacyConfigRemainIdleUntilConsent() {
        func state(_ configured: Bool, _ embedded: Bool, _ optIn: Bool?) -> CampusNetworkOwnership {
            CampusNetworkMigration.decision(legacyAppRunning: false, legacyJob: false, lock: .free,
                hasConfiguration: configured, previouslyEmbedded: embedded, optedIn: optIn)
        }
        XCTAssertEqual(state(false, false, nil), .unconfigured)
        XCTAssertEqual(state(false, true, true), .unconfigured)
        XCTAssertEqual(state(true, false, nil), .offerExisting)
        XCTAssertEqual(state(true, true, nil), .managed)
        XCTAssertEqual(state(true, true, false), .offerExisting)
        XCTAssertEqual(state(true, false, true), .managed)
    }

    func testConsentNeverOverridesOldServiceOrUnknownLock() {
        for (running, loaded, lock) in [(true, false, CampusNetworkMigration.LockStatus.free),
            (false, true, .free), (false, false, .held), (false, false, .unreadable)] {
            let mode = CampusNetworkMigration.decision(legacyAppRunning: running, legacyJob: loaded, lock: lock,
                hasConfiguration: true, previouslyEmbedded: true, optedIn: true)
            guard case .conflict = mode else { return XCTFail("A conflict cannot enable hosting") }
        }
    }

    func testLockProbeNeverCreatesOrChangesFilesAndIgnoresAnOldPID() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let lockURL = folder.appendingPathComponent("fixture.lock")
        XCTAssertEqual(CampusNetworkMigration.lockStatus(at: lockURL), .free)
        XCTAssertFalse(FileManager.default.fileExists(atPath: lockURL.path))
        let original = Data("12345\n".utf8)
        try original.write(to: lockURL)
        let fd = Darwin.open(lockURL.path, O_RDWR | O_CLOEXEC)
        XCTAssertGreaterThanOrEqual(fd, 0)
        defer { Darwin.close(fd) }
        XCTAssertEqual(flock(fd, LOCK_EX | LOCK_NB), 0)
        XCTAssertEqual(CampusNetworkMigration.lockStatus(at: lockURL), .held)
        XCTAssertEqual(flock(fd, LOCK_UN), 0)
        XCTAssertEqual(CampusNetworkMigration.lockStatus(at: lockURL), .free)
        XCTAssertEqual(try Data(contentsOf: lockURL), original)
        let link = folder.appendingPathComponent("symlink.lock")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: lockURL)
        XCTAssertEqual(CampusNetworkMigration.lockStatus(at: link), .unreadable)
        XCTAssertEqual(CampusNetworkMigration.lockStatus(at: folder), .unreadable)
    }

    func testUpdatingOnlyLibrariesAndRejectingBrokenPackagePreservesExistingHelper() throws {
        let fm = FileManager.default
        let directory = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: directory) }
        let libs = directory.appendingPathComponent("fixture-libs"), exe = directory.appendingPathComponent("fixture-bin")
        let target = directory.appendingPathComponent("fixture-install")
        try fm.createDirectory(at: libs, withIntermediateDirectories: true)
        try Data("executable-fixture".utf8).write(to: exe)
        for name in ["libcurl.4.dylib", "libssl.3.dylib", "libcrypto.3.dylib"] {
            try Data("first".utf8).write(to: libs.appendingPathComponent(name))
        }
        try EmbeddedEngineInstaller.install(binary: exe, frameworks: libs, into: target)
        let revision = target.appendingPathComponent(".installed-revision"), initial = try Data(contentsOf: revision)
        let curl = libs.appendingPathComponent("libcurl.4.dylib")
        try Data("updated".utf8).write(to: curl)
        try EmbeddedEngineInstaller.install(binary: exe, frameworks: libs, into: target)
        XCTAssertNotEqual(try Data(contentsOf: revision), initial)
        try fm.removeItem(at: curl)
        XCTAssertThrowsError(try EmbeddedEngineInstaller.install(binary: exe, frameworks: libs, into: target))
        XCTAssertEqual(try Data(contentsOf: target.appendingPathComponent("Contents/Frameworks/libcurl.4.dylib")), Data("updated".utf8))
        XCTAssertTrue(fm.isExecutableFile(atPath: target.appendingPathComponent("Contents/MacOS/AutoSZUWeb").path))
    }

    func testUntrustedHeartbeatPIDIsNeverAProcessHandle() {
        XCTAssertNil(CampusNetworkSnapshot(json: ["pid": Int.max]).pid)
        XCTAssertNil(CampusNetworkSnapshot(json: ["pid": -1]).pid)
    }
}
