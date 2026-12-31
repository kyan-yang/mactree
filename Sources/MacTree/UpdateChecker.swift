import AppKit
import Foundation

/// On-demand GitHub Releases update check (never runs automatically in the background).
enum UpdateChecker {
    private static let latestURL = URL(string: "https://api.github.com/repos/kyan-yang/mactree/releases/latest")!
    private static let releasesPage = URL(string: "https://github.com/kyan-yang/mactree/releases")!

    /// Parses a version string like "v1.2.3" or "1.2.3" into numeric components.
    static func parseVersion(_ raw: String) -> [Int]? {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.hasPrefix("v") || s.hasPrefix("V") { s.removeFirst() }
        if let dash = s.firstIndex(of: "-") { s = String(s[..<dash]) }
        let parts = s.split(separator: ".").map { Int($0) }
        guard !parts.isEmpty, parts.allSatisfy({ $0 != nil }) else { return nil }
        return parts.compactMap { $0 }
    }

    /// Returns true when `remote` is strictly newer than `current`.
    static func isNewer(_ remote: String, than current: String) -> Bool {
        guard let r = parseVersion(remote), let c = parseVersion(current) else { return false }
        let n = max(r.count, c.count)
        for i in 0..<n {
            let rv = i < r.count ? r[i] : 0
            let cv = i < c.count ? c[i] : 0
            if rv != cv { return rv > cv }
        }
        return false
    }

    private struct Release: Decodable {
        let tag_name: String
        let html_url: String
    }

    static func check(window: NSWindow?) {
        var req = URLRequest(url: latestURL, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 10)
        req.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        req.setValue("MacTree/\(AboutInfo.version)", forHTTPHeaderField: "User-Agent")

        URLSession.shared.dataTask(with: req) { data, response, error in
            DispatchQueue.main.async {
                let alert = NSAlert()
                alert.alertStyle = .informational

                if let error = error {
                    alert.messageText = "Could not check for updates"
                    alert.informativeText = error.localizedDescription
                    alert.addButton(withTitle: "Open Releases Page")
                    alert.addButton(withTitle: "Close")
                    present(alert, on: window) { resp in
                        if resp == .alertFirstButtonReturn { NSWorkspace.shared.open(releasesPage) }
                    }
                    return
                }

                let status = (response as? HTTPURLResponse)?.statusCode ?? 0
                guard status == 200, let data = data,
                      let release = try? JSONDecoder().decode(Release.self, from: data) else {
                    alert.messageText = "Could not check for updates"
                    alert.informativeText = status == 404
                        ? "No public releases were found yet on GitHub."
                        : "GitHub returned HTTP \(status). You can check the releases page directly."
                    alert.addButton(withTitle: "Open Releases Page")
                    alert.addButton(withTitle: "Close")
                    present(alert, on: window) { resp in
                        if resp == .alertFirstButtonReturn { NSWorkspace.shared.open(releasesPage) }
                    }
                    return
                }

                if isNewer(release.tag_name, than: AboutInfo.version) {
                    let targetURL = URL(string: release.html_url) ?? releasesPage
                    alert.messageText = "MacTree \(release.tag_name) is available"
                    alert.informativeText = "You are running v\(AboutInfo.version). View the release on GitHub or run `git pull && ./build.sh --install` in your local clone."
                    alert.addButton(withTitle: "View Release")
                    alert.addButton(withTitle: "Later")
                    present(alert, on: window) { resp in
                        if resp == .alertFirstButtonReturn { NSWorkspace.shared.open(targetURL) }
                    }
                } else {
                    alert.messageText = "MacTree is up to date"
                    alert.informativeText = "MacTree v\(AboutInfo.version) is the latest release."
                    alert.addButton(withTitle: "OK")
                    present(alert, on: window) { _ in }
                }
            }
        }.resume()
    }

    private static func present(_ alert: NSAlert, on window: NSWindow?, completion: @escaping (NSApplication.ModalResponse) -> Void) {
        if let w = window ?? NSApp.mainWindow ?? NSApp.windows.first(where: { $0.isVisible }) {
            alert.beginSheetModal(for: w, completionHandler: completion)
        } else {
            completion(alert.runModal())
        }
    }
}
