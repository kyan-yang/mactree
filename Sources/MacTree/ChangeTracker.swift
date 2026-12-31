import Foundation
import CoreServices

/// Watches a scanned tree for changes with FSEvents so that "Rescan" only has to re-read the folders that
/// changed instead of walking the whole disk again (the macOS counterpart of WizTree's NTFS journal tricks).
///
/// * FSEvents reports one event per *directory* whose entries changed (create/delete/rename/resize of an entry),
///   which is exactly the unit the scanner re-reads; a new sub-tree produces one event per directory in it.
/// * The stream is started *before* the full scan, so changes racing the scan are caught as well (they cost one
///   redundant directory read on the next rescan).
/// * Paths on the Data volume arrive through their firmlinks ("/Users/…"), the way the tree stores them; the raw
///   "/System/Volumes/Data/…" spelling is normalised just in case.
/// * When fseventsd reports lost events ("must scan sub-directories") the affected sub-tree is re-read completely;
///   if that happens for the root, or the event ids wrapped, or the root moved, the tracker invalidates itself and
///   the next rescan is a full scan.
final class ChangeTracker {
    let rootPath: String
    /// `rootPath` with symbolic links resolved: FSEvents reports real paths ("/private/tmp/x") even when the
    /// tree spells its root through a link ("/tmp/x").
    private let realRootPath: String
    private var stream: FSEventStreamRef?
    private let queue = DispatchQueue(label: "MacTree.FSEvents")
    private let lock = UnfairLock()
    private var dirty: Set<String> = []
    private var recursive: Set<String> = []
    private var _invalidated: String? = nil
    private var eventCount = 0
    private var _historyDone = false
    private var historyStart = Date()
    private var onHistoryDone: (() -> Void)? = nil
    /// The FSEvents id from which this tracker has seen everything (captured before the stream started).
    let startEventId: UInt64
    /// Historical replay: give up (full scan instead) beyond this many replayed events / seconds.
    static let maxHistoryEvents = 400_000
    static let maxHistorySeconds: TimeInterval = 30

    /// Firmlink (source, target) pairs, e.g. ("/Users", "/System/Volumes/Data/Users").
    private static let firmlinks: [(String, String)] = {
        var pairs: [(String, String)] = []
        for t in DiskScanner.firmlinkTargets() {
            pairs.append(("/" + t, "/System/Volumes/Data/" + t))
        }
        return pairs
    }()

    /// `sinceWhen`: nil watches from now on; an event id (from a cached scan) first replays the journal from
    /// that id — `historyDone` / `waitForHistory` tell when the replay is complete.
    init(rootPath: String, extraPaths: [String] = [], sinceWhen: UInt64? = nil) {
        self.rootPath = DiskScanner.normalizePath(rootPath)
        if let real = realpath(self.rootPath, nil) {
            realRootPath = DiskScanner.normalizePath(String(cString: real))
            free(real)
        } else {
            realRootPath = self.rootPath
        }
        var paths = [self.rootPath]
        for p in extraPaths where !paths.contains(p) { paths.append(p) }
        let current = FSEventsGetCurrentEventId()
        startEventId = sinceWhen ?? current
        _historyDone = sinceWhen == nil
        if let s = sinceWhen, s > current { _invalidated = "cached event id is newer than the journal" }
        var context = FSEventStreamContext(version: 0, info: Unmanaged.passUnretained(self).toOpaque(), retain: nil, release: nil, copyDescription: nil)
        let flags = UInt32(kFSEventStreamCreateFlagUseCFTypes | kFSEventStreamCreateFlagNoDefer | kFSEventStreamCreateFlagWatchRoot)
        stream = FSEventStreamCreate(nil, ChangeTracker.callback, &context, paths as CFArray,
                                     sinceWhen.map { FSEventStreamEventId($0) } ?? FSEventStreamEventId(kFSEventStreamEventIdSinceNow),
                                     sinceWhen == nil ? 0.5 : 0.05, FSEventStreamCreateFlags(flags))
        if let s = stream {
            FSEventStreamSetDispatchQueue(s, queue)
            if !FSEventStreamStart(s) { invalidate("FSEvents stream could not be started") }
        } else {
            invalidate("FSEvents stream could not be created")
        }
    }

    deinit { stop() }

    func stop() {
        guard let s = stream else { return }
        FSEventStreamStop(s)
        FSEventStreamInvalidate(s)
        FSEventStreamRelease(s)
        stream = nil
    }

    /// Why the tracker cannot be used for an incremental rescan, nil while it is usable.
    var invalidationReason: String? { lock.withLock { _invalidated } }
    var isValid: Bool { invalidationReason == nil }

    /// Number of change events seen so far (diagnostics).
    var changeCount: Int { lock.withLock { eventCount } }

    /// True once a historical replay finished (always true for a tracker watching from now on).
    var historyDone: Bool { lock.withLock { _historyDone || _invalidated != nil } }

    /// Calls `body` on the main queue as soon as the historical replay is complete (immediately if it is).
    func waitForHistory(_ body: @escaping () -> Void) {
        let done: Bool = lock.withLock {
            if _historyDone || _invalidated != nil { return true }
            onHistoryDone = body
            return false
        }
        if done { DispatchQueue.main.async(execute: body) }
    }

    /// The id of the newest event seen by this tracker (everything up to it is in the snapshot).
    var latestEventId: UInt64 {
        guard let s = stream else { return startEventId }
        let id = FSEventStreamGetLatestEventId(s)
        return id == 0 || id == UInt64(kFSEventStreamEventIdSinceNow) ? startEventId : max(id, startEventId)
    }

    /// The changes seen so far, or nil when the tracker was invalidated. The sets are left in place: call
    /// `commit(_:)` once the rescan of those directories succeeded. `eventId` is the journal position the
    /// snapshot corresponds to (store it with a cached tree).
    func snapshot() -> (dirty: [String], recursive: [String], eventId: UInt64)? {
        lock.withLock {
            if _invalidated != nil { return nil }
            let id = stream.map { FSEventStreamGetLatestEventId($0) } ?? 0
            return (Array(dirty), Array(recursive), id == 0 || id == UInt64(kFSEventStreamEventIdSinceNow) ? startEventId : max(id, startEventId))
        }
    }

    /// Forgets the changes contained in `snapshot` (they have been re-read); changes reported since stay.
    func commit(_ snapshot: (dirty: [String], recursive: [String], eventId: UInt64)) {
        lock.withLock {
            dirty.subtract(snapshot.dirty)
            recursive.subtract(snapshot.recursive)
        }
    }

    private func invalidate(_ reason: String) {
        lock.withLock { if _invalidated == nil { _invalidated = reason } }
    }

    /// Maps an FSEvents path onto the spelling used by the scanned tree.
    static func normalize(_ raw: String) -> String {
        var p = DiskScanner.normalizePath(raw)
        if p.hasPrefix("/System/Volumes/Data/") {
            for (source, target) in firmlinks {
                if p == target { p = source; break }
                if p.hasPrefix(target + "/") { p = source + p.dropFirst(target.count); break }
            }
        }
        return p
    }

    /// `normalize` plus the root's real path mapped back to the root as scanned (FSEvents resolves links).
    func normalizeEvent(_ raw: String) -> String {
        let p = ChangeTracker.normalize(raw)
        if realRootPath != rootPath {
            if p == realRootPath { return rootPath }
            if p.hasPrefix(realRootPath == "/" ? "/" : realRootPath + "/") { return rootPath + p.dropFirst(realRootPath.count) }
        }
        return p
    }

    private static let callback: FSEventStreamCallback = { _, info, count, eventPaths, eventFlags, _ in
        guard let info = info else { return }
        let tracker = Unmanaged<ChangeTracker>.fromOpaque(info).takeUnretainedValue()
        guard let paths = unsafeBitCast(eventPaths, to: NSArray.self) as? [String] else { return }
        tracker.handle(paths: paths, flags: eventFlags, count: count)
    }

    private func handle(paths: [String], flags: UnsafePointer<FSEventStreamEventFlags>, count: Int) {
        let mustScan = UInt32(kFSEventStreamEventFlagMustScanSubDirs)
        let wrapped = UInt32(kFSEventStreamEventFlagEventIdsWrapped)
        let rootChanged = UInt32(kFSEventStreamEventFlagRootChanged)
        let mountFlags = UInt32(kFSEventStreamEventFlagMount | kFSEventStreamEventFlagUnmount)
        let historyDone = UInt32(kFSEventStreamEventFlagHistoryDone)
        lock.lock()
        var finished: (() -> Void)? = nil
        defer { lock.unlock(); if let f = finished { DispatchQueue.main.async(execute: f) } }
        if !_historyDone && _invalidated == nil {
            if eventCount > ChangeTracker.maxHistoryEvents { _invalidated = "too many changes since the last scan" }
            else if Date().timeIntervalSince(historyStart) > ChangeTracker.maxHistorySeconds { _invalidated = "journal replay took too long" }
            if _invalidated != nil { finished = onHistoryDone; onHistoryDone = nil }
        }
        for i in 0..<min(count, paths.count) {
            let f = flags[i]
            if f & wrapped != 0 { _invalidated = _invalidated ?? "event ids wrapped"; continue }
            if f & rootChanged != 0 { _invalidated = _invalidated ?? "scan root changed"; continue }
            if f & historyDone != 0 {
                if !_historyDone { _historyDone = true; finished = onHistoryDone; onHistoryDone = nil }
                if f & mustScan == 0 { continue }
            }
            let p = normalizeEvent(paths[i])
            eventCount += 1
            if f & mustScan != 0 {
                // Dropped events: fseventsd cannot say what changed below this directory.
                if p == rootPath || rootPath.hasPrefix(p == "/" ? "/" : p + "/") {
                    _invalidated = _invalidated ?? "too many changes (events dropped)"
                } else {
                    recursive.insert(p)
                }
            } else if f & mountFlags != 0 {
                // A volume appeared or disappeared under this directory: the directory and its parent changed.
                recursive.insert(p)
                dirty.insert((p as NSString).deletingLastPathComponent)
            } else {
                dirty.insert(p)
            }
        }
    }
}
