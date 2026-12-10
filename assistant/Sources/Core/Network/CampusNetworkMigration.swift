import AppKit
import Darwin
import Foundation

enum CampusNetworkOwnership: Equatable {
    case unconfigured, offerExisting, managed
    case conflict(String)
}

/// Detects existing ownership without decrypting data, signaling a process, loading a job or changing a lock file.
enum CampusNetworkMigration {
    static let legacyID = "com.autoszuweb.AutoSZUWeb"
    enum LockStatus { case free, held, unreadable }

    static func decision(legacyAppRunning: Bool, legacyJob: Bool, lock: LockStatus, hasConfiguration: Bool,
                         previouslyEmbedded: Bool, optedIn: Bool?) -> CampusNetworkOwnership {
        if legacyAppRunning || legacyJob {
            return .conflict("旧版 AutoSZUWeb 正在运行或仍有登录项。请先关闭旧版自启并退出旧版，再点「重新检查」。")
        }
        guard lock == .free else {
            return .conflict(lock == .held ? "校园网服务正由另一个进程管理。请先退出原应用，再点「重新检查」。"
                                      : "无法确认校园网实例锁的状态。请检查旧版是否已退出和数据目录的权限，再重新检查。")
        }
        guard hasConfiguration else { return .unconfigured }
        return (optedIn ?? previouslyEmbedded) ? .managed : .offerExisting
    }

    static func lockStatus(at url: URL) -> LockStatus {
        let fd = Darwin.open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return errno == ENOENT ? .free : .unreadable }
        defer { Darwin.close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG,
              info.st_uid == geteuid(), info.st_nlink == 1 else { return .unreadable }
        // The resident takes an exclusive flock. A shared probe neither writes nor creates anything.
        if flock(fd, LOCK_SH | LOCK_NB) == 0 { _ = flock(fd, LOCK_UN); return .free }
        return (errno == EWOULDBLOCK || errno == EAGAIN) ? .held : .unreadable
    }

    /// A disabled plist may still have a loaded job until logout. 'print' only inspects the user's domain.
    static func hasLoadedJob() async -> Bool {
        await Task.detached(priority: .utility) {
            let task = Process()
            task.executableURL = URL(fileURLWithPath: "/bin/launchctl")
            task.arguments = ["print", "gui/\(getuid())/\(legacyID)"]
            task.standardOutput = FileHandle.nullDevice
            task.standardError = FileHandle.nullDevice
            do { try task.run(); task.waitUntilExit() } catch { return true }
            // Darwin's launchctl uses ESRCH/ENOENT or its service-not-found status 113.
            // Unexpected failures leave ownership unresolved and must not enable the resident.
            return ![Int32(ESRCH), Int32(ENOENT), 113].contains(task.terminationStatus)
        }.value
    }

    @MainActor static func oldUIRunning() -> Bool {
        NSRunningApplication.runningApplications(withBundleIdentifier: legacyID).contains { !$0.isTerminated }
    }
}
