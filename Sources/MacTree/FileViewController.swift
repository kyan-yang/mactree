import AppKit

// MARK: - Duplicate index

/// Duplicate-file groups for one scanned tree. `counts[preOrderIndex]` is the number of files in the
/// group of that file (0 or 1 = unique). Built off the main thread over every file of the scan.
final class DuplicateIndex {
    enum Mode: Int { case nameSize = 0, nameSizeDate = 1, size = 2, off = 3 }

    let mode: Mode
    let rootID: ObjectIdentifier
    let counts: [UInt32]
    /// Number of files that belong to a duplicate group.
    let duplicateFiles: Int

    private init(mode: Mode, rootID: ObjectIdentifier, counts: [UInt32], duplicateFiles: Int) {
        self.mode = mode; self.rootID = rootID; self.counts = counts; self.duplicateFiles = duplicateFiles
    }

    @inline(__always) func count(at index: Int) -> Int {
        index >= 0 && index < counts.count ? Int(counts[index]) : 0
    }

    private struct Pair { var h: UInt64; var i: UInt32 }

    @inline(__always) private static func mix(_ x: UInt64) -> UInt64 {
        var h = x
        h ^= h >> 33; h &*= 0xff51afd7ed558ccd
        h ^= h >> 33; h &*= 0xc4ceb9fe1a85ec53
        h ^= h >> 33
        return h
    }

    /// Hash of the duplicate key (lower-cased name, size[, date]) — never 0.
    static func keyHash(_ node: FSNode, mode: Mode) -> UInt64 {
        var h: UInt64 = 0xcbf29ce484222325
        if mode != .size {
            let nb = node.nameBytes
            if utf8IsASCII(nb) {
                let lower = ASCIITable.lower
                for b in nb { h = (h ^ UInt64(lower[Int(b)])) &* 0x100000001b3 }
            } else {
                for b in node.name.lowercased().utf8 { h = (h ^ UInt64(b)) &* 0x100000001b3 }
            }
        }
        h = mix(h ^ (UInt64(bitPattern: node.size) &* 0x9E3779B97F4A7C15))
        if mode == .nameSizeDate { h = mix(h ^ (UInt64(bitPattern: node.modified) &* 0xC2B2AE3D27D4EB4F)) }
        return h == 0 ? 1 : h
    }

    /// Builds the index (parallel hashing, bucketed sort). Returns nil when cancelled.
    static func build(root: FSNode, partition: TreePartition, mode: Mode, cancel: CancelFlag) -> DuplicateIndex? {
        let total = partition.total
        guard mode != .off, total > 0 else { return nil }
        var hashes = [UInt64](repeating: 0, count: total)
        let items = partition.items
        var aborted = false
        let lock = NSLock()
        hashes.withUnsafeMutableBufferPointer { hpRaw in
            let hp = UnsafeSendable(hpRaw)
            DispatchQueue.concurrentPerform(iterations: items.count) { i in
                var visited = 0
                let ok = TreeWalk.walk(items[i], needPath: false, enter: { node, index, _ in
                    visited += 1
                    if visited & 4095 == 0 && cancel.isCancelled { return false }
                    if node.kind == .file && index < total { hp.value[index] = keyHash(node, mode: mode) }
                    return true
                })
                if !ok { lock.lock(); aborted = true; lock.unlock() }
            }
        }
        if aborted { return nil }

        // scatter (hash, index) pairs into 64 buckets by the top hash bits
        let nb = 64
        var bucketCounts = [Int](repeating: 0, count: nb)
        for h in hashes where h != 0 { bucketCounts[Int(h >> 58)] += 1 }
        var buckets: [[Pair]] = bucketCounts.map { n in
            var a: [Pair] = []; a.reserveCapacity(n); return a
        }
        for (i, h) in hashes.enumerated() where h != 0 { buckets[Int(h >> 58)].append(Pair(h: h, i: UInt32(i))) }
        hashes = []
        if cancel.isCancelled { return nil }

        var counts = [UInt32](repeating: 0, count: total)
        var dupFiles = 0
        counts.withUnsafeMutableBufferPointer { cpRaw in
            buckets.withUnsafeMutableBufferPointer { bpRaw in
                let cp = UnsafeSendable(cpRaw), bp = UnsafeSendable(bpRaw)
                DispatchQueue.concurrentPerform(iterations: nb) { b in
                    if bp.value[b].count < 2 { return }
                    bp.value[b].sort { $0.h < $1.h }
                    var local = 0
                    bp.value[b].withUnsafeBufferPointer { pairs in
                        var s = 0
                        let n = pairs.count
                        while s < n {
                            var e = s + 1
                            while e < n && pairs[e].h == pairs[s].h { e += 1 }
                            if e - s > 1 {
                                let c = UInt32(e - s)
                                for k in s..<e { cp.value[Int(pairs[k].i)] = c }
                                local += e - s
                            }
                            s = e
                        }
                    }
                    bp.value[b] = []
                    lock.lock(); dupFiles += local; lock.unlock()
                }
            }
        }
        if cancel.isCancelled { return nil }
        return DuplicateIndex(mode: mode, rootID: ObjectIdentifier(root), counts: counts, duplicateFiles: dupFiles)
    }
}

// MARK: - List builder

/// Parameters of one File View list build.
struct FileListParams: Equatable {
    var includeFolders = false
    var maxFiles = 1000              // Int.max = ALL
    var searchText = ""
    var matchEntirePath = false
    var globalFilter = FilterSpec()
    var dupMode = DuplicateIndex.Mode.nameSize
    var dupOnly = false
    var sortKey = "allocated"
    var sortAscending = false

    var isAllocatedSort: Bool { sortKey == "allocated" || sortKey == "percent" }
    var needsDupsBeforeList: Bool { dupMode != .off && (dupOnly || sortKey == "dupcount" || sortKey == "dupsize") }
}

/// Result of a list build: rows plus their pre-order indices (for duplicate lookups) and totals.
final class FileListResult {
    var rows: [FSNode] = []
    var indices: [UInt32] = []
    var totalSize: Int64 = 0
    var totalAllocated: Int64 = 0
    /// Row of the node that was selected when the build started (if it is in the list).
    var selectedRow: Int?
    /// Number of matching items before the Max-files cut.
    var candidateCount = 0
}

enum FileListBuilder {
    struct Entry {
        var alloc: Int64
        var size: Int64
        var node: Unmanaged<FSNode>
        var index: UInt32
    }

    /// True when `a` ranks above `b` (larger allocated, then larger size, then earlier in the tree).
    @inline(__always) static func ranksAbove(_ a: Entry, _ b: Entry) -> Bool {
        if a.alloc != b.alloc { return a.alloc > b.alloc }
        if a.size != b.size { return a.size > b.size }
        return a.index < b.index
    }

    /// Bounded min-heap keeping the top-N entries (the root is the worst one kept).
    struct TopN {
        private(set) var items: [Entry] = []
        let capacity: Int
        init(capacity: Int) { self.capacity = capacity; items.reserveCapacity(min(capacity, 1 << 16)) }

        mutating func offer(_ e: Entry) {
            if items.count < capacity {
                items.append(e)
                var i = items.count - 1
                while i > 0 {
                    let p = (i - 1) >> 1
                    if ranksAbove(items[p], items[i]) { items.swapAt(p, i); i = p } else { break }
                }
            } else if ranksAbove(e, items[0]) {
                items[0] = e
                var i = 0
                let n = items.count
                while true {
                    let l = 2 * i + 1, r = l + 1
                    var worst = i
                    if l < n && ranksAbove(items[worst], items[l]) { worst = l }
                    if r < n && ranksAbove(items[worst], items[r]) { worst = r }
                    if worst == i { break }
                    items.swapAt(i, worst); i = worst
                }
            }
        }
        /// The threshold below which a candidate cannot enter (nil while not full).
        var floor: Entry? { items.count >= capacity ? items[0] : nil }
    }

    /// Collects the matching nodes (top-N by allocated size, or all of them) using every core.
    static func build(root: FSNode, partition: TreePartition, params: FileListParams,
                      search: FilterEngine?, global: FilterEngine?, dups: DuplicateIndex?,
                      selected: ObjectIdentifier?, cancel: CancelFlag) -> FileListResult? {
        let needPath = (search?.needsPath ?? false) || (global?.needsPath ?? false)
        let includeFolders = params.includeFolders
        let limit = params.maxFiles
        let bounded = limit < Int.max
        let dupOnly = params.dupOnly && dups != nil
        let items = partition.items
        var perItem = [[Entry]](repeating: [], count: items.count)
        var candidates = [Int](repeating: 0, count: items.count)
        var aborted = false
        let lock = NSLock()

        perItem.withUnsafeMutableBufferPointer { outRaw in
            candidates.withUnsafeMutableBufferPointer { candRaw in
                let out = UnsafeSendable(outRaw), cand = UnsafeSendable(candRaw)
                DispatchQueue.concurrentPerform(iterations: items.count) { i in
                    let item = items[i]
                    let search = search?.clone()
                    let global = global?.clone()
                    var heap = TopN(capacity: bounded ? limit : 0)
                    var all: [Entry] = []
                    var visited = 0
                    var count = 0
                    let ok = TreeWalk.walk(item, needPath: needPath, enter: { node, index, path in
                        visited += 1
                        if visited & 4095 == 0 && cancel.isCancelled { return false }
                        if node === root { return true }
                        switch node.kind {
                        case .directory: if !includeFolders { return true }
                        case .file, .symlink, .other: break
                        default: return true
                        }
                        if dupOnly, let d = dups, d.count(at: index) < 2 { return true }
                        if let s = search, !s.matches(node, path: path) { return true }
                        if let g = global, !g.matches(node, path: path) { return true }
                        count += 1
                        let e = Entry(alloc: node.allocated, size: node.size, node: Unmanaged.passUnretained(node), index: UInt32(truncatingIfNeeded: index))
                        if bounded { heap.offer(e) } else { all.append(e) }
                        return true
                    })
                    if !ok { lock.lock(); aborted = true; lock.unlock(); return }
                    out.value[i] = bounded ? heap.items : all
                    cand.value[i] = count
                }
            }
        }
        if aborted || cancel.isCancelled { return nil }

        var entries: [Entry] = []
        entries.reserveCapacity(perItem.reduce(0) { $0 + $1.count })
        for i in perItem.indices { entries.append(contentsOf: perItem[i]); perItem[i] = [] }
        let result = FileListResult()
        result.candidateCount = candidates.reduce(0, +)

        // primary ranking (allocated desc) and the max-files cut
        entries.sort(by: ranksAbove)
        if cancel.isCancelled { return nil }
        if bounded && entries.count > limit { entries.removeLast(entries.count - limit) }

        // display sort
        if !(params.isAllocatedSort && !params.sortAscending) {
            applyDisplaySort(&entries, params: params, dups: dups)
        }
        if cancel.isCancelled { return nil }

        var rows: [FSNode] = []
        rows.reserveCapacity(entries.count)
        var indices: [UInt32] = []
        indices.reserveCapacity(entries.count)
        var totalSize: Int64 = 0, totalAlloc: Int64 = 0
        for (r, e) in entries.enumerated() {
            let n = e.node.takeUnretainedValue()
            rows.append(n)
            indices.append(e.index)
            totalSize &+= e.size; totalAlloc &+= e.alloc
            if let sel = selected, ObjectIdentifier(n) == sel { result.selectedRow = r }
            if r & 0xFFFF == 0 && cancel.isCancelled { return nil }
        }
        result.rows = rows
        result.indices = indices
        result.totalSize = totalSize
        result.totalAllocated = totalAlloc
        return result
    }

    /// Sorts the selected entries by the column the user clicked.
    static func applyDisplaySort(_ entries: inout [Entry], params: FileListParams, dups: DuplicateIndex?) {
        let asc = params.sortAscending
        let n = entries.count
        switch params.sortKey {
        case "allocated", "percent":
            entries.sort { asc ? ranksAbove($1, $0) : ranksAbove($0, $1) }
        case "size":
            entries.sort { a, b in
                if a.size != b.size { return asc ? a.size < b.size : a.size > b.size }
                return ranksAbove(a, b)
            }
        case "name", "path":
            let byPath = params.sortKey == "path"
            if n <= 300_000 {
                let keys: [String] = entries.map { e in
                    let node = e.node.takeUnretainedValue()
                    return byPath ? node.path : node.name
                }
                var perm = Array(0..<n)
                perm.sort { i, j in
                    let r = keys[i].localizedStandardCompare(keys[j])
                    if r == .orderedSame { return ranksAbove(entries[i], entries[j]) }
                    return asc ? r == .orderedAscending : r == .orderedDescending
                }
                entries = perm.map { entries[$0] }
            } else if byPath {
                // huge lists: tree order approximates path order
                entries.sort { asc ? $0.index < $1.index : $0.index > $1.index }
            } else {
                entries.sort { a, b in
                    let r = compareNamesCI(a.node.takeUnretainedValue().nameBytes, b.node.takeUnretainedValue().nameBytes)
                    if r == 0 { return ranksAbove(a, b) }
                    return asc ? r < 0 : r > 0
                }
            }
        case "modified":
            sortByKey(&entries, asc: asc) { Int64($0.node.takeUnretainedValue().modified) }
        case "attributes":
            let keys = entries.map { $0.node.takeUnretainedValue().flags.attributeString }
            var perm = Array(0..<n)
            perm.sort { i, j in
                if keys[i] == keys[j] { return ranksAbove(entries[i], entries[j]) }
                return asc ? keys[i] < keys[j] : keys[i] > keys[j]
            }
            entries = perm.map { entries[$0] }
        case "dupcount":
            sortByKey(&entries, asc: asc) { Int64(dups?.count(at: Int($0.index)) ?? 0) }
        case "dupsize":
            sortByKey(&entries, asc: asc) { e in
                let c = Int64(dups?.count(at: Int(e.index)) ?? 0)
                return c > 1 ? c &* e.alloc : 0
            }
        default:
            break
        }
    }

    private static func sortByKey(_ entries: inout [Entry], asc: Bool, key: (Entry) -> Int64) {
        struct Rec { var k: Int64; var e: Entry }
        var recs = entries.map { Rec(k: key($0), e: $0) }
        recs.sort { a, b in
            if a.k != b.k { return asc ? a.k < b.k : a.k > b.k }
            return ranksAbove(a.e, b.e)
        }
        entries = recs.map { $0.e }
    }

    /// Case-insensitive (ASCII) byte comparison: <0, 0, >0.
    static func compareNamesCI(_ a: UnsafeBufferPointer<UInt8>, _ b: UnsafeBufferPointer<UInt8>) -> Int {
        let lower = ASCIITable.lower
        let n = min(a.count, b.count)
        var i = 0
        while i < n {
            let x = lower[Int(a[i])], y = lower[Int(b[i])]
            if x != y { return Int(x) - Int(y) }
            i += 1
        }
        return a.count - b.count
    }
}

// MARK: - Table / header / row views

/// Table view of the File View: Delete moves the selection to the Trash, Return opens it.
final class FileListTableView: NSTableView {
    weak var controller: FileViewController?
    override func keyDown(with event: NSEvent) {
        switch event.keyCode {
        case 51, 117:   // backspace / forward delete
            controller?.wtDelete(nil)
        case 36, 76:    // return / enter
            controller?.openSelection()
        default:
            super.keyDown(with: event)
        }
    }
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        backgroundColor = Theme.gridBackground
        gridColor = Theme.gridLine
        needsDisplay = true
    }
}

/// Header cell with WizTree colours; keeps the title clear of the sort arrow.
final class FileViewHeaderCell: NSTableHeaderCell {
    override func draw(withFrame cellFrame: NSRect, in controlView: NSView) {
        let sorted = isSortedColumn(in: controlView)
        (sorted ? Theme.gridHeaderSortedBackground : Theme.gridHeaderBackground).setFill()
        cellFrame.fill()
        Theme.gridHeaderBorder.setFill()
        NSRect(x: cellFrame.maxX - 1, y: cellFrame.minY, width: 1, height: cellFrame.height).fill()
        NSRect(x: cellFrame.minX, y: cellFrame.maxY - 1, width: cellFrame.width, height: 1).fill()
        drawInterior(withFrame: cellFrame, in: controlView)
    }

    private func isSortedColumn(in controlView: NSView) -> Bool {
        guard let header = controlView as? NSTableHeaderView, let table = header.tableView,
              let key = table.sortDescriptors.first?.key else { return false }
        return table.tableColumns.first { $0.headerCell === self }?.identifier.rawValue == key
    }

    override func drawInterior(withFrame cellFrame: NSRect, in controlView: NSView) {
        let title = stringValue
        let para = NSMutableParagraphStyle()
        para.alignment = alignment
        para.lineBreakMode = .byTruncatingTail
        let attrs: [NSAttributedString.Key: Any] = [.font: Theme.font, .foregroundColor: Theme.gridHeaderText, .paragraphStyle: para]
        var r = cellFrame.insetBy(dx: 4, dy: 0)
        if isSortedColumn(in: controlView) { r.size.width -= 12 }
        let size = (title as NSString).size(withAttributes: attrs)
        r.origin.y = cellFrame.midY - size.height / 2
        r.size.height = size.height
        (title as NSString).draw(in: r, withAttributes: attrs)
    }

    override func drawSortIndicator(withFrame cellFrame: NSRect, in controlView: NSView, ascending: Bool, priority: Int) {
        let cx = cellFrame.maxX - 10
        let cy = cellFrame.midY
        let p = NSBezierPath()
        if ascending {
            p.move(to: NSPoint(x: cx - 4, y: cy + 2)); p.line(to: NSPoint(x: cx + 4, y: cy + 2)); p.line(to: NSPoint(x: cx, y: cy - 2))
        } else {
            p.move(to: NSPoint(x: cx - 4, y: cy - 2)); p.line(to: NSPoint(x: cx + 4, y: cy - 2)); p.line(to: NSPoint(x: cx, y: cy + 2))
        }
        p.close()
        Theme.secondaryText.setFill()
        p.fill()
    }
}

/// Row view: flat WizTree selection colour and a slightly different background under the sorted column.
final class FileRowView: NSTableRowView {
    var sortedColumn = "allocated"
    override var isEmphasized: Bool { get { true } set {} }

    override func drawBackground(in dirtyRect: NSRect) {
        (isSelected ? Theme.selection : backgroundColor).setFill()
        bounds.fill()
        guard !isSelected, let table = superview as? NSTableView else { return }
        let c = table.column(withIdentifier: NSUserInterfaceItemIdentifier(sortedColumn))
        if c >= 0 {
            let r = table.rect(ofColumn: c)
            Theme.gridSortedColumn.setFill()
            NSRect(x: r.minX, y: bounds.minY, width: r.width, height: bounds.height).fill()
        }
    }
    override func drawSelection(in dirtyRect: NSRect) {
        if selectionHighlightStyle != .none { Theme.selection.setFill(); bounds.fill() }
    }
}

// MARK: - Controller

/// "File View" tab: flat list of the largest files.
/// Row 1: ◉ Match file name only  ○ Match entire path   Max files to display: [1,000]  ☐ Folders   Duplicate Files: [Locate by Name, Size]  ☐ Duplicates only
/// Row 2: 🔍 [search combobox ▾]  [Clear]
/// Grid: File Name | Path | % of Drive | Size | Allocated ▼ | Modified | Attributes | Dup Count | Dup Size
final class FileViewController: NSViewController, NSTableViewDataSource, NSTableViewDelegate, NodeActionResponder, NSMenuDelegate, NSComboBoxDelegate {
    let model = AppModel.shared
    let tableView = FileListTableView()
    private let scrollView = NSScrollView()
    private let matchNameRadio = NSButton(radioButtonWithTitle: "Match file name only", target: nil, action: nil)
    private let matchPathRadio = NSButton(radioButtonWithTitle: "Match entire path", target: nil, action: nil)
    private let maxFilesPopup = NSPopUpButton(frame: .zero, pullsDown: false)
    private let foldersCheck = NSButton(checkboxWithTitle: "Folders", target: nil, action: nil)
    private let dupPopup = NSPopUpButton(frame: .zero, pullsDown: false)
    private let dupOnlyCheck = NSButton(checkboxWithTitle: "Duplicates only", target: nil, action: nil)
    private let searchField = NSComboBox()
    private let clearButton = NSButton(title: "Clear", target: nil, action: nil)
    private let busyLabel = NSTextField(labelWithString: "Building list…")
    private let busyBox = NSView()

    // Displayed data
    private var rows: [FSNode] = []
    private var rowIndices: [UInt32] = []
    private var dups: DuplicateIndex?
    private(set) var statusText = ""
    private var sortKey = "allocated"
    private var sortAscending = false

    // Build machinery
    private final class BuildJob {
        let id: Int
        let cancel = CancelFlag()
        let done = DispatchSemaphore(value: 0)
        let params: FileListParams
        let generation: Int
        init(id: Int, params: FileListParams, generation: Int) { self.id = id; self.params = params; self.generation = generation }
    }
    private let buildQueue = DispatchQueue(label: "mactree.fileview.build", qos: .userInitiated)
    private var currentJob: BuildJob?
    private var jobSerial = 0
    private var treeGeneration = 0
    private var displayedParams: FileListParams?
    private var displayedGeneration = -1
    private var partitionCache: (generation: Int, partition: TreePartition)?
    private var dupCache: (generation: Int, index: DuplicateIndex)?
    private var typingTimer: Timer?
    private var busyTimer: Timer?
    private var observers: [NSObjectProtocol] = []
    private var debugHooksApplied = false
    private let bench = ProcessInfo.processInfo.environment["MACTREE_BENCH"] != nil

    private static let historyKey = "mactree.fileView.searchHistory"
    private static let settingsKey = "mactree.fileView.settings"

    init() { super.init(nibName: nil, bundle: nil) }
    required init?(coder: NSCoder) { fatalError() }
    deinit { observers.forEach { NotificationCenter.default.removeObserver($0) } }

    // MARK: - View

    override func loadView() {
        let container = ColorView(color: Theme.windowBackground)

        // --- option row
        for r in [matchNameRadio, matchPathRadio] { r.font = Theme.font; r.target = self; r.action = #selector(matchModeChanged(_:)) }
        matchNameRadio.state = .on
        let maxLabel = makeLabel("Max files to display:")
        maxFilesPopup.font = Theme.font
        for n in ["100", "1,000", "10,000", "100,000", "ALL"] { maxFilesPopup.addItem(withTitle: n) }
        maxFilesPopup.selectItem(at: 1)
        maxFilesPopup.target = self; maxFilesPopup.action = #selector(settingsChanged(_:))
        foldersCheck.font = Theme.font
        foldersCheck.target = self; foldersCheck.action = #selector(settingsChanged(_:))
        let dupLabel = makeLabel("Duplicate Files:")
        dupPopup.font = Theme.font
        for t in ["Locate by Name, Size", "Locate by Name, Size, Date", "Locate by Size", "Off"] { dupPopup.addItem(withTitle: t) }
        dupPopup.selectItem(at: 0)
        dupPopup.target = self; dupPopup.action = #selector(settingsChanged(_:))
        dupOnlyCheck.font = Theme.font
        dupOnlyCheck.target = self; dupOnlyCheck.action = #selector(settingsChanged(_:))
        for p in [maxFilesPopup, dupPopup] { p.controlSize = .small; p.font = Theme.font }

        // --- search row
        let searchIcon = NSImageView(image: NSImage(systemSymbolName: "magnifyingglass", accessibilityDescription: "Search") ?? NSImage())
        searchIcon.contentTintColor = Theme.secondaryText
        searchIcon.imageScaling = .scaleProportionallyUpOrDown
        searchField.font = Theme.font
        searchField.completes = false
        searchField.usesDataSource = false
        searchField.numberOfVisibleItems = 12
        searchField.target = self; searchField.action = #selector(searchChanged(_:))
        searchField.delegate = self
        searchField.toolTip = "File search filter — wildcards * ?, space = AND, | = OR, ! = NOT, \"quoted\", >100m, a>1g, >2024/01/01, <today-7, namelen>100, =folder, /regex"
        clearButton.bezelStyle = .rounded; clearButton.font = Theme.font
        clearButton.target = self; clearButton.action = #selector(clearSearch(_:))

        // --- grid
        let columns: [(String, String, CGFloat, NSTextAlignment)] = [
            ("name", "File Name", 204, .left), ("path", "Path", 320, .left), ("percent", "% of Drive", 84, .right),
            ("size", "Size", 82, .right), ("allocated", "Allocated", 86, .right), ("modified", "Modified", 152, .left),
            ("attributes", "Attributes", 70, .left), ("dupcount", "Dup Count", 78, .right), ("dupsize", "Dup Size", 88, .right),
        ]
        for (id, title, width, align) in columns {
            let col = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(id))
            col.title = title; col.width = width; col.minWidth = 30; col.maxWidth = 2000
            col.headerCell.alignment = align
            col.sortDescriptorPrototype = NSSortDescriptor(key: id, ascending: id == "name" || id == "path" || id == "attributes")
            tableView.addTableColumn(col)
        }
        tableView.controller = self
        tableView.dataSource = self
        tableView.delegate = self
        tableView.headerView = NSTableHeaderView()
        applyStyle()
        tableView.columnAutoresizingStyle = .noColumnAutoresizing
        tableView.sortDescriptors = [NSSortDescriptor(key: "allocated", ascending: false)]
        tableView.target = self
        tableView.doubleAction = #selector(doubleClicked(_:))
        tableView.menu = NSMenu()
        tableView.menu?.delegate = self
        tableView.autosaveTableColumns = true
        tableView.autosaveName = "MacTreeFileView2"
        tableView.setDraggingSourceOperationMask([.copy], forLocal: false)
        tableView.allowsEmptySelection = true
        scrollView.documentView = tableView
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = true
        scrollView.autohidesScrollers = false
        scrollView.borderType = .lineBorder
        scrollView.backgroundColor = Theme.gridBackground
        scrollView.drawsBackground = true

        // --- "Building list…" overlay
        busyBox.wantsLayer = true
        busyBox.layer?.cornerRadius = 4
        busyLabel.font = Theme.font
        busyLabel.textColor = Theme.text
        busyLabel.alignment = .center
        busyLabel.translatesAutoresizingMaskIntoConstraints = false
        busyBox.addSubview(busyLabel)
        busyBox.isHidden = true

        let views: [NSView] = [matchNameRadio, matchPathRadio, maxLabel, maxFilesPopup, foldersCheck, dupLabel, dupPopup, dupOnlyCheck, searchIcon, searchField, clearButton, scrollView, busyBox]
        for v in views { v.translatesAutoresizingMaskIntoConstraints = false; container.addSubview(v) }
        for v in [matchNameRadio, matchPathRadio, maxLabel, foldersCheck, dupLabel, dupOnlyCheck] {
            v.setContentCompressionResistancePriority(.required, for: .horizontal)
        }
        NSLayoutConstraint.activate([
            // option row (compact single-row option bar)
            matchNameRadio.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 34),
            matchNameRadio.centerYAnchor.constraint(equalTo: container.topAnchor, constant: 18),
            matchPathRadio.leadingAnchor.constraint(equalTo: matchNameRadio.trailingAnchor, constant: 42),
            matchPathRadio.centerYAnchor.constraint(equalTo: matchNameRadio.centerYAnchor),
            maxLabel.leadingAnchor.constraint(equalTo: matchPathRadio.trailingAnchor, constant: 40),
            maxLabel.centerYAnchor.constraint(equalTo: matchNameRadio.centerYAnchor),
            maxFilesPopup.leadingAnchor.constraint(equalTo: maxLabel.trailingAnchor, constant: 26),
            maxFilesPopup.centerYAnchor.constraint(equalTo: matchNameRadio.centerYAnchor),
            maxFilesPopup.widthAnchor.constraint(equalToConstant: 74),
            foldersCheck.leadingAnchor.constraint(equalTo: maxFilesPopup.trailingAnchor, constant: 18),
            foldersCheck.centerYAnchor.constraint(equalTo: matchNameRadio.centerYAnchor),
            dupLabel.leadingAnchor.constraint(equalTo: foldersCheck.trailingAnchor, constant: 36),
            dupLabel.centerYAnchor.constraint(equalTo: matchNameRadio.centerYAnchor),
            dupPopup.leadingAnchor.constraint(equalTo: dupLabel.trailingAnchor, constant: 28),
            dupPopup.centerYAnchor.constraint(equalTo: matchNameRadio.centerYAnchor),
            dupPopup.widthAnchor.constraint(equalToConstant: 206),
            dupOnlyCheck.leadingAnchor.constraint(equalTo: dupPopup.trailingAnchor, constant: 22),
            dupOnlyCheck.centerYAnchor.constraint(equalTo: matchNameRadio.centerYAnchor),

            // search row
            searchIcon.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 15),
            searchIcon.centerYAnchor.constraint(equalTo: searchField.centerYAnchor),
            searchIcon.widthAnchor.constraint(equalToConstant: 15), searchIcon.heightAnchor.constraint(equalToConstant: 15),
            searchField.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 34),
            searchField.centerYAnchor.constraint(equalTo: matchNameRadio.centerYAnchor, constant: 26),
            searchField.trailingAnchor.constraint(equalTo: clearButton.leadingAnchor, constant: -8),
            clearButton.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -12),
            clearButton.centerYAnchor.constraint(equalTo: searchField.centerYAnchor),
            clearButton.widthAnchor.constraint(equalToConstant: 80),

            // grid
            scrollView.topAnchor.constraint(equalTo: searchField.centerYAnchor, constant: 19),
            scrollView.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 8),
            scrollView.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -8),
            scrollView.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -8),

            busyBox.centerXAnchor.constraint(equalTo: scrollView.centerXAnchor),
            busyBox.centerYAnchor.constraint(equalTo: scrollView.centerYAnchor),
            busyLabel.leadingAnchor.constraint(equalTo: busyBox.leadingAnchor, constant: 18),
            busyLabel.trailingAnchor.constraint(equalTo: busyBox.trailingAnchor, constant: -18),
            busyLabel.topAnchor.constraint(equalTo: busyBox.topAnchor, constant: 10),
            busyLabel.bottomAnchor.constraint(equalTo: busyBox.bottomAnchor, constant: -10),
        ])
        view = container

        loadSettings()
        loadHistory()

        let nc = NotificationCenter.default
        observers.append(nc.addObserver(forName: .scanDidStart, object: nil, queue: .main) { [weak self] _ in self?.treeChanged(reset: true) })
        observers.append(nc.addObserver(forName: .scanDidFinish, object: nil, queue: .main) { [weak self] _ in self?.applyDebugHooks(); self?.treeChanged(reset: true) })
        observers.append(nc.addObserver(forName: .treeDidChange, object: nil, queue: .main) { [weak self] _ in self?.treeChanged(reset: false) })
        observers.append(nc.addObserver(forName: .filterDidChange, object: nil, queue: .main) { [weak self] _ in self?.syncFromModelFilter() })
        observers.append(nc.addObserver(forName: .activeTabDidChange, object: nil, queue: .main) { [weak self] _ in self?.rebuildIfVisible() })
        observers.append(nc.addObserver(forName: .optionsDidChange, object: nil, queue: .main) { [weak self] _ in self?.optionsChanged() })
        observers.append(nc.addObserver(forName: .selectionDidChange, object: nil, queue: .main) { [weak self] _ in self?.syncSelectionFromModel() })
        observers.append(nc.addObserver(forName: .changeMarksDidChange, object: nil, queue: .main) { [weak self] _ in self?.reloadVisibleNames() })
    }

    private func applyStyle() {
        tableView.applyMacTreeStyle()
        tableView.allowsMultipleSelection = true
        for col in tableView.tableColumns {
            let cell = FileViewHeaderCell(textCell: col.title)
            cell.alignment = col.headerCell.alignment
            col.headerCell = cell
        }
        busyBox.layer?.backgroundColor = Theme.panelBackground.cgColor
        busyBox.layer?.borderColor = Theme.panelBorder.cgColor
        busyBox.layer?.borderWidth = 1
    }

    private func optionsChanged() {
        applyStyle()
        for v in [matchNameRadio, matchPathRadio, foldersCheck, dupOnlyCheck, clearButton] { v.font = Theme.font }
        searchField.font = Theme.font
        busyLabel.font = Theme.font
        tableView.reloadData()
        if let r = displayedResult { updateStatus(from: r) }
    }

    /// Called by the window controller when the tab becomes active.
    func becomeActive() {
        rebuildIfVisible()
        view.window?.makeFirstResponder(tableView)
    }

    // MARK: - Settings persistence

    private func loadSettings() {
        guard let d = UserDefaults.standard.dictionary(forKey: FileViewController.settingsKey) else { return }
        if let i = d["maxFiles"] as? Int, i >= 0, i < maxFilesPopup.numberOfItems { maxFilesPopup.selectItem(at: i) }
        if let i = d["dupMode"] as? Int, i >= 0, i < dupPopup.numberOfItems { dupPopup.selectItem(at: i) }
        if let b = d["folders"] as? Bool { foldersCheck.state = b ? .on : .off }
        if let b = d["dupOnly"] as? Bool { dupOnlyCheck.state = b ? .on : .off }
        if let b = d["matchPath"] as? Bool { matchPathRadio.state = b ? .on : .off; matchNameRadio.state = b ? .off : .on }
    }

    private func saveSettings() {
        let d: [String: Any] = [
            "maxFiles": maxFilesPopup.indexOfSelectedItem, "dupMode": dupPopup.indexOfSelectedItem,
            "folders": foldersCheck.state == .on, "dupOnly": dupOnlyCheck.state == .on, "matchPath": matchPathRadio.state == .on,
        ]
        UserDefaults.standard.set(d, forKey: FileViewController.settingsKey)
    }

    private func loadHistory() {
        let items = (UserDefaults.standard.array(forKey: FileViewController.historyKey) as? [String]) ?? []
        searchField.removeAllItems()
        searchField.addItems(withObjectValues: items)
    }

    private func rememberSearch(_ text: String) {
        let v = text.trimmingCharacters(in: .whitespaces)
        guard !v.isEmpty else { return }
        var items = (searchField.objectValues.compactMap { $0 as? String })
        items.removeAll { $0 == v }
        items.insert(v, at: 0)
        if items.count > 25 { items.removeLast(items.count - 25) }
        searchField.removeAllItems()
        searchField.addItems(withObjectValues: items)
        searchField.stringValue = v
        UserDefaults.standard.set(items, forKey: FileViewController.historyKey)
    }

    // MARK: - Parameters

    private var maxFiles: Int {
        switch maxFilesPopup.indexOfSelectedItem {
        case 0: return 100
        case 1: return 1000
        case 2: return 10_000
        case 3: return 100_000
        default: return Int.max
        }
    }

    private var currentParams: FileListParams {
        FileListParams(includeFolders: foldersCheck.state == .on, maxFiles: maxFiles,
                       searchText: searchField.stringValue.trimmingCharacters(in: .whitespaces),
                       matchEntirePath: matchPathRadio.state == .on,
                       globalFilter: model.filter.isActive ? model.filter : FilterSpec(),
                       dupMode: DuplicateIndex.Mode(rawValue: dupPopup.indexOfSelectedItem) ?? .off,
                       dupOnly: dupOnlyCheck.state == .on, sortKey: sortKey, sortAscending: sortAscending)
    }

    private func treeChanged(reset: Bool) {
        treeGeneration += 1
        partitionCache = nil
        dupCache = nil
        currentJob?.cancel.cancel()
        if reset || model.root == nil {
            rows = []; rowIndices = []; dups = nil; displayedResult = nil
            displayedParams = nil
            tableView.reloadData()
            statusText = ""
            (view.window?.windowController as? MainWindowController)?.updateStatusBar()
        }
        rebuildIfVisible()
    }

    private func rebuildIfVisible(immediate: Bool = true) {
        guard model.activeTab == .fileView else { return }
        guard model.root != nil else { return }
        let params = currentParams
        if displayedGeneration == treeGeneration, displayedParams == params, currentJob == nil { return }
        if let job = currentJob, job.generation == treeGeneration, job.params == params { return }
        startBuild(params: params)
    }

    // MARK: - Background build

    private var displayedResult: FileListResult?

    private func startBuild(params: FileListParams) {
        guard let res = model.scanResult else { return }
        currentJob?.cancel.cancel()
        jobSerial += 1
        let job = BuildJob(id: jobSerial, params: params, generation: treeGeneration)
        currentJob = job
        let root = res.root
        let search = params.searchText.isEmpty ? nil : FilterEngine(include: params.searchText, exclude: "", matchEntirePath: params.matchEntirePath)
        let global = params.globalFilter.isActive ? FilterEngine.current : nil
        let partition = partitionCache?.generation == treeGeneration ? partitionCache?.partition : nil
        let cachedDups = (dupCache?.generation == treeGeneration && dupCache?.index.mode == params.dupMode) ? dupCache?.index : nil
        let selected = model.selectedNode.map { ObjectIdentifier($0) }
        let keepAlive = res
        let bench = self.bench
        showBusySoon()

        buildQueue.async { [weak self] in
            defer { job.done.signal() }
            _ = keepAlive
            let t0 = Date()
            let part = partition ?? TreePartition(root: root)
            let tPart = Date()
            if job.cancel.isCancelled { return }

            var dupIndex = cachedDups
            if dupIndex == nil && params.needsDupsBeforeList {
                dupIndex = DuplicateIndex.build(root: root, partition: part, mode: params.dupMode, cancel: job.cancel)
                if dupIndex == nil { return }
            }
            let tDup1 = Date()
            guard let result = FileListBuilder.build(root: root, partition: part, params: params, search: search, global: global,
                                                     dups: dupIndex, selected: selected, cancel: job.cancel) else { return }
            let tList = Date()
            if bench {
                NSLog("[fileview] build #%d nodes=%d partition=%.3fs dups=%.3fs list=%.3fs rows=%d candidates=%d",
                      job.id, part.total, tPart.timeIntervalSince(t0), tDup1.timeIntervalSince(tPart), tList.timeIntervalSince(tDup1), result.rows.count, result.candidateCount)
            }
            DispatchQueue.main.async {
                guard let self = self, self.currentJob === job else { return }
                self.partitionCache = (job.generation, part)
                if let d = dupIndex { self.dupCache = (job.generation, d) }
                self.install(result: result, dups: dupIndex, job: job)
            }
            // duplicates are computed after the list is on screen when they are not needed for it
            if dupIndex == nil && params.dupMode != .off {
                let tD0 = Date()
                guard let d = DuplicateIndex.build(root: root, partition: part, mode: params.dupMode, cancel: job.cancel) else { return }
                if bench { NSLog("[fileview] dups #%d mode=%d %.3fs duplicateFiles=%d", job.id, params.dupMode.rawValue, Date().timeIntervalSince(tD0), d.duplicateFiles) }
                DispatchQueue.main.async {
                    guard let self = self, self.currentJob === job else { return }
                    self.dupCache = (job.generation, d)
                    self.dups = d
                    self.currentJob = nil
                    self.reloadDuplicateColumns()
                }
            } else {
                DispatchQueue.main.async {
                    guard let self = self, self.currentJob === job else { return }
                    self.currentJob = nil
                }
            }
        }
    }

    private func install(result: FileListResult, dups: DuplicateIndex?, job: BuildJob) {
        hideBusy()
        let paramsChanged = displayedParams != job.params
        rows = result.rows
        rowIndices = result.indices
        self.dups = dups
        displayedResult = result
        displayedParams = job.params
        displayedGeneration = job.generation
        tableView.reloadData()
        if let r = result.selectedRow {
            tableView.selectRowIndexes(IndexSet(integer: r), byExtendingSelection: false)
            if paramsChanged { tableView.scrollRowToVisible(r) }
        } else if paramsChanged && !rows.isEmpty {
            tableView.scrollRowToVisible(0)
        }
        updateStatus(from: result)
    }

    private func updateStatus(from result: FileListResult) {
        statusText = "(\(Format.count(rows.count)) files  Total Size: \(Format.size(result.totalSize))  Allocated: \(Format.size(result.totalAllocated)))"
        (view.window?.windowController as? MainWindowController)?.updateStatusBar()
    }

    /// Redraws the name column of the visible rows (change marks appeared or disappeared).
    private func reloadVisibleNames() {
        let col = tableView.column(withIdentifier: NSUserInterfaceItemIdentifier("name"))
        let visible = tableView.rows(in: tableView.visibleRect)
        guard col >= 0, visible.length > 0, visible.location + visible.length <= rows.count else { return }
        tableView.reloadData(forRowIndexes: IndexSet(integersIn: visible.location..<(visible.location + visible.length)), columnIndexes: IndexSet(integer: col))
    }

    private func reloadDuplicateColumns() {
        let cols = IndexSet([tableView.column(withIdentifier: NSUserInterfaceItemIdentifier("dupcount")), tableView.column(withIdentifier: NSUserInterfaceItemIdentifier("dupsize"))].filter { $0 >= 0 })
        let visible = tableView.rows(in: tableView.visibleRect)
        if visible.length > 0 && visible.location + visible.length <= rows.count {
            tableView.reloadData(forRowIndexes: IndexSet(integersIn: visible.location..<(visible.location + visible.length)), columnIndexes: cols)
        } else {
            tableView.reloadData()
        }
    }

    private func showBusySoon() {
        busyTimer?.invalidate()
        busyTimer = Timer.scheduledTimer(withTimeInterval: 0.15, repeats: false) { [weak self] _ in
            guard let self = self, self.currentJob != nil else { return }
            self.busyBox.isHidden = false
            self.statusText = "(Building list…)"
            (self.view.window?.windowController as? MainWindowController)?.updateStatusBar()
        }
    }

    private func hideBusy() {
        busyTimer?.invalidate(); busyTimer = nil
        busyBox.isHidden = true
    }

    /// Cancels the running build and waits briefly for it, so the tree can be mutated safely afterwards.
    private func waitForBuild() {
        guard let job = currentJob else { return }
        job.cancel.cancel()
        _ = job.done.wait(timeout: .now() + 2)
        currentJob = nil
        hideBusy()
    }

    // MARK: - Controls

    private func syncFromModelFilter() {
        // The File Types panel "Select" puts "*.ext" into the global include filter; mirror it in the search box.
        let inc = model.filter.include.trimmingCharacters(in: .whitespaces)
        if !inc.isEmpty && searchField.stringValue.trimmingCharacters(in: .whitespaces) != inc {
            searchField.stringValue = inc
            rememberSearch(inc)
        }
        rebuildIfVisible()
    }

    @objc private func matchModeChanged(_ sender: Any?) {
        matchNameRadio.state = (sender as AnyObject) === matchNameRadio ? .on : .off
        matchPathRadio.state = (sender as AnyObject) === matchPathRadio ? .on : .off
        saveSettings()
        rebuildIfVisible()
    }

    @objc private func settingsChanged(_ sender: Any?) {
        saveSettings()
        rebuildIfVisible()
    }

    @objc private func searchChanged(_ sender: Any?) {
        typingTimer?.invalidate(); typingTimer = nil
        rememberSearch(searchField.stringValue)
        rebuildIfVisible()
    }

    @objc private func clearSearch(_ sender: Any?) {
        typingTimer?.invalidate(); typingTimer = nil
        searchField.stringValue = ""
        rebuildIfVisible()
        view.window?.makeFirstResponder(searchField)
    }

    func controlTextDidChange(_ obj: Notification) {
        // live filtering while typing, debounced; the previous evaluation is cancelled
        typingTimer?.invalidate()
        typingTimer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: false) { [weak self] _ in self?.rebuildIfVisible() }
    }

    func comboBoxSelectionDidChange(_ notification: Notification) {
        DispatchQueue.main.async { [weak self] in self?.rebuildIfVisible() }
    }

    // MARK: - Table data source / delegate

    func numberOfRows(in tableView: NSTableView) -> Int { rows.count }

    func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
        let v = (tableView.makeView(withIdentifier: NSUserInterfaceItemIdentifier("row"), owner: nil) as? FileRowView) ?? FileRowView()
        v.identifier = NSUserInterfaceItemIdentifier("row")
        v.sortedColumn = sortKey == "percent" ? "allocated" : sortKey
        return v
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard let col = tableColumn, row < rows.count else { return nil }
        let n = rows[row]
        if n.isUnreadable, let cell = GridTextCell.unreadable(in: tableView, column: col) { return cell }
        switch col.identifier.rawValue {
        case "name":
            let cell = (tableView.makeView(withIdentifier: col.identifier, owner: nil) as? GridIconTextCell) ?? GridIconTextCell(frame: .zero)
            cell.identifier = col.identifier
            cell.leadingConstraint.constant = 24
            cell.icon.image = IconCache.icon(for: n)
            cell.label.font = Theme.font
            cell.setText(n.name, mark: n.flags)
            return cell
        case "percent":
            let cell = (tableView.makeView(withIdentifier: col.identifier, owner: nil) as? PercentBarCell) ?? PercentBarCell(frame: .zero)
            cell.identifier = col.identifier
            let p = n.percentOfDrive
            cell.percent = p
            cell.text = Format.percent(p)
            return cell
        default:
            let cell = (tableView.makeView(withIdentifier: col.identifier, owner: nil) as? GridTextCell) ?? GridTextCell(frame: .zero)
            cell.identifier = col.identifier
            cell.label.font = Theme.font
            let d = dupCount(forRow: row)
            switch col.identifier.rawValue {
            case "path": cell.label.alignment = .left; cell.label.stringValue = n.displayPath
            case "size": cell.label.alignment = .right; cell.label.stringValue = Format.size(n.size)
            case "allocated": cell.label.alignment = .right; cell.label.stringValue = Format.size(n.allocated)
            case "modified": cell.label.alignment = .left; cell.label.stringValue = Format.date(n.modified)
            case "attributes": cell.label.alignment = .left; cell.label.stringValue = n.flags.attributeString
            case "dupcount": cell.label.alignment = .right; cell.label.stringValue = d > 1 ? Format.count(d) : ""
            case "dupsize": cell.label.alignment = .right; cell.label.stringValue = d > 1 ? Format.size(Int64(d) * n.allocated) : ""
            default: cell.label.stringValue = ""
            }
            return cell
        }
    }

    private func dupCount(forRow row: Int) -> Int {
        guard let d = dups, row < rowIndices.count, rows[row].kind == .file else { return 0 }
        return d.count(at: Int(rowIndices[row]))
    }

    func tableView(_ tableView: NSTableView, sortDescriptorsDidChange oldDescriptors: [NSSortDescriptor]) {
        guard let d = tableView.sortDescriptors.first, let k = d.key else { return }
        sortKey = k; sortAscending = d.ascending
        tableView.enumerateAvailableRowViews { rv, _ in (rv as? FileRowView)?.sortedColumn = k == "percent" ? "allocated" : k; rv.needsDisplay = true }
        tableView.headerView?.needsDisplay = true
        rebuildIfVisible()
    }

    func tableViewColumnDidResize(_ notification: Notification) {
        tableView.enumerateAvailableRowViews { rv, _ in rv.needsDisplay = true }
    }
    func tableViewColumnDidMove(_ notification: Notification) {
        tableView.enumerateAvailableRowViews { rv, _ in rv.needsDisplay = true }
    }

    func tableView(_ tableView: NSTableView, pasteboardWriterForRow row: Int) -> NSPasteboardWriting? {
        guard row < rows.count, !rows[row].isSynthetic else { return nil }
        return URL(fileURLWithPath: rows[row].path) as NSURL
    }

    func tableView(_ tableView: NSTableView, toolTipFor cell: NSCell, rect: NSRectPointer, tableColumn: NSTableColumn?, row: Int, mouseLocation: NSPoint) -> String {
        row < rows.count ? rows[row].path : ""
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        let sel = selectedNodes
        guard let first = sel.first else { return }
        if sel.count == 1 {
            if model.selectedNode !== first || model.selectedNodes.count != 1 { model.select(first, source: self) }
        } else {
            model.select(sel, source: self)
        }
    }

    private func syncSelectionFromModel() {
        guard model.selectionSource !== self, let n = model.selectedNode, model.activeTab == .fileView else { return }
        guard rows.count <= 2_000_000 else { return }
        if let i = rows.firstIndex(where: { $0 === n }) {
            tableView.selectRowIndexes(IndexSet(integer: i), byExtendingSelection: false)
            tableView.scrollRowToVisible(i)
        }
    }

    var selectedNodes: [FSNode] { tableView.selectedRowIndexes.compactMap { $0 < rows.count ? rows[$0] : nil } }
    private var clickedOrSelectedNodes: [FSNode] {
        let c = tableView.clickedRow
        if c >= 0 && c < rows.count && !tableView.selectedRowIndexes.contains(c) { return [rows[c]] }
        return selectedNodes
    }

    @objc private func doubleClicked(_ sender: Any?) {
        guard tableView.clickedRow >= 0, let n = clickedOrSelectedNodes.first else { return }
        if model.options.openFileOnDoubleClick { FileActions.open(n) }
    }

    func openSelection() {
        guard let n = selectedNodes.first else { return }
        FileActions.open(n)
    }

    // MARK: - Context menu

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let nodes = clickedOrSelectedNodes
        guard !nodes.isEmpty else { return }
        let built = FileActions.contextMenu(for: nodes, target: self, treemapZoom: false)
        for item in built.items { built.removeItem(item); menu.addItem(item) }
        // WizTree's file view has no expand/collapse
        for item in menu.items where item.action == #selector(NodeActionResponder.wtExpandAll(_:)) || item.action == #selector(NodeActionResponder.wtCollapseAll(_:)) {
            menu.removeItem(item)
        }
        // drop a separator that may now be doubled / leading
        var i = 0
        while i < menu.items.count {
            let it = menu.items[i]
            if it.isSeparatorItem && (i == 0 || i == menu.items.count - 1 || menu.items[i - 1].isSeparatorItem) { menu.removeItem(at: i) } else { i += 1 }
        }
        let show = NSMenuItem(title: "Show in Tree View", action: #selector(showInTreeView(_:)), keyEquivalent: "")
        show.target = self
        menu.insertItem(show, at: 0)
        menu.insertItem(.separator(), at: 1)
    }

    @objc private func showInTreeView(_ sender: Any?) {
        guard let n = clickedOrSelectedNodes.first else { return }
        model.select(n, source: nil)
        model.activeTab = .treeView
    }

    // MARK: - NodeActionResponder

    @objc func wtOpen(_ sender: Any?) { clickedOrSelectedNodes.forEach { FileActions.open($0) } }
    @objc func wtReveal(_ sender: Any?) { if let n = clickedOrSelectedNodes.first { FileActions.revealInFinder(n) } }
    @objc func wtTerminal(_ sender: Any?) { if let n = clickedOrSelectedNodes.first { FileActions.openTerminal(n) } }
    @objc func wtZoomIn(_ sender: Any?) { if let n = clickedOrSelectedNodes.first { model.zoomTreemap(to: n.isDirectory ? n : n.parent) } }
    @objc func wtZoomOut(_ sender: Any?) { if let z = model.treemapZoomRoot { model.zoomTreemap(to: z.parent) } }
    @objc func wtCopy(_ sender: Any?) { FileActions.copyFiles(clickedOrSelectedNodes) }
    @objc func wtCopyPath(_ sender: Any?) { FileActions.copyPath(clickedOrSelectedNodes) }
    @objc func wtCopyName(_ sender: Any?) { FileActions.copyName(clickedOrSelectedNodes) }
    @objc func wtCopyListing(_ sender: Any?) { if let n = clickedOrSelectedNodes.first { FileActions.copyListing(n) } }
    @objc func wtRename(_ sender: Any?) {
        guard model.options.enableRename, let n = clickedOrSelectedNodes.first, let w = view.window else { NSSound.beep(); return }
        let alert = NSAlert()
        alert.messageText = "Rename \"\(n.name)\""
        alert.addButton(withTitle: "Rename"); alert.addButton(withTitle: "Cancel")
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 300, height: 24))
        field.stringValue = n.name
        alert.accessoryView = field
        alert.window.initialFirstResponder = field
        alert.beginSheetModal(for: w) { [weak self] resp in
            guard resp == .alertFirstButtonReturn else { return }
            self?.waitForBuild()
            FileActions.rename(n, to: field.stringValue, window: w)
        }
    }
    @objc func wtDelete(_ sender: Any?) {
        let nodes = clickedOrSelectedNodes.filter { !$0.isSynthetic && !$0.isRoot }
        guard !nodes.isEmpty else { NSSound.beep(); return }
        waitForBuild()
        FileActions.moveToTrash(nodes, window: view.window)
    }
    @objc func wtExpandAll(_ sender: Any?) { }
    @objc func wtCollapseAll(_ sender: Any?) { }
    @objc func wtProperties(_ sender: Any?) { if let n = clickedOrSelectedNodes.first { FileActions.showProperties(n, window: view.window) } }

    // MARK: - Debug hooks (screenshot automation)

    /// Environment variables applied once after the first scan:
    ///   MACTREE_TAB=fileview  MACTREE_SEARCH="*.dylib >10m"  MACTREE_DUPONLY=1  MACTREE_FOLDERS=1
    ///   MACTREE_MAXFILES=100|1000|10000|100000|ALL  MACTREE_MATCHPATH=1  MACTREE_DUPMODE=0-3  MACTREE_SORT=key[:asc]
    ///   MACTREE_FILTER="*.dylib" (global include filter)  MACTREE_EXCLUDE=…  MACTREE_TAB=fileview|treeview
    private func applyDebugHooks() {
        guard !debugHooksApplied else { return }
        debugHooksApplied = true
        let env = ProcessInfo.processInfo.environment
        if let s = env["MACTREE_SEARCH"] { searchField.stringValue = s; rememberSearch(s) }
        if env["MACTREE_DUPONLY"] == "1" { dupOnlyCheck.state = .on }
        if env["MACTREE_FOLDERS"] == "1" { foldersCheck.state = .on }
        if env["MACTREE_MATCHPATH"] == "1" { matchPathRadio.state = .on; matchNameRadio.state = .off }
        if let m = env["MACTREE_MAXFILES"], let i = ["100", "1000", "10000", "100000", "ALL"].firstIndex(of: m) { maxFilesPopup.selectItem(at: i) }
        if let m = env["MACTREE_DUPMODE"], let i = Int(m), i >= 0, i < 4 { dupPopup.selectItem(at: i) }
        if let s = env["MACTREE_SORT"] {
            let parts = s.split(separator: ":")
            let key = String(parts[0])
            let asc = parts.count > 1 && parts[1] == "asc"
            tableView.sortDescriptors = [NSSortDescriptor(key: key, ascending: asc)]
        }
        if let f = env["MACTREE_FILTER"] {
            model.filterBarVisible = true
            model.filter = FilterSpec(include: f, exclude: env["MACTREE_EXCLUDE"] ?? "", matchEntirePath: env["MACTREE_MATCHPATH"] == "1")
        }
        switch env["MACTREE_TAB"]?.lowercased() {
        case "fileview": model.activeTab = .fileView
        case "treeview": model.activeTab = .treeView
        default: break
        }
    }
}
