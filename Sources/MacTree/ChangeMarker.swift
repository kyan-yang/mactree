import Foundation
import CoreServices

/// Marks the nodes of a scanned tree whose files changed or vanished after the scan, the way WizTree does:
/// deleted files and folders are shown struck through in red, modified ones in red, until the next rescan.
///
/// The marker watches the scan root with FSEvents. Every event names a directory whose entries changed; the
/// marker `lstat`s the children the tree knows for that directory and compares them with what the scan saw:
///
/// * entry gone (or the directory itself gone)      → `.deleted` (a folder marks its whole sub-tree)
/// * file / link still there but size or date differ → `.changed`
/// * entry present and unchanged                     → marks cleared again (e.g. a file that was restored)
///
/// New entries are not in the tree and cannot be marked; a rescan picks them up. With `sinceWhen` (the journal
/// position recorded when a tree was saved) the FSEvents history is replayed first, so a tree loaded at the next
/// launch shows what changed while MacTree was not running.
///
/// Threading: FSEvents delivers on a private queue, the `lstat` work runs there too, but the tree is only ever
/// read and its flags only ever written on the main thread (in batches, so the UI stays responsive after a
/// large replay). Stop the marker before the tree is released.
final class ChangeMarker {
    let root: FSNode
    let rootPath: String
    /// `rootPath` with symbolic links resolved, the spelling FSEvents uses.
    private let realRootPath: String
    /// Called on the main thread after marks were added or removed.
    var onChange: (() -> Void)?

    private var stream: FSEventStreamRef?
    private let queue = DispatchQueue(label: "MacTree.ChangeMarker", qos: .utility)
    private let lock = UnfairLock()
    private var pending: Set<String> = []          // directories to diff (guarded by lock)
    private var pendingRecursive: Set<String> = [] // sub-trees to diff (guarded by lock)
    private var flushScheduled = false             // guarded by lock
    private var _invalidated: String? = nil        // guarded by lock
    private var _historyDone: Bool                 // guarded by lock
    private var _eventCount = 0                    // guarded by lock
    private var stopped = false                    // main thread
    private var running = false                    // main thread: a batch is in flight
    /// Nodes that currently carry a mark (main thread), so that everything can be cleared cheaply.
    private var marked: Set<FSNode> = []

    /// Above this many directories a "must scan sub-directories" event is not expanded (the diff would take
    /// longer than a rescan); the marker reports itself as invalidated instead.
    static let recursiveLimit = 250_000
    /// Directories diffed per main-thread hop.
    private static let batchSize = 512

    /// Firmlink (source, target) pairs, e.g. ("/Users", "/System/Volumes/Data/Users").
    private static let firmlinks: [(String, String)] = DiskScanner.firmlinkTargets().map { ("/" + $0, "/System/Volumes/Data/" + $0) }

    /// `sinceWhen`: nil watches from now on; a journal event id first replays every change recorded since.
    init(root: FSNode, rootPath: String, sinceWhen: UInt64? = nil) {
        self.root = root
        self.rootPath = DiskScanner.normalizePath(rootPath)
        // FSEvents reports real paths ("/private/tmp/x"); the tree may spell its root through a symlink ("/tmp/x").
        if let real = realpath(self.rootPath, nil) {
            realRootPath = DiskScanner.normalizePath(String(cString: real))
            free(real)
        } else {
            realRootPath = self.rootPath
        }
        _historyDone = sinceWhen == nil
        var context = FSEventStreamContext(version: 0, info: Unmanaged.passUnretained(self).toOpaque(), retain: nil, release: nil, copyDescription: nil)
        let flags = UInt32(kFSEventStreamCreateFlagUseCFTypes | kFSEventStreamCreateFlagNoDefer | kFSEventStreamCreateFlagWatchRoot)
        let since = sinceWhen.map { FSEventStreamEventId($0) } ?? FSEventStreamEventId(kFSEventStreamEventIdSinceNow)
        stream = FSEventStreamCreate(nil, ChangeMarker.callback, &context, [self.rootPath] as CFArray, since,
                                     sinceWhen == nil ? 0.5 : 0.05, FSEventStreamCreateFlags(flags))
        if let s = stream {
            FSEventStreamSetDispatchQueue(s, queue)
            if !FSEventStreamStart(s) { invalidate("FSEvents stream could not be started") }
        } else {
            invalidate("FSEvents stream could not be created")
        }
    }

    deinit { stopStream() }

    /// Stops watching and drops every pending diff. Marks already applied stay on the nodes (call
    /// `clearMarks()` to remove them). Main thread.
    func stop() {
        stopped = true
        stopStream()
        lock.withLock { pending.removeAll(); pendingRecursive.removeAll() }
    }

    private func stopStream() {
        guard let s = stream else { return }
        FSEventStreamStop(s)
        FSEventStreamInvalidate(s)
        FSEventStreamRelease(s)
        stream = nil
    }

    /// Removes every mark from the tree. Main thread.
    func clearMarks() {
        guard !marked.isEmpty else { return }
        for n in marked {
            n.flags.subtract(NodeFlags.changeMarks)
            if n.kind == .directory { ChangeMarker.setSubtree(n, deleted: false) }
        }
        marked.removeAll()
        onChange?()
    }

    /// Number of nodes carrying a mark (a deleted folder counts once). Main thread.
    var markedCount: Int { marked.count }
    /// Why change tracking is unreliable (events dropped, journal too old …), nil while it works.
    var invalidationReason: String? { lock.withLock { _invalidated } }
    /// True once a replayed history has been delivered (always true without `sinceWhen`).
    var historyDone: Bool { lock.withLock { _historyDone } }
    /// True while events are queued or being diffed.
    var isBusy: Bool { running || lock.withLock { !pending.isEmpty || !pendingRecursive.isEmpty } }
    /// Number of FSEvents received (diagnostics).
    var eventCount: Int { lock.withLock { _eventCount } }
    /// The journal position of the last event delivered.
    var latestEventId: UInt64 { stream.map { UInt64(FSEventStreamGetLatestEventId($0)) } ?? 0 }

    private func invalidate(_ reason: String) {
        lock.withLock { if _invalidated == nil { _invalidated = reason } }
    }

    // MARK: - Paths

    /// Maps an FSEvents path onto the spelling used by the scanned tree: the root's real path back to the
    /// root as scanned, and firmlink targets on the Data volume ("/System/Volumes/Data/Users/…", reported by
    /// some producers) to their firmlink ("/Users/…").
    func normalize(_ raw: String) -> String {
        var p = DiskScanner.normalizePath(raw)
        if p.hasPrefix("/System/Volumes/Data/") {
            for (source, target) in ChangeMarker.firmlinks {
                if p == target { p = source; break }
                if p.hasPrefix(target + "/") { p = source + p.dropFirst(target.count); break }
            }
        }
        if realRootPath != rootPath {
            if p == realRootPath { p = rootPath }
            else if p.hasPrefix(realRootPath == "/" ? "/" : realRootPath + "/") { p = rootPath + p.dropFirst(realRootPath.count) }
        }
        return p
    }

    // MARK: - FSEvents

    private static let callback: FSEventStreamCallback = { _, info, count, eventPaths, eventFlags, _ in
        guard let info = info else { return }
        let marker = Unmanaged<ChangeMarker>.fromOpaque(info).takeUnretainedValue()
        guard let paths = unsafeBitCast(eventPaths, to: NSArray.self) as? [String] else { return }
        marker.handle(paths: paths, flags: eventFlags, count: count)
    }

    private func handle(paths: [String], flags: UnsafePointer<FSEventStreamEventFlags>, count: Int) {
        let mustScan = UInt32(kFSEventStreamEventFlagMustScanSubDirs)
        let rootChanged = UInt32(kFSEventStreamEventFlagRootChanged)
        let historyDone = UInt32(kFSEventStreamEventFlagHistoryDone)
        let mountFlags = UInt32(kFSEventStreamEventFlagMount | kFSEventStreamEventFlagUnmount)
        lock.lock()
        for i in 0..<min(count, paths.count) {
            let f = flags[i]
            if f & historyDone != 0 { _historyDone = true; if f & mustScan == 0 { continue } }
            let p = normalize(paths[i])
            _eventCount += 1
            if f & rootChanged != 0 {
                // The scan root was removed, renamed or replaced: check the root itself.
                pending.insert(rootPath)
                continue
            }
            if f & mustScan != 0 {
                pendingRecursive.insert(p)
            } else if f & mountFlags != 0 {
                pendingRecursive.insert(p)
                pending.insert((p as NSString).deletingLastPathComponent)
            } else {
                pending.insert(p)
            }
        }
        let schedule = !flushScheduled
        flushScheduled = true
        lock.unlock()
        if schedule {
            // Coalesce bursts (a large copy or delete produces thousands of events) before touching the tree.
            queue.asyncAfter(deadline: .now() + 0.3) { [weak self] in
                self?.lock.withLock { self?.flushScheduled = false }
                DispatchQueue.main.async { self?.processNextBatch() }
            }
        }
    }

    // MARK: - Diffing

    /// What the scan recorded for one entry; compared against `lstat` off the main thread.
    private struct Entry {
        let node: FSNode
        let path: String
        let kind: NodeKind
        let size: Int64
        let modified: Int64
    }

    /// Takes a batch of pending directories, snapshots their children (main thread), stats them on the
    /// background queue and applies the marks back on the main thread; repeats while work is pending.
    private func processNextBatch() {
        guard !stopped, !running else { return }
        var dirs: [String] = []
        lock.lock()
        // Expand "must scan sub-directories" requests into their directories first (bounded).
        if !pendingRecursive.isEmpty {
            let rec = pendingRecursive
            pendingRecursive.removeAll()
            lock.unlock()
            var expanded: Set<String> = []
            var tooMany = false
            for p in rec {
                guard let node = node(atPath: p) else { pending.insert((p as NSString).deletingLastPathComponent); continue }
                expanded.insert(p)
                if node.kind == .directory {
                    node.forEachNode { n in
                        if n.kind == .directory && n !== node && expanded.count <= ChangeMarker.recursiveLimit { expanded.insert(n.path) }
                    }
                }
                if expanded.count > ChangeMarker.recursiveLimit { tooMany = true; break }
            }
            lock.lock()
            if tooMany {
                if _invalidated == nil { _invalidated = "too many changes to track (\(Format.count(expanded.count))+ folders)" }
                // Keep at least the directories themselves: their own entries are still cheap to check.
                for p in rec { pending.insert(p) }
            } else {
                pending.formUnion(expanded)
            }
        }
        var it = pending.makeIterator()
        while dirs.count < ChangeMarker.batchSize, let p = it.next() { dirs.append(p) }
        for p in dirs { pending.remove(p) }
        lock.unlock()
        guard !dirs.isEmpty else { return }

        // Main thread: snapshot what the tree knows about these directories.
        var entries: [Entry] = []
        var dirEntries: [Entry] = []
        for p in dirs {
            guard let node = node(atPath: p) else { continue }
            if node.kind != .directory { continue }
            dirEntries.append(Entry(node: node, path: p, kind: .directory, size: 0, modified: 0))
            let prefix = p == "/" ? "/" : p + "/"
            for c in node.children {
                entries.append(Entry(node: c, path: prefix + c.name, kind: c.kind, size: c.size, modified: c.modified))
            }
        }
        running = true
        queue.async { [weak self] in
            var updates: [(FSNode, NodeFlags)] = []
            var st = stat()
            // A directory that vanished marks its sub-tree; its entries need no individual check then.
            var goneDirs: Set<FSNode> = []
            for d in dirEntries {
                if lstat(d.path, &st) != 0 && errno == ENOENT {
                    goneDirs.insert(d.node); updates.append((d.node, .deleted))
                } else {
                    updates.append((d.node, []))
                }
            }
            for e in entries {
                if let p = e.node.parent, goneDirs.contains(p) { continue }
                let mark: NodeFlags
                if lstat(e.path, &st) != 0 {
                    mark = errno == ENOENT || errno == ENOTDIR ? .deleted : []
                } else {
                    let mode = st.st_mode & S_IFMT
                    switch e.kind {
                    case .directory:
                        mark = mode == S_IFDIR ? [] : .deleted          // replaced by a file: the folder is gone
                    case .file, .symlink, .other:
                        let kindMatches = (e.kind == .file && mode == S_IFREG) || (e.kind == .symlink && mode == S_IFLNK)
                            || (e.kind == .other && mode != S_IFREG && mode != S_IFLNK && mode != S_IFDIR)
                        if !kindMatches { mark = .deleted }
                        else if Int64(st.st_size) != e.size || Int64(st.st_mtimespec.tv_sec) != e.modified { mark = .changed }
                        else { mark = [] }
                    default:
                        mark = []
                    }
                }
                updates.append((e.node, mark))
            }
            DispatchQueue.main.async { self?.apply(updates) }
        }
    }

    /// Applies the diff results (main thread) and continues with the next batch.
    private func apply(_ updates: [(FSNode, NodeFlags)]) {
        running = false
        guard !stopped else { return }
        var changed = false
        for (node, mark) in updates {
            let old = node.flags.intersection(NodeFlags.changeMarks)
            if old == mark { continue }
            changed = true
            node.flags.subtract(NodeFlags.changeMarks)
            node.flags.formUnion(mark)
            if node.kind == .directory && (old.contains(.deleted) || mark.contains(.deleted)) {
                ChangeMarker.setSubtree(node, deleted: mark.contains(.deleted))
            }
            if mark.isEmpty { marked.remove(node) } else { marked.insert(node) }
        }
        if changed { onChange?() }
        let more = lock.withLock { !pending.isEmpty || !pendingRecursive.isEmpty }
        if more { DispatchQueue.main.async { [weak self] in self?.processNextBatch() } }
    }

    /// Marks (or unmarks) every node below `dir` as deleted; `dir` itself is handled by the caller.
    private static func setSubtree(_ dir: FSNode, deleted: Bool) {
        var stack: [FSNode] = dir.children
        while let n = stack.popLast() {
            if deleted { n.flags.subtract(NodeFlags.changeMarks); n.flags.insert(.deleted) } else { n.flags.remove(.deleted) }
            if !n.children.isEmpty { stack.append(contentsOf: n.children) }
        }
    }

    private func node(atPath p: String) -> FSNode? {
        root.node(atPath: p)
    }
}
