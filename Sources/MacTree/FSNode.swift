import Foundation

/// Kind of a node in the scanned tree.
enum NodeKind: UInt8 {
    case file
    case directory
    case symlink
    case other        // sockets, fifos, devices …
    case fileGroup    // synthetic "[n Files in <folder>]" node used by the tree view
    case freeSpace    // synthetic "Free Space" node (root child)
}

/// Attribute flags shown in the "Attributes" column.
///   H = hidden, R = read-only (locked / immutable), S = system (SIP restricted / system flags),
///   C = compressed (APFS transparent compression), L = symbolic link, P = package (bundle)
///   ! = folder could not be read (permission denied)
struct NodeFlags: OptionSet {
    let rawValue: UInt16
    init(rawValue: UInt16) { self.rawValue = rawValue }
    static let hidden       = NodeFlags(rawValue: 1 << 0)
    static let readOnly     = NodeFlags(rawValue: 1 << 1)
    static let system       = NodeFlags(rawValue: 1 << 2)
    static let compressed   = NodeFlags(rawValue: 1 << 3)
    static let symlink      = NodeFlags(rawValue: 1 << 4)
    static let package      = NodeFlags(rawValue: 1 << 5)
    static let accessDenied = NodeFlags(rawValue: 1 << 6)
    static let hardLink     = NodeFlags(rawValue: 1 << 7)
    static let mountPoint   = NodeFlags(rawValue: 1 << 8)
    /// Set by FilterEngine passes (not shown in the Attributes column).
    static let filterMatch        = NodeFlags(rawValue: 1 << 9)
    static let filterSubtreeMatch = NodeFlags(rawValue: 1 << 10)
    static let dataless     = NodeFlags(rawValue: 1 << 11)   // iCloud / dataless file (evicted)
    /// Change marks maintained by `ChangeMarker` (not shown in the Attributes column): the entry vanished after
    /// the scan / its size or date changed since. Drawn struck through in red / in red until the next rescan.
    static let deleted      = NodeFlags(rawValue: 1 << 12)
    static let changed      = NodeFlags(rawValue: 1 << 13)
    static let changeMarks: NodeFlags = [.deleted, .changed]

    /// WizTree style attribute string, e.g. "HS", "A", "R". (O = offline / dataless, like WizTree's O attribute)
    var attributeString: String {
        var s = ""
        if contains(.readOnly) { s += "R" }
        if contains(.hidden) { s += "H" }
        if contains(.system) { s += "S" }
        if contains(.compressed) { s += "C" }
        if contains(.symlink) { s += "L" }
        if contains(.package) { s += "P" }
        if contains(.dataless) { s += "O" }
        if contains(.accessDenied) { s += "!" }
        return s
    }

    // Windows FILE_ATTRIBUTE_* bits as written by WizTree into its CSV "Attributes" column.
    static let winReadOnly: UInt32 = 0x1, winHidden: UInt32 = 0x2, winSystem: UInt32 = 0x4, winDirectory: UInt32 = 0x10
    static let winArchive: UInt32 = 0x20, winReparse: UInt32 = 0x400, winCompressed: UInt32 = 0x800, winOffline: UInt32 = 0x1000
    // Mac-only extras stored in bits Windows never uses (ignored by Windows WizTree)
    static let winMacPackage: UInt32 = 0x1000_0000, winMacAccessDenied: UInt32 = 0x2000_0000

    /// Numeric attribute value for CSV export (WizTree writes the Windows attribute bitmask).
    func windowsAttributes(isDirectory: Bool) -> UInt32 {
        var a: UInt32 = 0
        if contains(.readOnly) { a |= NodeFlags.winReadOnly }
        if contains(.hidden) { a |= NodeFlags.winHidden }
        if contains(.system) { a |= NodeFlags.winSystem }
        if isDirectory { a |= NodeFlags.winDirectory } else { a |= NodeFlags.winArchive }
        if contains(.symlink) { a |= NodeFlags.winReparse }
        if contains(.compressed) { a |= NodeFlags.winCompressed }
        if contains(.dataless) { a |= NodeFlags.winOffline }
        if contains(.package) { a |= NodeFlags.winMacPackage }
        if contains(.accessDenied) { a |= NodeFlags.winMacAccessDenied }
        return a
    }

    /// Flags from a CSV attribute field: either a Windows bitmask ("8230") or a letter string ("HS", "RC!").
    init(csvAttributes s: Substring) {
        var f: NodeFlags = []
        if let n = UInt32(s) {
            if n & NodeFlags.winReadOnly != 0 { f.insert(.readOnly) }
            if n & NodeFlags.winHidden != 0 { f.insert(.hidden) }
            if n & NodeFlags.winSystem != 0 { f.insert(.system) }
            if n & NodeFlags.winReparse != 0 { f.insert(.symlink) }
            if n & NodeFlags.winCompressed != 0 { f.insert(.compressed) }
            if n & NodeFlags.winOffline != 0 { f.insert(.dataless) }
            if n & NodeFlags.winMacPackage != 0 { f.insert(.package) }
            if n & NodeFlags.winMacAccessDenied != 0 { f.insert(.accessDenied) }
        } else {
            for ch in s.utf8 {
                switch ch {
                case UInt8(ascii: "R"): f.insert(.readOnly)
                case UInt8(ascii: "H"): f.insert(.hidden)
                case UInt8(ascii: "S"): f.insert(.system)
                case UInt8(ascii: "C"): f.insert(.compressed)
                case UInt8(ascii: "L"): f.insert(.symlink)
                case UInt8(ascii: "P"): f.insert(.package)
                case UInt8(ascii: "O"): f.insert(.dataless)
                case UInt8(ascii: "!"): f.insert(.accessDenied)
                default: break
                }
            }
        }
        self = f
    }
}

/// A file or folder in the scanned tree.
///
/// Memory layout is kept compact on purpose: a scan of a full disk can hold several million nodes.
/// `children` of a directory are filled by exactly one scanner worker; aggregate values
/// (`size`, `allocated`, `fileCount`, `folderCount`, `modified` for folders) are computed in a
/// post-pass (`FSNode.aggregate()`), after which children are sorted by allocated size, descending.
final class FSNode {
    /// Name bytes (UTF-8). Scanner-created nodes point into a `NameArena`; nodes created with
    /// `init(name:parent:kind:)` own a private copy (freed in `deinit`).
    private let namePtr: UnsafePointer<UInt8>
    private let nameLen: UInt16
    private let ownsName: Bool

    unowned(unsafe) var parent: FSNode?
    var children: [FSNode] = []

    /// Logical size in bytes (recursive for directories).
    var size: Int64 = 0
    /// Allocated (on-disk) size in bytes (recursive for directories).
    var allocated: Int64 = 0
    /// Modification time (unix seconds). For folders this is the newest date of the contents
    /// once `aggregate()` ran (WizTree "max modified date"); see `ownModified` for the folder's own date.
    var modified: Int64 = 0
    /// Recursive number of files / folders contained (directories only).
    var fileCount: Int32 = 0
    var folderCount: Int32 = 0
    var kind: NodeKind
    var flags: NodeFlags = []
    /// Index into `ExtensionTable` (files only, -1 for none/dirs).
    var extIndex: Int32 = -1

    /// Treemap layout rectangle (in treemap pixel coordinates) — written by the treemap layout.
    var mapX: UInt16 = 0, mapY: UInt16 = 0, mapW: UInt16 = 0, mapH: UInt16 = 0

    /// Creates a node whose name lives in an arena (scanner fast path).
    init(namePtr: UnsafePointer<UInt8>, nameLen: Int, parent: FSNode?, kind: NodeKind) {
        self.namePtr = namePtr
        self.nameLen = UInt16(min(nameLen, Int(UInt16.max)))
        self.ownsName = false
        self.parent = parent
        self.kind = kind
    }

    /// Creates a node with its own copy of `name` (root / synthetic nodes).
    init(name: String, parent: FSNode?, kind: NodeKind) {
        let utf8 = Array(name.utf8)
        let buf = UnsafeMutablePointer<UInt8>.allocate(capacity: max(1, utf8.count))
        utf8.withUnsafeBufferPointer { src in
            if let base = src.baseAddress { buf.initialize(from: base, count: src.count) }
        }
        self.namePtr = UnsafePointer(buf)
        self.nameLen = UInt16(min(utf8.count, Int(UInt16.max)))
        self.ownsName = true
        self.parent = parent
        self.kind = kind
    }

    deinit {
        if ownsName { UnsafeMutablePointer(mutating: namePtr).deallocate() }
    }

    var name: String {
        String(decoding: UnsafeBufferPointer(start: namePtr, count: Int(nameLen)), as: UTF8.self)
    }

    /// Raw UTF-8 bytes of the name (valid while the tree is alive).
    var nameBytes: UnsafeBufferPointer<UInt8> { UnsafeBufferPointer(start: namePtr, count: Int(nameLen)) }

    /// The folder's own modification date (files: same as `modified`). Read lazily from disk for folders.
    var ownModified: Int64 {
        if kind != .directory { return modified }
        var st = stat()
        if lstat(path, &st) == 0 { return Int64(st.st_mtimespec.tv_sec) }
        return modified
    }

    // MARK: - Derived properties

    var isDirectory: Bool { kind == .directory || kind == .fileGroup }
    var isRealDirectory: Bool { kind == .directory }
    var isUnreadable: Bool { isRealDirectory && flags.contains(.accessDenied) }
    var isSynthetic: Bool { kind == .fileGroup || kind == .freeSpace }
    var isRoot: Bool { parent == nil }
    var itemCount: Int { Int(fileCount) + Int(folderCount) }
    var hasChildren: Bool { !children.isEmpty }

    var mapRect: CGRect {
        get { CGRect(x: CGFloat(mapX), y: CGFloat(mapY), width: CGFloat(mapW), height: CGFloat(mapH)) }
        set {
            func clamp(_ v: CGFloat) -> UInt16 { UInt16(max(0, min(CGFloat(UInt16.max), v.rounded()))) }
            mapX = clamp(newValue.origin.x); mapY = clamp(newValue.origin.y); mapW = clamp(newValue.width); mapH = clamp(newValue.height)
        }
    }
    var hasMapRect: Bool { mapW > 0 && mapH > 0 }

    /// The root node of the tree this node belongs to.
    var root: FSNode {
        var n = self
        while let p = n.parent { n = p }
        return n
    }

    /// Depth (root = 0).
    var depth: Int {
        var d = 0
        var n = self
        while let p = n.parent { d += 1; n = p }
        return d
    }

    /// Replaces `old` with a newly-named node in `self.children`, reparenting every child of `old`
    /// so no child keeps a dangling `unowned(unsafe)` parent pointer when `old` is deallocated.
    @discardableResult
    func replaceChild(_ old: FSNode, withName newName: String, extIndex: Int32? = nil) -> FSNode {
        let replacement = FSNode(name: newName, parent: self, kind: old.kind)
        replacement.children = old.children
        for child in replacement.children { child.parent = replacement }
        old.children = []
        replacement.size = old.size
        replacement.allocated = old.allocated
        replacement.modified = old.modified
        replacement.fileCount = old.fileCount
        replacement.folderCount = old.folderCount
        replacement.flags = old.flags
        replacement.extIndex = extIndex ?? old.extIndex
        if let i = children.firstIndex(where: { $0 === old }) { children[i] = replacement }
        return replacement
    }

    /// Full POSIX path. The root node's `name` is its full path (e.g. "/" or "/Users/alice").
    /// Synthetic nodes (file group / free space) report their parent's path.
    var path: String {
        if isSynthetic { return parent?.path ?? name }
        var parts: [String] = []
        var n: FSNode = self
        while let p = n.parent {
            if !n.isSynthetic { parts.append(n.name) }
            n = p
        }
        var result = n.name
        if !result.hasSuffix("/") { result += "/" }
        result += parts.reversed().joined(separator: "/")
        return result
    }

    /// Path of the containing directory.
    var parentPath: String {
        var p = parent
        while let pp = p, pp.isSynthetic { p = pp.parent }
        return p?.path ?? (path as NSString).deletingLastPathComponent
    }

    /// Path with a trailing slash for directories ("/Users/alice/"), matching folder display conventions.
    var displayPath: String {
        let p = path
        if isDirectory && !p.hasSuffix("/") { return p + "/" }
        return p
    }

    /// Lower-cased extension including the dot ("" if none) for a raw file name.
    static func extensionForName(_ name: String) -> String {
        guard let dot = name.lastIndex(of: "."), dot != name.startIndex else { return "" }
        let ext = name[dot...]
        return ext.count > 1 ? ext.lowercased() : ""
    }

    /// Lower-cased extension including the dot ("" if none). Windows semantics: everything after the last dot.
    var fileExtension: String {
        guard kind == .file || kind == .symlink || kind == .other else { return "" }
        return FSNode.extensionOf(name)
    }

    static func extensionOf(_ name: String) -> String {
        guard let dot = name.utf8.lastIndex(of: UInt8(ascii: ".")) else { return "" }
        let ext = name[dot...]
        if ext.utf8.count > 40 { return "" }
        return ext.lowercased()
    }

    /// Percentage of the parent's allocated size (0…100).
    var percentOfParent: Double {
        guard let parent = parent else { return 100 }
        // the free-space pseudo node is measured against used + free space
        let base = kind == .freeSpace ? parent.allocated + allocated : parent.allocated
        guard base > 0 else { return 0 }
        return Double(allocated) / Double(base) * 100
    }

    /// Percentage of the root's allocated size (0…100).
    var percentOfDrive: Double {
        let base = root.allocated
        guard base > 0 else { return 0 }
        return Double(allocated) / Double(base) * 100
    }

    // MARK: - Tree helpers

    /// True if `self` is `node` or one of its descendants.
    func isDescendant(of node: FSNode) -> Bool {
        var n: FSNode? = self
        while let c = n {
            if c === node { return true }
            n = c.parent
        }
        return false
    }

    /// Ancestors from the root down to (excluding) self.
    var ancestors: [FSNode] {
        var list: [FSNode] = []
        var n = parent
        while let p = n { list.append(p); n = p.parent }
        return list.reversed()
    }

    /// Depth-first traversal (pre-order) over real nodes (synthetic children are never stored in `children`).
    func forEachNode(_ body: (FSNode) -> Void) {
        var stack: [FSNode] = [self]
        while let n = stack.popLast() {
            body(n)
            if !n.children.isEmpty { stack.append(contentsOf: n.children) }
        }
    }

    /// Finds the child with a given name (after aggregation children are sorted by size, so this is linear).
    func child(named name: String) -> FSNode? {
        // Byte comparison against the arena names: no String is built per child (directories can hold 100k+ entries).
        var key = name
        return key.withUTF8 { buf -> FSNode? in
            for c in children {
                let nb = c.nameBytes
                if nb.count == buf.count, nb.count == 0 || memcmp(nb.baseAddress!, buf.baseAddress!, nb.count) == 0 { return c }
            }
            return nil
        }
    }

    /// Resolves a path relative to this (root) node.
    func node(atPath path: String) -> FSNode? {
        var rootPath = self.path
        if rootPath.count > 1 && rootPath.hasSuffix("/") { rootPath.removeLast() }
        guard path.hasPrefix(rootPath) else { return nil }
        var rel = String(path.dropFirst(rootPath.count))
        if !rel.isEmpty && !rel.hasPrefix("/") && rootPath != "/" { return nil }   // "/Users2" is not under "/Users"
        while rel.hasPrefix("/") { rel.removeFirst() }
        while rel.hasSuffix("/") { rel.removeLast() }
        if rel.isEmpty { return self }
        var n = self
        for comp in rel.split(separator: "/") {
            guard let c = n.child(named: String(comp)) else { return nil }
            n = c
        }
        return n
    }

    // MARK: - Aggregation

    /// Computes recursive sizes / counts / max-modified for the whole subtree and sorts children
    /// by allocated size (descending), then name. Iterative to survive very deep trees.
    func aggregate() {
        // post-order traversal using an explicit stack
        var stack: [(FSNode, Bool)] = [(self, false)]
        stack.reserveCapacity(256)
        while let (n, visited) = stack.popLast() {
            if n.kind != .directory { continue }
            if !visited {
                // A directory without children keeps whatever values it has: 0 for a scanned empty folder,
                // the values from the file for an imported folders-only CSV.
                if n.children.isEmpty { continue }
                stack.append((n, true))
                for c in n.children where c.kind == .directory { stack.append((c, false)) }
            } else {
                var size: Int64 = 0, alloc: Int64 = 0, files: Int32 = 0, folders: Int32 = 0
                var maxMod = n.modified
                for c in n.children {
                    size &+= c.size
                    alloc &+= c.allocated
                    if c.kind == .directory {
                        folders &+= 1 &+ c.folderCount
                        files &+= c.fileCount
                    } else {
                        files &+= 1
                    }
                    if c.modified > maxMod { maxMod = c.modified }
                }
                n.size = size; n.allocated = alloc; n.fileCount = files; n.folderCount = folders; n.modified = maxMod
                n.children.sort { a, b in
                    if a.allocated != b.allocated { return a.allocated > b.allocated }
                    if a.size != b.size { return a.size > b.size }
                    return a.name.localizedStandardCompare(b.name) == .orderedAscending
                }
            }
        }
    }

    /// Re-aggregates only this node and its ancestors (after a deletion).
    func reaggregateUpwards() {
        var n: FSNode? = self
        while let d = n {
            if d.kind == .directory {
                var size: Int64 = 0, alloc: Int64 = 0, files: Int32 = 0, folders: Int32 = 0
                var maxMod = d.modified
                for c in d.children {
                    size &+= c.size; alloc &+= c.allocated
                    if c.kind == .directory { folders &+= 1 &+ c.folderCount; files &+= c.fileCount } else { files &+= 1 }
                    if c.modified > maxMod { maxMod = c.modified }
                }
                d.size = size; d.allocated = alloc; d.fileCount = files; d.folderCount = folders; d.modified = maxMod
                d.children.sort { a, b in
                    if a.allocated != b.allocated { return a.allocated > b.allocated }
                    return a.name.localizedStandardCompare(b.name) == .orderedAscending
                }
            }
            n = d.parent
        }
    }

    /// Removes a child (used after moving a file to the trash).
    func removeChild(_ child: FSNode) {
        if let i = children.firstIndex(where: { $0 === child }) {
            children.remove(at: i)
        }
        FileGroupCache.shared.invalidate(self)
    }

    // MARK: - Teardown

    /// Frees a whole tree without deep recursion. Dropping the last reference to a root normally releases
    /// its children recursively (deinit → array → deinit …), which overflows the stack for very deep trees.
    /// This detaches the children arrays level by level with an explicit stack instead. Call it from a
    /// background thread for big trees; the caller must hold the only remaining strong references.
    static func releaseTree(_ root: FSNode) {
        var stack: [FSNode] = [root]
        while let n = stack.popLast() {
            if !n.children.isEmpty {
                let kids = n.children
                n.children = []
                stack.append(contentsOf: kids)
            }
        }
    }

    // MARK: - Synthetic nodes

    /// Returns the children as displayed in the tree view: folders, then either the files directly
    /// or (when there are at least `groupMinSize` files) a single "[n Files in <path>]" group node.
    func displayChildren(groupMinSize: Int) -> [FSNode] {
        guard kind == .directory else { return children }
        var fileKidCount = 0
        for c in children where c.kind != .directory { fileKidCount += 1 }
        if groupMinSize > 0 && fileKidCount >= groupMinSize {
            let group = FileGroupCache.shared.group(for: self, fileCount: fileKidCount)
            var result: [FSNode] = []
            result.reserveCapacity(children.count - fileKidCount + 1)
            var inserted = false
            for c in children where c.kind == .directory {
                if !inserted && c.allocated < group.allocated { result.append(group); inserted = true }
                result.append(c)
            }
            if !inserted { result.append(group) }
            return result
        }
        return children
    }

    static func makeFreeSpaceNode(parent: FSNode, bytes: Int64) -> FSNode {
        let n = FSNode(name: "<Free Space>", parent: parent, kind: .freeSpace)
        n.size = bytes
        n.allocated = bytes
        return n
    }
}

extension FSNode: Hashable {
    static func == (lhs: FSNode, rhs: FSNode) -> Bool { lhs === rhs }
    func hash(into hasher: inout Hasher) { hasher.combine(ObjectIdentifier(self)) }
}


/// Cache of synthetic "[n Files in <folder>]" nodes, keyed by directory.
final class FileGroupCache {
    static let shared = FileGroupCache()
    private var groups: [ObjectIdentifier: FSNode] = [:]

    func group(for dir: FSNode, fileCount: Int) -> FSNode {
        if let g = groups[ObjectIdentifier(dir)], g.children.count == fileCount, g.parent === dir { return g }
        let files = dir.children.filter { $0.kind != .directory }
        let group = FSNode(name: "[\(Format.count(files.count)) Files in \(dir.displayPath)]", parent: dir, kind: .fileGroup)
        group.children = files
        var size: Int64 = 0, alloc: Int64 = 0, maxMod: Int64 = 0
        for f in files { size &+= f.size; alloc &+= f.allocated; if f.modified > maxMod { maxMod = f.modified } }
        group.size = size; group.allocated = alloc; group.fileCount = Int32(files.count); group.modified = maxMod
        groups[ObjectIdentifier(dir)] = group
        return group
    }

    func invalidate(_ dir: FSNode) { groups.removeValue(forKey: ObjectIdentifier(dir)) }
    func removeAll() { groups.removeAll() }
}

/// Append-only UTF-8 storage for node names. One arena per scanner worker; all arenas are kept alive
/// by the `ScanResult` for as long as the tree exists.
final class NameArena {
    private var chunks: [UnsafeMutablePointer<UInt8>] = []
    private var current: UnsafeMutablePointer<UInt8>? = nil
    private var used = 0
    private let chunkSize = 4 << 20

    deinit { for c in chunks { c.deallocate() } }

    /// Copies `count` bytes from `src` into the arena and returns a stable pointer.
    func store(_ src: UnsafePointer<UInt8>, count: Int) -> UnsafePointer<UInt8> {
        let n = max(1, count)
        if current == nil || used + n > chunkSize {
            let size = max(chunkSize, n)
            let c = UnsafeMutablePointer<UInt8>.allocate(capacity: size)
            chunks.append(c)
            current = c
            used = 0
        }
        let dst = current! + used
        dst.update(from: src, count: count)
        used += n
        return UnsafePointer(dst)
    }
}
