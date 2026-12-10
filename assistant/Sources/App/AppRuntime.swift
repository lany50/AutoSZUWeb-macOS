import Foundation

/// Tests and the local UI preview must leave the user's network and system settings alone.
enum AppRuntime {
    static let isIsolated: Bool = {
        let environment = ProcessInfo.processInfo.environment
        if environment["XCTestConfigurationFilePath"] != nil { return true }
        #if DEBUG
        return environment["SZU_PANEL_PREVIEW"] != nil
        #else
        return false
        #endif
    }()
}
