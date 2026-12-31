// Command-line harness for the MacTree scanner (no UI). Build with scripts/verify_scan.sh or:
//   mkdir -p build/cli && cp scripts/scan_cli.swift build/cli/main.swift && \
//   swiftc -O -wmo -o build/scan_cli build/cli/main.swift \
//       Sources/MacTree/{DiskAccess,Scanner,FSNode,FileTypes,Volumes,Formatting,CSVExport,ChangeTracker,ScanCache,ChangeMarker}.swift
// (swiftc only accepts top-level code in a file called main.swift.)
//
// Usage:
//   scan_cli <path> [--workers N] [--cancel-after-ms N] [--subtree P]... [--list P] [--rss] [--release]
//                   [--export FILE] [--import FILE]
//   scan_cli --deep-test DEPTH [--naive]     synthetic tree teardown test
//   scan_cli --volumes                        print Volumes.mounted()
//   scan_cli --fda                            check this process's effective Full Disk Access
//
// Prints one "RESULT" line with files, folders, size, allocated, errors and duration, one "SUBTREE" line per
// --subtree path (counts of that folder inside the scan), and RSS figures when --rss is given.
import Foundation
import AppKit

// MARK: - Stubs for the AppKit-facing parts that CSVExport.swift talks to (the real ones live in AppModel.swift)

enum AboutInfo { static let version = "1.0.0" }

final class AppModel {
    static let shared = AppModel()
    var imported: ScanResult?
    var importedStatus = ""
    func setStatusText(_ text: String, fraction: Double? = nil) { /* progress; quiet in the harness */ }
    var isImporting = true
    func beginImport(name: String) -> Bool { true }
    static func releaseInBackground(_ result: ScanResult) { FSNode.releaseTree(result.root) }
    func failImport(message: String) { importedStatus = message }
    func beginExport(root: FSNode) {}
    func endExport(root: FSNode) {}
    func loadImportedTree(_ result: ScanResult, statusText: String) { imported = result; importedStatus = statusText }
}

// MARK: - Helpers

func residentMB() -> Double {
    var info = mach_task_basic_info()
    var count = mach_msg_type_number_t(MemoryLayout<mach_task_basic_info>.size / MemoryLayout<natural_t>.size)
    let kr = withUnsafeMutablePointer(to: &info) {
        $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
            task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), $0, &count)
        }
    }
    return kr == KERN_SUCCESS ? Double(info.resident_size) / 1048576 : -1
}

func footprintMB() -> Double {
    var info = task_vm_info_data_t()
    var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
    let kr = withUnsafeMutablePointer(to: &info) {
        $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
            task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
        }
    }
    return kr == KERN_SUCCESS ? Double(info.phys_footprint) / 1048576 : -1
}

func fmtBytes(_ b: Int64) -> String { "\(b) (\(Format.size(b)))" }

func printNode(_ n: FSNode, indent: String = "") {
    let kind: String
    switch n.kind { case .file: kind = "F"; case .directory: kind = "D"; case .symlink: kind = "L"; default: kind = "?" }
    var extra = ""
    if n.kind == .directory { extra = " files=\(n.fileCount) folders=\(n.folderCount)" }
    print("\(indent)\(kind) \(n.name)\tsize=\(n.size)\talloc=\(n.allocated)\tattr=\(n.flags.attributeString)\tmod=\(n.modified)\(extra)")
}

// MARK: - Argument parsing

var args = Array(CommandLine.arguments.dropFirst())
func takeOption(_ name: String) -> String? {
    guard let i = args.firstIndex(of: name), i + 1 < args.count else { return nil }
    let v = args[i + 1]; args.removeSubrange(i...(i + 1)); return v
}
func takeFlag(_ name: String) -> Bool {
    guard let i = args.firstIndex(of: name) else { return false }
    args.remove(at: i); return true
}
func takeAll(_ name: String) -> [String] {
    var out: [String] = []
    while let v = takeOption(name) { out.append(v) }
    return out
}

let deepTest = takeOption("--deep-test").flatMap { Int($0) }
let naive = takeFlag("--naive")
let showVolumes = takeFlag("--volumes")
let showFDA = takeFlag("--fda")
let workers = takeOption("--workers")
let cancelAfter = takeOption("--cancel-after-ms").flatMap { Int($0) }
let subtrees = takeAll("--subtree")
let listPath = takeOption("--list")
let wantRSS = takeFlag("--rss")
let wantRelease = takeFlag("--release")
let exportPath = takeOption("--export")
let importPath = takeOption("--import")
let quiet = takeFlag("--quiet")

if let w = workers { setenv("MACTREE_WORKERS", w, 1) }

// MARK: - Modes

if showVolumes {
    for v in Volumes.mounted() {
        print("\(v.displayName)\ttotal=\(fmtBytes(v.total))\tfree=\(fmtBytes(v.free))\tpurgeable=\(fmtBytes(v.purgeable))\tused=\(Format.size(v.used)) \(Format.percentParen(v.usedPercent))")
    }
    exit(0)
}

if showFDA {
    print("Full Disk Access for this process: \(DiskAccess.current())")
    exit(0)
}

/// Builds a chain root -> d0 -> d1 -> … (`depth` levels, one file per level) and returns it boxed, so that
/// no global keeps it alive.
func buildDeepTree(depth: Int) -> NSMutableArray {
    let root = FSNode(name: "/synthetic", parent: nil, kind: .directory)
    var cur = root
    for i in 0..<depth {
        let d = FSNode(name: "d\(i)", parent: cur, kind: .directory)
        let f = FSNode(name: "f\(i).dat", parent: cur, kind: .file)
        f.size = 1000; f.allocated = 1024
        cur.children = [d, f]
        cur = d
    }
    root.aggregate()
    print("DEEP built depth=\(depth) files=\(root.fileCount) folders=\(root.folderCount) alloc=\(root.allocated) deepest path length=\(cur.path.utf8.count)")
    return NSMutableArray(object: root)
}

if let depth = deepTest {
    let before = residentMB()
    let box = buildDeepTree(depth: depth)
    let built = residentMB()
    // Release on a thread with the default 512 KB secondary-thread stack (what a GCD global queue gives you).
    let done = DispatchSemaphore(value: 0)
    let t = Thread {
        var r: FSNode? = (box[0] as! FSNode)
        box.removeAllObjects()
        if naive {
            r = nil          // plain drop: recursive deinit chain — overflows the stack for deep trees
        } else {
            FSNode.releaseTree(r!)
            r = nil
        }
        done.signal()
    }
    t.stackSize = 512 * 1024
    t.start()
    done.wait()
    print("DEEP released (\(naive ? "naive drop" : "FSNode.releaseTree")) OK, rss before=\(String(format: "%.1f", before)) built=\(String(format: "%.1f", built)) after=\(String(format: "%.1f", residentMB())) MB")
    exit(0)
}

if let file = importPath {
    let t0 = Date()
    let r = CSVImporter.parse(url: URL(fileURLWithPath: file)) { _, _ in /* progress */ }
    switch r {
    case .failure(let e): print("IMPORT failed: \(e.localizedDescription)"); exit(1)
    case .success(let res):
        print("IMPORT rows-> root=\(res.rootPath) volume=\(res.volume.displayName) total=\(res.volume.total) isVolumeScan=\(res.isVolumeScan) files=\(res.fileCount) folders=\(res.folderCount) size=\(res.root.size) alloc=\(res.root.allocated) exts=\(res.extensions.count) in \(String(format: "%.2f", Date().timeIntervalSince(t0)))s")
        for p in subtrees {
            if let n = res.root.node(atPath: p) { print("SUBTREE \(p): files=\(n.fileCount) folders=\(n.folderCount) size=\(n.size) alloc=\(n.allocated) attr=\(n.flags.attributeString)") }
            else { print("SUBTREE \(p): not found") }
        }
        if let lp = listPath, let n = res.root.node(atPath: lp) {
            printNode(n)
            for c in n.children { printNode(c, indent: "  ") }
        }
    }
    exit(0)
}

// MARK: - Incremental rescan test
//
//   scan_cli --incremental-test ROOT       full scan of ROOT with a change tracker, mutate a temp folder inside ROOT,
//                                          incremental rescan, then compare with a fresh full scan (exit 1 on mismatch)

/// One line per node of a sub-tree: relative path, kind, size, allocated, attributes (sorted for comparison).
func signature(_ node: FSNode) -> [String] {
    var lines: [String] = []
    let base = node.path
    node.forEachNode { n in
        let rel = String(n.path.dropFirst(base.count))
        lines.append("\(rel)\t\(n.kind)\t\(n.size)\t\(n.allocated)\t\(n.flags.attributeString)")
    }
    return lines.sorted()
}

/// Prints the sub-trees (up to `depth` levels) whose file count or allocated size differs between two trees.
func diffTrees(_ a: FSNode, _ b: FSNode, depth: Int, limit: Int = 12) {
    var lines: [(Int, String)] = []
    func walk(_ x: FSNode, _ y: FSNode, _ level: Int) {
        let byName = Dictionary(y.children.map { ($0.name, $0) }, uniquingKeysWith: { f, _ in f })
        for c in x.children where c.kind == .directory {
            guard let d = byName[c.name] else { lines.append((Int(c.fileCount), "only in first: \(c.path) files=\(c.fileCount)")); continue }
            if c.fileCount != d.fileCount || c.allocated != d.allocated {
                lines.append((abs(Int(c.fileCount) - Int(d.fileCount)), "\(c.path): files \(c.fileCount) vs \(d.fileCount), alloc \(c.allocated) vs \(d.allocated), attr '\(c.flags.attributeString)' vs '\(d.flags.attributeString)'"))
                if level < depth { walk(c, d, level + 1) }
            }
        }
        for d in y.children where d.kind == .directory && x.child(named: d.name) == nil { lines.append((Int(d.fileCount), "only in second: \(d.path) files=\(d.fileCount)")) }
    }
    walk(a, b, 1)
    for (_, l) in lines.sorted(by: { $0.0 > $1.0 }).prefix(limit) { print("   DIFF \(l)") }
}

func fullScan(_ path: String) -> ScanResult {
    let done = DispatchSemaphore(value: 0)
    var r: Result<ScanResult, Error>?
    let t = Thread { r = DiskScanner(rootPath: path).runSynchronously(); done.signal() }
    t.stackSize = 16 << 20; t.start(); done.wait()
    switch r! {
    case .failure(let e): print("scan failed: \(e.localizedDescription)"); exit(1)
    case .success(let res): return res
    }
}

/// Waits until the tracker has been quiet for a moment (FSEvents latency is 0.5 s).
func settle(_ tracker: ChangeTracker, minimum: Int) {
    var last = -1
    var quiet = 0
    for _ in 0..<60 {
        Thread.sleep(forTimeInterval: 0.25)
        let c = tracker.changeCount
        if c == last && c >= minimum { quiet += 1; if quiet >= 4 { return } } else { quiet = 0 }
        last = c
    }
}

// MARK: - Scan cache test
//
//   scan_cli --cache-test ROOT     full scan → write cache → load cache → compare every node; then mutate a temp
//                                  folder, replay the FSEvents journal from the cached id, rescan incrementally
//                                  and compare with a fresh scan (exit 1 on mismatch)

if let cacheRoot = takeOption("--cache-test") {
    let fm = FileManager.default
    let tmp = cacheRoot + "/mactree_cache_test_\(getpid())"
    func write(_ rel: String, _ bytes: Int) {
        let p = tmp + "/" + rel
        try? fm.createDirectory(atPath: (p as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        fm.createFile(atPath: p, contents: Data(repeating: 0x42, count: bytes))
    }
    try? fm.removeItem(atPath: tmp)
    write("a.txt", 50_000); write("sub/b.bin", 700_000); write("hl1.dat", 300_000); link(tmp + "/hl1.dat", tmp + "/hl2.dat")
    var failures = 0

    let tracker = ChangeTracker(rootPath: cacheRoot)
    let first = fullScan(cacheRoot)
    print("CACHETEST scan: files=\(first.fileCount) folders=\(first.folderCount) alloc=\(first.root.allocated) in \(String(format: "%.2f", first.duration))s")
    let tw = Date()
    let size: Int
    do { size = try ScanCache.write(first, eventId: tracker.startEventId) } catch { print("CACHETEST write failed: \(error)"); exit(1) }
    let writeTime = Date().timeIntervalSince(tw)
    let tl = Date()
    let loaded: ScanResult, header: ScanCache.Header
    do { (loaded, header) = try ScanCache.load(rootPath: cacheRoot) } catch { print("CACHETEST load failed: \(error)"); exit(1) }
    let loadTime = Date().timeIntervalSince(tl)
    print("CACHETEST write \(String(format: "%.2f", writeTime))s (\(Format.size(Int64(size))), \(String(format: "%.1f", Double(size) / Double(max(1, header.nodeCount)))) bytes/node), load \(String(format: "%.2f", loadTime))s (\(Format.count(Int(header.nodeCount))) nodes, \(Format.count(Int(Double(header.nodeCount) / max(0.001, loadTime)))) nodes/s), eventId=\(header.eventId) uuid=\(header.deviceUUID)")
    let sa = signature(first.root), sb = signature(loaded.root)
    let same = sa == sb && first.extensions.names == loaded.extensions.names && first.fileCount == loaded.fileCount && first.folderCount == loaded.folderCount
    print("CACHETEST round trip: \(same ? "IDENTICAL" : "DIFFERENT") (\(sa.count) vs \(sb.count) nodes, \(first.extensions.count) vs \(loaded.extensions.count) extensions, hard links \(first.state!.hardLinks.count) vs \(loaded.state!.hardLinks.count))")
    if !same {
        failures += 1
        for l in Set(sa).symmetricDifference(Set(sb)).sorted().prefix(20) { print("   \(sa.contains(l) ? "scan " : "cache") \(l)") }
    }
    // child order (sorted by allocated size) must survive as well
    var orderBad = 0
    loaded.root.forEachNode { n in
        if n.kind == .directory, n.children.count > 1 {
            for i in 1..<n.children.count where n.children[i - 1].allocated < n.children[i].allocated { orderBad += 1; break }
        }
    }
    if orderBad > 0 { failures += 1; print("   \(orderBad) directories with children out of order") }

    // mutate, then revive the loaded tree the way the app does at launch: replay the journal from the cached id
    try? fm.removeItem(atPath: tmp + "/a.txt"); write("new/c.txt", 123_000); write("sub/b.bin", 10)
    try? fm.removeItem(atPath: tmp + "/hl1.dat")
    settle(tracker, minimum: 1)
    tracker.stop()
    let replay = ChangeTracker(rootPath: cacheRoot, sinceWhen: header.eventId)
    let tr = Date()
    while !replay.historyDone && Date().timeIntervalSince(tr) < 40 { Thread.sleep(forTimeInterval: 0.05) }
    let replayTime = Date().timeIntervalSince(tr)
    settle(replay, minimum: 1)
    guard let snap = replay.snapshot() else { print("CACHETEST replay invalid: \(replay.invalidationReason ?? "?")"); exit(1) }
    print("CACHETEST journal replay: done=\(replay.historyDone) in \(String(format: "%.2f", replayTime))s, \(replay.changeCount) events, dirty=\(snap.dirty.count) recursive=\(snap.recursive.count), tmp dirs=\(snap.dirty.filter { $0.hasPrefix(tmp) }.map { String($0.dropFirst(tmp.count)) }.sorted())")
    let inc = DiskScanner(rootPath: cacheRoot, extensions: loaded.extensions)
    guard case .success(let r1) = inc.runIncrementalSynchronously(previous: loaded, dirty: snap.dirty, recursive: snap.recursive) else { print("incremental failed"); exit(1) }
    let fresh = fullScan(cacheRoot)
    let ta = signature(r1.root.node(atPath: tmp)!), tb = signature(fresh.root.node(atPath: tmp)!)
    print("CACHETEST revived + incremental: \(String(format: "%.3f", r1.duration))s (\(r1.rescannedFolders) folders re-read); tmp subtree \(ta == tb ? "IDENTICAL" : "DIFFERENT"); totals inc=\(r1.fileCount)/\(r1.folderCount)/\(r1.root.allocated) fresh=\(fresh.fileCount)/\(fresh.folderCount)/\(fresh.root.allocated)")
    if ta != tb { failures += 1; for l in Set(ta).symmetricDifference(Set(tb)).sorted().prefix(20) { print("   \(ta.contains(l) ? "inc  " : "fresh") \(l)") } }
    if r1.fileCount != fresh.fileCount || r1.root.allocated != fresh.root.allocated { diffTrees(r1.root, fresh.root, depth: 3) }
    replay.stop()
    try? fm.removeItem(atPath: tmp)
    ScanCache.remove(forRoot: cacheRoot)
    print(failures == 0 ? "CACHETEST PASS" : "CACHETEST FAIL (\(failures))")
    exit(failures == 0 ? 0 : 1)
}

if let cmpRoot = takeOption("--compare") {
    let a = fullScan(cmpRoot), b = fullScan(cmpRoot)
    print("COMPARE two consecutive full scans of \(cmpRoot): \(a.fileCount)/\(a.folderCount)/\(a.root.allocated) vs \(b.fileCount)/\(b.folderCount)/\(b.root.allocated) in \(String(format: "%.2f", a.duration))s / \(String(format: "%.2f", b.duration))s")
    diffTrees(a.root, b.root, depth: 4)
    exit(0)
}

if let testRoot = takeOption("--incremental-test") {
    let fm = FileManager.default
    let tmp = testRoot + "/mactree_inc_test_\(getpid())"
    func write(_ rel: String, _ bytes: Int) {
        let p = tmp + "/" + rel
        try? fm.createDirectory(atPath: (p as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        fm.createFile(atPath: p, contents: Data(repeating: 0x41, count: bytes))
    }
    try? fm.removeItem(atPath: tmp)
    write("a.txt", 100_000); write("b.log", 5_000); write("sub/c.bin", 2_000_000); write("sub/deep/d.txt", 1_000)
    write("hl1.dat", 1_000_000); link(tmp + "/hl1.dat", tmp + "/hl2.dat")
    write("empty/.keep", 0)

    var failures = 0
    func check(_ label: String, _ inc: ScanResult, _ fresh: ScanResult) {
        let a = signature(inc.root.node(atPath: tmp)!), b = signature(fresh.root.node(atPath: tmp)!)
        let sameTmp = a == b
        let sameTotals = inc.fileCount == fresh.fileCount && inc.folderCount == fresh.folderCount && inc.root.allocated == fresh.root.allocated && inc.root.size == fresh.root.size
        print("INCTEST \(label): incremental \(String(format: "%.3f", inc.duration))s (\(inc.rescannedFolders) folders re-read) vs full \(String(format: "%.2f", fresh.duration))s; tmp subtree \(sameTmp ? "IDENTICAL" : "DIFFERENT"); totals inc=\(inc.fileCount)/\(inc.folderCount)/\(inc.root.allocated) fresh=\(fresh.fileCount)/\(fresh.folderCount)/\(fresh.root.allocated) \(sameTotals ? "IDENTICAL" : "DIFFERENT")")
        if !sameTmp {
            failures += 1
            for l in Set(a).symmetricDifference(Set(b)).sorted() { print("   \(a.contains(l) ? "inc " : "full") \(l)") }
        }
        if !sameTotals { diffTrees(inc.root, fresh.root, depth: 3) }
        if !sameTotals && testRoot == tmpParentQuiet { failures += 1 }
        // structural sanity: every node's parent link and the aggregate of every folder
        var bad = 0
        inc.root.forEachNode { n in
            if n.kind == .directory && !n.children.isEmpty {
                var files: Int32 = 0, folders: Int32 = 0, alloc: Int64 = 0
                for c in n.children { if c.parent !== n { bad += 1 }; if c.kind == .directory { folders += 1 + c.folderCount; files += c.fileCount } else { files += 1 }; alloc &+= c.allocated }
                if files != n.fileCount || folders != n.folderCount || alloc != n.allocated { bad += 1 }
            }
        }
        if bad > 0 { failures += 1; print("   \(bad) nodes with wrong parent links or aggregates") }
    }
    let tmpParentQuiet = testRoot   // totals are only exact when nobody else writes into the root

    let tracker = ChangeTracker(rootPath: testRoot)
    let first = fullScan(testRoot)
    print("INCTEST base: files=\(first.fileCount) folders=\(first.folderCount) alloc=\(first.root.allocated) in \(String(format: "%.2f", first.duration))s, tracker changes so far=\(tracker.changeCount)")
    settle(tracker, minimum: 0)             // changes racing the scan stay queued, as in the app

    // --- round 1: ordinary edits
    try? fm.removeItem(atPath: tmp + "/b.log")
    write("a.txt", 300_000)                                             // grew
    write("e.dat", 3_000_000)                                           // new file
    write("sub2/f.txt", 10); write("sub2/g.txt", 20); write("sub2/x/y/z.txt", 30)   // new nested folders
    try? fm.removeItem(atPath: tmp + "/sub/deep")                       // vanished folder
    try? fm.moveItem(atPath: tmp + "/sub/c.bin", toPath: tmp + "/sub/c2.bin")   // rename
    link(tmp + "/hl1.dat", tmp + "/hl3.dat"); try? fm.removeItem(atPath: tmp + "/hl1.dat")   // counted link moves
    try? fm.removeItem(atPath: tmp + "/empty")
    settle(tracker, minimum: 1)
    let snap1 = tracker.snapshot()!
    print("INCTEST round 1 changes: dirty=\(snap1.dirty.filter { $0.hasPrefix(tmp) }.map { String($0.dropFirst(tmp.count)) }.sorted()) recursive=\(snap1.recursive.count) (invalid: \(tracker.invalidationReason ?? "no"))")
    let inc1 = DiskScanner(rootPath: testRoot, extensions: first.extensions)
    guard case .success(let r1) = inc1.runIncrementalSynchronously(previous: first, dirty: snap1.dirty, recursive: snap1.recursive) else { print("incremental failed"); exit(1) }
    tracker.commit(snap1)
    check("round 1", r1, fullScan(testRoot))

    // --- round 2: forced recursive re-read of the temp folder (what "must scan sub-directories" does) after more edits
    write("sub2/x/y/z.txt", 40_000); try? fm.removeItem(atPath: tmp + "/sub2/g.txt"); write("sub/deep2/q.txt", 7)
    settle(tracker, minimum: 1)
    let snap2 = tracker.snapshot()!
    let inc2 = DiskScanner(rootPath: testRoot, extensions: r1.extensions)
    guard case .success(let r2) = inc2.runIncrementalSynchronously(previous: r1, dirty: [], recursive: [tmp]) else { print("incremental failed"); exit(1) }
    tracker.commit(snap2)
    check("round 2 (recursive)", r2, fullScan(testRoot))

    // --- round 3: nothing changed
    let inc3 = DiskScanner(rootPath: testRoot, extensions: r2.extensions)
    guard case .success(let r3) = inc3.runIncrementalSynchronously(previous: r2, dirty: [], recursive: []) else { print("incremental failed"); exit(1) }
    check("round 3 (no changes)", r3, fullScan(testRoot))

    // --- round 4: the whole temp folder disappears
    try? fm.removeItem(atPath: tmp)
    settle(tracker, minimum: 1)
    let snap4 = tracker.snapshot()!
    let inc4 = DiskScanner(rootPath: testRoot, extensions: r3.extensions)
    guard case .success(let r4) = inc4.runIncrementalSynchronously(previous: r3, dirty: snap4.dirty, recursive: snap4.recursive) else { print("incremental failed"); exit(1) }
    let fresh4 = fullScan(testRoot)
    let gone = r4.root.node(atPath: tmp) == nil
    print("INCTEST round 4 (folder removed): incremental \(String(format: "%.3f", r4.duration))s; temp folder gone=\(gone); totals inc=\(r4.fileCount)/\(r4.folderCount)/\(r4.root.allocated) fresh=\(fresh4.fileCount)/\(fresh4.folderCount)/\(fresh4.root.allocated)")
    if !gone { failures += 1 }
    tracker.stop()
    print(failures == 0 ? "INCTEST PASS" : "INCTEST FAIL (\(failures))")
    exit(failures == 0 ? 0 : 1)
}

// MARK: - Change-mark test
//
//   scan_cli --mark-test ROOT     scan ROOT, then delete / modify / restore files in a temp folder inside it and check
//                                 that ChangeMarker marks them (live watching, then a journal replay from a saved
//                                 event id, the way a scan restored from disk is marked). Exit 1 on mismatch.

if let testRoot = takeOption("--mark-test") {
    let fm = FileManager.default
    let tmp = testRoot + "/mactree_mark_test_\(getpid())"
    func write(_ rel: String, _ bytes: Int) {
        let p = tmp + "/" + rel
        try? fm.createDirectory(atPath: (p as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        fm.createFile(atPath: p, contents: Data(repeating: 0x41, count: bytes))
    }
    func setMTime(_ rel: String, _ t: Date) {
        try? fm.setAttributes([.modificationDate: t], ofItemAtPath: tmp + "/" + rel)
    }
    func scan() -> ScanResult {
        let done = DispatchSemaphore(value: 0)
        var r: Result<ScanResult, Error>?
        let t = Thread { r = DiskScanner(rootPath: testRoot).runSynchronously(); done.signal() }
        t.stackSize = 16 << 20; t.start(); done.wait()
        switch r! {
        case .failure(let e): print("scan failed: \(e.localizedDescription)"); exit(1)
        case .success(let res): return res
        }
    }
    /// "D rel" / "C rel" for every marked node below the temp folder, sorted.
    func marks(_ root: FSNode) -> [String] {
        var out: [String] = []
        guard let t = root.node(atPath: tmp) else { return ["<temp folder missing from tree>"] }
        t.forEachNode { n in
            let m = n.flags.intersection(NodeFlags.changeMarks)
            if !m.isEmpty { out.append("\(m.contains(.deleted) ? "D" : "C") \(String(n.path.dropFirst(tmp.count)))") }
        }
        return out.sorted()
    }
    func pump(_ seconds: Double) { RunLoop.main.run(until: Date(timeIntervalSinceNow: seconds)) }
    /// Pumps the main run loop until the marks match `expected` (or 12 s passed).
    func waitFor(_ expected: [String], _ root: FSNode) -> Bool {
        let end = Date(timeIntervalSinceNow: 12)
        while Date() < end {
            pump(0.2)
            if marks(root) == expected { return true }
        }
        return false
    }
    var failures = 0
    func check(_ label: String, _ expectedList: [String], _ root: FSNode, _ marker: ChangeMarker) {
        let expected = expectedList.sorted()
        let ok = waitFor(expected, root)
        let got = marks(root)
        print("MARKTEST \(label): \(ok ? "PASS" : "FAIL") marks=\(got) events=\(marker.eventCount) historyDone=\(marker.historyDone) invalid=\(marker.invalidationReason ?? "no")")
        if !ok { failures += 1; print("   expected \(expected)") }
    }

    try? fm.removeItem(atPath: tmp)
    write("a.txt", 1000); write("b.txt", 2000); write("sub/c.txt", 300); write("sub/deep/d.txt", 40); write("keep/e.txt", 5); write("same/f.txt", 7)
    let old = Date(timeIntervalSinceNow: -3600)
    for rel in ["a.txt", "b.txt", "sub/c.txt", "sub/deep/d.txt", "keep/e.txt", "same/f.txt"] { setMTime(rel, old) }
    let res = scan()
    guard res.root.node(atPath: tmp) != nil else { print("temp folder not in scan"); exit(1) }
    print("MARKTEST base: files=\(res.fileCount) folders=\(res.folderCount) in \(String(format: "%.2f", res.duration))s")

    // --- live: watch from now on
    let live = ChangeMarker(root: res.root, rootPath: testRoot)
    var changes = 0
    live.onChange = { changes += 1 }
    pump(0.5)
    try? fm.removeItem(atPath: tmp + "/b.txt")                    // deleted file
    write("a.txt", 1500)                                          // size changed
    try? fm.removeItem(atPath: tmp + "/sub")                      // deleted folder (marks its sub-tree)
    setMTime("keep/e.txt", Date())                                // same size, new date
    write("same/f.txt", 7); setMTime("same/f.txt", old)           // rewritten identically: no mark
    write("new.txt", 3)                                           // new entry: not in the tree, no mark
    check("live", ["C /a.txt", "C /keep/e.txt", "D /b.txt", "D /sub", "D /sub/deep", "D /sub/deep/d.txt", "D /sub/c.txt"], res.root, live)
    // restore b.txt exactly: its mark must go away again
    write("b.txt", 2000); setMTime("b.txt", old)
    check("live restore", ["C /a.txt", "C /keep/e.txt", "D /sub", "D /sub/deep", "D /sub/deep/d.txt", "D /sub/c.txt"], res.root, live)
    print("MARKTEST live: onChange fired \(changes) times, marked=\(live.markedCount)")
    live.stop()
    live.clearMarks()
    if !marks(res.root).isEmpty { failures += 1; print("MARKTEST clear: FAIL marks left \(marks(res.root))") } else { print("MARKTEST clear: PASS") }

    // --- replay: changes made while nobody watched, replayed from the journal position saved with the tree
    let since = UInt64(FSEventsGetCurrentEventId())
    pump(0.3)
    try? fm.removeItem(atPath: tmp + "/keep/e.txt")
    write("a.txt", 1700)
    pump(1.0)   // let fseventsd journal the changes
    // (the "sub" folder deleted earlier is still in the tree, so re-diffing the temp folder marks it again)
    let stale = ["D /sub", "D /sub/deep", "D /sub/deep/d.txt", "D /sub/c.txt"]
    let replay = ChangeMarker(root: res.root, rootPath: testRoot, sinceWhen: since)
    check("replay", ["C /a.txt", "D /keep/e.txt"] + stale, res.root, replay)
    // the marker keeps watching after the replay
    try? fm.removeItem(atPath: tmp + "/same")
    check("replay+live", ["C /a.txt", "D /keep/e.txt", "D /same", "D /same/f.txt"] + stale, res.root, replay)
    replay.stop()

    // --- the scan root itself disappears
    let rootScan: ScanResult = {
        let done = DispatchSemaphore(value: 0)
        var r: Result<ScanResult, Error>?
        let t = Thread { r = DiskScanner(rootPath: tmp).runSynchronously(); done.signal() }
        t.stackSize = 16 << 20; t.start(); done.wait()
        guard case .success(let res) = r! else { print("scan failed"); exit(1) }
        return res
    }()
    let rootMarker = ChangeMarker(root: rootScan.root, rootPath: tmp)
    pump(0.5)
    try? fm.removeItem(atPath: tmp)
    let end = Date(timeIntervalSinceNow: 12)
    while Date() < end && !rootScan.root.flags.contains(.deleted) { pump(0.2) }
    var allDeleted = rootScan.root.flags.contains(.deleted)
    rootScan.root.forEachNode { n in if !n.flags.contains(.deleted) { allDeleted = false } }
    print("MARKTEST root removed: \(allDeleted ? "PASS" : "FAIL") rootDeleted=\(rootScan.root.flags.contains(.deleted)) events=\(rootMarker.eventCount)")
    if !allDeleted { failures += 1 }
    rootMarker.stop()

    print(failures == 0 ? "MARKTEST PASS" : "MARKTEST FAIL (\(failures))")
    exit(failures == 0 ? 0 : 1)
}

guard let path = args.first else {
    print("usage: scan_cli <path> [--workers N] [--cancel-after-ms N] [--subtree P] [--list P] [--rss] [--release] [--export FILE] | --deep-test N [--naive] | --volumes | --fda | --import FILE | --incremental-test ROOT | --cache-test ROOT | --mark-test ROOT")
    exit(2)
}

let rss0 = residentMB()
var scanner: DiskScanner! = DiskScanner(rootPath: path)
var cancelLatency: TimeInterval = -1
var progressSamples = 0
var progressCost: TimeInterval = 0
let sema = DispatchSemaphore(value: 0)
var result: Result<ScanResult, Error>?
let scanThread = Thread {
    result = scanner.runSynchronously()
    sema.signal()
}
scanThread.stackSize = 16 << 20
let tStart = Date()
scanThread.start()

if let ms = cancelAfter {
    Thread.sleep(forTimeInterval: Double(ms) / 1000)
    let tc = Date()
    scanner.cancel()
    sema.wait()
    cancelLatency = Date().timeIntervalSince(tc)
} else {
    // poll progress 10×/s like the UI does and measure the cost of reading it
    while sema.wait(timeout: .now() + 0.1) == .timedOut {
        let t = Date()
        let p = scanner.progress
        progressCost += Date().timeIntervalSince(t)
        progressSamples += 1
        if !quiet && progressSamples % 50 == 0 {
            print("  … \(Format.count(p.files)) files, \(Format.count(p.folders)) folders, \(Format.size(p.allocatedBytes)) alloc, \(p.errors) errors, \(String(format: "%.1f", p.elapsed))s")
        }
    }
}
let elapsed = Date().timeIntervalSince(tStart)

switch result! {
case .failure(let e):
    print("RESULT failed: \(e.localizedDescription)")
    exit(1)
case .success(let res):
    let rss1 = residentMB()
    print("RESULT \(res.rootPath): files=\(res.fileCount) folders=\(res.folderCount) size=\(res.root.size) alloc=\(res.root.allocated) errors=\(res.errorCount) cancelled=\(res.cancelled) duration=\(String(format: "%.2f", res.duration))s wall=\(String(format: "%.2f", elapsed))s exts=\(res.extensions.count) volume=\(res.volume.displayName) isVolumeScan=\(res.isVolumeScan)")
    if cancelLatency >= 0 { print("CANCEL latency=\(Int(cancelLatency * 1000)) ms, tree consistent: root.files=\(res.root.fileCount) root.folders=\(res.root.folderCount)") }
    if progressSamples > 0 { print("PROGRESS samples=\(progressSamples) avg read cost=\(String(format: "%.2f", progressCost / Double(progressSamples) * 1e6)) µs") }
    for p in subtrees {
        if let n = res.root.node(atPath: p) { print("SUBTREE \(p): files=\(n.fileCount) folders=\(n.folderCount) size=\(n.size) alloc=\(n.allocated) attr=\(n.flags.attributeString)") }
        else { print("SUBTREE \(p): not found") }
    }
    if let lp = listPath {
        if let n = res.root.node(atPath: lp) {
            printNode(n)
            for c in n.children { printNode(c, indent: "  ") }
        } else { print("LIST \(lp): not found") }
    }
    // consistency check: recount by traversal
    var files = 0, folders = 0, alloc: Int64 = 0, errs = 0, mounts = 0, dataless = 0, hard = 0
    var errorPaths: [String] = []
    res.root.forEachNode { n in
        if n.kind == .directory { if n !== res.root { folders += 1 } } else { files += 1; alloc &+= n.allocated }
        if n.flags.contains(.accessDenied) { errs += 1; if errorPaths.count < 5 { errorPaths.append(n.path) } }
        if n.flags.contains(.mountPoint) { mounts += 1 }
        if n.flags.contains(.dataless) { dataless += 1 }
        if n.flags.contains(.hardLink) { hard += 1 }
    }
    print("CHECK traversal: files=\(files) folders=\(folders) alloc=\(alloc) accessDenied=\(errs) mountPoints=\(mounts) dataless=\(dataless) hardLinks=\(hard) \(files == res.fileCount && folders == res.folderCount && alloc == res.root.allocated ? "OK" : "MISMATCH")")
    if !errorPaths.isEmpty { print("  first unreadable: \(errorPaths.joined(separator: ", "))") }
    if wantRSS { print("RSS before=\(String(format: "%.0f", rss0)) MB after scan=\(String(format: "%.0f", rss1)) MB footprint=\(String(format: "%.0f", footprintMB())) MB") }
    if let ep = exportPath {
        let t0 = Date()
        let written = CSVExporter.write(root: res.root, to: URL(fileURLWithPath: ep)) { _ in }
        switch written {
        case .success(let rows): print("EXPORT \(rows) rows to \(ep) in \(String(format: "%.2f", Date().timeIntervalSince(t0)))s")
        case .failure(let e): print("EXPORT failed: \(e.localizedDescription)")
        }
    }
    if wantRelease {
        let t0 = Date()
        var holder: ScanResult? = res
        FSNode.releaseTree(holder!.root)
        holder = nil
        result = nil
        scanner = nil   // drops the scanner's own references (name arenas, hard-link set)
        print("RELEASE in \(String(format: "%.2f", Date().timeIntervalSince(t0)))s, rss after release=\(String(format: "%.0f", residentMB())) MB footprint=\(String(format: "%.0f", footprintMB())) MB")
    }
}
