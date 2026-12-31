import AppKit
import QuartzCore

/// Application entry point: builds the menu bar and the main window.
final class AppDelegate: NSObject, NSApplicationDelegate {
    /// MACTREE_HEADLESS=1: no Dock icon, no activation, window parked off-screen (automated UI checks).
    static let headless = ProcessInfo.processInfo.environment["MACTREE_HEADLESS"] == "1"
    static let background = ProcessInfo.processInfo.environment["MACTREE_BACKGROUND"] == "1"
    private var controller: NSWindowController?
    private var mainWindowController: MainWindowController? { controller as? MainWindowController }
    private var launchFolder: String?

    func applicationWillFinishLaunching(_ notification: Notification) {
        installExitTracing()
        MenuBuilder.installSetupMenu()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        if AppDelegate.headless || AppDelegate.background || ProcessInfo.processInfo.environment["MACTREE_ENABLE_DEBUG_HOOKS"] == "1" {
            installScreenshotHook()
        }
        let argument = CommandLine.arguments.dropFirst().first
        if launchFolder == nil, let argument, !argument.isEmpty, !argument.hasPrefix("-") {
            launchFolder = URL(fileURLWithPath: argument).standardizedFileURL.path
        }
        updateAccess()
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        guard controller != nil else { return }
        FullDiskAccessPanel.dismiss()
        updateAccess()
    }

    @discardableResult
    private func updateAccess() -> Bool {
        let access = DiskAccess.current()
        if access != .granted {
            launchFolder = nil
            if let setup = controller as? DiskAccessWindowController {
                setup.update(access)
                return false
            }
            let previous = mainWindowController
            if let window = previous?.window, let sheet = window.attachedSheet {
                window.endSheet(sheet, returnCode: .cancel)
            }
            previous?.window?.orderOut(nil)
            MenuBuilder.installSetupMenu()
            present(DiskAccessWindowController(access: access))
            previous?.close()
            previous?.model.suspendForDiskAccess()
            return false
        }

        if mainWindowController != nil { return true }
        let setup = controller as? DiskAccessWindowController
        FullDiskAccessPanel.dismiss()
        NSApp.appearance = AppModel.shared.options.colorTheme.appearance
        MenuBuilder.installMainMenu()
        let main = MainWindowController()
        main.model.requireDiskAccess = { [weak self] in self?.updateAccess() == true }
        present(main)
        setup?.close()
        if let folder = launchFolder {
            launchFolder = nil
            main.model.startScan(path: folder)
        } else if setup == nil && ProcessInfo.processInfo.environment["MACTREE_NO_RESTORE"] == nil {
            main.model.restoreLastScan()
        }
        return true
    }

    private func present(_ next: NSWindowController) {
        controller = next
        guard let window = next.window else { return }
        if Self.headless {
            window.setFrameOrigin(NSPoint(x: -30000, y: -30000))
        } else if Self.background {
            window.center()
        }
        next.showWindow(nil)
        if Self.background {
            window.orderBack(nil)
            fputs("MT-WINID: \(window.windowNumber)\n", stderr)
            fflush(stderr)
        } else if !Self.headless {
            window.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        if ProcessInfo.processInfo.environment["MACTREE_TRACE_EXIT"] != nil {
            let wins = NSApp.windows.map { "\(type(of: $0)) '\($0.title)' visible=\($0.isVisible) frame=\($0.frame)" }.joined(separator: " | ")
            fputs("MT: last window closed; windows: \(wins); main=\(String(describing: mainWindowController?.window))\n", stderr)
        }
        return true
    }

    private var traceObservers: [NSObjectProtocol] = []
    private func installExitTracing() {
        guard ProcessInfo.processInfo.environment["MACTREE_TRACE_EXIT"] != nil else { return }
        let nc = NotificationCenter.default
        for name in [NSWindow.willCloseNotification, NSWindow.didResignKeyNotification, NSWindow.didBecomeKeyNotification, NSWindow.didResignMainNotification] {
            traceObservers.append(nc.addObserver(forName: name, object: nil, queue: .main) { n in
                let w = n.object as? NSWindow
                fputs("MT: \(name.rawValue) \(w.map { "\(type(of: $0)) '\($0.title)' visible=\($0.isVisible)" } ?? "nil")\n", stderr)
                if name == NSWindow.willCloseNotification, w is MacTreeWindow {
                    fputs(Thread.callStackSymbols.joined(separator: "\n") + "\n", stderr)
                }
            })
        }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if ProcessInfo.processInfo.environment["MACTREE_TRACE_EXIT"] != nil {
            fputs("MT: applicationShouldTerminate\n" + Thread.callStackSymbols.joined(separator: "\n") + "\n", stderr)
        }
        return .terminateNow
    }

    /// Clicking the Dock icon with no window open re-shows the main window.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        updateAccess()
        if !flag || controller is DiskAccessWindowController { controller?.showWindow(nil) }
        return true
    }

    // Debug helper: `kill -USR1 <pid>` writes a PNG of the main window to $MACTREE_SHOT_PATH
    // (default /tmp/mactree-shot.png). Used for automated UI verification without screen-recording permission.
    private var signalSource: DispatchSourceSignal?
    func installScreenshotHook() {
        signal(SIGUSR1, SIG_IGN)
        let src = DispatchSource.makeSignalSource(signal: SIGUSR1, queue: .main)
        src.setEventHandler { [weak self] in self?.captureWindow() }
        src.resume()
        signalSource = src
        // SIGUSR2: run a scripted UI action for automated checks, e.g. MACTREE_DEBUG_ACTION_FILE
        signal(SIGUSR2, SIG_IGN)
        let src2 = DispatchSource.makeSignalSource(signal: SIGUSR2, queue: .main)
        src2.setEventHandler { [weak self] in self?.runDebugAction() }
        src2.resume()
        signalSource2 = src2
    }
    private var signalSource2: DispatchSourceSignal?

    func captureWindow() {
        guard let window = controller?.window, let view = window.contentView else { return }
        let path = ProcessInfo.processInfo.environment["MACTREE_SHOT_PATH"] ?? "/tmp/mactree-shot.png"
        view.wantsLayer = true
        view.layoutSubtreeIfNeeded()
        view.displayIfNeeded()
        CATransaction.flush()
        let scale = max(window.backingScaleFactor, 2.0)
        let w = Int(round(view.bounds.width * scale))
        let h = Int(round(view.bounds.height * scale))
        guard w > 0, h > 0,
              let rep = NSBitmapImageRep(
                  bitmapDataPlanes: nil, pixelsWide: w, pixelsHigh: h,
                  bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                  colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
              ),
              let ctx = NSGraphicsContext(bitmapImageRep: rep) else { return }
        let prev = NSGraphicsContext.current
        NSGraphicsContext.current = ctx
        let cg = ctx.cgContext
        cg.scaleBy(x: scale, y: scale)
        window.effectiveAppearance.performAsCurrentDrawingAppearance {
            if let layer = view.layer {
                layer.render(in: cg)
            } else {
                view.cacheDisplay(in: view.bounds, to: rep)
            }
        }
        NSGraphicsContext.current = prev
        if let data = rep.representation(using: NSBitmapImageRep.FileType.png, properties: [:]) {
            try? data.write(to: URL(fileURLWithPath: path))
        }
    }

    /// Debug actions (read from the file $MACTREE_DEBUG_ACTION_FILE, one action per line, consumed on SIGUSR2).
    private func runDebugAction() {
        guard let file = ProcessInfo.processInfo.environment["MACTREE_DEBUG_ACTION_FILE"],
              let text = try? String(contentsOfFile: file, encoding: .utf8) else { return }
        try? FileManager.default.removeItem(atPath: file)
        guard let mainWindowController, DiskAccess.current() == .granted else {
            fputs("MT-STATUS: Full Disk Access required\n", stderr)
            return
        }
        let model = mainWindowController.model
        for raw in text.split(separator: "\n") {
            let parts = raw.split(separator: ":", maxSplits: 1).map(String.init)
            let cmd = parts[0], arg = parts.count > 1 ? parts[1] : ""
            var o = model.options
            switch cmd {
            case "theme": o.colorTheme = arg == "dark" ? .dark : arg == "light" ? .light : .system; model.options = o
            case "tab": model.activeTab = MainTab(rawValue: Int(arg) ?? 0) ?? .treeView
            case "filterbar": model.filterBarVisible = arg != "0"
            case "filter": var f = model.filter; f.include = arg; model.filter = f
            case "filetypes": o.showFileTypes = arg != "0"; model.options = o
            case "treemap": o.showTreemap = arg != "0"; model.options = o
            case "font": o.fontSize = CGFloat(Double(arg) ?? 12); model.options = o
            case "menu": // send a menu action by title, e.g. menu:Expand All
                if let item = findMenuItem(titled: arg, in: NSApp.mainMenu), let sel = item.action {
                    // headless windows are never key, so resolve nil targets along our own responder chain
                    let wc = mainWindowController
                    let candidates: [AnyObject?] = [item.target, wc.treeViewController, wc, NSApp.delegate]
                    if let target = candidates.compactMap({ $0 }).first(where: { $0.responds(to: sel) }) {
                        _ = target.perform(sel, with: item)
                    } else {
                        NSApp.sendAction(sel, to: item.target, from: item)
                    }
                }
            case "key": // press a key equivalent, e.g. key:cmd+1
                sendKey(arg)
            case "scan": model.startScan(path: arg)
            case "rescan": model.rescan(full: arg == "full")
            case "expand", "select": // expand:/Applications/Xcode.app  select:/Applications/Xcode.app
                if let root = model.root, let node = root.node(atPath: arg) {
                    mainWindowController.treeViewController.reveal(node, select: true)
                    if cmd == "expand" { mainWindowController.treeViewController.outlineView.expandItem(node) }
                    model.select(node, source: nil)
                }
            case "zoom": if let root = model.root, let node = root.node(atPath: arg) { model.zoomTreemap(to: node) }
            case "selecttype": // selecttype:.dylib  (blank = no extension, "-" = clear)
                if arg == "-" { model.selectFileType(-1) }
                else if let s = model.fileTypeStats.first(where: { $0.ext == arg }) {
                    model.selectFileType(s.extIndex)
                    let t = mainWindowController.fileTypesViewController.tableView
                    if let row = (0..<t.numberOfRows).first(where: { _ in false }) { t.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false) }
                }
            case "sort": // sort:tree|files|types:<key>:asc|desc
                let p = arg.split(separator: ":").map(String.init)
                if p.count == 3 {
                    let wc = mainWindowController
                    let table: NSTableView = p[0] == "tree" ? wc.treeViewController.outlineView : (p[0] == "files" ? wc.fileViewController.tableView : wc.fileTypesViewController.tableView)
                    table.sortDescriptors = [NSSortDescriptor(key: p[1], ascending: p[2] == "asc")]
                }
            case "export": if let root = model.root { CSVExport.exportTree(root: root, to: URL(fileURLWithPath: arg), window: nil) }
            case "exporttypes": CSVExport.exportFileTypes(model.fileTypeStats, to: URL(fileURLWithPath: arg), window: nil)
            case "exportmap": if let data = mainWindowController.treemapView.exportPNG(size: NSSize(width: 1600, height: 900)) { try? data.write(to: URL(fileURLWithPath: arg)) }
            case "import": CSVExport.importCSV(from: URL(fileURLWithPath: arg), window: nil)
            case "status": fputs("MT-STATUS: \(model.scanStatusText) | sel=\(model.selectedNode?.path ?? "-") | tab=\(model.activeTab) | zoom=\(model.treemapZoomRoot?.path ?? "-") | files=\(model.root?.fileCount ?? 0) | folders=\(model.root?.folderCount ?? 0) | alloc=\(model.root?.allocated ?? 0) | inc=\(model.scanResult.map { $0.isIncremental ? "\($0.rescannedFolders)" : "full" } ?? "-") | changes=\(model.changeTracker?.changeCount ?? -1) | marks=\(model.changeMarker?.markedCount ?? -1) | markbusy=\(model.changeMarker?.isBusy ?? false) | markinvalid=\(model.changeMarker?.invalidationReason ?? "-")\n", stderr)
            case "eventid": fputs("MT-EVENTID: \(FSEventsGetCurrentEventId())\n", stderr)
            case "marksince": model.startChangeMarker(sinceEventId: UInt64(arg))   // replay the journal from an event id (what a restored scan does)
            case "restore": fputs("MT-RESTORE: \(model.restoreLastScan())\n", stderr)   // load the last scan from the cache without rescanning
            case "marks": // list the marked nodes: D = deleted, C = changed
                var lines: [String] = []
                model.root?.forEachNode { n in
                    let m = n.flags.intersection(NodeFlags.changeMarks)
                    if !m.isEmpty { lines.append("\(m.contains(.deleted) ? "D" : "C") \(n.path)") }
                }
                fputs("MT-MARKS: \(lines.sorted().joined(separator: " ; "))\n", stderr)
            case "hover": if let root = model.root, let node = root.node(atPath: arg) { model.setHovered(node) }
            case "widen": // resize a File Types column to force a column autosave
                mainWindowController.fileTypesViewController.tableView.tableColumns[2].width = CGFloat(Double(arg) ?? 101)
            case "dump":
                let wc = mainWindowController
                let tables: [(String, NSTableView)] = [("tree", wc.treeViewController.outlineView), ("files", wc.fileViewController.tableView), ("types", wc.fileTypesViewController.tableView)]
                for (name, t) in tables {
                    var line = "\(name): frame=\(t.frame) hidden=\(t.isHiddenOrHasHiddenAncestor) rows=\(t.numberOfRows) header=\(String(describing: t.headerView?.frame)) scroll=\(String(describing: t.enclosingScrollView?.frame)) clip=\(String(describing: t.enclosingScrollView?.contentView.bounds))\n"
                    for c in t.tableColumns { line += "   \(c.identifier.rawValue) w=\(c.width) hidden=\(c.isHidden)\n" }
                    FileHandle.standardError.write(line.data(using: .utf8)!)
                }
            default: break
            }
        }
    }

    private func findMenuItem(titled title: String, in menu: NSMenu?) -> NSMenuItem? {
        guard let menu = menu else { return nil }
        for it in menu.items {
            if it.title == title && !it.isHidden { return it }
            if let found = findMenuItem(titled: title, in: it.submenu) { return found }
        }
        return nil
    }

    private func sendKey(_ spec: String) {
        var mods: NSEvent.ModifierFlags = []
        var key = ""
        for p in spec.split(separator: "+").map(String.init) {
            switch p.lowercased() {
            case "cmd": mods.insert(.command)
            case "shift": mods.insert(.shift)
            case "ctrl": mods.insert(.control)
            case "alt", "opt": mods.insert(.option)
            case "f2": key = MenuBuilder.F2
            case "f3": key = MenuBuilder.F3
            case "f4": key = MenuBuilder.F4
            case "f5": key = MenuBuilder.F5
            case "f6": key = MenuBuilder.F6
            case "f7": key = MenuBuilder.F7
            case "f8": key = MenuBuilder.F8
            case "f9": key = MenuBuilder.F9
            case "f10": key = MenuBuilder.F10
            case "f11": key = MenuBuilder.F11
            case "up": key = MenuBuilder.upArrow
            case "down": key = MenuBuilder.downArrow
            case "return": key = "\r"
            default: key = p
            }
        }
        guard let window = mainWindowController?.window,
              let ev = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: mods, timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: key, charactersIgnoringModifiers: key, isARepeat: false, keyCode: key == "\r" ? 36 : 0) else { return }
        if !window.performKeyEquivalent(with: ev) && !(NSApp.mainMenu?.performKeyEquivalent(with: ev) ?? false) {
            window.sendEvent(ev)
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        FullDiskAccessPanel.dismiss()
        mainWindowController?.model.cancelScan()
        mainWindowController?.saveWindowState()
    }

    func application(_ sender: NSApplication, openFile filename: String) -> Bool {
        openFolder([filename])
    }

    func application(_ sender: NSApplication, openFiles filenames: [String]) {
        sender.reply(toOpenOrPrint: openFolder(filenames) ? .success : .cancel)
    }

    private func openFolder(_ filenames: [String]) -> Bool {
        guard DiskAccess.current() == .granted else {
            if controller != nil {
                updateAccess()
                controller?.showWindow(nil)
            }
            return false
        }
        guard let path = filenames.first(where: { path in
            var directory: ObjCBool = false
            return FileManager.default.fileExists(atPath: path, isDirectory: &directory) && directory.boolValue
        }) else { return false }
        if controller == nil {
            launchFolder = path
        } else {
            updateAccess()
            mainWindowController?.model.startScan(path: path)
        }
        return true
    }
}
let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy((AppDelegate.headless || AppDelegate.background) ? .accessory : .regular)
app.run()
