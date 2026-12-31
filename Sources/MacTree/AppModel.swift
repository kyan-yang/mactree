import AppKit
import CoreServices

extension Notification.Name {
    static let scanDidStart = Notification.Name("mactree.scanDidStart")
    static let scanProgress = Notification.Name("mactree.scanProgress")
    static let scanDidFinish = Notification.Name("mactree.scanDidFinish")
    static let selectionDidChange = Notification.Name("mactree.selectionDidChange")
    static let hoverDidChange = Notification.Name("mactree.hoverDidChange")
    static let optionsDidChange = Notification.Name("mactree.optionsDidChange")
    static let treemapZoomDidChange = Notification.Name("mactree.treemapZoomDidChange")
    static let filterDidChange = Notification.Name("mactree.filterDidChange")
    static let fileTypeSelectionDidChange = Notification.Name("mactree.fileTypeSelectionDidChange")
    static let treeDidChange = Notification.Name("mactree.treeDidChange")   // nodes removed / renamed
    static let activeTabDidChange = Notification.Name("mactree.activeTabDidChange")
    static let changeMarksDidChange = Notification.Name("mactree.changeMarksDidChange")   // deleted / changed marks added or removed
}

/// User options (Options menu + Tweaks). Persisted in UserDefaults.
struct Options {
    var showFreeSpaceOnTree = true
    var showFreeSpaceOnTreemap = false
    var showAllocatedColumn = true
    var showTreemap = true
    var showFileTypes = true
    var showNamesInTreemap = true
    var colorTheme: ColorTheme = .system
    // Tweaks
    var openFileOnDoubleClick = true
    var gridHorizontalLines = true
    var alternateRowColors = false
    var gradientTreemap = true
    var decimalPlaces = 1
    var fileGroupMinSize = 3
    var showMaxModifiedDate = true
    var enableRename = true
    var deleteToTrash = true
    var fontSize: CGFloat = 12
    /// Keep the scanned tree on disk so that the next launch loads it and only re-reads what changed since.
    var useScanCache = true

    static let defaultsKey = "mactree.options"

    static func load() -> Options {
        var o = Options()
        let d = UserDefaults.standard
        guard let dict = d.dictionary(forKey: defaultsKey) else { return o }
        func b(_ k: String, _ v: inout Bool) { if let x = dict[k] as? Bool { v = x } }
        func i(_ k: String, _ v: inout Int) { if let x = dict[k] as? Int { v = x } }
        b("showFreeSpaceOnTree", &o.showFreeSpaceOnTree)
        b("showFreeSpaceOnTreemap", &o.showFreeSpaceOnTreemap)
        b("showAllocatedColumn", &o.showAllocatedColumn)
        b("showTreemap", &o.showTreemap)
        b("showFileTypes", &o.showFileTypes)
        b("showNamesInTreemap", &o.showNamesInTreemap)
        b("openFileOnDoubleClick", &o.openFileOnDoubleClick)
        b("gridHorizontalLines", &o.gridHorizontalLines)
        b("alternateRowColors", &o.alternateRowColors)
        b("gradientTreemap", &o.gradientTreemap)
        b("showMaxModifiedDate", &o.showMaxModifiedDate)
        b("enableRename", &o.enableRename)
        b("deleteToTrash", &o.deleteToTrash)
        b("useScanCache", &o.useScanCache)
        i("decimalPlaces", &o.decimalPlaces)
        i("fileGroupMinSize", &o.fileGroupMinSize)
        var theme = 0; i("colorTheme", &theme); o.colorTheme = ColorTheme(rawValue: theme) ?? .system
        if let f = dict["fontSize"] as? Double { o.fontSize = CGFloat(f) }
        return o
    }

    func save() {
        let dict: [String: Any] = [
            "showFreeSpaceOnTree": showFreeSpaceOnTree, "showFreeSpaceOnTreemap": showFreeSpaceOnTreemap,
            "showAllocatedColumn": showAllocatedColumn, "showTreemap": showTreemap, "showFileTypes": showFileTypes,
            "showNamesInTreemap": showNamesInTreemap, "openFileOnDoubleClick": openFileOnDoubleClick,
            "gridHorizontalLines": gridHorizontalLines, "alternateRowColors": alternateRowColors,
            "gradientTreemap": gradientTreemap, "showMaxModifiedDate": showMaxModifiedDate, "enableRename": enableRename,
            "deleteToTrash": deleteToTrash, "decimalPlaces": decimalPlaces, "fileGroupMinSize": fileGroupMinSize,
            "colorTheme": colorTheme.rawValue, "fontSize": Double(fontSize), "useScanCache": useScanCache,
        ]
        UserDefaults.standard.set(dict, forKey: Options.defaultsKey)
    }
}

/// Filter settings (Options ▸ Filter Scan Results / funnel button).
struct FilterSpec: Equatable {
    var include = ""
    var exclude = ""
    var matchEntirePath = false
    var isActive: Bool { !include.trimmingCharacters(in: .whitespaces).isEmpty || !exclude.trimmingCharacters(in: .whitespaces).isEmpty }
}

enum MainTab: Int { case treeView = 0, fileView = 1, about = 2 }

/// Central application state shared by every view. All access happens on the main thread.
final class AppModel {
    static let shared = AppModel()

    private(set) var scanResult: ScanResult?
    private(set) var scanner: DiskScanner?
    private var progressTimer: Timer?
    private(set) var lastProgress = ScanProgress()

    /// Status text shown under the Select: row ("Scan complete in 3.17 seconds").
    private(set) var scanStatusText = "Select a drive or folder and press Scan"
    /// 0…1 progress of the running scan, 1 when finished.
    private(set) var scanFraction: Double = 0
    var isScanning: Bool { scanner != nil || cacheLoader != nil }

    /// Volumes shown in the "Select:" dropdown.
    private(set) var volumes: [VolumeInfo] = Volumes.mounted()
    /// The path currently chosen in the dropdown (volume mount point or folder).
    var selectedScanPath: String = "/"

    var options = Options.load() {
        didSet {
            options.save()
            Format.decimalPlaces = options.decimalPlaces
            Theme.fontSize = options.fontSize
            NSApp.appearance = options.colorTheme.appearance
            NotificationCenter.default.post(name: .optionsDidChange, object: self)
        }
    }

    var filter = FilterSpec() {
        didSet { if filter != oldValue { NotificationCenter.default.post(name: .filterDidChange, object: self) } }
    }
    var filterBarVisible = false {
        didSet { NotificationCenter.default.post(name: .filterDidChange, object: self) }
    }

    var activeTab: MainTab = .treeView {
        didSet { if activeTab != oldValue { NotificationCenter.default.post(name: .activeTabDidChange, object: self) } }
    }

    /// Currently selected node (tree view / file view / treemap are kept in sync through this).
    private(set) var selectedNode: FSNode?
    /// All selected nodes when the user multi-selects in a grid (first element == selectedNode).
    private(set) var selectedNodes: [FSNode] = []
    /// The view that made the selection, so it can skip re-selecting itself.
    private(set) var selectionSource: AnyObject?

    /// Node under the mouse in the treemap (nil when none) — shown in the status bar.
    private(set) var hoveredNode: FSNode?

    /// Root of the treemap (zoom). nil = scan root.
    private(set) var treemapZoomRoot: FSNode?

    /// Extension statistics for the File Types view and treemap colours.
    private(set) var fileTypeStats: [FileTypeStat] = []
    private(set) var extensionColors: [UInt32] = []
    /// Extension currently selected in the File Types view (highlighted in the treemap), -1 = none.
    private(set) var selectedExtIndex: Int32 = -1

    /// Synthetic free-space node for the current scan (shown under the root when enabled).
    private(set) var freeSpaceNode: FSNode?

    private var observers: [NSObjectProtocol] = []

    private init() {
        Format.decimalPlaces = options.decimalPlaces
        Theme.fontSize = options.fontSize
        // Mount / unmount: NSWorkspace posts on its own notification center. Refresh the volume list and
        // forward the event to the default center (where the window controller listens) plus `.volumesDidChange`.
        let wnc = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didMountNotification, NSWorkspace.didUnmountNotification, NSWorkspace.didRenameVolumeNotification] {
            observers.append(wnc.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
                self?.volumesDidChange()
                NotificationCenter.default.post(name: note.name, object: nil, userInfo: note.userInfo)
            })
        }
        observers.append(NotificationCenter.default.addObserver(forName: .volumesDidChange, object: nil, queue: .main) { [weak self] note in
            if note.object as AnyObject? !== self { self?.volumesDidChange() }
        })
        installDebugHooks()
    }

    /// Volume figures changed (mount, unmount, purgeable space refreshed): reload the list, update the
    /// current scan's volume info and tell the views.
    private func volumesDidChange() {
        volumes = Volumes.mounted()
        if let r = scanResult {
            let v = Volumes.info(forPath: r.rootPath, name: r.isVolumeScan ? nil : r.volume.name)
            if v != r.volume {
                scanResult = ScanResult(root: r.root, rootPath: r.rootPath, volume: v, isVolumeScan: r.isVolumeScan, duration: r.duration,
                                        fileCount: r.fileCount, folderCount: r.folderCount, errorCount: r.errorCount, cancelled: r.cancelled,
                                        extensions: r.extensions, nameStorage: r.nameStorage, state: r.state,
                                        isIncremental: r.isIncremental, rescannedFolders: r.rescannedFolders)
                if let free = freeSpaceNode { free.size = v.free; free.allocated = v.free }
            }
        }
        NotificationCenter.default.post(name: .volumesDidChange, object: self)
    }

    /// Debug hooks (environment variables), used by the automated UI checks:
    ///   MACTREE_DEBUG_IMPORT_CSV=<file>   import that CSV right after launch
    ///   MACTREE_DEBUG_NO_FDA=1            pretend Full Disk Access is missing (exercise the status text / alert)
    private func installDebugHooks() {
        let env = ProcessInfo.processInfo.environment
        if let file = env["MACTREE_DEBUG_IMPORT_CSV"], !file.isEmpty {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                CSVExport.importCSV(from: URL(fileURLWithPath: file), window: NSApp.mainWindow)
            }
        }
    }
    private var debugForceNoFDA: Bool { ProcessInfo.processInfo.environment["MACTREE_DEBUG_NO_FDA"] == "1" }

    // MARK: - Scanning
    //
    // A tree of `selectedScanPath` can be obtained four ways, cheapest first; `startScan` picks one:
    //
    //   incremental rescan   the displayed tree is a complete scan of that path and its `ChangeTracker` (an
    //                        FSEvents stream started before the scan) knows which folders changed since →
    //                        `DiskScanner.startIncremental` re-reads only those, in place;
    //   cached scan          `ScanCache` holds the tree from an earlier launch → load it, replay the FSEvents
    //                        journal from the saved position into a tracker, then rescan incrementally;
    //   restored scan        launch only (`restoreLastScan`): the cached tree is shown as it was, without
    //                        re-reading; the next Rescan continues as an incremental rescan;
    //   full scan            everything else, and Full Rescan (⇧F5): walk the whole tree.
    //
    // Whenever a tree is displayed, a `ChangeMarker` (its own FSEvents stream, replaying the journal for a
    // restored tree) marks the entries that vanished or changed since the scan (`NodeFlags.changeMarks`,
    // drawn red / struck through by the grids). Finished scans are written back to the cache in the background.

    var root: FSNode? { scanResult?.root }

    func refreshVolumes() {
        volumes = Volumes.mounted()
    }

    /// Watches the scanned tree for changes (FSEvents) so that a rescan only re-reads the changed folders.
    private(set) var changeTracker: ChangeTracker?

    /// Scan (⌘R): the cheapest way to a current tree of `path` (see the overview above). `forceFull` walks
    /// everything again (Full Rescan).
    func startScan(path: String, forceFull: Bool = false) {
        let rootPath = DiskScanner(rootPath: path).rootPath
        if !forceFull && !isScanning && !isImporting {
            if let res = scanResult, let tracker = trackerForIncrementalRescan(of: res, rootPath: rootPath) {
                rescanIncrementally(res, tracker: tracker)
                return
            }
            if let header = usableCacheHeader(rootPath: rootPath) {
                startCachedScan(path: rootPath, header: header)
                return
            }
        }
        startFullScan(path: path)
    }

    /// Rescan (F5) of the current selection.
    func rescan(full: Bool = false) {
        startScan(path: selectedScanPath, forceFull: full)
    }

    func cancelScan() {
        scanner?.cancel()
        cacheLoader?.cancel()
    }

    /// Launch: shows the last cached scan the way it was saved, without re-reading anything. What changed
    /// since (while MacTree was closed) is marked by the change marker from the FSEvents journal; Rescan then
    /// re-reads only the changed folders. Returns false when there is nothing usable to restore.
    @discardableResult
    func restoreLastScan() -> Bool {
        guard !isScanning, !isImporting, scanResult == nil,
              let path = UserDefaults.standard.string(forKey: AppModel.lastScanPathKey),
              let header = usableCacheHeader(rootPath: path) else { return false }
        startCachedScan(path: path, header: header, restoreOnly: true)
        return true
    }

    /// The tracker that can vouch for `res` being a complete, up-to-date-able scan of `rootPath`: same root,
    /// not cancelled, scanner bookkeeping present, no events lost. nil → the tree cannot be patched in place.
    private func trackerForIncrementalRescan(of res: ScanResult, rootPath: String) -> ChangeTracker? {
        guard res.state != nil, !res.cancelled, res.rootPath == rootPath,
              let tracker = changeTracker, tracker.rootPath == rootPath, tracker.isValid else { return nil }
        return tracker
    }

    /// Incremental rescan of the displayed tree. A restored tree whose journal replay is still running is
    /// rescanned as soon as the replay is complete (the snapshot must cover everything since the save).
    private func rescanIncrementally(_ res: ScanResult, tracker: ChangeTracker) {
        if tracker.historyDone, let changes = tracker.snapshot() {
            startIncrementalScan(previous: res, tracker: tracker, changes: changes)
            return
        }
        scanStatusText = "Checking for changes since the last scan…"
        NotificationCenter.default.post(name: .scanProgress, object: self)
        tracker.waitForHistory { [weak self] in
            guard let self = self, !self.isScanning, !self.isImporting,
                  self.changeTracker === tracker, self.scanResult?.root === res.root else { return }
            if let changes = tracker.snapshot() {
                self.startIncrementalScan(previous: res, tracker: tracker, changes: changes)
            } else {
                self.startFullScan(path: res.rootPath)   // journal unusable (events lost): walk everything
            }
        }
    }

    // MARK: Scan cache (persisted tree + FSEvents journal replay)

    /// UserDefaults key of the root whose scan was cached last (restored at the next launch).
    static let lastScanPathKey = "mactree.lastScanPath"

    /// The cache header for `rootPath` when caching is on and the file can be revived: written for this very
    /// volume (FSEvents device UUID) at a journal position that still exists.
    private func usableCacheHeader(rootPath: String) -> ScanCache.Header? {
        guard options.useScanCache, let header = ScanCache.peek(rootPath: rootPath),
              !header.deviceUUID.isEmpty, header.deviceUUID == ScanCache.deviceUUID(forPath: rootPath),
              header.eventId <= FSEventsGetCurrentEventId() else { return nil }
        return header
    }

    /// Cancellation token of a cache load in progress.
    final class CacheLoadToken {
        private let lock = UnfairLock()
        private var _cancelled = false
        var isCancelled: Bool { lock.withLock { _cancelled } }
        func cancel() { lock.withLock { _cancelled = true } }
    }
    private(set) var cacheLoader: CacheLoadToken?
    private var cacheWriter: ScanCache.WriteJob?

    /// Stops a cache write in progress (call before mutating the tree).
    func cancelCacheWrite() {
        cacheWriter?.cancel()
        cacheWriter = nil
    }

    /// Writes the current tree to the cache in the background (the tree must stay untouched meanwhile: every
    /// mutation goes through `cancelCacheWrite()` first).
    private func scheduleCacheWrite(_ res: ScanResult, eventId: UInt64) {
        cancelCacheWrite()
        guard options.useScanCache, res.state != nil, !res.cancelled else { return }
        UserDefaults.standard.set(res.rootPath, forKey: AppModel.lastScanPathKey)
        cacheWriter = ScanCache.save(res, eventId: eventId) { [weak self] r in
            if case .failure(let e) = r, ProcessInfo.processInfo.environment["MACTREE_DEBUG_SCAN"] == "1" {
                FileHandle.standardError.write("cache write failed: \(e.localizedDescription)\n".data(using: .utf8)!)
            }
            self?.cacheWriter = nil
        }
    }

    /// Loads the cached tree of `path`, replays the FSEvents journal since it was saved and re-reads only the
    /// folders that changed. Falls back to a full scan when anything about the cache does not work out.
    /// `restoreOnly` (launch): install the cached tree as it was and leave the re-reading to the next Rescan.
    private func startCachedScan(path: String, header: ScanCache.Header, restoreOnly: Bool = false) {
        cancelScan()
        cancelCacheWrite()
        isImporting = false
        selectedScanPath = path
        discardCurrentTree()
        changeTracker?.stop()
        // Replays the journal from the cached position while the tree is loading.
        let tracker = ChangeTracker(rootPath: path, extraPaths: path == "/" ? AppModel.containerVolumeMountPoints() : [],
                                    sinceWhen: header.eventId)
        changeTracker = tracker
        let token = CacheLoadToken()
        cacheLoader = token
        scanFraction = 0
        scanStatusText = restoreOnly ? "Restoring last scan…" : "Loading previous scan…"
        NotificationCenter.default.post(name: .scanDidStart, object: self)
        let t0 = Date()
        let thread = Thread { [weak self] in
            let r = Result { try ScanCache.load(rootPath: path, progress: { done, total in
                DispatchQueue.main.async {
                    guard let self = self, self.cacheLoader === token else { return }
                    self.scanFraction = total > 0 ? min(0.95, Double(done) / Double(total)) : 0
                    self.scanStatusText = "Loading previous scan… \(Format.count(Int(done))) of \(Format.count(Int(total))) items"
                    NotificationCenter.default.post(name: .scanProgress, object: self)
                }
            }, isCancelled: { token.isCancelled }) }
            DispatchQueue.main.async { self?.cacheDidLoad(r, token: token, tracker: tracker, path: path, loadTime: Date().timeIntervalSince(t0), restoreOnly: restoreOnly) }
        }
        thread.name = "MacTree.CacheLoad"
        thread.stackSize = 16 << 20
        thread.qualityOfService = .userInitiated
        thread.start()
    }

    private func cacheDidLoad(_ r: Result<(ScanResult, ScanCache.Header), Error>, token: CacheLoadToken, tracker: ChangeTracker,
                              path: String, loadTime: TimeInterval, restoreOnly: Bool) {
        guard cacheLoader === token else {
            if case .success(let (res, _)) = r { AppModel.releaseInBackground(res) }
            return
        }
        cacheLoader = nil
        switch r {
        case .failure(let e):
            if token.isCancelled {
                scanStatusText = "Scan cancelled"
                scanFraction = 0
                NotificationCenter.default.post(name: .scanDidFinish, object: self)
                return
            }
            if ProcessInfo.processInfo.environment["MACTREE_DEBUG_SCAN"] == "1" {
                FileHandle.standardError.write("cache load failed: \(e.localizedDescription)\n".data(using: .utf8)!)
            }
            ScanCache.remove(forRoot: path)
            if restoreOnly {
                // Never start a (possibly very long) full scan on the user's behalf at launch.
                changeTracker?.stop(); changeTracker = nil
                scanStatusText = "Select a drive or folder and press Scan"
                scanFraction = 0
                NotificationCenter.default.post(name: .scanDidFinish, object: self)
                return
            }
            startFullScan(path: path)
        case .success(let (res, header)):
            if restoreOnly {
                installResult(res)
                scanFraction = 1
                scanStatusText = "Last scan restored (\(Format.date(Int64(header.savedAt))))"
                // Marks what changed while MacTree was closed; the tracker keeps replaying for the next Rescan.
                startChangeMarker(sinceEventId: header.eventId)
                NotificationCenter.default.post(name: .scanDidFinish, object: self)
                NotificationCenter.default.post(name: .selectionDidChange, object: self)
                return
            }
            scanStatusText = "Checking for changes since the last scan…"
            scanFraction = 0.96
            NotificationCenter.default.post(name: .scanProgress, object: self)
            tracker.waitForHistory { [weak self] in
                guard let self = self else { return }
                guard self.cacheLoader == nil, self.scanner == nil, self.changeTracker === tracker else {
                    AppModel.releaseInBackground(res)     // superseded by another scan meanwhile
                    return
                }
                guard let changes = tracker.snapshot() else {
                    AppModel.releaseInBackground(res)     // journal unusable (too old, events lost): walk everything
                    self.startFullScan(path: path)
                    return
                }
                self.startIncrementalScan(previous: res, tracker: tracker, changes: changes, cacheLoadTime: loadTime)
            }
        }
    }

    // MARK: Full scan

    /// Mount points of the other volumes of the system container (VM, Preboot, Update, …) that a scan of "/"
    /// enters; they are watched for changes too.
    private static func containerVolumeMountPoints() -> [String] {
        Volumes.mountEntries().compactMap { m in
            guard m.fsType == "apfs", m.mountPoint.hasPrefix("/System/Volumes/") else { return nil }
            let rel = m.mountPoint.dropFirst("/System/Volumes/".count)
            guard !rel.isEmpty, !rel.contains("/"), rel != "Data" else { return nil }
            return m.mountPoint
        }
    }

    private func startFullScan(path: String) {
        cancelScan()
        cancelCacheWrite()
        isImporting = false
        selectedScanPath = path
        let scanner = DiskScanner(rootPath: path)
        self.scanner = scanner
        discardCurrentTree()
        // Start watching before the walk begins so that changes racing the scan are caught as well.
        changeTracker?.stop()
        changeTracker = ChangeTracker(rootPath: scanner.rootPath,
                                      extraPaths: scanner.rootPath == "/" ? AppModel.containerVolumeMountPoints() : [])
        scanFraction = 0
        scanStatusText = "Scanning…"
        NotificationCenter.default.post(name: .scanDidStart, object: self)

        let volume = Volumes.info(forPath: path)
        let usedBytes = max(1, volume.used)
        progressTimer?.invalidate()
        progressTimer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            guard let self = self, let s = self.scanner else { return }
            let p = s.progress
            self.lastProgress = p
            self.scanFraction = min(0.98, Double(p.allocatedBytes) / Double(usedBytes))
            self.scanStatusText = "Scanning… \(Format.count(p.files)) files, \(Format.count(p.folders)) folders (\(Format.size(p.allocatedBytes)))"
            NotificationCenter.default.post(name: .scanProgress, object: self)
        }
        RunLoop.main.add(progressTimer!, forMode: .common)

        scanner.start { [weak self] result in
            guard let self = self, self.scanner === scanner else { return }
            self.progressTimer?.invalidate()
            self.progressTimer = nil
            self.scanner = nil
            switch result {
            case .failure(let error):
                self.changeTracker?.stop(); self.changeTracker = nil
                self.scanStatusText = "Scan failed: \(error.localizedDescription)"
                self.scanFraction = 0
                NotificationCenter.default.post(name: .scanDidFinish, object: self)
            case .success(let res):
                self.installResult(res)
                self.scanFraction = 1
                if !res.cancelled { self.startChangeMarker(sinceEventId: nil) }
                let fdaMissing = res.errorCount > 0 && self.isFullDiskAccessRelevant(path: res.rootPath) && self.fullDiskAccessLikelyMissing
                if res.cancelled {
                    self.changeTracker?.stop(); self.changeTracker = nil   // partial tree: the next scan is a full one
                    self.scanStatusText = "Scan cancelled after \(Format.seconds(res.duration))"
                } else if res.errorCount > 0 {
                    let n = Format.count(res.errorCount)
                    // keep it short: the status label is only ~330 px wide
                    self.scanStatusText = fdaMissing
                        ? "Scan complete in \(String(format: "%.2f", res.duration)) s (no Full Disk Access: \(n) unreadable)"
                        : "Scan complete in \(Format.seconds(res.duration)) (\(n) unreadable)"
                } else {
                    self.scanStatusText = "Scan complete in \(Format.seconds(res.duration))"
                }
                if !res.cancelled, let tracker = self.changeTracker { self.scheduleCacheWrite(res, eventId: tracker.startEventId) }
                NotificationCenter.default.post(name: .scanDidFinish, object: self)
                NotificationCenter.default.post(name: .selectionDidChange, object: self)
                if fdaMissing && !res.cancelled {
                    self.offerFullDiskAccessIfNeeded(unreadableFolders: res.errorCount)
                }
            }
        }
    }

    // MARK: Incremental rescan

    /// Re-reads only the directories that changed since the previous scan, patching the tree in place.
    private func startIncrementalScan(previous: ScanResult, tracker: ChangeTracker, changes: (dirty: [String], recursive: [String], eventId: UInt64),
                                      cacheLoadTime: TimeInterval? = nil) {
        cancelCacheWrite()
        isImporting = false
        selectedScanPath = previous.rootPath
        let scanner = DiskScanner(rootPath: previous.rootPath, extensions: previous.extensions)
        self.scanner = scanner
        // The workers patch the tree in place: detach it from the views without releasing it.
        discardCurrentTree(release: false)
        scanFraction = 0
        let changed = changes.dirty.count + changes.recursive.count
        scanStatusText = changed == 0 ? "Rescanning…" : "Rescanning \(Format.count(changed)) changed folders…"
        NotificationCenter.default.post(name: .scanDidStart, object: self)

        progressTimer?.invalidate()
        progressTimer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            guard let self = self, let s = self.scanner else { return }
            let p = s.progress
            self.lastProgress = p
            self.scanFraction = changed == 0 ? 0.5 : min(0.98, Double(p.folders) / Double(changed))
            self.scanStatusText = "Rescanning \(Format.count(changed)) changed folders… \(Format.count(p.files)) files"
            NotificationCenter.default.post(name: .scanProgress, object: self)
        }
        RunLoop.main.add(progressTimer!, forMode: .common)

        scanner.startIncremental(previous: previous, dirty: changes.dirty, recursive: changes.recursive) { [weak self] result in
            guard let self = self, self.scanner === scanner else { return }
            self.progressTimer?.invalidate()
            self.progressTimer = nil
            self.scanner = nil
            switch result {
            case .failure:
                // Cannot patch the previous tree: fall back to a full scan.
                self.scanResult = previous
                self.startFullScan(path: previous.rootPath)
            case .success(let res):
                if !res.cancelled { tracker.commit(changes) }
                self.installResult(res)
                self.scanFraction = 1
                if !res.cancelled { self.startChangeMarker(sinceEventId: nil) }
                if res.cancelled {
                    self.changeTracker?.stop(); self.changeTracker = nil   // partially patched: the next scan is a full one
                    self.scanStatusText = "Rescan cancelled after \(Format.seconds(res.duration))"
                } else {
                    let what = res.rescannedFolders == 0 ? "no changes"
                        : "\(Format.count(res.rescannedFolders)) folder\(res.rescannedFolders == 1 ? "" : "s") re-read"
                    let unreadable = res.errorCount > 0 ? ", \(Format.count(res.errorCount)) unreadable" : ""
                    if let load = cacheLoadTime {
                        // keep it short: the status label is only ~330 px wide
                        let folders = res.rescannedFolders == 0 ? "no changes" : "\(Format.count(res.rescannedFolders)) folder\(res.rescannedFolders == 1 ? "" : "s")"
                        self.scanStatusText = "Scan complete in \(String(format: "%.2f", load + res.duration)) s (from cache, \(folders))"
                    } else {
                        self.scanStatusText = "Rescan complete in \(Format.seconds(res.duration)) (\(what)\(unreadable))"
                    }
                    self.scheduleCacheWrite(res, eventId: changes.eventId)
                }
                NotificationCenter.default.post(name: .scanDidFinish, object: self)
                NotificationCenter.default.post(name: .selectionDidChange, object: self)
            }
        }
    }

    // MARK: - Change marks

    /// Watches the scanned tree and marks entries that vanished or changed after the scan (drawn in red /
    /// struck through in the grids until the next rescan). nil while there is no live tree.
    private(set) var changeMarker: ChangeMarker?

    /// Starts marking changes to the current tree. `sinceEventId` first replays the FSEvents journal from that
    /// position (a tree restored from disk shows what changed while MacTree was closed); nil watches from now on.
    func startChangeMarker(sinceEventId: UInt64?) {
        stopChangeMarker()
        guard let res = scanResult, !res.cancelled, !isImporting else { return }
        let marker = ChangeMarker(root: res.root, rootPath: res.rootPath, sinceWhen: sinceEventId)
        marker.onChange = { [weak self] in
            guard let self = self else { return }
            NotificationCenter.default.post(name: .changeMarksDidChange, object: self)
        }
        changeMarker = marker
    }

    /// Stops change marking and removes the marks (nodes may be reused by an in-place rescan). Quiet: the
    /// views are told by whatever replaces the tree, not by the clearing.
    func stopChangeMarker() {
        guard let m = changeMarker else { return }
        m.onChange = nil
        m.stop()
        m.clearMarks()
        changeMarker = nil
    }

    // MARK: - Import (CSV) / external trees

    /// True while a CSV import is being parsed in the background.
    private(set) var isImporting = false

    private var exportingRoots: [ObjectIdentifier: Int] = [:]
    private var deferredReleases: [ObjectIdentifier: ScanResult] = [:]

    func beginExport(root: FSNode) {
        exportingRoots[ObjectIdentifier(root), default: 0] += 1
    }

    func endExport(root: FSNode) {
        let id = ObjectIdentifier(root)
        guard let n = exportingRoots[id] else { return }
        if n <= 1 {
            exportingRoots.removeValue(forKey: id)
            if let pending = deferredReleases.removeValue(forKey: id) {
                AppModel.releaseInBackground(pending)
            }
        } else {
            exportingRoots[id] = n - 1
        }
    }

    /// Puts the model into the "loading" state for a CSV import while keeping the current scan intact
    /// until the new CSV parses cleanly.
    func beginImport(name: String) {
        cancelScan()
        isImporting = true
        scanFraction = 0
        scanStatusText = "Importing \(name)…"
        NotificationCenter.default.post(name: .scanProgress, object: self)
    }

    func failImport(message: String) {
        isImporting = false
        scanStatusText = message
        scanFraction = 0
        NotificationCenter.default.post(name: .scanProgress, object: self)
    }

    /// Updates the status line (and optionally the progress bar) — used by the CSV import/export progress.
    func setStatusText(_ text: String, fraction: Double? = nil) {
        scanStatusText = text
        if let f = fraction { scanFraction = max(0, min(1, f)) }
        NotificationCenter.default.post(name: .scanProgress, object: self)
    }

    /// Installs a tree that was not produced by the scanner (CSV import). Behaves like a finished scan.
    func loadImportedTree(_ result: ScanResult, statusText: String) {
        if scanner != nil {   // the user started a scan meanwhile: the scan wins
            AppModel.releaseInBackground(result)
            return
        }
        isImporting = false
        changeTracker?.stop(); changeTracker = nil
        installResult(result)
        selectedScanPath = result.rootPath
        scanStatusText = statusText
        scanFraction = 1
        NotificationCenter.default.post(name: .scanDidFinish, object: self)
        NotificationCenter.default.post(name: .selectionDidChange, object: self)
    }

    /// Drops the current tree and every reference to its nodes; the (possibly huge) node graph is torn down
    /// iteratively on a background thread so the UI never stalls and deep trees cannot overflow the stack.
    /// `release: false` only detaches the tree (an incremental rescan patches it in place and installs it again).
    private func discardCurrentTree(release: Bool = true) {
        cancelCacheWrite()
        stopChangeMarker()
        FileGroupCache.shared.removeAll()
        freeSpaceNode = nil
        fileTypeStats = []
        extensionColors = []
        selectedNode = nil
        selectedNodes = []
        selectionSource = nil
        hoveredNode = nil
        treemapZoomRoot = nil
        selectedExtIndex = -1
        if let old = scanResult {
            scanResult = nil
            if release {
                let id = ObjectIdentifier(old.root)
                if exportingRoots[id, default: 0] > 0 { deferredReleases[id] = old }
                else { AppModel.releaseInBackground(old) }
            }
        }
    }

    /// Releases a scan result (tree + name storage) off the main thread.
    static func releaseInBackground(_ result: ScanResult) {
        let thread = Thread {
            FSNode.releaseTree(result.root)
            _ = result.nameStorage.count
        }
        thread.name = "MacTree.Release"
        thread.qualityOfService = .utility
        thread.stackSize = 4 << 20
        thread.start()
    }

    private func installResult(_ res: ScanResult) {
        discardCurrentTree(release: scanResult?.root !== res.root)
        scanResult = res
        selectedScanPath = res.rootPath
        freeSpaceNode = FSNode.makeFreeSpaceNode(parent: res.root, bytes: res.volume.free)
        fileTypeStats = FileTypeStats.compute(root: res.root, table: res.extensions)
        extensionColors = FileTypeStats.colorTable(stats: fileTypeStats, table: res.extensions)
        selectedNode = res.root
        selectedNodes = [res.root]
        selectionSource = nil
        hoveredNode = nil
        treemapZoomRoot = nil
        selectedExtIndex = -1
    }

    // MARK: - Full Disk Access

    /// Heuristic: without Full Disk Access, macOS refuses to list protected folders in the user's Library
    /// (Mail, Safari, Messages, Cookies …) with EPERM even for the owner. Cheap (a few opendir calls).
    var fullDiskAccessLikelyMissing: Bool {
        if debugForceNoFDA { return true }
        let home = NSHomeDirectory()
        var sawProtected = false
        let candidates = [
            home + "/Library/Mail",
            home + "/Library/Safari",
            home + "/Library/Messages",
            home + "/Library/Cookies",
            home + "/Library/Application Support/com.apple.TCC",
            "/Library/Application Support/com.apple.TCC",
        ]
        for path in candidates {
            var st = stat()
            guard stat(path, &st) == 0, (st.st_mode & S_IFMT) == S_IFDIR else { continue }
            sawProtected = true
            if let d = opendir(path) { closedir(d); return false }   // readable → we have FDA
            if errno != EPERM && errno != EACCES { return false }
        }
        return sawProtected
    }

    /// Opens System Settings ▸ Privacy & Security ▸ Full Disk Access.
    func openFullDiskAccessSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles") {
            NSWorkspace.shared.open(url)
        }
    }

    static let suppressFullDiskAccessAlertKey = "mactree.suppressFullDiskAccessAlert"
    private var fullDiskAccessAlertShown = false

    /// Scans of the start-up disk or of the home folder are the ones that hit the protected folders.
    private func isFullDiskAccessRelevant(path: String) -> Bool {
        if debugForceNoFDA { return true }
        let home = NSHomeDirectory()
        if path == "/" || path == home || path == "/Users" || path == "/System/Volumes/Data" { return true }
        return home.hasPrefix(path + "/") || path.hasPrefix(home + "/Library")
    }

    /// Shows the floating Full Disk Access helper once at launch when FDA is missing so users can
    /// open System Settings and drop MacTree directly onto the list (no scrolling, no per-folder prompts).
    func offerFullDiskAccessAtLaunch(window: NSWindow?) {
        guard fullDiskAccessLikelyMissing,
              !fullDiskAccessAlertShown,
              !UserDefaults.standard.bool(forKey: AppModel.suppressFullDiskAccessAlertKey) else { return }
        fullDiskAccessAlertShown = true
        FullDiskAccessPanel.showIfNeeded(relativeTo: window)
    }

    /// One-time (per launch, and never again once "don't show again" was ticked) explanation of why some
    /// folders could not be read, with a shortcut to the Full Disk Access settings pane.
    func offerFullDiskAccessIfNeeded(unreadableFolders: Int) {
        guard !fullDiskAccessAlertShown, !UserDefaults.standard.bool(forKey: AppModel.suppressFullDiskAccessAlertKey) else { return }
        fullDiskAccessAlertShown = true
        let alert = NSAlert()
        alert.messageText = "Some folders could not be read"
        alert.informativeText = "\(Format.count(unreadableFolders)) folders could not be scanned because MacTree does not have Full Disk Access. macOS protects folders such as Mail, Messages, Safari and Time Machine backups.\n\nTo scan everything, open System Settings ▸ Privacy & Security ▸ Full Disk Access, add MacTree and enable it, then restart MacTree and rescan (F5)."
        alert.alertStyle = .informational
        alert.addButton(withTitle: "Open System Settings")
        alert.addButton(withTitle: "Later")
        alert.showsSuppressionButton = true
        alert.suppressionButton?.title = "Don't show this again"
        let handle: (NSApplication.ModalResponse) -> Void = { [weak self] response in
            if alert.suppressionButton?.state == .on {
                UserDefaults.standard.set(true, forKey: AppModel.suppressFullDiskAccessAlertKey)
            }
            if response == .alertFirstButtonReturn { self?.openFullDiskAccessSettings() }
        }
        if debugForceNoFDA { FileHandle.standardError.write("MacTree: Full Disk Access alert shown (\(unreadableFolders) unreadable folders)\n".data(using: .utf8)!) }
        if let window = NSApp.mainWindow ?? NSApp.windows.first(where: { $0.isVisible }) {
            alert.beginSheetModal(for: window, completionHandler: handle)
        } else {
            handle(alert.runModal())
        }
    }

    // MARK: - Selection / hover / zoom

    func select(_ node: FSNode?, source: AnyObject?) {
        selectedNode = node
        selectedNodes = node.map { [$0] } ?? []
        selectionSource = source
        NotificationCenter.default.post(name: .selectionDidChange, object: self)
    }

    /// Multi-selection (first node is the primary selection).
    func select(_ nodes: [FSNode], source: AnyObject?) {
        selectedNode = nodes.first
        selectedNodes = nodes
        selectionSource = source
        NotificationCenter.default.post(name: .selectionDidChange, object: self)
    }

    /// Free space is only meaningful for whole-volume scans (WizTree shows it only for drives).
    var showsFreeSpaceOnTree: Bool { options.showFreeSpaceOnTree && (scanResult?.isVolumeScan ?? false) }
    var showsFreeSpaceOnTreemap: Bool { options.showFreeSpaceOnTreemap && (scanResult?.isVolumeScan ?? false) }

    func setHovered(_ node: FSNode?) {
        if hoveredNode === node { return }
        hoveredNode = node
        NotificationCenter.default.post(name: .hoverDidChange, object: self)
    }

    /// Zooms the treemap to `node` (nil = scan root).
    func zoomTreemap(to node: FSNode?) {
        let target = (node === root) ? nil : node
        if treemapZoomRoot === target { return }
        treemapZoomRoot = target
        NotificationCenter.default.post(name: .treemapZoomDidChange, object: self)
    }

    var effectiveTreemapRoot: FSNode? { treemapZoomRoot ?? root }

    func selectFileType(_ extIndex: Int32) {
        if selectedExtIndex == extIndex { return }
        selectedExtIndex = extIndex
        NotificationCenter.default.post(name: .fileTypeSelectionDidChange, object: self)
    }

    func color(forExtIndex i: Int32) -> UInt32 {
        guard i >= 0 && Int(i) < extensionColors.count else { return TreemapPalette.gray.packed }
        return extensionColors[Int(i)]
    }

    // MARK: - Mutations (delete / rename)

    /// Removes nodes from the tree after they were moved to the trash and re-aggregates their ancestors.
    func nodesWereRemoved(_ nodes: [FSNode]) {
        cancelCacheWrite()
        var parents = Set<FSNode>()
        for n in nodes {
            guard let p = n.parent else { continue }
            var real = p
            while real.isSynthetic, let pp = real.parent { real = pp }
            real.removeChild(n)
            parents.insert(real)
        }
        for p in parents { p.reaggregateUpwards() }
        if let sel = selectedNode, nodes.contains(where: { sel.isDescendant(of: $0) }) {
            selectedNode = parents.first ?? root
        }
        if let zoom = treemapZoomRoot, nodes.contains(where: { zoom.isDescendant(of: $0) }) {
            treemapZoomRoot = nil
        }
        if let res = scanResult {
            fileTypeStats = FileTypeStats.compute(root: res.root, table: res.extensions)
            extensionColors = FileTypeStats.colorTable(stats: fileTypeStats, table: res.extensions)
        }
        NotificationCenter.default.post(name: .treeDidChange, object: self)
        NotificationCenter.default.post(name: .selectionDidChange, object: self)
    }

    func treeStructureDidChange() {
        NotificationCenter.default.post(name: .treeDidChange, object: self)
    }

    // MARK: - Window title / labels

    var windowTitle: String {
        if let r = scanResult {
            if r.isVolumeScan { return "[\(r.volume.path)] - MacTree" }
            return "\(r.rootPath) - MacTree"
        }
        return "MacTree"
    }

    /// Display name of the root node: "[/] Macintosh HD" for a volume scan, the folder path otherwise.
    func displayName(for node: FSNode) -> String {
        if node.isRoot, let r = scanResult, node === r.root {
            return r.isVolumeScan ? r.volume.displayName : node.displayPath
        }
        return node.name
    }
}
