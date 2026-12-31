import Foundation

// MARK: - Small helpers shared by the filter engine and the File View list builder

/// ASCII lower-casing table (256 entries) used by the byte-level matchers.
enum ASCIITable {
    static let lower: UnsafePointer<UInt8> = {
        let p = UnsafeMutablePointer<UInt8>.allocate(capacity: 256)
        for i in 0..<256 { p[i] = (i >= 65 && i <= 90) ? UInt8(i + 32) : UInt8(i) }
        return UnsafePointer(p)
    }()
}

/// Wraps a pointer so it can be captured by `DispatchQueue.concurrentPerform` closures without diagnostics
/// (the callers guarantee disjoint writes).
struct UnsafeSendable<T>: @unchecked Sendable {
    let value: T
    init(_ value: T) { self.value = value }
}

/// Thread-safe cancellation flag (checked every few thousand nodes by background passes).
final class CancelFlag {
    private var lock = os_unfair_lock()
    private var value = false
    var isCancelled: Bool {
        os_unfair_lock_lock(&lock); defer { os_unfair_lock_unlock(&lock) }
        return value
    }
    func cancel() { os_unfair_lock_lock(&lock); value = true; os_unfair_lock_unlock(&lock) }
}

/// Growable byte buffer used to keep the full path of the node being visited (no String allocations).
struct PathBuffer {
    private var ptr: UnsafeMutablePointer<UInt8>
    private var capacity: Int
    private(set) var count = 0

    init(capacity: Int = 1024) {
        self.capacity = max(16, capacity)
        ptr = UnsafeMutablePointer<UInt8>.allocate(capacity: self.capacity)
    }
    func release() { ptr.deallocate() }

    var buffer: UnsafeBufferPointer<UInt8> { UnsafeBufferPointer(start: ptr, count: count) }
    var last: UInt8? { count > 0 ? ptr[count - 1] : nil }

    mutating func truncate(_ n: Int) { count = min(count, n) }
    mutating func append(_ byte: UInt8) {
        ensure(1)
        ptr[count] = byte; count += 1
    }
    mutating func append(_ bytes: UnsafeBufferPointer<UInt8>) {
        guard let base = bytes.baseAddress, bytes.count > 0 else { return }
        ensure(bytes.count)
        (ptr + count).update(from: base, count: bytes.count)
        count += bytes.count
    }
    mutating func append(_ s: String) {
        var str = s
        str.withUTF8 { self.append($0) }
    }
    private mutating func ensure(_ extra: Int) {
        if count + extra <= capacity { return }
        var newCap = capacity * 2
        while newCap < count + extra { newCap *= 2 }
        let np = UnsafeMutablePointer<UInt8>.allocate(capacity: newCap)
        np.update(from: ptr, count: count)
        ptr.deallocate()
        ptr = np; capacity = newCap
    }
}

/// Number of Unicode scalars in a UTF-8 buffer (bytes that are not continuation bytes).
@inline(__always) func utf8ScalarCount(_ b: UnsafeBufferPointer<UInt8>) -> Int {
    var n = 0
    for x in b where x & 0xC0 != 0x80 { n += 1 }
    return n
}

@inline(__always) func utf8IsASCII(_ b: UnsafeBufferPointer<UInt8>) -> Bool {
    for x in b where x >= 0x80 { return false }
    return true
}

// MARK: - Glob matcher

/// Case-insensitive wildcard (`*`, `?`) matcher that works directly on UTF-8 bytes.
/// ASCII names take the byte fast path; names with non-ASCII characters fall back to a
/// Unicode-scalar comparison only when the pattern needs it (it contains `?` or non-ASCII letters).
struct GlobPattern {
    enum Mode { case all, contains, prefix, suffix, exact, general }
    let mode: Mode
    /// Lower-cased literal (contains/prefix/suffix/exact) or full pattern with wildcards (general).
    let bytes: [UInt8]
    /// True when the byte path is exact for every input (pattern is pure ASCII and has no `?`).
    let bytesAlwaysExact: Bool
    /// Lower-cased scalars of the full pattern (wildcards included) for the fallback path.
    let scalars: [UInt32]
    let source: String

    init(_ pattern: String) {
        source = pattern
        // collapse runs of '*'
        var p = ""
        var lastStar = false
        for ch in pattern {
            if ch == "*" { if lastStar { continue }; lastStar = true } else { lastStar = false }
            p.append(ch)
        }
        let lowered = p.lowercased()
        scalars = lowered.unicodeScalars.map { $0.value }
        let hasQ = lowered.contains("?")
        let stars = lowered.filter { $0 == "*" }.count
        let ascii = lowered.utf8.allSatisfy { $0 < 0x80 }
        bytesAlwaysExact = ascii && !hasQ
        if lowered.isEmpty || lowered == "*" {
            mode = .all; bytes = []
        } else if !hasQ && stars == 2 && lowered.hasPrefix("*") && lowered.hasSuffix("*") && lowered.count > 2 {
            mode = .contains; bytes = Array(lowered.dropFirst().dropLast().utf8)
        } else if !hasQ && stars == 1 && lowered.hasPrefix("*") {
            mode = .suffix; bytes = Array(lowered.dropFirst().utf8)
        } else if !hasQ && stars == 1 && lowered.hasSuffix("*") {
            mode = .prefix; bytes = Array(lowered.dropLast().utf8)
        } else if !hasQ && stars == 0 {
            mode = .exact; bytes = Array(lowered.utf8)
        } else {
            mode = .general; bytes = Array(lowered.utf8)
        }
    }

    var isMatchAll: Bool { mode == .all }

    func matches(_ text: UnsafeBufferPointer<UInt8>) -> Bool {
        if mode == .all { return true }
        if !bytesAlwaysExact && !utf8IsASCII(text) { return matchesScalars(text) }
        return bytes.withUnsafeBufferPointer { pat in
            switch mode {
            case .all: return true
            case .contains: return GlobPattern.contains(text, pat)
            case .prefix: return GlobPattern.hasPrefix(text, pat)
            case .suffix: return GlobPattern.hasSuffix(text, pat)
            case .exact: return text.count == pat.count && GlobPattern.hasPrefix(text, pat)
            case .general: return GlobPattern.glob(text, pat)
            }
        }
    }

    func matches(_ s: String) -> Bool {
        var str = s
        return str.withUTF8 { matches($0) }
    }

    private func matchesScalars(_ text: UnsafeBufferPointer<UInt8>) -> Bool {
        let s = String(decoding: text, as: UTF8.self).lowercased()
        let t = s.unicodeScalars.map { $0.value }
        return GlobPattern.glob(t, scalars)
    }

    // -- byte primitives (text is lower-cased on the fly, pattern is already lower-case)

    @inline(__always) private static func contains(_ t: UnsafeBufferPointer<UInt8>, _ p: UnsafeBufferPointer<UInt8>) -> Bool {
        let m = p.count, n = t.count
        if m == 0 { return true }
        if m > n { return false }
        let lower = ASCIITable.lower
        let first = p[0]
        var i = 0
        while i <= n - m {
            if lower[Int(t[i])] == first {
                var k = 1
                while k < m && lower[Int(t[i + k])] == p[k] { k += 1 }
                if k == m { return true }
            }
            i += 1
        }
        return false
    }

    @inline(__always) private static func hasPrefix(_ t: UnsafeBufferPointer<UInt8>, _ p: UnsafeBufferPointer<UInt8>) -> Bool {
        if p.count > t.count { return false }
        let lower = ASCIITable.lower
        var i = 0
        while i < p.count { if lower[Int(t[i])] != p[i] { return false }; i += 1 }
        return true
    }

    @inline(__always) private static func hasSuffix(_ t: UnsafeBufferPointer<UInt8>, _ p: UnsafeBufferPointer<UInt8>) -> Bool {
        if p.count > t.count { return false }
        let lower = ASCIITable.lower
        let off = t.count - p.count
        var i = 0
        while i < p.count { if lower[Int(t[off + i])] != p[i] { return false }; i += 1 }
        return true
    }

    /// Iterative wildcard match with single-star backtracking (bytes, case-insensitive).
    static func glob(_ t: UnsafeBufferPointer<UInt8>, _ p: UnsafeBufferPointer<UInt8>) -> Bool {
        let lower = ASCIITable.lower
        var ti = 0, pi = 0, starP = -1, starT = -1
        let n = t.count, m = p.count
        while ti < n {
            if pi < m && (p[pi] == 0x3F /* ? */ || p[pi] == lower[Int(t[ti])]) {
                ti += 1; pi += 1
            } else if pi < m && p[pi] == 0x2A /* * */ {
                starP = pi; starT = ti; pi += 1
            } else if starP >= 0 {
                pi = starP + 1; starT += 1; ti = starT
            } else {
                return false
            }
        }
        while pi < m && p[pi] == 0x2A { pi += 1 }
        return pi == m
    }

    /// Same algorithm over Unicode scalars (both sides already lower-cased).
    static func glob(_ t: [UInt32], _ p: [UInt32]) -> Bool {
        var ti = 0, pi = 0, starP = -1, starT = -1
        let n = t.count, m = p.count
        while ti < n {
            if pi < m && (p[pi] == 0x3F || p[pi] == t[ti]) {
                ti += 1; pi += 1
            } else if pi < m && p[pi] == 0x2A {
                starP = pi; starT = ti; pi += 1
            } else if starP >= 0 {
                pi = starP + 1; starT += 1; ti = starT
            } else {
                return false
            }
        }
        while pi < m && p[pi] == 0x2A { pi += 1 }
        return pi == m
    }
}

// MARK: - Tree partition & walker

/// Splits a scanned tree into independent work items so that several threads can traverse it.
/// Every item covers a contiguous range of pre-order indices (`base ..< base+count`) — the counts
/// come from `FSNode.aggregate()` (`1 + fileCount + folderCount`). A "self only" item visits just the
/// split directory itself; its children are separate items.
struct TreePartition {
    struct Item {
        let node: FSNode
        let selfOnly: Bool
        let base: Int
        let count: Int
    }
    let items: [Item]
    /// Directories that were split (parents before children).
    let splitNodes: [FSNode]
    let total: Int
    /// False when the aggregate counts did not add up (tree mutated without re-aggregation);
    /// the partition then contains the single root item and indices are assigned sequentially.
    let consistent: Bool

    static func subtreeCount(_ n: FSNode) -> Int {
        n.kind == .directory ? 1 + Int(n.fileCount) + Int(n.folderCount) : 1
    }

    init(root: FSNode, targetItems: Int = max(16, ProcessInfo.processInfo.activeProcessorCount * 4)) {
        let total = TreePartition.subtreeCount(root)
        var items = [Item(node: root, selfOnly: false, base: 0, count: total)]
        var splits: [FSNode] = []
        var ok = true
        let minSplit = max(2, total / max(1, targetItems * 4))
        while items.count < targetItems {
            var best = -1
            var bestCount = minSplit
            for (i, it) in items.enumerated() where !it.selfOnly && it.count > bestCount && !it.node.children.isEmpty {
                best = i; bestCount = it.count
            }
            if best < 0 { break }
            let it = items.remove(at: best)
            splits.append(it.node)
            items.append(Item(node: it.node, selfOnly: true, base: it.base, count: 1))
            var b = it.base + 1
            for c in it.node.children {
                let cnt = TreePartition.subtreeCount(c)
                items.append(Item(node: c, selfOnly: false, base: b, count: cnt))
                b += cnt
            }
            if b != it.base + it.count { ok = false; break }
        }
        if !ok {
            items = [Item(node: root, selfOnly: false, base: 0, count: total)]
            splits = []
        }
        items.sort { $0.count > $1.count }
        self.items = items
        self.splitNodes = splits
        self.total = total
        self.consistent = ok
    }
}

enum TreeWalk {
    /// Pre-order traversal of one partition item. `enter` receives the node, its pre-order index and
    /// (when `needPath`) the full path bytes; it returns false to abort. `leave` is called for every
    /// directory that had children, after its subtree was visited. Returns false when aborted.
    @discardableResult
    static func walk(_ item: TreePartition.Item, needPath: Bool,
                     enter: (FSNode, Int, UnsafeBufferPointer<UInt8>) -> Bool,
                     leave: ((FSNode) -> Void)? = nil) -> Bool {
        var path = PathBuffer(capacity: 2048)
        defer { path.release() }
        if needPath { path.append(item.node.path) }
        var index = item.base
        if !enter(item.node, index, path.buffer) { return false }
        if item.selfOnly { return true }

        struct Frame {
            let node: FSNode
            let children: [FSNode]
            var idx: Int
            let mark: Int
        }
        var frames: [Frame] = []
        frames.reserveCapacity(64)
        let rootKids = item.node.children
        if rootKids.isEmpty { return true }
        frames.append(Frame(node: item.node, children: rootKids, idx: 0, mark: path.count))
        while !frames.isEmpty {
            let fi = frames.count - 1
            let i = frames[fi].idx
            if i < frames[fi].children.count {
                frames[fi].idx = i + 1
                let child = frames[fi].children[i]
                index += 1
                if needPath {
                    path.truncate(frames[fi].mark)
                    if path.last != 0x2F { path.append(0x2F) }
                    path.append(child.nameBytes)
                }
                if !enter(child, index, path.buffer) { return false }
                let kids = child.children
                if !kids.isEmpty {
                    frames.append(Frame(node: child, children: kids, idx: 0, mark: path.count))
                }
            } else {
                let f = frames.removeLast()
                leave?(f.node)
            }
        }
        return true
    }

    /// Serial pre-order traversal of the whole tree with sequential indices (used when a partition is inconsistent).
    static func walkAll(root: FSNode, needPath: Bool, enter: (FSNode, Int, UnsafeBufferPointer<UInt8>) -> Bool, leave: ((FSNode) -> Void)? = nil) {
        let item = TreePartition.Item(node: root, selfOnly: false, base: 0, count: TreePartition.subtreeCount(root))
        walk(item, needPath: needPath, enter: enter, leave: leave)
    }
}

// MARK: - Filter engine

/// WizTree file search filter (Include/Exclude filter and the File View search).
///
///   wildcards `*` `?`      space = AND      `|` = OR      `!` = NOT      `"quoted terms"`
///   size:      `>100m` `>=1g` `<500k` `=0` `<>0` (bare number = bytes; k/m/g/t suffixes, optional `b`)
///   allocated: `a>100m` (also `alloc>`, `allocated>`); explicit size: `size>100m`, `s>100m`
///   date:      `>2024/01/01` `<today-7` `>now-2h` `=yesterday` (yyyy/mm/dd, yyyy/mm, yyyy, today, now,
///              yesterday, ±N with s/m/h/d/w units); `date>`, `d>`, `modified>` prefixes are accepted too
///   namelen>100   pathlen>200
///   =folder / =file
///   /regex     (whole filter, or one term, is a regular expression matched against name or path)
/// A plain word matches anywhere in the name (`*word*`).
final class FilterEngine {
    // MARK: Global filter

    private static var cached: (FilterSpec, FilterEngine)?

    /// The engine for the global (Options ▸ Filter Scan Results) filter, rebuilt on demand.
    /// Accessing it also kicks off the background precompute of the per-node match bits for the current tree.
    static var current: FilterEngine? {
        let model = AppModel.shared
        let spec = model.filter
        guard spec.isActive else {
            if let c = cached { c.1.cancelPrecompute(); cached = nil }
            return nil
        }
        let engine: FilterEngine
        if let c = cached, c.0 == spec {
            engine = c.1
        } else {
            cached?.1.cancelPrecompute()
            engine = FilterEngine(include: spec.include, exclude: spec.exclude, matchEntirePath: spec.matchEntirePath)
            cached = (spec, engine)
        }
        if let res = model.scanResult { engine.ensurePrecomputed(result: res) }
        return engine
    }

    // MARK: Terms

    enum Cmp { case eq, ne, lt, le, gt, ge }

    indirect enum Term {
        case text(GlobPattern)
        case regex(NSRegularExpression)
        case size(Cmp, Int64, allocated: Bool)
        /// `=` matches [lo, hi) — a day, an hour, … depending on the granularity of the value.
        case date(Cmp, lo: Int64, hi: Int64)
        case nameLen(Cmp, Int)
        case pathLen(Cmp, Int)
        case isFolder(Bool)
        case not(Term)
        case anyOf([Term])
    }

    let includeTerms: [Term]   // AND of these
    let excludeTerms: [Term]   // AND of these; an item matching all of them is excluded
    let matchEntirePath: Bool
    let includeText: String
    let excludeText: String
    /// True when evaluation needs the full path of the node (path matching or `pathlen`).
    let needsPath: Bool

    init(include: String, exclude: String, matchEntirePath: Bool) {
        self.matchEntirePath = matchEntirePath
        includeText = include
        excludeText = exclude
        includeTerms = FilterEngine.parse(include)
        excludeTerms = FilterEngine.parse(exclude)
        var needs = false
        func scan(_ t: Term) {
            switch t {
            case .text, .regex: if matchEntirePath { needs = true }
            case .pathLen: needs = true
            case .not(let x): scan(x)
            case .anyOf(let xs): xs.forEach(scan)
            default: break
            }
        }
        includeTerms.forEach(scan); excludeTerms.forEach(scan)
        needsPath = needs
    }

    var isEmpty: Bool { includeTerms.isEmpty && excludeTerms.isEmpty }

    /// A fresh engine with the same filter. Worker threads evaluate their own clone so that the
    /// reference counts of the pattern storage are not shared (contended) between cores.
    func clone() -> FilterEngine { FilterEngine(include: includeText, exclude: excludeText, matchEntirePath: matchEntirePath) }

    // MARK: Matching

    /// Matches a single node (builds the path when the filter needs it).
    func matches(_ node: FSNode) -> Bool {
        if node.isSynthetic { return false }
        if needsPath {
            var p = node.path
            return p.withUTF8 { matches(node, path: $0) }
        }
        return matches(node, path: UnsafeBufferPointer(start: nil, count: 0))
    }

    /// Fast path: `path` must hold the node's full path when `needsPath` is true (ignored otherwise).
    @inline(__always)
    func matches(_ node: FSNode, path: UnsafeBufferPointer<UInt8>) -> Bool {
        if !includeTerms.isEmpty {
            for t in includeTerms where !eval(t, node, path) { return false }
        }
        if !excludeTerms.isEmpty {
            var all = true
            for t in excludeTerms where !eval(t, node, path) { all = false; break }
            if all { return false }
        }
        return true
    }

    private func eval(_ term: Term, _ node: FSNode, _ path: UnsafeBufferPointer<UInt8>) -> Bool {
        switch term {
        case .text(let g):
            return matchEntirePath ? g.matches(path) : g.matches(node.nameBytes)
        case .regex(let re):
            let s = matchEntirePath ? String(decoding: path, as: UTF8.self) : node.name
            return re.firstMatch(in: s, range: NSRange(location: 0, length: (s as NSString).length)) != nil
        case .size(let op, let v, let allocated):
            return FilterEngine.compare(allocated ? node.allocated : node.size, op, v)
        case .date(let op, let lo, let hi):
            let m = node.modified
            switch op {
            case .eq: return m >= lo && m < hi
            case .ne: return m < lo || m >= hi
            case .lt: return m < lo
            case .le: return m < hi
            case .gt: return m >= hi
            case .ge: return m >= lo
            }
        case .nameLen(let op, let v):
            return FilterEngine.compare(Int64(utf8ScalarCount(node.nameBytes)), op, Int64(v))
        case .pathLen(let op, let v):
            return FilterEngine.compare(Int64(utf8ScalarCount(path)), op, Int64(v))
        case .isFolder(let wantFolder):
            return node.isDirectory == wantFolder
        case .not(let t):
            return !eval(t, node, path)
        case .anyOf(let ts):
            for t in ts where eval(t, node, path) { return true }
            return false
        }
    }

    @inline(__always) static func compare(_ a: Int64, _ op: Cmp, _ b: Int64) -> Bool {
        switch op {
        case .eq: return a == b
        case .ne: return a != b
        case .lt: return a < b
        case .le: return a <= b
        case .gt: return a > b
        case .ge: return a >= b
        }
    }

    // MARK: Subtree matching (tree view)

    private struct PrecomputeKey: Equatable {
        let root: ObjectIdentifier
        let files: Int32
        let folders: Int32
        init(_ root: FSNode) { self.root = ObjectIdentifier(root); files = root.fileCount; folders = root.folderCount }
    }
    private var readyKey: PrecomputeKey?
    private var runningKey: PrecomputeKey?
    private var precomputeCancel: CancelFlag?
    private var subtreeCache: [ObjectIdentifier: Bool] = [:]
    /// Nodes the main-thread fallback may still evaluate before it starts answering "visible" optimistically.
    private var fallbackBudget = 400_000

    /// True when the precomputed `filterMatch`/`filterSubtreeMatch` bits are valid for `root`.
    func isPrecomputed(for root: FSNode) -> Bool { readyKey == PrecomputeKey(root) }

    /// True if the node or anything inside it matches (keeps folders visible in the tree view).
    /// O(1) once the background precompute finished; before that a bounded amount of work is done
    /// on the caller's thread and remaining folders are reported as visible.
    func matchesSubtree(_ node: FSNode) -> Bool {
        switch node.kind {
        case .freeSpace: return false
        case .fileGroup:
            for c in node.children where matchesSubtree(c) { return true }
            return false
        default: break
        }
        if readyKey != nil, readyKey == PrecomputeKey(node.root) {
            return node.flags.contains(.filterSubtreeMatch)
        }
        return fallbackSubtree(node)
    }

    private func fallbackSubtree(_ node: FSNode) -> Bool {
        fallbackBudget -= 1
        if matches(node) { return true }
        if !node.isDirectory { return false }
        let key = ObjectIdentifier(node)
        if let c = subtreeCache[key] { return c }
        if fallbackBudget <= 0 { return true }
        var found = false
        for c in node.children {
            if fallbackSubtree(c) { found = true; break }
            if fallbackBudget <= 0 { return true }   // optimistic, not cached
        }
        subtreeCache[key] = found
        return found
    }

    /// Starts (once) the background computation of the match bits for the tree of `result`.
    /// Posts `.filterDidChange` on the main thread when the bits are ready so views can refresh.
    func ensurePrecomputed(result: ScanResult) {
        let key = PrecomputeKey(result.root)
        if readyKey == key || runningKey == key { return }
        precomputeCancel?.cancel()
        let cancel = CancelFlag()
        precomputeCancel = cancel
        runningKey = key
        readyKey = nil
        let keepAlive = result
        DispatchQueue.global(qos: .userInitiated).async { [self] in
            let ok = self.computeBits(root: keepAlive.root, cancel: cancel)
            DispatchQueue.main.async {
                guard self.runningKey == key, self.precomputeCancel === cancel else { return }
                self.runningKey = nil
                self.precomputeCancel = nil
                if ok {
                    self.readyKey = key
                    self.subtreeCache.removeAll()
                    NotificationCenter.default.post(name: .filterDidChange, object: AppModel.shared)
                }
            }
        }
    }

    func cancelPrecompute() {
        precomputeCancel?.cancel()
        precomputeCancel = nil
        runningKey = nil
    }

    /// Computes `.filterMatch` / `.filterSubtreeMatch` for every node under `root` (parallel, post-order).
    /// Returns false when cancelled.
    @discardableResult
    func computeBits(root: FSNode, cancel: CancelFlag? = nil) -> Bool {
        let partition = TreePartition(root: root)
        let items = partition.items
        var aborted = false
        let lock = NSLock()
        DispatchQueue.concurrentPerform(iterations: items.count) { i in
            let item = items[i]
            let engine = self.clone()
            var anyStack: [Bool] = []
            anyStack.reserveCapacity(64)
            var visited = 0
            let ok = TreeWalk.walk(item, needPath: needsPath, enter: { node, _, path in
                visited += 1
                if visited & 4095 == 0, let c = cancel, c.isCancelled { return false }
                let m = engine.matches(node, path: path)
                var f = node.flags
                if m { f.insert(.filterMatch) } else { f.remove(.filterMatch) }
                if node.children.isEmpty || item.selfOnly {
                    // leaves: subtree bit == own bit. Split directories get their subtree bit below.
                    if m { f.insert(.filterSubtreeMatch) } else { f.remove(.filterSubtreeMatch) }
                    if let last = anyStack.indices.last, m { anyStack[last] = true }
                } else {
                    anyStack.append(m)
                }
                node.flags = f
                return true
            }, leave: { node in
                let any = anyStack.removeLast()
                if any { node.flags.insert(.filterSubtreeMatch) } else { node.flags.remove(.filterSubtreeMatch) }
                if let last = anyStack.indices.last, any { anyStack[last] = true }
            })
            if !ok { lock.lock(); aborted = true; lock.unlock() }
        }
        if aborted { return false }
        // Split directories were visited as "self only": their subtree bit is own match || any child subtree.
        for dir in partition.splitNodes.reversed() {
            var any = dir.flags.contains(.filterMatch)
            if !any { for c in dir.children where c.flags.contains(.filterSubtreeMatch) { any = true; break } }
            if any { dir.flags.insert(.filterSubtreeMatch) } else { dir.flags.remove(.filterSubtreeMatch) }
        }
        return true
    }

    // MARK: - Parsing

    struct RawTerm {
        var negate = false
        var text = ""
        var quoted = false
        var regex = false
    }

    /// Splits the filter text into AND groups of OR alternatives.
    static func tokenize(_ text: String) -> [[RawTerm]] {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return [] }
        // whole-filter regular expression: "/pattern" or "!/pattern"
        var t = Substring(trimmed)
        var neg = false
        while t.hasPrefix("!") { neg.toggle(); t = t.dropFirst() }
        if t.hasPrefix("/") {
            return [[RawTerm(negate: neg, text: String(t.dropFirst()), quoted: false, regex: true)]]
        }
        var groups: [[RawTerm]] = []
        var group: [RawTerm] = []
        var cur = RawTerm()
        var started = false
        var inQuote = false
        func flushAlt() {
            if started {
                if !cur.quoted && cur.text.hasPrefix("/") { cur.regex = true; cur.text.removeFirst() }
                group.append(cur)
            }
            cur = RawTerm(); started = false
        }
        func flushGroup() {
            flushAlt()
            if !group.isEmpty { groups.append(group) }
            group = []
        }
        var regexMode = false   // a "/regex" term runs to the next space ("|" is part of the expression)
        var pendingOr = false   // spaces immediately after "|" do not start a new AND group
        for ch in trimmed {
            if inQuote {
                if ch == "\"" { inQuote = false } else { cur.text.append(ch) }
                continue
            }
            if regexMode {
                if ch == " " || ch == "\t" || ch == "\n" || ch == "\r" { regexMode = false; flushGroup() } else { cur.text.append(ch) }
                continue
            }
            switch ch {
            case "\"": inQuote = true; cur.quoted = true; started = true; pendingOr = false
            case " ", "\t", "\n", "\r":
                if !pendingOr { flushGroup() }
            case "|":
                if !started && group.isEmpty, let prev = groups.popLast() {
                    group = prev
                } else {
                    flushAlt()
                }
                pendingOr = true
            case "!" where !started: cur.negate.toggle(); pendingOr = false
            case "/" where !started: regexMode = true; cur.text.append(ch); started = true; pendingOr = false
            default: cur.text.append(ch); started = true; pendingOr = false
            }
        }
        flushGroup()
        return groups
    }

    static func parse(_ text: String) -> [Term] {
        var terms: [Term] = []
        for group in tokenize(text) {
            let alts = group.compactMap { parseSingle($0) }
            if alts.count == 1 { terms.append(alts[0]) } else if alts.count > 1 { terms.append(.anyOf(alts)) }
        }
        return terms
    }

    static func parseSingle(_ raw: RawTerm) -> Term? {
        var term: Term?
        if raw.regex {
            guard !raw.text.isEmpty, let re = try? NSRegularExpression(pattern: raw.text, options: [.caseInsensitive]) else { return nil }
            term = .regex(re)
        } else {
            let s = raw.text
            if s.isEmpty { return nil }
            if !raw.quoted { term = parseKeyword(s.lowercased()) }
            if term == nil {
                var pattern = s
                if !pattern.contains("*") && !pattern.contains("?") { pattern = "*" + pattern + "*" }
                term = .text(GlobPattern(pattern))
            }
        }
        guard let t = term else { return nil }
        return raw.negate ? .not(t) : t
    }

    /// Non-wildcard terms: =folder, namelen>, pathlen>, a>, size>, date>, bare comparisons.
    private static func parseKeyword(_ lower: String) -> Term? {
        switch lower {
        case "=folder", "=folders", "=dir", "=dirs", "=directory", "=directories": return .isFolder(true)
        case "=file", "=files": return .isFolder(false)
        default: break
        }
        if let (op, rest) = splitOperator(lower, prefix: "namelen"), let v = Int(rest) { return .nameLen(op, v) }
        if let (op, rest) = splitOperator(lower, prefix: "pathlen"), let v = Int(rest) { return .pathLen(op, v) }
        for p in ["allocated", "alloc", "a"] {
            if let (op, rest) = splitOperator(lower, prefix: p), let v = parseSize(rest) { return .size(op, v, allocated: true) }
        }
        for p in ["size", "s"] {
            if let (op, rest) = splitOperator(lower, prefix: p), let v = parseSize(rest) { return .size(op, v, allocated: false) }
        }
        for p in ["modified", "date", "d", "m"] {
            if let (op, rest) = splitOperator(lower, prefix: p), let (lo, hi) = parseDate(rest) { return .date(op, lo: lo, hi: hi) }
        }
        if let (op, rest) = splitOperator(lower, prefix: "") {
            if let (lo, hi) = parseDate(rest) { return .date(op, lo: lo, hi: hi) }
            if let v = parseSize(rest) { return .size(op, v, allocated: false) }
        }
        return nil
    }

    /// Splits "prefix>=value" into (.ge, "value"). With an empty prefix the string must start with an operator.
    static func splitOperator(_ s: String, prefix: String) -> (Cmp, String)? {
        guard s.hasPrefix(prefix) else { return nil }
        let rest = s.dropFirst(prefix.count)
        let ops: [(String, Cmp)] = [(">=", .ge), ("<=", .le), ("<>", .ne), ("!=", .ne), ("==", .eq), (">", .gt), ("<", .lt), ("=", .eq)]
        for (text, op) in ops where rest.hasPrefix(text) {
            let value = String(rest.dropFirst(text.count))
            if value.isEmpty { return nil }
            return (op, value)
        }
        return nil
    }

    /// "100", "1.5g", "500k", "10mb", "2t" → bytes.
    static func parseSize(_ s: String) -> Int64? {
        var str = s.lowercased().replacingOccurrences(of: ",", with: "").replacingOccurrences(of: "_", with: "")
        if str.hasSuffix("bytes") { str.removeLast(5) } else if str.hasSuffix("b") { str.removeLast() }
        var mult: Double = 1
        if let last = str.last, "kmgtp".contains(last) {
            switch last {
            case "k": mult = 1024
            case "m": mult = 1024 * 1024
            case "g": mult = 1024 * 1024 * 1024
            case "t": mult = 1024 * 1024 * 1024 * 1024
            default: mult = 1024 * 1024 * 1024 * 1024 * 1024
            }
            str.removeLast()
        }
        guard !str.isEmpty, str.allSatisfy({ $0.isNumber || $0 == "." }), let v = Double(str) else { return nil }
        return Int64(v * mult)
    }

    /// Parses a date value; returns the [lo, hi) interval it denotes (unix seconds).
    ///   yyyy/mm/dd (also yyyy-mm-dd), yyyy/mm, yyyy, today, now, yesterday, today-7, today+1d, now-2h, now-30m, now-10s, today-1w
    static func parseDate(_ s: String, now: Date = Date(), calendar: Calendar = .current) -> (Int64, Int64)? {
        let cal = calendar
        let str = s.lowercased()
        var base: Date?
        var granularity: TimeInterval = 86400
        var rest = ""
        if str.hasPrefix("today") { base = cal.startOfDay(for: now); rest = String(str.dropFirst(5)) }
        else if str.hasPrefix("yesterday") { base = cal.date(byAdding: .day, value: -1, to: cal.startOfDay(for: now)); rest = String(str.dropFirst(9)) }
        else if str.hasPrefix("now") { base = now; granularity = 1; rest = String(str.dropFirst(3)) }
        if var b = base {
            if !rest.isEmpty {
                var sign: Double = 1
                if rest.hasPrefix("-") { sign = -1; rest.removeFirst() } else if rest.hasPrefix("+") { rest.removeFirst() } else { return nil }
                var unit: Character = "d"
                if let l = rest.last, l.isLetter { unit = l; rest.removeLast() }
                guard !rest.isEmpty, let n = Double(rest) else { return nil }
                let secs: TimeInterval
                switch unit {
                case "s": secs = 1
                case "m": secs = 60
                case "h": secs = 3600
                case "w": secs = 7 * 86400
                case "d": secs = 86400
                default: return nil
                }
                b = b.addingTimeInterval(sign * n * secs)
                if str.hasPrefix("now") { granularity = 1 } else { granularity = min(86400, secs) }
            }
            let lo = Int64(floor(b.timeIntervalSince1970))
            return (lo, lo + Int64(granularity))
        }
        let comps = str.split(whereSeparator: { $0 == "/" || $0 == "-" || $0 == "." })
        guard (1...3).contains(comps.count), comps.allSatisfy({ !$0.isEmpty && $0.allSatisfy { $0.isNumber } }) else { return nil }
        guard let y = Int(comps[0]), y >= 1970, y <= 9999 else { return nil }
        var dc = DateComponents()
        dc.year = y
        var unit: Calendar.Component = .year
        if comps.count >= 2 { guard let m = Int(comps[1]), (1...12).contains(m) else { return nil }; dc.month = m; unit = .month }
        else { dc.month = 1 }
        if comps.count == 3 { guard let d = Int(comps[2]), (1...31).contains(d) else { return nil }; dc.day = d; unit = .day }
        else { dc.day = 1 }
        guard let lo = cal.date(from: dc), let hi = cal.date(byAdding: unit, value: 1, to: lo) else { return nil }
        return (Int64(lo.timeIntervalSince1970), Int64(hi.timeIntervalSince1970))
    }
}
