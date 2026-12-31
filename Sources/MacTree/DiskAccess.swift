import Foundation

enum DiskAccess {
    static let settingsURL = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles")!
    static let settingsPath = "System Settings › Privacy & Security › Full Disk Access"
    private static let pendingKey = "mactree.pendingAccessTarget"
    private static let suppressKey = "mactree.suppressFullDiskAccessAlert"

    // macOS has no general Full Disk Access status API. Only use this hint to
    // choose the initial action, never to label a scan or decide it succeeded.
    enum Hint {
        case restricted, readable, unknown
    }

    static func hint() -> Hint {
        let environment = ProcessInfo.processInfo.environment
        if environment["MACTREE_DEBUG_NO_FDA"] == "1" { return .restricted }
        let library = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library")
        var result = Hint.unknown
        for name in ["Mail", "Messages"] {
            let path = library.appendingPathComponent(name, isDirectory: true).path
            if let directory = opendir(path) {
                closedir(directory)
                result = .readable
            } else if errno == EPERM || errno == EACCES {
                return .restricted
            }
        }
        return result
    }

    static func shouldSuggestSetup(for path: String, defaults: UserDefaults = .standard) -> Bool {
        path == "/" && !defaults.bool(forKey: suppressKey) && hint() != .readable
    }

    static func rememberTarget(_ path: String, defaults: UserDefaults = .standard) {
        defaults.set(path, forKey: pendingKey)
    }

    static func takeTarget(defaults: UserDefaults = .standard) -> String? {
        let path = defaults.string(forKey: pendingKey)
        if path != nil { defaults.removeObject(forKey: pendingKey) }
        return path
    }
}
