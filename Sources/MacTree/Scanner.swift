import Foundation
import Darwin

/// Live counters exposed while a scan runs. Cheap to read (one short critical section).
struct ScanProgress {
    var files: Int = 0
    var folders: Int = 0
    var allocatedBytes: Int64 = 0
    var errors: Int = 0
    var elapsed: TimeInterval = 0
}

/// Result of a finished scan.
struct ScanResult {
    let root: FSNode
    let rootPath: String
    /// Info about the volume that contains `rootPath`.
    let volume: VolumeInfo
    /// True when the root is a volume mount point (drive scan), false for a folder scan.
    let isVolumeScan: Bool
    let duration: TimeInterval
    let fileCount: Int
    let folderCount: Int
    let errorCount: Int
    let cancelled: Bool
    let extensions: ExtensionTable
    /// Keeps the node-name storage alive as long as the tree.
    let nameStorage: [NameArena]
    /// Scanner bookkeeping (hard links, allowed volumes, skipped firmlink targets) reused by incremental rescans.
    /// nil for trees that did not come from the scanner (CSV import).
    let state: ScanState?
    /// True when the scanner updated a previous tree in place.
    var isIncremental: Bool = false
    /// Number of directories that were re-read by an incremental rescan (0 for a full scan).
    var rescannedFolders: Int = 0
}

/// Bookkeeping that outlives a scan so that a later incremental rescan can patch the same tree.
final class ScanState {
    let rootDev: UInt32
    let allowedDevices: Set<UInt32>
    let skipPaths: Set<String>
    /// Mount points of the other volumes of the system container that were entered when scanning "/".
    let extraMountPoints: [String]
    /// (device, file id) of every hard-linked file whose allocated size has been counted → the node that counts it.
    var hardLinks: [HardLinkKey: ObjectIdentifier]
    var unreadablePaths = Set<String>()

    init(rootDev: UInt32, allowedDevices: Set<UInt32>, skipPaths: Set<String>, extraMountPoints: [String], hardLinks: [HardLinkKey: ObjectIdentifier]) {
        self.rootDev = rootDev; self.allowedDevices = allowedDevices; self.skipPaths = skipPaths
        self.extraMountPoints = extraMountPoints; self.hardLinks = hardLinks
    }
}

struct HardLinkKey: Hashable {
    let dev: UInt32
    let fileID: UInt64
}

enum ScanError: Error, LocalizedError {
    case cannotOpen(String, Int32)
    var errorDescription: String? {
        switch self {
        case .cannotOpen(let p, let err): return "Cannot open \(p): \(String(cString: strerror(err)))"
        }
    }
}

/// A tiny wrapper around `os_unfair_lock` with a stable address (the lock must never be copied).
final class UnfairLock {
    private let p: UnsafeMutablePointer<os_unfair_lock>
    init() { p = .allocate(capacity: 1); p.initialize(to: os_unfair_lock()) }
    deinit { p.deinitialize(count: 1); p.deallocate() }
    @inline(__always) func lock() { os_unfair_lock_lock(p) }
    @inline(__always) func unlock() { os_unfair_lock_unlock(p) }
    @inline(__always) func withLock<T>(_ body: () throws -> T) rethrows -> T {
        os_unfair_lock_lock(p); defer { os_unfair_lock_unlock(p) }
        return try body()
    }
}

/// Very fast parallel directory scanner built on `getattrlistbulk(2)`.
///
/// * one `getattrlistbulk` call returns hundreds of entries with name, type, size, allocated size,
///   modification time and flags — no per-file `stat` needed;
/// * directories are processed by a pool of worker threads fed from a shared LIFO queue;
/// * the tree is built lock-free: each directory's `children` array is written by exactly one worker,
///   and a directory is only enqueued after its node is fully initialised (the queue lock orders it);
/// * mount points are not crossed, except the volumes of the APFS system container when scanning "/"
///   (System, Data, VM, Preboot, Update, …). External disks (/Volumes/*), disk images mounted elsewhere
///   and autofs triggers (/home, /net) are never entered;
/// * firmlinks (/Users, /Applications, /Library, /private, …) are transparent path-wise, so their targets
///   under /System/Volumes/Data are skipped to avoid counting anything twice;
/// * symbolic links are never followed (size = length of the link);
/// * hard links: the allocated size is counted for the first link only (per volume);
/// * dataless (iCloud-evicted) files are neither materialised nor counted as allocated;
/// * unreadable directories are flagged (`accessDenied`, "!" in the Attributes column) and counted as errors.
final class DiskScanner {
    let rootPath: String
    let extensions: ExtensionTable

    private let stateLock = UnfairLock()          // guards _progress, _cancelled and readFailures
    private var _progress = ScanProgress()
    private var readFailures: Set<String> = []
    private var _cancelled = false
    private let startTime = Date()

    private let queueCond = NSCondition()          // guards pending, activeWorkers
    private var pending: [DirTask] = []
    private var activeWorkers = 0

    // Immutable after `run()` set them up (before the workers start).
    private var allowedDevices: Set<UInt32> = []
    private var skipPaths: Set<String> = []
    private var extraMountPoints: [String] = []

    private let hardLinkLock = UnfairLock()
    /// Hard links whose allocated size has been counted, and by which node (guarded by `hardLinkLock`).
    private var hardLinks: [HardLinkKey: ObjectIdentifier] = [:]
    /// Reverse of `hardLinks`, built on demand during an incremental rescan when counted links vanish.
    private var hardLinkOwners: [ObjectIdentifier: HardLinkKey]? = nil
    private let arenaLock = UnfairLock()
    private var arenas: [NameArena] = []
    /// Incremental rescan: the previous result whose tree is patched in place.
    private var previous: ScanResult? = nil
    /// Incremental rescan: sub-trees that disappeared, torn down iteratively after the workers finished.
    private var removedTrees: [FSNode] = []

    /// A directory waiting to be read.
    private struct DirTask {
        let node: FSNode
        let path: String
        /// Device of the volume the directory lives on (for hard-link bookkeeping).
        let dev: UInt32
        /// Number of entries reported by the parent listing (capacity hint), 0 = unknown.
        let entryHint: Int32
        /// The parent listing reported the directory as a mount point → verify the device before entering.
        let isMountPoint: Bool
        /// Incremental rescan: the directory's previous children; unchanged entries keep their nodes (and, for
        /// sub-directories, their whole sub-trees). nil = fresh scan of a new directory.
        var existing: [FSNode]? = nil
        /// Incremental rescan: also re-read every existing sub-directory (FSEvents "must scan sub-directories").
        var recursive: Bool = false
    }

    init(rootPath: String, extensions: ExtensionTable = ExtensionTable()) {
        self.extensions = extensions
        var p = rootPath
        while p.count > 1 && p.hasSuffix("/") { p.removeLast() }
        if p.isEmpty { p = "/" }
        // A path whose last component is a symbolic link cannot be opened with O_NOFOLLOW; scan its target.
        var st = stat()
        if p != "/", lstat(p, &st) == 0, (st.st_mode & S_IFMT) == S_IFLNK,
           let real = realpath(p, nil) {
            p = String(cString: real)
            free(real)
        }
        self.rootPath = p
    }

    var progress: ScanProgress {
        var p = stateLock.withLock { _progress }
        p.elapsed = Date().timeIntervalSince(startTime)
        return p
    }

    var isCancelled: Bool { stateLock.withLock { _cancelled } }

    func cancel() {
        stateLock.withLock { _cancelled = true }
        queueCond.lock(); queueCond.broadcast(); queueCond.unlock()
    }

    /// Starts the scan on background threads. `completion` is invoked on the main queue.
    func start(completion: @escaping (Result<ScanResult, Error>) -> Void) {
        let thread = Thread { [self] in
            let result = self.run()
            DispatchQueue.main.async { completion(result) }
        }
        thread.name = "MacTree.Scan"
        thread.stackSize = 16 << 20
        thread.qualityOfService = .userInitiated
        thread.start()
    }

    /// Runs the scan synchronously on the calling thread (CLI harness / tests).
    func runSynchronously() -> Result<ScanResult, Error> { run() }

    // MARK: - Implementation

    private func run() -> Result<ScanResult, Error> {
        var st = stat()
        guard stat(rootPath, &st) == 0 else {
            return .failure(ScanError.cannotOpen(rootPath, errno))
        }
        let isDir = (st.st_mode & S_IFMT) == S_IFDIR
        guard isDir else { return .failure(ScanError.cannotOpen(rootPath, ENOTDIR)) }
        // Probe readability of the root itself so that an unreadable root fails instead of yielding an empty tree.
        let probe = open(rootPath, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        if probe < 0 { return .failure(ScanError.cannotOpen(rootPath, errno)) }
        close(probe)

        let rootDev = UInt32(truncatingIfNeeded: st.st_dev)
        let setup = DiskScanner.setup(rootPath: rootPath, rootDev: rootDev)
        allowedDevices = setup.allowedDevices
        skipPaths = setup.skipPaths
        extraMountPoints = setup.extraMountPoints
        let isVolumeScan = setup.isVolumeScan
        // Kick off the (slow) purgeable-space query in parallel with the scan so that the result carries
        // Finder's figures without delaying "Scan complete" or a cancellation.
        Volumes.refreshInBackground(paths: [rootPath])
        if ProcessInfo.processInfo.environment["MACTREE_DEBUG_SCAN"] == "1" {
            FileHandle.standardError.write("scan \(rootPath): rootDev=\(rootDev) allowed=\(allowedDevices.sorted()) skip=\(skipPaths.sorted())\n".data(using: .utf8)!)
        }
        let root = FSNode(name: rootPath, parent: nil, kind: .directory)
        root.modified = Int64(st.st_mtimespec.tv_sec)

        pending = [DirTask(node: root, path: rootPath, dev: rootDev, entryHint: 0, isMountPoint: false)]
        runWorkers()

        root.aggregate()
        let volume = Volumes.info(forPath: rootPath)
        let state = ScanState(rootDev: rootDev, allowedDevices: allowedDevices, skipPaths: skipPaths,
                              extraMountPoints: extraMountPoints, hardLinks: hardLinks)
        state.unreadablePaths = readFailures
        let result = ScanResult(root: root, rootPath: rootPath, volume: volume, isVolumeScan: isVolumeScan,
                                duration: Date().timeIntervalSince(startTime),
                                fileCount: Int(root.fileCount), folderCount: Int(root.folderCount),
                                errorCount: readFailures.count, cancelled: isCancelled, extensions: extensions,
                                nameStorage: arenaLock.withLock { arenas }, state: state)
        return .success(result)
    }

    /// Number of worker threads. APFS serialises directory enumeration behind volume-wide locks: on a 10-core
    /// Apple Silicon Mac the wall time is the same from ~12 threads on, but the kernel CPU burnt spinning on
    /// those locks keeps growing (24 threads: +60 % system time for no gain), so stay moderate.
    static var defaultWorkerCount: Int {
        if let env = ProcessInfo.processInfo.environment["MACTREE_WORKERS"], let n = Int(env), n > 0 { return n }
        return max(4, min(12, ProcessInfo.processInfo.activeProcessorCount + 2))
    }

    /// Runs the worker pool over `pending` until the queue is drained (or the scan is cancelled).
    private func runWorkers() {
        let group = DispatchGroup()
        for i in 0..<DiskScanner.defaultWorkerCount {
            group.enter()
            let t = Thread { [self] in
                self.workerLoop()
                group.leave()
            }
            t.name = "MacTree.Worker.\(i)"
            t.stackSize = 4 << 20
            t.qualityOfService = .userInitiated
            t.start()
        }
        group.wait()
    }

    // MARK: - Incremental rescan

    /// Re-reads changed and previously unreadable directories in place.
    ///
    /// `dirty` are directories whose own entries changed (FSEvents directory-level events), `recursive` are
    /// sub-trees that must be re-read completely (FSEvents "must scan sub-directories"). Unchanged entries keep
    /// their nodes, new directories are scanned fully, vanished sub-trees are released. The previous result's
    /// tree must not be used by anyone else while this runs. `completion` is invoked on the main queue.
    func startIncremental(previous: ScanResult, dirty: [String], recursive: [String],
                          completion: @escaping (Result<ScanResult, Error>) -> Void) {
        let thread = Thread { [self] in
            let result = self.runIncremental(previous: previous, dirty: dirty, recursive: recursive)
            DispatchQueue.main.async { completion(result) }
        }
        thread.name = "MacTree.Rescan"
        thread.stackSize = 16 << 20
        thread.qualityOfService = .userInitiated
        thread.start()
    }

    /// Synchronous variant (CLI harness / tests).
    func runIncrementalSynchronously(previous: ScanResult, dirty: [String], recursive: [String]) -> Result<ScanResult, Error> {
        runIncremental(previous: previous, dirty: dirty, recursive: recursive)
    }

    private func runIncremental(previous: ScanResult, dirty: [String], recursive: [String]) -> Result<ScanResult, Error> {
        guard let state = previous.state, previous.rootPath == rootPath else {
            return .failure(ScanError.cannotOpen(rootPath, EINVAL))
        }
        self.previous = previous
        allowedDevices = state.allowedDevices
        skipPaths = state.skipPaths
        extraMountPoints = state.extraMountPoints
        hardLinks = state.hardLinks
        arenaLock.withLock { arenas = previous.nameStorage }
        Volumes.refreshInBackground(paths: [rootPath])

        // Changing access may produce no FSEvent. A rename or trash operation in the app can also
        // invalidate the saved paths between scans, so fall back to the flags in the current tree.
        let root = previous.root
        func stillUnreadable(_ path: String) -> Bool {
            root.node(atPath: path)?.flags.contains(.accessDenied) == true
        }
        var unreadable = state.unreadablePaths
        if !unreadable.allSatisfy(stillUnreadable) {
            unreadable = DiskScanner.unreadablePaths(in: root)
        }

        // Normalise: sorted, unique, no path under a recursive one (that sub-tree is re-read anyway).
        let recursiveRoots = DiskScanner.pruneNested(Set(recursive.map(DiskScanner.normalizePath)))
        var dirtyDirs = Set(dirty.map(DiskScanner.normalizePath))
        dirtyDirs.formUnion(unreadable)
        dirtyDirs.subtract(recursiveRoots)
        if !recursiveRoots.isEmpty {
            dirtyDirs = dirtyDirs.filter { d in !recursiveRoots.contains(where: { d.hasPrefix($0 == "/" ? "/" : $0 + "/") }) }
        }

        var tasks: [DirTask] = []
        func addTask(_ path: String, recursive: Bool) {
            guard let node = root.node(atPath: path), node.kind == .directory else { return }
            var st = stat()
            guard stat(path, &st) == 0 else { return }   // vanished: the parent's re-read drops it
            let dev = UInt32(truncatingIfNeeded: st.st_dev)
            // isMountPoint: verify the device before opening — the directory may have become a mount point.
            tasks.append(DirTask(node: node, path: path, dev: dev, entryHint: Int32(min(node.children.count, 1 << 30)),
                                 isMountPoint: node.parent != nil, existing: node.children, recursive: recursive))
        }
        for p in recursiveRoots.sorted() { addTask(p, recursive: true) }
        for p in dirtyDirs.sorted() { addTask(p, recursive: false) }
        let taskCount = tasks.count

        if !tasks.isEmpty {
            // Largest directories first (LIFO queue → append last).
            tasks.sort { $0.entryHint < $1.entryHint }
            pending = tasks
            runWorkers()
        }
        // Vanished sub-trees: release iteratively (deinit chains would overflow the stack on deep trees).
        let removed = removedTrees
        removedTrees = []
        for r in removed { FSNode.releaseTree(r) }

        // Retrying folders with no visible children before or after cannot change the totals.
        if tasks.contains(where: { $0.existing?.isEmpty == false || !$0.node.children.isEmpty }) {
            root.aggregate()
        }
        // A removed subtree or a successful retry no longer contributes to the count.
        unreadable.formUnion(readFailures)
        unreadable = unreadable.filter(stillUnreadable)
        state.unreadablePaths = unreadable
        let volume = Volumes.info(forPath: rootPath, name: previous.isVolumeScan ? nil : previous.volume.name)
        state.hardLinks = hardLinks
        var result = ScanResult(root: root, rootPath: rootPath, volume: volume, isVolumeScan: previous.isVolumeScan,
                                duration: Date().timeIntervalSince(startTime),
                                fileCount: Int(root.fileCount), folderCount: Int(root.folderCount),
                                errorCount: unreadable.count,
                                cancelled: isCancelled, extensions: extensions,
                                nameStorage: arenaLock.withLock { arenas }, state: state)
        result.isIncremental = true
        result.rescannedFolders = taskCount
        self.previous = nil
        return .success(result)
    }

    /// Strips a trailing slash ("/Users/alice/" → "/Users/alice"); "/" stays "/".
    static func normalizePath(_ p: String) -> String {
        var s = p
        while s.count > 1 && s.hasSuffix("/") { s.removeLast() }
        return s.isEmpty ? "/" : s
    }

    /// Removes every path that has an ancestor in the set.
    static func pruneNested(_ paths: Set<String>) -> Set<String> {
        var out: Set<String> = []
        for p in paths.sorted() {
            if out.contains(where: { p == $0 || p.hasPrefix($0 == "/" ? "/" : $0 + "/") }) { continue }
            out.insert(p)
        }
        return out
    }

    private static func unreadablePaths(in root: FSNode) -> Set<String> {
        var paths: Set<String> = []
        var stack = [root]
        while let node = stack.popLast() {
            if node.flags.contains(.accessDenied) { paths.insert(normalizePath(node.path)) }
            for child in node.children where child.kind == .directory { stack.append(child) }
        }
        return paths
    }

    /// Allow another link to claim the allocated bytes of a vanished file.
    private func forgetVanished(_ node: FSNode) {
        node.forEachNode { n in
            if n.flags.contains(.hardLink) && n.allocated > 0 {
                hardLinkLock.lock()
                if hardLinkOwners == nil {
                    var owners: [ObjectIdentifier: HardLinkKey] = [:]
                    owners.reserveCapacity(hardLinks.count)
                    for (k, v) in hardLinks { owners[v] = k }
                    hardLinkOwners = owners
                }
                if let key = hardLinkOwners!.removeValue(forKey: ObjectIdentifier(n)) { hardLinks.removeValue(forKey: key) }
                hardLinkLock.unlock()
            }
        }
    }

    struct Setup {
        var allowedDevices: Set<UInt32>
        var skipPaths: Set<String>
        var extraMountPoints: [String]
        var isVolumeScan: Bool
    }

    /// Which volumes a scan of `rootPath` may enter and which paths it must skip (see the class comment).
    static func setup(rootPath: String, rootDev: UInt32) -> Setup {
        var allowedDevices: Set<UInt32> = [rootDev]
        var skipPaths: Set<String> = []
        var extraMountPoints: [String] = []
        let mounts = Volumes.mountEntries()
        let mountPoint = Volumes.mountPoint(forPath: rootPath)
        let isVolumeScan = (mountPoint == rootPath)

        // The system volume ("/") and its Data volume form one volume group joined by firmlinks: paths on the
        // system volume (/Users, /Applications, /usr/local, …) transparently continue on the Data volume, and
        // since macOS 10.15 both volumes even report the same st_dev. The Data volume is also mounted at
        // /System/Volumes/Data, so whenever the scan root contains that mount point the firmlink targets under
        // it must be skipped or everything reachable through a firmlink would be counted twice.
        let dataMount = "/System/Volumes/Data"
        if rootPath == "/" || dataMount.hasPrefix(rootPath + "/") {
            for target in DiskScanner.firmlinkTargets() { skipPaths.insert(dataMount + "/" + target) }
            skipPaths.insert(dataMount + "/home")
            var dst = stat()
            if stat(dataMount, &dst) == 0 { allowedDevices.insert(UInt32(truncatingIfNeeded: dst.st_dev)) }
        }
        if rootPath == "/" {
            // The other volumes of the APFS container live under /System/Volumes/<name> (VM, Preboot, Update…).
            // Finder's "Used" figure includes them, so a drive scan does too. Excluded: anything mounted deeper
            // (e.g. /System/Volumes/Update/mnt1 is the *same* system volume mounted a second time), non-APFS
            // mounts (autofs) and a mount of the very volume the root snapshot was taken from.
            let rootFrom = mounts.first(where: { $0.mountPoint == "/" })?.device ?? ""
            var seenDevices: Set<String> = [rootFrom]
            for m in mounts where m.mountPoint.hasPrefix("/System/Volumes/") {
                let rel = m.mountPoint.dropFirst("/System/Volumes/".count)
                guard !rel.isEmpty, !rel.contains("/") else { continue }           // depth exactly 3
                guard m.fsType == "apfs" else { continue }
                guard !m.device.isEmpty, !seenDevices.contains(m.device) else { continue }
                if rootFrom.hasPrefix(m.device + "s") { continue }               // snapshot of the same volume
                var mst = stat()
                guard stat(m.mountPoint, &mst) == 0 else { continue }
                seenDevices.insert(m.device)
                allowedDevices.insert(UInt32(truncatingIfNeeded: mst.st_dev))
                extraMountPoints.append(m.mountPoint)
            }
            skipPaths.insert("/home"); skipPaths.insert("/net"); skipPaths.insert("/Network"); skipPaths.insert("/dev")
        }
        return Setup(allowedDevices: allowedDevices, skipPaths: skipPaths, extraMountPoints: extraMountPoints, isVolumeScan: isVolumeScan)
    }

    /// Scanner bookkeeping for a tree that was loaded from the cache (devices/skips for the current mounts).
    static func makeState(rootPath: String, hardLinks: [HardLinkKey: ObjectIdentifier]) -> ScanState {
        var st = stat()
        let rootDev: UInt32 = stat(rootPath, &st) == 0 ? UInt32(truncatingIfNeeded: st.st_dev) : 0
        let setup = DiskScanner.setup(rootPath: rootPath, rootDev: rootDev)
        return ScanState(rootDev: rootDev, allowedDevices: setup.allowedDevices, skipPaths: setup.skipPaths,
                         extraMountPoints: setup.extraMountPoints, hardLinks: hardLinks)
    }

    /// Relative firmlink targets from /usr/share/firmlinks ("Users", "Applications", "System/Library/Caches", …).
    static func firmlinkTargets() -> [String] {
        var targets: [String] = []
        if let text = try? String(contentsOfFile: "/usr/share/firmlinks", encoding: .utf8) {
            for line in text.split(separator: "\n") {
                let cols = line.split(separator: "\t")
                if cols.count >= 2 {
                    var t = cols[1].trimmingCharacters(in: .whitespaces)
                    while t.hasPrefix("/") { t.removeFirst() }
                    if !t.isEmpty { targets.append(t) }
                }
            }
        }
        if targets.isEmpty {   // sensible fallback when the file is missing
            targets = ["AppleInternal", "Applications", "Library", "System/Library/Caches", "System/Library/Assets",
                       "System/Library/PreinstalledAssets", "System/Library/AssetsV2", "System/Library/PreinstalledAssetsV2",
                       "System/Library/CoreServices/CoreTypes.bundle/Contents/Library", "System/Library/Speech",
                       "Users", "Volumes", "cores", "opt", "private", "usr/local", "usr/libexec/cups", "usr/share/snmp"]
        }
        return targets
    }

    /// Per-worker progress counters, flushed to the shared counters every few directories.
    private struct LocalProgress {
        var files = 0, folders = 0, dirs = 0
        var alloc: Int64 = 0
        var isEmpty: Bool { files == 0 && folders == 0 && alloc == 0 }
    }

    private func flush(_ p: inout LocalProgress) {
        if p.isEmpty { p.dirs = 0; return }
        stateLock.lock()
        _progress.files += p.files
        _progress.folders += p.folders
        _progress.allocatedBytes &+= p.alloc
        stateLock.unlock()
        p = LocalProgress()
    }

    private func workerLoop() {
        // Never materialise iCloud/dataless content, never resolve automount triggers, never touch atimes.
        setiopolicy_np(IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_THREAD, IOPOL_MATERIALIZE_DATALESS_FILES_OFF)
        setiopolicy_np(IOPOL_TYPE_VFS_TRIGGER_RESOLVE, IOPOL_SCOPE_THREAD, IOPOL_VFS_TRIGGER_RESOLVE_OFF)
        setiopolicy_np(IOPOL_TYPE_VFS_ATIME_UPDATES, IOPOL_SCOPE_THREAD, IOPOL_ATIME_UPDATES_OFF)

        let bufSize = 512 * 1024
        let buffer = UnsafeMutableRawPointer.allocate(byteCount: bufSize, alignment: 16)
        defer { buffer.deallocate() }
        var localExt: [String: Int32] = [:]
        localExt.reserveCapacity(256)
        let arena = NameArena()
        arenaLock.withLock { arenas.append(arena) }
        var local = LocalProgress()
        defer { flush(&local) }

        while true {
            queueCond.lock()
            while pending.isEmpty && activeWorkers > 0 && !isCancelled {
                queueCond.wait()
            }
            if pending.isEmpty || isCancelled {
                queueCond.broadcast()
                queueCond.unlock()
                return
            }
            let task = pending.removeLast()
            activeWorkers += 1
            queueCond.unlock()

            var subdirs = processDirectory(task, buffer: buffer, bufSize: bufSize, arena: arena, localExt: &localExt, progress: &local)
            local.dirs += 1
            if local.dirs >= 16 || local.files >= 4096 { flush(&local) }

            queueCond.lock()
            activeWorkers -= 1
            if !subdirs.isEmpty {
                // LIFO queue: push the largest directories last so they are picked up first. A 100k-entry
                // folder read single-threaded at the end of a scan is the classic long tail.
                if subdirs.count > 1 { subdirs.sort { $0.entryHint < $1.entryHint } }
                pending.append(contentsOf: subdirs)
            }
            queueCond.broadcast()
            queueCond.unlock()
        }
    }

    private static let packageExtensions: Set<String> = [
        ".app", ".framework", ".bundle", ".kext", ".plugin", ".appex", ".xpc", ".prefpane", ".qlgenerator",
        ".photoslibrary", ".musiclibrary", ".tvlibrary", ".xcodeproj", ".xcworkspace", ".playground", ".pkg",
        ".mpkg", ".dsym", ".lproj", ".nib", ".rtfd", ".pages", ".numbers", ".key", ".band", ".fcpbundle", ".sparsebundle",
    ]

    // Attribute bit constants (sys/attr.h)
    private static let ATTR_CMN_NAME_: UInt32 = 0x00000001
    private static let ATTR_CMN_OBJTYPE_: UInt32 = 0x00000008
    private static let ATTR_CMN_MODTIME_: UInt32 = 0x00000400
    private static let ATTR_CMN_FLAGS_: UInt32 = 0x00040000
    private static let ATTR_CMN_FILEID_: UInt32 = 0x02000000
    private static let ATTR_CMN_RETURNED_ATTRS_: UInt32 = 0x80000000
    private static let ATTR_DIR_ENTRYCOUNT_: UInt32 = 0x00000002
    private static let ATTR_DIR_MOUNTSTATUS_: UInt32 = 0x00000004
    private static let ATTR_FILE_LINKCOUNT_: UInt32 = 0x00000001
    private static let ATTR_FILE_TOTALSIZE_: UInt32 = 0x00000002
    private static let ATTR_FILE_ALLOCSIZE_: UInt32 = 0x00000004
    private static let FSOPT_NOFOLLOW_: UInt64 = 0x1
    private static let DIR_MNTSTATUS_MNTPOINT_: UInt32 = 0x1
    private static let DIR_MNTSTATUS_TRIGGER_: UInt32 = 0x2

    // chflags bits
    private static let UF_IMMUTABLE_: UInt32 = 0x00000002
    private static let UF_COMPRESSED_: UInt32 = 0x00000020
    private static let UF_HIDDEN_: UInt32 = 0x00008000
    private static let SF_IMMUTABLE_: UInt32 = 0x00020000
    private static let SF_RESTRICTED_: UInt32 = 0x00080000
    private static let SF_DATALESS_: UInt32 = 0x40000000

    // vtype values
    private static let VREG: UInt32 = 1, VDIR: UInt32 = 2, VLNK: UInt32 = 5

    /// Lower-cased extension (with dot) of a raw UTF-8 name, "" when none. Same rules as `FSNode.extensionOf`.
    @inline(__always)
    static func extensionOf(_ name: UnsafeBufferPointer<UInt8>) -> String {
        var dot = -1
        var i = name.count - 1
        while i >= 0 {
            if name[i] == UInt8(ascii: ".") { dot = i; break }
            i -= 1
        }
        if dot < 0 { return "" }
        let len = name.count - dot
        if len > 40 || len <= 1 { return len == 1 ? "." : "" }
        var ascii = true
        for j in dot..<name.count where name[j] >= 0x80 { ascii = false; break }
        if ascii {
            return String(unsafeUninitializedCapacity: len) { buf in
                for j in 0..<len {
                    var c = name[dot + j]
                    if c >= 65 && c <= 90 { c += 32 }
                    buf[j] = c
                }
                return len
            }
        }
        return String(decoding: UnsafeBufferPointer(rebasing: name[dot...]), as: UTF8.self).lowercased()
    }

    /// Reads one directory, creates child nodes, returns the sub-directories to enqueue.
    ///
    /// Incremental rescan (`task.existing != nil`): entries that still exist keep their previous node — files
    /// are updated in place, sub-directories keep their whole sub-tree unless `task.recursive` — new entries get
    /// fresh nodes (new sub-directories are scanned fully) and vanished entries are dropped.
    private func processDirectory(_ task: DirTask, buffer: UnsafeMutableRawPointer, bufSize: Int,
                                  arena: NameArena, localExt: inout [String: Int32], progress local: inout LocalProgress) -> [DirTask] {
        let dir = task.node
        let path = task.path
        if !skipPaths.isEmpty && skipPaths.contains(path) { dir.flags.insert(.mountPoint); return [] }

        // Previous children by name (incremental rescan only). Whatever is left at the end has vanished.
        var existingByName: [String: FSNode]? = nil
        if let old = task.existing {
            var map: [String: FSNode] = [:]
            map.reserveCapacity(old.count)
            for c in old { map[c.name] = c }
            existingByName = map
            dir.flags.subtract([.accessDenied, .dataless, .mountPoint])
        }
        /// Drops the previous children that were not seen again (and releases their sub-trees).
        func dropVanished(_ map: [String: FSNode]) {
            guard !map.isEmpty else { return }
            var gone: [FSNode] = []
            for (_, n) in map {
                forgetVanished(n)
                if n.kind == .directory { gone.append(n) }
            }
            if !gone.isEmpty { queueCond.lock(); removedTrees.append(contentsOf: gone); queueCond.unlock() }
        }

        func markUnreadable() {
            dir.flags.insert(.accessDenied)
            stateLock.withLock {
                readFailures.insert(path)
                _progress.errors = readFailures.count
            }
        }

        var dev = task.dev
        if task.isMountPoint {
            // Decide before opening (opening is what would resolve a trigger / spin up a disk image).
            // Incremental rescan: a directory that cannot be read any more keeps its previous children; its
            // parent's re-read (this pass or the next) drops or re-flags it.
            var st = stat()
            guard stat(path, &st) == 0 else {
                if errno == EACCES || errno == EPERM { markUnreadable() }
                return []
            }
            dev = UInt32(truncatingIfNeeded: st.st_dev)
            if !allowedDevices.contains(dev) {
                dir.flags.insert(.mountPoint)
                if existingByName != nil { queueCond.lock(); removedTrees.append(contentsOf: dir.children); queueCond.unlock(); dir.children = [] }
                return []
            }
        }

        let fd = open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        if fd < 0 {
            switch errno {
            case EDEADLK:
                // dataless (iCloud-evicted) folder: its contents are not on this disk
                dir.flags.insert(.dataless)
            case ENOENT, ENOTDIR, ELOOP:
                break   // vanished or replaced while scanning
            default:
                markUnreadable()
            }
            return []
        }
        defer { close(fd) }
        // No fstat() here: real mount points are always flagged by ATTR_DIR_MOUNTSTATUS in the parent listing
        // (and verified with stat() above before opening); the system/Data volume group shares one st_dev.
        // Every syscall on a directory takes the APFS locks that limit the whole scan, so the cheap ones matter.

        var attrs = attrlist()
        attrs.bitmapcount = u_short(ATTR_BIT_MAP_COUNT)
        attrs.commonattr = attrgroup_t(DiskScanner.ATTR_CMN_RETURNED_ATTRS_ | DiskScanner.ATTR_CMN_NAME_ | DiskScanner.ATTR_CMN_OBJTYPE_ | DiskScanner.ATTR_CMN_MODTIME_ | DiskScanner.ATTR_CMN_FLAGS_ | DiskScanner.ATTR_CMN_FILEID_)
        attrs.dirattr = attrgroup_t(DiskScanner.ATTR_DIR_ENTRYCOUNT_ | DiskScanner.ATTR_DIR_MOUNTSTATUS_)
        attrs.fileattr = attrgroup_t(DiskScanner.ATTR_FILE_LINKCOUNT_ | DiskScanner.ATTR_FILE_TOTALSIZE_ | DiskScanner.ATTR_FILE_ALLOCSIZE_)

        var children: [FSNode] = []
        if task.entryHint > 0 { children.reserveCapacity(Int(task.entryHint)) }
        var subdirs: [DirTask] = []
        var files = 0, folders = 0
        var alloc: Int64 = 0
        let dirPathPrefix = path == "/" ? "/" : path + "/"
        let isRootOfScan = dir.parent == nil && rootPath == "/"
        var cancelled = false
        var received = 0
        let incremental = existingByName != nil
        /// Hard links whose (device, file id) was already counted elsewhere; re-checked once the vanished entries
        /// of this directory are known (the counted link may be one of them).
        var deferredLinks: [(index: Int, key: HardLinkKey, alloc: Int64)] = []

        while true {
            let count = getattrlistbulk(fd, &attrs, buffer, bufSize, DiskScanner.FSOPT_NOFOLLOW_)
            if count < 0 {
                if errno == EINTR { continue }
                if errno == EDEADLK { dir.flags.insert(.dataless); break }
                markUnreadable()
                break
            }
            if count == 0 { break }
            received += Int(count)

            var entry = UnsafeRawPointer(buffer)
            for _ in 0..<Int(count) {
                let entryLength = Int(entry.load(as: UInt32.self))
                var field = entry + 4
                let returned = field.loadUnaligned(as: attribute_set_t.self)
                field += MemoryLayout<attribute_set_t>.size

                var rawName: UnsafePointer<UInt8>? = nil
                var nameLen = 0
                if returned.commonattr & DiskScanner.ATTR_CMN_NAME_ != 0 {
                    let ref = field.loadUnaligned(as: attrreference_t.self)
                    rawName = (field + Int(ref.attr_dataoffset)).assumingMemoryBound(to: UInt8.self)
                    nameLen = max(0, Int(ref.attr_length) - 1)
                    // attr_length counts the NUL terminator; be defensive about names lacking it
                    if nameLen > 0, rawName![nameLen - 1] == 0 { nameLen -= 1 }
                    field += MemoryLayout<attrreference_t>.size
                }
                var objType: UInt32 = 0
                if returned.commonattr & DiskScanner.ATTR_CMN_OBJTYPE_ != 0 {
                    objType = field.loadUnaligned(as: UInt32.self)
                    field += 4
                }
                var mtime: Int64 = 0
                if returned.commonattr & DiskScanner.ATTR_CMN_MODTIME_ != 0 {
                    mtime = field.loadUnaligned(as: Int64.self)   // timespec.tv_sec
                    field += 16
                }
                var cflags: UInt32 = 0
                if returned.commonattr & DiskScanner.ATTR_CMN_FLAGS_ != 0 {
                    cflags = field.loadUnaligned(as: UInt32.self)
                    field += 4
                }
                var fileID: UInt64 = 0
                if returned.commonattr & DiskScanner.ATTR_CMN_FILEID_ != 0 {
                    fileID = field.loadUnaligned(as: UInt64.self)
                    field += 8
                }
                var entryCount: UInt32 = 0
                if returned.dirattr & DiskScanner.ATTR_DIR_ENTRYCOUNT_ != 0 {
                    entryCount = field.loadUnaligned(as: UInt32.self)
                    field += 4
                }
                var mountStatus: UInt32 = 0
                if returned.dirattr & DiskScanner.ATTR_DIR_MOUNTSTATUS_ != 0 {
                    mountStatus = field.loadUnaligned(as: UInt32.self)
                    field += 4
                }
                var linkCount: UInt32 = 1
                if returned.fileattr & DiskScanner.ATTR_FILE_LINKCOUNT_ != 0 {
                    linkCount = field.loadUnaligned(as: UInt32.self)
                    field += 4
                }
                var totalSize: Int64 = 0
                if returned.fileattr & DiskScanner.ATTR_FILE_TOTALSIZE_ != 0 {
                    totalSize = field.loadUnaligned(as: Int64.self)
                    field += 8
                }
                var allocSize: Int64 = 0
                if returned.fileattr & DiskScanner.ATTR_FILE_ALLOCSIZE_ != 0 {
                    allocSize = field.loadUnaligned(as: Int64.self)
                    field += 8
                }
                entry += entryLength

                guard let src = rawName, nameLen > 0 else { continue }
                if src[0] == UInt8(ascii: ".") && (nameLen == 1 || (nameLen == 2 && src[1] == UInt8(ascii: "."))) { continue }
                let storedLen = min(nameLen, Int(UInt16.max))
                let srcBuf = UnsafeBufferPointer(start: src, count: storedLen)

                // Incremental: the node this entry had before (removed from the map → what is left has vanished).
                var reused: FSNode? = nil
                if incremental {
                    reused = existingByName!.removeValue(forKey: String(decoding: srcBuf, as: UTF8.self))
                }

                var flags: NodeFlags = []
                if cflags & DiskScanner.UF_HIDDEN_ != 0 || src[0] == UInt8(ascii: ".") { flags.insert(.hidden) }
                if cflags & (DiskScanner.UF_IMMUTABLE_ | DiskScanner.SF_IMMUTABLE_) != 0 { flags.insert(.readOnly) }
                if cflags & DiskScanner.SF_RESTRICTED_ != 0 { flags.insert(.system) }
                if cflags & DiskScanner.UF_COMPRESSED_ != 0 { flags.insert(.compressed) }
                if cflags & DiskScanner.SF_DATALESS_ != 0 { flags.insert(.dataless) }

                if objType == DiskScanner.VDIR {
                    folders += 1
                    if let old = reused, old.kind == .directory {
                        // Unchanged sub-directory: keep the node and its sub-tree (its own changes arrive as
                        // separate events), unless the whole sub-tree must be re-read.
                        if task.recursive {
                            let childPath = dirPathPrefix + old.name
                            if mountStatus & DiskScanner.DIR_MNTSTATUS_TRIGGER_ == 0 && !flags.contains(.dataless) && !skipPaths.contains(childPath) {
                                subdirs.append(DirTask(node: old, path: childPath, dev: dev, entryHint: Int32(min(entryCount, 1 << 30)),
                                                       isMountPoint: mountStatus & DiskScanner.DIR_MNTSTATUS_MNTPOINT_ != 0 || old.flags.contains(.mountPoint),
                                                       existing: old.children, recursive: true))
                            } else {
                                if !old.children.isEmpty { queueCond.lock(); removedTrees.append(contentsOf: old.children); queueCond.unlock() }
                                old.children = []
                                old.flags.insert(.mountPoint)
                            }
                        }
                        children.append(old)
                        continue
                    }
                    let stored = arena.store(src, count: storedLen)
                    let nameBuf = UnsafeBufferPointer(start: stored, count: storedLen)
                    let node = FSNode(namePtr: stored, nameLen: storedLen, parent: dir, kind: .directory)
                    node.modified = mtime
                    let ext = DiskScanner.extensionOf(nameBuf)
                    if !ext.isEmpty && DiskScanner.packageExtensions.contains(ext) { flags.insert(.package) }
                    let name = node.name
                    let childPath = dirPathPrefix + name
                    if mountStatus & DiskScanner.DIR_MNTSTATUS_TRIGGER_ != 0 {
                        flags.insert(.mountPoint)                      // autofs trigger: never resolve
                    } else if isRootOfScan && (name == "dev" || name == "home" || name == "net" || name == "Network") {
                        flags.insert(.mountPoint)
                    } else if flags.contains(.dataless) {
                        // evicted iCloud folder: nothing of it is on disk, don't fetch it
                    } else {
                        subdirs.append(DirTask(node: node, path: childPath, dev: dev, entryHint: Int32(min(entryCount, 1 << 30)),
                                               isMountPoint: mountStatus & DiskScanner.DIR_MNTSTATUS_MNTPOINT_ != 0))
                    }
                    node.flags = flags
                    children.append(node)
                } else {
                    let kind: NodeKind = objType == DiskScanner.VREG ? .file : (objType == DiskScanner.VLNK ? .symlink : .other)
                    let node: FSNode
                    var wasCountedLink = false
                    if let old = reused, old.kind == kind {
                        node = old
                        wasCountedLink = old.flags.contains(.hardLink) && old.allocated > 0
                    } else {
                        let stored = arena.store(src, count: storedLen)
                        let nameBuf = UnsafeBufferPointer(start: stored, count: storedLen)
                        node = FSNode(namePtr: stored, nameLen: storedLen, parent: dir, kind: kind)
                        let ext = DiskScanner.extensionOf(nameBuf)
                        if let i = localExt[ext] {
                            node.extIndex = i
                        } else {
                            let i = extensions.index(for: ext)
                            localExt[ext] = i
                            node.extIndex = i
                        }
                    }
                    if kind == .symlink { flags.insert(.symlink) }
                    node.modified = mtime
                    node.size = totalSize
                    var allocated = allocSize
                    if flags.contains(.dataless) {
                        allocated = 0                                  // content lives in the cloud
                    } else if linkCount > 1 && kind == .file {
                        flags.insert(.hardLink)
                        if !wasCountedLink {
                            let key = HardLinkKey(dev: dev, fileID: fileID)
                            hardLinkLock.lock()
                            let seen = hardLinks[key] != nil
                            if !seen { hardLinks[key] = ObjectIdentifier(node); hardLinkOwners?[ObjectIdentifier(node)] = key }
                            hardLinkLock.unlock()
                            if seen {
                                allocated = 0
                                if incremental { deferredLinks.append((children.count, key, allocSize)) }
                            }
                        }
                    }
                    node.allocated = allocated
                    node.flags = flags
                    children.append(node)
                    files += 1
                    alloc &+= allocated
                }
            }
            if isCancelled { cancelled = true; break }
            // The parent listing told us how many entries to expect: when they all arrived in this call there is
            // nothing left, and the trailing "0 entries" call (one more trip through the APFS locks per directory,
            // 4 million directories on a full disk) can be skipped.
            if !incremental && task.entryHint > 0 && received == Int(task.entryHint) { break }
        }

        if cancelled, existingByName != nil {
            // Half-read directory: keep the previous children so the tree stays consistent; the caller will
            // rescan it next time.
            return []
        }
        if let map = existingByName {
            dropVanished(map)
            // Links whose counted twin vanished (in this directory or a sub-tree dropped earlier in this pass).
            for d in deferredLinks {
                let node = children[d.index]
                hardLinkLock.lock()
                let claim = hardLinks[d.key] == nil
                if claim { hardLinks[d.key] = ObjectIdentifier(node); hardLinkOwners?[ObjectIdentifier(node)] = d.key }
                hardLinkLock.unlock()
                if claim { node.allocated = d.alloc; alloc &+= d.alloc }
            }
        }

        // Millions of directories: don't keep the growth slack of the children arrays.
        if children.capacity > children.count + max(4, children.count / 4) {
            children = children.withUnsafeBufferPointer { Array($0) }
        }
        dir.children = children
        local.files += files
        local.folders += folders
        local.alloc &+= alloc
        return cancelled ? [] : subdirs
    }
}
