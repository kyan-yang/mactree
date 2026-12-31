import Foundation

enum DiskAccess {
    case granted, required, unverified

    static let settingsURL = URL(string: "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?Privacy_AllFiles")!

    static var supportsDrag: Bool {
        !ProcessInfo.processInfo.isOperatingSystemAtLeast(.init(majorVersion: 27, minorVersion: 3, patchVersion: 0))
    }

    // macOS has no general Full Disk Access status API. Test effective access
    // without reading any file contents.
    static func current() -> Self {
        if ProcessInfo.processInfo.environment["MACTREE_DEBUG_NO_FDA"] == "1" { return .required }
        return check(macOSMajor: ProcessInfo.processInfo.operatingSystemVersion.majorVersion) { path in
            let fd = open(path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
            guard fd >= 0 else { return errno }
            close(fd)
            return 0
        }
    }

    static func check(macOSMajor: Int, openError: (String) -> Int32) -> Self {
        let system = "/Library/Application Support/com.apple.TCC/TCC.db"
        // macOS 27 removed direct access to the per-user database (Apple 90775556).
        let paths = macOSMajor >= 27 ? [system] : [system, NSHomeDirectory() + system]
        var result = Self.unverified
        for path in paths {
            switch openError(path) {
            case 0: result = .granted
            case EPERM: return .required
            case ENOENT, ENOTDIR, EACCES: continue
            default: return .unverified
            }
        }
        return result
    }
}
