import AppKit

/// File-system actions used by context menus in every view (Open, Reveal in Finder, Terminal here,
/// Copy Path, Move to Trash, Rename, Get Info, Copy/Cut).
enum FileActions {
    static func open(_ node: FSNode) {
        guard !node.isSynthetic else { return }
        NSWorkspace.shared.open(URL(fileURLWithPath: node.path))
    }

    /// "Explore folder" — reveals the item in Finder (opens the folder itself for directories).
    static func revealInFinder(_ node: FSNode) {
        let path = node.path
        if node.isRealDirectory && !node.flags.contains(.package) {
            NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: path)
        } else {
            NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
        }
    }

    /// "Command prompt here" — opens Terminal in the item's folder.
    static func openTerminal(_ node: FSNode) {
        let dir = node.isRealDirectory ? node.path : node.parentPath
        let url = URL(fileURLWithPath: dir)
        let terminal = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.Terminal") ?? URL(fileURLWithPath: "/System/Applications/Utilities/Terminal.app")
        let config = NSWorkspace.OpenConfiguration()
        NSWorkspace.shared.open([url], withApplicationAt: terminal, configuration: config, completionHandler: nil)
    }

    static func copyPath(_ nodes: [FSNode]) {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(nodes.map { $0.path }.joined(separator: "\n"), forType: .string)
    }

    static func copyName(_ nodes: [FSNode]) {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(nodes.map { $0.name }.joined(separator: "\n"), forType: .string)
    }

    /// Ctrl+C in WizTree copies the files themselves (so they can be pasted in Explorer).
    static func copyFiles(_ nodes: [FSNode]) {
        let urls = nodes.filter { !$0.isSynthetic }.map { URL(fileURLWithPath: $0.path) as NSURL }
        guard !urls.isEmpty else { return }
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.writeObjects(urls)
    }

    /// Copies an indented "name  size" listing of the node and its children (Ctrl+Alt+C in WizTree ≥ 4.1).
    static func copyListing(_ node: FSNode, depth: Int = 2) {
        var lines: [String] = []
        func walk(_ n: FSNode, level: Int) {
            let indent = String(repeating: "    ", count: level)
            let sizes = n.isUnreadable ? "Unreadable\t—" : "\(Format.size(n.size))\t\(Format.size(n.allocated))"
            lines.append("\(indent)\(n.isRoot ? n.path : n.name)\t\(sizes)")
            if level < depth { for c in n.children.prefix(200) { walk(c, level: level + 1) } }
        }
        walk(node, level: 0)
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(lines.joined(separator: "\n"), forType: .string)
    }

    /// Moves the nodes to the Trash after confirmation, then updates the model.
    static func moveToTrash(_ nodes: [FSNode], window: NSWindow?) {
        let real = nodes.filter { !$0.isSynthetic && !$0.isRoot }
        guard !real.isEmpty else { return }
        let alert = NSAlert()
        alert.messageText = real.count == 1 ? "Move \"\(real[0].name)\" to the Trash?" : "Move \(real.count) items to the Trash?"
        let total = real.reduce(Int64(0)) { $0 + $1.allocated }
        let summary = real.contains(where: \.isUnreadable)
            ? "The selection includes unreadable folders. The total size is unknown."
            : "This moves \(Format.size(total)) to the Trash (space is freed when you empty the Trash)."
        alert.informativeText = summary + "\n" + real.prefix(5).map { $0.path }.joined(separator: "\n") + (real.count > 5 ? "\n…" : "")
        alert.alertStyle = .warning
        alert.addButton(withTitle: "Move to Trash")
        alert.addButton(withTitle: "Cancel")
        let perform = {
            var removed: [FSNode] = []
            var failed: [String] = []
            for n in real {
                do {
                    try FileManager.default.trashItem(at: URL(fileURLWithPath: n.path), resultingItemURL: nil)
                    removed.append(n)
                } catch {
                    failed.append("\(n.name): \(error.localizedDescription)")
                }
            }
            if !removed.isEmpty { AppModel.shared.nodesWereRemoved(removed) }
            if !failed.isEmpty {
                let a = NSAlert()
                a.messageText = "Some items could not be moved to the Trash"
                a.informativeText = failed.joined(separator: "\n")
                a.alertStyle = .warning
                if let w = window { a.beginSheetModal(for: w) } else { a.runModal() }
            }
        }
        if let w = window {
            alert.beginSheetModal(for: w) { resp in if resp == .alertFirstButtonReturn { perform() } }
        } else if alert.runModal() == .alertFirstButtonReturn {
            perform()
        }
    }

    /// Renames the node on disk. Returns the new node name on success.
    @discardableResult
    static func rename(_ node: FSNode, to newName: String, window: NSWindow?) -> Bool {
        guard !node.isSynthetic, !node.isRoot, !newName.isEmpty, !newName.contains("/") else { return false }
        let src = URL(fileURLWithPath: node.path)
        let dst = src.deletingLastPathComponent().appendingPathComponent(newName)
        do {
            try FileManager.default.moveItem(at: src, to: dst)
        } catch {
            let a = NSAlert(error: error)
            if let w = window { a.beginSheetModal(for: w) } else { a.runModal() }
            return false
        }
        // FSNode.name is immutable: replace the node in its parent.
        AppModel.shared.cancelCacheWrite()
        if let parent = node.parent {
            var newExt: Int32? = nil
            if node.kind == .file, let exts = AppModel.shared.scanResult?.extensions {
                let ext = FSNode.extensionForName(newName)
                newExt = exts.index(for: ext)
            }
            let replacement = parent.replaceChild(node, withName: newName, extIndex: newExt)
            FileGroupCache.shared.invalidate(parent)
            AppModel.shared.treeStructureDidChange()
            AppModel.shared.select(replacement, source: nil)
        }
        return true
    }

    /// "Properties" — shows the Finder Get Info window (falls back to an alert with the details).
    static func showProperties(_ node: FSNode, window: NSWindow?) {
        guard !node.isSynthetic else { return }
        let escaped = node.path.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
        let script = """
        tell application "Finder"
            activate
            open information window of (POSIX file "\(escaped)" as alias)
        end tell
        """
        var err: NSDictionary?
        if let s = NSAppleScript(source: script) {
            s.executeAndReturnError(&err)
        }
        if err != nil {
            let a = NSAlert()
            a.messageText = node.name
            a.informativeText = node.isUnreadable ? "\(node.path)\nUnreadable folder. Size and item counts are unknown." : """
            Path: \(node.path)
            Size: \(Format.size(node.size)) (\(Format.count(node.size)) bytes)
            Allocated: \(Format.size(node.allocated)) (\(Format.count(node.allocated)) bytes)
            Modified: \(Format.date(node.modified))
            Files: \(Format.count(node.fileCount))   Folders: \(Format.count(node.folderCount))
            Attributes: \(node.flags.attributeString)
            """
            if let w = window { a.beginSheetModal(for: w) } else { a.runModal() }
        }
    }

    /// Builds the standard WizTree item context menu. `target`/selectors live on the calling controller.
    static func contextMenu(for nodes: [FSNode], target: AnyObject, treemapZoom: Bool = true) -> NSMenu {
        let menu = NSMenu()
        guard let first = nodes.first else { return menu }
        func item(_ title: String, _ sel: Selector, key: String = "", mods: NSEvent.ModifierFlags = []) -> NSMenuItem {
            let it = NSMenuItem(title: title, action: sel, keyEquivalent: key)
            it.keyEquivalentModifierMask = mods
            it.target = target
            return it
        }
        let synthetic = first.isSynthetic
        if !synthetic {
            menu.addItem(item("Open", #selector(NodeActionResponder.wtOpen(_:))))
            menu.addItem(item(first.isRealDirectory ? "Reveal in Finder" : "Reveal in Finder (Explore folder)", #selector(NodeActionResponder.wtReveal(_:))))
            menu.addItem(item("Open Terminal Here", #selector(NodeActionResponder.wtTerminal(_:))))
            menu.addItem(.separator())
        }
        if treemapZoom && first.isDirectory {
            menu.addItem(item("Zoom in Treemap", #selector(NodeActionResponder.wtZoomIn(_:)), key: "\u{F70D}"))   // F10
            menu.addItem(item("Zoom out Treemap", #selector(NodeActionResponder.wtZoomOut(_:)), key: "\u{F70E}")) // F11
            menu.addItem(.separator())
        }
        if !synthetic {
            menu.addItem(item("Copy", #selector(NodeActionResponder.wtCopy(_:)), key: "c", mods: [.command]))
            menu.addItem(item("Copy Path", #selector(NodeActionResponder.wtCopyPath(_:)), key: "c", mods: [.command, .option]))
            menu.addItem(item("Copy Name", #selector(NodeActionResponder.wtCopyName(_:))))
            menu.addItem(item("Copy File/Folder Data to Clipboard", #selector(NodeActionResponder.wtCopyListing(_:))))
            menu.addItem(.separator())
            if !first.isRoot {
                menu.addItem(item("Rename…", #selector(NodeActionResponder.wtRename(_:)), key: "\u{F705}"))       // F2
                menu.addItem(item("Move to Trash", #selector(NodeActionResponder.wtDelete(_:)), key: "\u{8}", mods: [.command]))
                menu.addItem(.separator())
            }
        }
        menu.addItem(item("Expand All", #selector(NodeActionResponder.wtExpandAll(_:))))
        menu.addItem(item("Collapse All", #selector(NodeActionResponder.wtCollapseAll(_:))))
        menu.addItem(.separator())
        if !synthetic {
            menu.addItem(item("Properties (Get Info)", #selector(NodeActionResponder.wtProperties(_:))))
        }
        return menu
    }
}

/// Selectors implemented by controllers that host item context menus.
@objc protocol NodeActionResponder: AnyObject {
    @objc func wtOpen(_ sender: Any?)
    @objc func wtReveal(_ sender: Any?)
    @objc func wtTerminal(_ sender: Any?)
    @objc func wtZoomIn(_ sender: Any?)
    @objc func wtZoomOut(_ sender: Any?)
    @objc func wtCopy(_ sender: Any?)
    @objc func wtCopyPath(_ sender: Any?)
    @objc func wtCopyName(_ sender: Any?)
    @objc func wtCopyListing(_ sender: Any?)
    @objc func wtRename(_ sender: Any?)
    @objc func wtDelete(_ sender: Any?)
    @objc func wtExpandAll(_ sender: Any?)
    @objc func wtCollapseAll(_ sender: Any?)
    @objc func wtProperties(_ sender: Any?)
}
