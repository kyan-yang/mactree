import AppKit

/// "Tree View" tab: hierarchical grid with the WizTree columns
/// Folder | % of Parent | Size | Allocated | Items | Files | Folders | Modified | Attributes.
///
/// The grid is a view-based `NSOutlineView` (`ClassicOutlineView`) drawn like the classic Windows tree control:
/// dotted connector lines and small square [+]/[-] expander boxes instead of disclosure triangles.
final class TreeViewController: NSViewController, NSOutlineViewDataSource, NSOutlineViewDelegate, NodeActionResponder, NSMenuDelegate, NSTextFieldDelegate {
    let model = AppModel.shared
    let outlineView = ClassicOutlineView()
    private let scrollView = NSScrollView()
    private var observers: [NSObjectProtocol] = []
    /// Sorted children cache (per parent) for the current sort descriptor.
    private var childrenCache: [ObjectIdentifier: [FSNode]] = [:]
    private var sortColumn = "allocated"
    private var sortAscending = false
    private var lastChildSelection: [ObjectIdentifier: FSNode] = [:]
    private var suppressSelectionNotification = false
    /// Node whose name is being edited inline (F2 / Rename…).
    private var renamingNode: FSNode?
    private var renameCancelled = false
    /// Placeholder returned by the data source if it is ever asked for a child that no longer exists
    /// (never expandable, never shown for long — only prevents a crash on stale state).
    private static let placeholderNode = FSNode(name: "", parent: nil, kind: .other)

    enum ColumnID: String {
        case name = "name", percent = "percent", size = "size", allocated = "allocated", items = "items"
        case files = "files", folders = "folders", modified = "modified", attributes = "attributes"
    }

    init() {
        super.init(nibName: nil, bundle: nil)
    }
    required init?(coder: NSCoder) { fatalError() }
    deinit { observers.forEach { NotificationCenter.default.removeObserver($0) } }

    override func loadView() {
        let columns: [(ColumnID, String, CGFloat, NSTextAlignment)] = [
            (.name, "Folder", 224, .left), (.percent, "% of Parent", 76, .right), (.size, "Size", 78, .right),
            (.allocated, "Allocated", 82, .right), (.items, "Items", 76, .right), (.files, "Files", 76, .right),
            (.folders, "Folders", 68, .right), (.modified, "Modified", 152, .left), (.attributes, "Attributes", 68, .left),
        ]
        for (id, title, width, align) in columns {
            let col = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(id.rawValue))
            col.title = title
            col.width = width
            col.minWidth = 40
            col.headerCell.alignment = align
            col.sortDescriptorPrototype = NSSortDescriptor(key: id.rawValue, ascending: id == .name || id == .attributes)
            outlineView.addTableColumn(col)
        }
        outlineView.outlineTableColumn = outlineView.tableColumns[0]
        outlineView.dataSource = self
        outlineView.delegate = self
        outlineView.autoresizesOutlineColumn = false
        outlineView.indentationPerLevel = ClassicOutlineView.indent
        outlineView.indentationMarkerFollowsCell = true
        outlineView.headerView = NSTableHeaderView(frame: NSRect(x: 0, y: 0, width: 0, height: Theme.rowHeight + 1))
        outlineView.applyMacTreeStyle()
        installHeaderCells()
        outlineView.columnAutoresizingStyle = .noColumnAutoresizing
        outlineView.target = self
        outlineView.doubleAction = #selector(doubleClicked(_:))
        outlineView.menu = NSMenu()
        outlineView.menu?.delegate = self
        outlineView.autosaveTableColumns = true
        outlineView.autosaveName = "MacTreeTreeView"
        outlineView.autosaveExpandedItems = false
        // column widths/order are remembered, the sort always starts as Allocated ▼ (WizTree default);
        // set after the autosave restore so a persisted sort cannot override it
        sortColumn = "allocated"; sortAscending = false
        outlineView.sortDescriptors = [NSSortDescriptor(key: "allocated", ascending: false)]
        outlineView.focusRingType = .none
        outlineView.setDraggingSourceOperationMask([.copy, .move], forLocal: false)

        scrollView.documentView = outlineView
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = true
        scrollView.autohidesScrollers = false
        scrollView.borderType = .noBorder
        scrollView.backgroundColor = Theme.gridBackground
        scrollView.drawsBackground = true
        view = scrollView
        observe()
    }

    /// Replaces the header cells with ours (sorted-column highlight + ▼/▲ indicator).
    private func installHeaderCells() {
        for col in outlineView.tableColumns {
            let cell = TreeHeaderCell(textCell: col.title)
            cell.alignment = col.headerCell.alignment
            cell.columnKey = col.identifier.rawValue
            col.headerCell = cell
        }
        outlineView.headerView?.needsDisplay = true
    }

    private func observe() {
        let nc = NotificationCenter.default
        observers.append(nc.addObserver(forName: .scanDidStart, object: nil, queue: .main) { [weak self] _ in
            self?.lastChildSelection.removeAll()
            self?.cancelInlineRename()
            self?.reload(expandRoot: false)
        })
        observers.append(nc.addObserver(forName: .scanDidFinish, object: nil, queue: .main) { [weak self] _ in
            self?.lastChildSelection.removeAll()
            self?.reload(expandRoot: true)
        })
        observers.append(nc.addObserver(forName: .treeDidChange, object: nil, queue: .main) { [weak self] _ in self?.reload(expandRoot: false) })
        observers.append(nc.addObserver(forName: .selectionDidChange, object: nil, queue: .main) { [weak self] _ in self?.syncSelectionFromModel() })
        observers.append(nc.addObserver(forName: .filterDidChange, object: nil, queue: .main) { [weak self] _ in self?.reload(expandRoot: false) })
        observers.append(nc.addObserver(forName: .changeMarksDidChange, object: nil, queue: .main) { [weak self] _ in self?.reloadVisibleNames() })
    }

    /// Redraws the name column of the visible rows (change marks appeared or disappeared); rows scrolled into
    /// view later read the marks when their cells are made.
    private func reloadVisibleNames() {
        let visible = outlineView.rows(in: outlineView.visibleRect)
        let col = outlineView.column(withIdentifier: NSUserInterfaceItemIdentifier(ColumnID.name.rawValue))
        guard visible.length > 0, col >= 0 else { return }
        outlineView.reloadData(forRowIndexes: IndexSet(integersIn: visible.location..<(visible.location + visible.length)), columnIndexes: IndexSet(integer: col))
    }

    // MARK: - Data

    private var groupMinSize: Int { model.options.fileGroupMinSize }

    /// Children of `node` as displayed (file group / free space inserted, filter applied, sorted).
    /// Cached per parent for the lifetime of the current sort / reload.
    private var lastParent: FSNode?
    private var lastKids: [FSNode] = []

    private func children(of node: FSNode) -> [FSNode] {
        // NSOutlineView asks for every child of the same parent in a row while expanding: skip the dictionary
        if node === lastParent { return lastKids }
        let key = ObjectIdentifier(node)
        if let c = childrenCache[key] { lastParent = node; lastKids = c; return c }
        var kids = node.displayChildren(groupMinSize: groupMinSize)   // already sorted by allocated desc
        let filterActive = model.filter.isActive
        if filterActive, let f = FilterEngine.current {
            kids = kids.filter { f.matchesSubtree($0) }
        }
        let free: FSNode? = (node.isRoot && node === model.root && !filterActive && model.showsFreeSpaceOnTree) ? model.freeSpaceNode : nil
        let sortedAlready = (sortColumn == "allocated" || sortColumn == "percent") && !sortAscending
        if sortedAlready {
            // children arrays come pre-sorted by allocated desc: only the free-space row has to be placed
            if let free = free {
                let idx = kids.firstIndex(where: { $0.allocated < free.allocated }) ?? kids.count
                kids.insert(free, at: idx)
            }
        } else {
            if let free = free { kids.append(free) }
            sort(&kids)
        }
        childrenCache[key] = kids
        lastParent = node; lastKids = kids
        return kids
    }

    private func invalidateChildren() {
        childrenCache.removeAll()
        lastParent = nil
        lastKids = []
    }

    /// Natural-order, case-insensitive name comparison on the raw UTF-8 bytes (no String allocation):
    /// digit runs compare numerically like Finder / `localizedStandardCompare`. Non-ASCII names fall back
    /// to `localizedStandardCompare`. Returns <0, 0, >0.
    static func compareNames(_ a: FSNode, _ b: FSNode) -> Int {
        let ab = a.nameBytes, bb = b.nameBytes
        var i = 0, j = 0
        let na = ab.count, nb = bb.count
        var caseTie = 0
        while i < na && j < nb {
            var ca = ab[i], cb = bb[j]
            if ca >= 0x80 || cb >= 0x80 {
                let r = a.name.localizedStandardCompare(b.name)
                return r == .orderedAscending ? -1 : (r == .orderedSame ? 0 : 1)
            }
            let da = ca >= 0x30 && ca <= 0x39, db = cb >= 0x30 && cb <= 0x39
            if da && db {
                // compare digit runs numerically (skip leading zeros, longer run wins, then lexical)
                var si = i, sj = j
                while si < na && ab[si] == 0x30 { si += 1 }
                while sj < nb && bb[sj] == 0x30 { sj += 1 }
                var ei = si, ej = sj
                while ei < na && ab[ei] >= 0x30 && ab[ei] <= 0x39 { ei += 1 }
                while ej < nb && bb[ej] >= 0x30 && bb[ej] <= 0x39 { ej += 1 }
                let la = ei - si, lb = ej - sj
                if la != lb { return la < lb ? -1 : 1 }
                var k = 0
                while k < la {
                    if ab[si + k] != bb[sj + k] { return ab[si + k] < bb[sj + k] ? -1 : 1 }
                    k += 1
                }
                if caseTie == 0 { caseTie = (si - i) - (sj - j) }  // more leading zeros sorts later
                i = ei; j = ej
                continue
            }
            if ca != cb {
                let la = ca >= 0x41 && ca <= 0x5A ? ca | 0x20 : ca
                let lb = cb >= 0x41 && cb <= 0x5A ? cb | 0x20 : cb
                if la != lb { return la < lb ? -1 : 1 }
                if caseTie == 0 { caseTie = ca < cb ? 1 : -1 }   // lowercase first, only as a last resort
            }
            ca = 0; cb = 0
            i += 1; j += 1
        }
        if i < na { return 1 }
        if j < nb { return -1 }
        return caseTie
    }

    private func sort(_ kids: inout [FSNode]) {
        let asc = sortAscending
        @inline(__always) func tie(_ a: FSNode, _ b: FSNode) -> Bool {
            if a.allocated != b.allocated { return a.allocated > b.allocated }
            return TreeViewController.compareNames(a, b) < 0
        }
        @inline(__always) func cmp<T: Comparable>(_ a: T, _ b: T, _ na: FSNode, _ nb: FSNode) -> Bool {
            if a == b { return tie(na, nb) }
            return asc ? a < b : a > b
        }
        switch sortColumn {
        case "name":
            kids.sort { a, b in
                // free space always last
                if (a.kind == .freeSpace) != (b.kind == .freeSpace) { return b.kind == .freeSpace }
                let r = TreeViewController.compareNames(a, b)
                if r == 0 { return tie(a, b) }
                return asc ? r < 0 : r > 0
            }
        case "size": kids.sort { cmp($0.size, $1.size, $0, $1) }
        case "items": kids.sort { cmp($0.itemCount, $1.itemCount, $0, $1) }
        case "files": kids.sort { cmp($0.fileCount, $1.fileCount, $0, $1) }
        case "folders": kids.sort { cmp($0.folderCount, $1.folderCount, $0, $1) }
        case "modified": kids.sort { cmp($0.modified, $1.modified, $0, $1) }
        case "attributes": kids.sort { cmp($0.flags.attributeString, $1.flags.attributeString, $0, $1) }
        case "percent", "allocated":
            kids.sort { a, b in
                if a.allocated == b.allocated { return TreeViewController.compareNames(a, b) < 0 }
                return asc ? a.allocated < b.allocated : a.allocated > b.allocated
            }
        default: break
        }
    }

    /// Rebuilds the outline from the model. Expansion state of nodes that still exist is preserved by
    /// NSOutlineView (items are compared by identity); after a rescan every node is new, so nothing is kept.
    func reload(expandRoot: Bool) {
        cancelInlineRename()
        invalidateChildren()
        let selected = model.selectedNode
        suppressSelectionNotification = true
        outlineView.reloadData()
        suppressSelectionNotification = false
        if expandRoot, let root = model.root {
            outlineView.expandItem(root)
            outlineView.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
            outlineView.scrollRowToVisible(0)
        } else if let sel = selected {
            reveal(sel, select: true)
        }
    }

    func optionsChanged() {
        cancelInlineRename()
        outlineView.applyMacTreeStyle()
        outlineView.rowHeight = Theme.rowHeight
        if let header = outlineView.headerView, abs(header.frame.height - (Theme.rowHeight + 1)) > 0.5 {
            outlineView.headerView = NSTableHeaderView(frame: NSRect(x: 0, y: 0, width: 0, height: Theme.rowHeight + 1))
        }
        installHeaderCells()
        if let col = outlineView.tableColumn(withIdentifier: NSUserInterfaceItemIdentifier("allocated")) {
            col.isHidden = !model.options.showAllocatedColumn
        }
        invalidateChildren()
        outlineView.reloadData()
        scrollView.tile()
        if let sel = model.selectedNode { reveal(sel, select: true) }
    }

    // MARK: - NSOutlineViewDataSource

    func outlineView(_ outlineView: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int {
        guard model.root != nil else { return 0 }
        guard let node = item as? FSNode else { return 1 }
        return node.isDirectory ? children(of: node).count : 0
    }

    func outlineView(_ outlineView: NSOutlineView, child index: Int, ofItem item: Any?) -> Any {
        guard let node = item as? FSNode else { return model.root ?? TreeViewController.placeholderNode }
        let kids = children(of: node)
        return index >= 0 && index < kids.count ? kids[index] : TreeViewController.placeholderNode
    }

    func outlineView(_ outlineView: NSOutlineView, isItemExpandable item: Any) -> Bool {
        guard let node = item as? FSNode else { return false }
        // kind check first: plain files (the bulk of a big folder) are answered without touching `children`
        return node.kind != .file && node.isDirectory && !node.children.isEmpty
    }

    func outlineView(_ outlineView: NSOutlineView, sortDescriptorsDidChange oldDescriptors: [NSSortDescriptor]) {
        guard let d = outlineView.sortDescriptors.first, let key = d.key else { return }
        sortColumn = key
        sortAscending = d.ascending
        invalidateChildren()
        let sel = model.selectedNode
        outlineView.reloadData()
        outlineView.headerView?.needsDisplay = true
        if let s = sel { reveal(s, select: true) }
    }

    func outlineView(_ outlineView: NSOutlineView, pasteboardWriterForItem item: Any) -> NSPasteboardWriting? {
        guard let node = item as? FSNode, !node.isSynthetic, node !== TreeViewController.placeholderNode else { return nil }
        return URL(fileURLWithPath: node.path) as NSURL
    }

    // MARK: - NSOutlineViewDelegate

    func outlineView(_ outlineView: NSOutlineView, rowViewForItem item: Any) -> NSTableRowView? {
        TreeRowView()
    }

    func outlineView(_ outlineView: NSOutlineView, viewFor tableColumn: NSTableColumn?, item: Any) -> NSView? {
        guard let node = item as? FSNode, let col = tableColumn, let id = ColumnID(rawValue: col.identifier.rawValue) else { return nil }
        switch id {
        case .name:
            let cell = (outlineView.makeView(withIdentifier: col.identifier, owner: nil) as? GridIconTextCell) ?? GridIconTextCell(frame: .zero)
            cell.identifier = col.identifier
            let icon = TreeIcons.icon(for: node)
            cell.icon.image = icon
            // synthetic rows ("[n Files in …]", "<Free Space>") have no icon: text starts where the icon would be
            cell.leadingConstraint.constant = icon == nil ? -18 : 2
            cell.label.usesSingleLineMode = true
            cell.label.font = Theme.font
            cell.setText(TreeViewController.singleLine(model.displayName(for: node)), mark: node.isSynthetic ? [] : node.flags)
            resetLabelEditing(cell.label)
            return cell
        case .percent where !node.flags.contains(.accessDenied):
            let cell = (outlineView.makeView(withIdentifier: col.identifier, owner: nil) as? PercentBarCell) ?? PercentBarCell(frame: .zero)
            cell.identifier = col.identifier
            let p = node.percentOfParent
            cell.percent = p
            cell.text = Format.percent(p)
            return cell
        default:
            let reuseID = id == .percent ? NSUserInterfaceItemIdentifier("unreadable") : col.identifier
            let cell = (outlineView.makeView(withIdentifier: reuseID, owner: nil) as? GridTextCell) ?? GridTextCell(frame: .zero)
            cell.identifier = reuseID
            cell.label.font = Theme.font
            cell.label.alignment = id == .percent ? .center : col.headerCell.alignment
            cell.label.stringValue = text(for: node, column: id)
            return cell
        }
    }

    /// Names may contain control characters (e.g. Adobe's "Icon\r" files): show them on one line like Finder.
    static func singleLine(_ name: String) -> String {
        guard name.unicodeScalars.contains(where: { $0.value < 0x20 }) else { return name }
        return String(String.UnicodeScalarView(name.unicodeScalars.filter { $0.value >= 0x20 }))
    }

    private func text(for node: FSNode, column: ColumnID) -> String {
        if node.flags.contains(.accessDenied) {
            switch column {
            case .percent: return "Unreadable"
            case .size, .allocated, .items, .files, .folders: return "—"
            default: break
            }
        }
        switch column {
        case .size: return Format.size(node.size)
        case .allocated:
            let s = Format.size(node.allocated)
            return node.flags.contains(.hardLink) && node.allocated == 0 ? "(0)" : s
        case .items: return node.isDirectory ? Format.count(node.itemCount) : ""
        case .files: return node.isDirectory ? Format.count(node.fileCount) : ""
        case .folders: return node.kind == .directory ? Format.count(node.folderCount) : ""
        case .modified:
            if node.kind == .freeSpace { return "" }
            if node.kind == .directory && !model.options.showMaxModifiedDate && !node.isRoot { return Format.date(node.ownModified) }
            return Format.date(node.modified)
        case .attributes: return node.flags.attributeString
        default: return ""
        }
    }

    func outlineViewSelectionDidChange(_ notification: Notification) {
        guard !suppressSelectionNotification else { return }
        let row = outlineView.selectedRow
        guard row >= 0, let node = outlineView.item(atRow: row) as? FSNode else { return }
        if let p = node.parent { lastChildSelection[ObjectIdentifier(p)] = node }
        let nodes = selectedNodes
        if nodes.count > 1 {
            // keep the clicked/anchor row first so it stays the "primary" selection
            var ordered = nodes
            if let i = ordered.firstIndex(where: { $0 === node }) { ordered.swapAt(0, i) }
            model.select(ordered, source: self)
        } else if model.selectedNode !== node || model.selectedNodes.count != 1 {
            model.select(node, source: self)
        }
    }

    func outlineViewItemDidExpand(_ notification: Notification) { redrawExpander(notification) }
    func outlineViewItemDidCollapse(_ notification: Notification) { redrawExpander(notification) }

    private func redrawExpander(_ notification: Notification) {
        guard let item = notification.userInfo?["NSObject"] else { return }
        let row = outlineView.row(forItem: item)
        if row >= 0, let rv = outlineView.rowView(atRow: row, makeIfNecessary: false) { rv.needsDisplay = true }
        // rows below may have shifted: connector lines of every visible row are cheap to repaint
        outlineView.enumerateAvailableRowViews { rv, _ in rv.needsDisplay = true }
    }

    private func syncSelectionFromModel() {
        guard model.selectionSource !== self, let node = model.selectedNode else { return }
        reveal(node, select: true)
    }

    /// Expands ancestors so that `node` is visible, optionally selecting it.
    func reveal(_ node: FSNode, select: Bool) {
        guard model.root != nil else { return }
        var chain = node.ancestors
        // a file inside a file group is displayed under the group node
        if let p = node.parent, p.kind == .directory, node.kind != .directory, node.kind != .freeSpace, groupMinSize > 0 {
            let kids = children(of: p)
            if let group = kids.first(where: { $0.kind == .fileGroup }) { chain.append(group) }
        }
        for a in chain { if !outlineView.isItemExpanded(a) { outlineView.expandItem(a) } }
        let row = outlineView.row(forItem: node)
        guard row >= 0 else { return }
        if select {
            suppressSelectionNotification = true
            outlineView.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
            suppressSelectionNotification = false
        }
        outlineView.scrollRowToVisible(row)
    }

    // MARK: - Selection helpers

    var selectedNodes: [FSNode] {
        outlineView.selectedRowIndexes.compactMap { outlineView.item(atRow: $0) as? FSNode }
    }

    private var clickedOrSelectedNodes: [FSNode] {
        let clicked = outlineView.clickedRow
        if clicked >= 0 && !outlineView.selectedRowIndexes.contains(clicked), let n = outlineView.item(atRow: clicked) as? FSNode { return [n] }
        return selectedNodes
    }

    func selectParent() {
        guard let n = model.selectedNode, let p = n.parent else { return }
        var target = p
        if target.isSynthetic, let pp = target.parent { target = pp }
        reveal(target, select: true)
        model.select(target, source: nil)
    }

    func reselectChild() {
        guard let n = model.selectedNode, n.isDirectory else { return }
        let remembered = lastChildSelection[ObjectIdentifier(n)]
        let candidate = remembered.flatMap { c -> FSNode? in
            // the remembered child may sit inside a file group: reveal handles that
            c.parent === n ? c : nil
        } ?? children(of: n).first
        if let c = candidate {
            if !outlineView.isItemExpanded(n) { outlineView.expandItem(n) }
            reveal(c, select: true)
            model.select(c, source: nil)
        }
    }

    func resetExpansion() {
        guard let root = model.root else { return }
        outlineView.collapseItem(root, collapseChildren: true)
        outlineView.expandItem(root)
        outlineView.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
        outlineView.scrollRowToVisible(0)
    }

    @objc private func doubleClicked(_ sender: Any?) {
        let row = outlineView.clickedRow
        guard row >= 0, let node = outlineView.item(atRow: row) as? FSNode else { return }
        if node.isDirectory {
            if outlineView.isItemExpanded(node) { outlineView.collapseItem(node) } else { outlineView.expandItem(node) }
        } else if model.options.openFileOnDoubleClick && !node.isSynthetic {
            FileActions.open(node)
        }
    }

    // MARK: - Font size (Ctrl + mouse wheel, like WizTree)

    func changeFontSize(by delta: CGFloat) {
        var o = model.options
        let newSize = max(9, min(24, o.fontSize + delta))
        guard newSize != o.fontSize else { return }
        o.fontSize = newSize
        model.options = o
    }

    // MARK: - Inline rename (F2)

    private func resetLabelEditing(_ label: NSTextField) {
        guard label.isEditable else { return }
        label.isEditable = false
        label.isSelectable = false
        label.drawsBackground = false
        label.isBezeled = false
        label.delegate = nil
    }

    /// Starts editing the name of `node` in place. Falls back to a sheet if the row is not visible.
    private func beginInlineRename(_ node: FSNode) {
        cancelInlineRename()
        reveal(node, select: true)
        let row = outlineView.row(forItem: node)
        let col = outlineView.column(withIdentifier: NSUserInterfaceItemIdentifier(ColumnID.name.rawValue))
        guard row >= 0, col >= 0, let cell = outlineView.view(atColumn: col, row: row, makeIfNecessary: true) as? GridIconTextCell else {
            renameWithSheet(node)
            return
        }
        renamingNode = node
        renameCancelled = false
        let label = cell.label
        label.stringValue = node.name
        label.isEditable = true
        label.isSelectable = true
        label.isBezeled = false
        label.drawsBackground = true
        label.backgroundColor = Theme.controlBackground
        label.textColor = Theme.text
        label.focusRingType = .none
        label.delegate = self
        outlineView.editColumn(col, row: row, with: nil, select: true)
        // select the name without the extension (Finder behaviour)
        if let editor = label.currentEditor(), node.kind != .directory {
            let ext = node.fileExtension
            if !ext.isEmpty, node.name.utf16.count > ext.utf16.count {
                editor.selectedRange = NSRange(location: 0, length: node.name.utf16.count - ext.utf16.count)
            }
        }
    }

    private func cancelInlineRename() {
        guard renamingNode != nil else { return }
        renameCancelled = true
        if let editor = view.window?.fieldEditor(false, for: nil), let field = editor.delegate as? NSTextField, field.delegate === self {
            field.abortEditing()
            resetLabelEditing(field)
        }
        renamingNode = nil
    }

    func controlTextDidEndEditing(_ obj: Notification) {
        guard let field = obj.object as? NSTextField, let node = renamingNode else { return }
        let newName = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let cancelled = renameCancelled
        renamingNode = nil
        renameCancelled = false
        resetLabelEditing(field)
        field.textColor = Theme.gridText
        field.stringValue = model.displayName(for: node)
        view.window?.makeFirstResponder(outlineView)
        guard !cancelled, !newName.isEmpty, newName != node.name else { return }
        if newName.contains("/") { NSSound.beep(); return }
        FileActions.rename(node, to: newName, window: view.window)
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
            renameCancelled = true
            control.abortEditing()
            if let field = control as? NSTextField, let node = renamingNode {
                renamingNode = nil
                resetLabelEditing(field)
                field.textColor = Theme.gridText
                field.stringValue = model.displayName(for: node)
            }
            view.window?.makeFirstResponder(outlineView)
            return true
        }
        return false
    }

    private func renameWithSheet(_ n: FSNode) {
        let alert = NSAlert()
        alert.messageText = "Rename \"\(n.name)\""
        alert.addButton(withTitle: "Rename"); alert.addButton(withTitle: "Cancel")
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 300, height: 24))
        field.stringValue = n.name
        alert.accessoryView = field
        alert.window.initialFirstResponder = field
        guard let w = view.window else { return }
        alert.beginSheetModal(for: w) { resp in
            if resp == .alertFirstButtonReturn { FileActions.rename(n, to: field.stringValue, window: w) }
        }
    }

    // MARK: - Context menu

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let nodes = clickedOrSelectedNodes
        guard !nodes.isEmpty else { return }
        let built = FileActions.contextMenu(for: nodes, target: self)
        for item in built.items { built.removeItem(item); menu.addItem(item) }
    }

    @objc func wtOpen(_ sender: Any?) { clickedOrSelectedNodes.forEach { FileActions.open($0) } }
    @objc func wtReveal(_ sender: Any?) { if let n = clickedOrSelectedNodes.first { FileActions.revealInFinder(n) } }
    @objc func wtTerminal(_ sender: Any?) { if let n = clickedOrSelectedNodes.first { FileActions.openTerminal(n) } }
    @objc func wtZoomIn(_ sender: Any?) {
        if let n = clickedOrSelectedNodes.first {
            var target = n
            if !target.isDirectory, let p = target.parent { target = p }
            while target.isSynthetic, let p = target.parent { target = p }
            model.zoomTreemap(to: target)
        }
    }
    @objc func wtZoomOut(_ sender: Any?) {
        if let z = model.treemapZoomRoot { model.zoomTreemap(to: z.parent) }
    }
    @objc func wtCopy(_ sender: Any?) { FileActions.copyFiles(clickedOrSelectedNodes) }
    @objc func wtCopyPath(_ sender: Any?) { FileActions.copyPath(clickedOrSelectedNodes) }
    @objc func wtCopyName(_ sender: Any?) { FileActions.copyName(clickedOrSelectedNodes) }
    @objc func wtCopyListing(_ sender: Any?) { if let n = clickedOrSelectedNodes.first { FileActions.copyListing(n) } }
    @objc func wtRename(_ sender: Any?) {
        guard model.options.enableRename, let n = clickedOrSelectedNodes.first, !n.isSynthetic, !n.isRoot else { NSSound.beep(); return }
        beginInlineRename(n)
    }
    @objc func wtDelete(_ sender: Any?) {
        let nodes = clickedOrSelectedNodes.filter { !$0.isSynthetic && !$0.isRoot }
        guard !nodes.isEmpty else { NSSound.beep(); return }
        FileActions.moveToTrash(nodes, window: view.window)
    }
    @objc func wtExpandAll(_ sender: Any?) {
        let nodes = clickedOrSelectedNodes
        let targets = (nodes.isEmpty ? [model.root].compactMap { $0 } : nodes).filter { $0.isDirectory }
        guard !targets.isEmpty else { return }
        let folders = targets.reduce(0) { $0 + Int($1.folderCount) }
        let perform = { [weak self] in
            guard let self = self else { return }
            for n in targets { self.outlineView.expandItem(n, expandChildren: true) }
            if let sel = self.model.selectedNode { self.reveal(sel, select: true) }
        }
        if folders > 50_000, let w = view.window {
            let alert = NSAlert()
            alert.messageText = "Expand \(Format.count(folders)) folders?"
            alert.informativeText = "Expanding this many rows can take a while and use a lot of memory."
            alert.addButton(withTitle: "Expand"); alert.addButton(withTitle: "Cancel")
            alert.beginSheetModal(for: w) { resp in if resp == .alertFirstButtonReturn { perform() } }
        } else {
            perform()
        }
    }
    @objc func wtCollapseAll(_ sender: Any?) {
        let nodes = clickedOrSelectedNodes
        let targets = nodes.isEmpty ? [model.root].compactMap { $0 } : nodes
        for n in targets where n.isDirectory { outlineView.collapseItem(n, collapseChildren: true) }
        if let sel = model.selectedNode { reveal(sel, select: true) }
    }
    @objc func wtProperties(_ sender: Any?) { if let n = clickedOrSelectedNodes.first { FileActions.showProperties(n, window: view.window) } }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 51 || event.keyCode == 117 { // backspace / forward delete
            wtDelete(nil)
        } else {
            super.keyDown(with: event)
        }
    }
}

// MARK: - Classic Windows tree outline view

/// NSOutlineView drawn like the classic Windows tree control: the native disclosure triangle is hidden and
/// the row views draw dotted connector lines plus 9×9 [+]/[-] expander boxes (see `TreeRowView`).
class ClassicOutlineView: NSOutlineView {
    /// Horizontal distance between tree levels (WizTree ≈ 19 px).
    static let indent: CGFloat = 19
    /// Left edge of the level-0 expander box inside the outline column.
    static let leftInset: CGFloat = 6
    /// Size of the expander box.
    static let boxSize: CGFloat = 9
    /// Distance from the box's left edge to the cell (icon) start.
    static let cellOffset: CGFloat = 16

    private var wheelAccumulator: CGFloat = 0

    private var outlineColumnIndex: Int {
        guard let c = outlineTableColumn else { return 0 }
        return tableColumns.firstIndex { $0 === c } ?? 0
    }

    // hide the native disclosure control
    override func frameOfOutlineCell(atRow row: Int) -> NSRect { .zero }

    override func frameOfCell(atColumn column: Int, row: Int) -> NSRect {
        var f = super.frameOfCell(atColumn: column, row: row)
        guard column == outlineColumnIndex, row >= 0 else { return f }
        let colRect = rect(ofColumn: column)
        let x = boxLeft(level: level(forRow: row), columnRect: colRect) + ClassicOutlineView.cellOffset
        f.origin.x = x
        f.size.width = max(0, colRect.maxX - x - 2)
        return f
    }

    private func boxLeft(level: Int, columnRect: NSRect) -> CGFloat {
        floor(columnRect.minX + ClassicOutlineView.leftInset + CGFloat(max(0, level)) * ClassicOutlineView.indent)
    }

    /// Frame of the [+]/[-] box of `row` in outline-view coordinates (empty when the row is not expandable).
    func expanderRect(forRow row: Int) -> NSRect {
        guard row >= 0, let item = item(atRow: row), isExpandable(item) else { return .zero }
        let colRect = rect(ofColumn: outlineColumnIndex)
        let rowRect = rect(ofRow: row)
        let x = boxLeft(level: level(forRow: row), columnRect: colRect)
        let y = floor(rowRect.midY - ClassicOutlineView.boxSize / 2)
        return NSRect(x: x, y: y, width: ClassicOutlineView.boxSize, height: ClassicOutlineView.boxSize)
    }

    /// True if `item` is followed by a sibling (used to continue the vertical line below it).
    private func hasFollowingSibling(_ item: Any) -> Bool {
        let parent = self.parent(forItem: item)
        let idx = childIndex(forItem: item)
        guard idx >= 0 else { return false }
        let count = dataSource?.outlineView?(self, numberOfChildrenOfItem: parent) ?? 0
        return idx < count - 1
    }

    /// Draws the connector lines and the expander box for `row` into `rowView` (called from TreeRowView.draw).
    func drawTreeDecorations(forRow row: Int, in rowView: NSTableRowView) {
        guard row >= 0, let item = item(atRow: row) else { return }
        let colIdx = outlineColumnIndex
        guard colIdx < tableColumns.count, !tableColumns[colIdx].isHidden else { return }
        let colRect = rowView.convert(rect(ofColumn: colIdx), from: self)
        let level = self.level(forRow: row)
        let bounds = rowView.bounds
        let rowTopAbs = rowView.frame.minY     // absolute (table) y of the row top, for dot phase continuity
        let midY = floor(bounds.midY)
        let lineColor = Theme.treeLine
        let clip = NSBezierPath(rect: colRect)
        NSGraphicsContext.saveGraphicsState()
        clip.addClip()

        func centerX(_ lvl: Int) -> CGFloat { boxLeft(level: lvl, columnRect: colRect) + 4 }

        // dotted vertical line at x from y0 to y1 (row-local coordinates); dots on even absolute pixels
        func vline(_ x: CGFloat, _ y0: CGFloat, _ y1: CGFloat) {
            var y = y0
            let phase = Int(rowTopAbs.rounded()) & 1
            while y < y1 {
                if (Int(y) + phase) & 1 == 0 { NSRect(x: x, y: y, width: 1, height: 1).fill() }
                y += 1
            }
        }
        func hline(_ x0: CGFloat, _ x1: CGFloat, _ y: CGFloat) {
            var x = x0
            while x < x1 {
                if Int(x) & 1 == 0 { NSRect(x: x, y: y, width: 1, height: 1).fill() }
                x += 1
            }
        }

        lineColor.setFill()
        // ancestor levels: vertical line through the whole row if that ancestor has a following sibling
        if level > 0 {
            var ancestor: Any? = parent(forItem: item)
            var lvl = level - 1
            while let a = ancestor, lvl >= 0 {
                if hasFollowingSibling(a) { vline(centerX(lvl), 0, bounds.height) }
                ancestor = parent(forItem: a)
                lvl -= 1
            }
        }
        let cx = centerX(level)
        let cellX = boxLeft(level: level, columnRect: colRect) + ClassicOutlineView.cellOffset
        if level > 0 {
            // own level: top → centre, and centre → bottom when a sibling follows
            vline(cx, 0, midY)
            if hasFollowingSibling(item) { vline(cx, midY, bounds.height) }
        }
        // horizontal stub from the line to the icon
        hline(cx + 1, cellX + 1, midY)

        // expander box
        if isExpandable(item) {
            let boxX = boxLeft(level: level, columnRect: colRect)
            let boxY = midY - 4
            let box = NSRect(x: boxX, y: boxY, width: ClassicOutlineView.boxSize, height: ClassicOutlineView.boxSize)
            Theme.expanderBackground.setFill()
            box.fill()
            Theme.expanderBorder.setStroke()
            let border = NSBezierPath(rect: box.insetBy(dx: 0.5, dy: 0.5))
            border.lineWidth = 1
            border.stroke()
            Theme.secondaryText.setFill()
            NSRect(x: boxX + 2, y: boxY + 4, width: 5, height: 1).fill()          // minus
            if !isItemExpanded(item) {
                NSRect(x: boxX + 4, y: boxY + 2, width: 1, height: 5).fill()      // plus
            }
        }
        NSGraphicsContext.restoreGraphicsState()
    }

    // MARK: Mouse

    override func mouseDown(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        let row = self.row(at: p)
        if row >= 0, let item = item(atRow: row), isExpandable(item) {
            let box = expanderRect(forRow: row).insetBy(dx: -2, dy: -2)
            if box.contains(p) {
                // toggle without touching the selection; option-click expands/collapses the whole subtree
                let deep = event.modifierFlags.contains(.option)
                if isItemExpanded(item) { collapseItem(item, collapseChildren: deep) } else { expandItem(item, expandChildren: deep) }
                return
            }
        }
        super.mouseDown(with: event)
    }

    /// Ctrl + wheel changes the font size like WizTree (Ctrl+wheel in the Windows version).
    override func scrollWheel(with event: NSEvent) {
        if event.modifierFlags.contains(.control), let vc = delegate as? TreeViewController {
            let dy = event.hasPreciseScrollingDeltas ? event.scrollingDeltaY : event.deltaY * 10
            wheelAccumulator += dy
            let threshold: CGFloat = 8
            while wheelAccumulator >= threshold { vc.changeFontSize(by: 1); wheelAccumulator -= threshold }
            while wheelAccumulator <= -threshold { vc.changeFontSize(by: -1); wheelAccumulator += threshold }
            if event.phase == .ended || event.momentumPhase == .ended { wheelAccumulator = 0 }
            return
        }
        super.scrollWheel(with: event)
    }

    // MARK: Keyboard

    override func keyDown(with event: NSEvent) {
        let vc = delegate as? TreeViewController
        switch event.keyCode {
        case 51, 117:   // backspace / forward delete → Move to Trash
            if let vc = vc { vc.wtDelete(nil); return }
        case 123:       // ← : collapse, or jump to the parent when already collapsed (Windows tree behaviour)
            if selectedRowIndexes.count == 1, let item = item(atRow: selectedRow) {
                if isExpandable(item) && isItemExpanded(item) {
                    collapseItem(item)
                } else if let p = parent(forItem: item) {
                    let r = row(forItem: p)
                    if r >= 0 { selectRowIndexes(IndexSet(integer: r), byExtendingSelection: false); scrollRowToVisible(r) }
                }
                return
            }
        case 124:       // → : expand, or move to the first child when already expanded
            if selectedRowIndexes.count == 1, let item = item(atRow: selectedRow), isExpandable(item) {
                if isItemExpanded(item) {
                    let r = selectedRow + 1
                    if r < numberOfRows { selectRowIndexes(IndexSet(integer: r), byExtendingSelection: false); scrollRowToVisible(r) }
                } else {
                    expandItem(item, expandChildren: event.modifierFlags.contains(.option))
                }
                return
            }
        case 36, 76:    // return / enter: toggle folder, open file (like double-click)
            if selectedRowIndexes.count == 1, let node = item(atRow: selectedRow) as? FSNode {
                if isExpandable(node) {
                    if isItemExpanded(node) { collapseItem(node) } else { expandItem(node) }
                } else if !node.isDirectory, AppModel.shared.options.openFileOnDoubleClick, !node.isSynthetic {
                    FileActions.open(node)
                }
                return
            }
        default: break
        }
        super.keyDown(with: event)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        backgroundColor = Theme.gridBackground
        gridColor = Theme.gridLine
        headerView?.needsDisplay = true
        needsDisplay = true
        enumerateAvailableRowViews { rv, _ in rv.needsDisplay = true }
    }

    override var acceptsFirstResponder: Bool { true }
}

/// Row view: WizTree selection colour, the sorted column's tinted background and the classic tree decorations.
final class TreeRowView: NSTableRowView {
    override var isEmphasized: Bool { get { true } set {} }

    private var outline: ClassicOutlineView? { superview as? ClassicOutlineView }

    override func drawBackground(in dirtyRect: NSRect) {
        guard let table = outline else { Theme.gridBackground.setFill(); bounds.fill(); return }
        let row = table.row(for: self)
        let alternate = table.usesAlternatingRowBackgroundColors && row >= 0 && row % 2 == 1
        (alternate ? Theme.gridAlternateRow : Theme.gridBackground).setFill()
        bounds.fill()
        // sorted column gets a slightly different background (WizTree)
        if let key = table.sortDescriptors.first?.key,
           let idx = table.tableColumns.firstIndex(where: { $0.identifier.rawValue == key }), !table.tableColumns[idx].isHidden {
            let r = convert(table.rect(ofColumn: idx), from: table)
            Theme.gridSortedColumn.setFill()
            NSRect(x: r.minX, y: bounds.minY, width: r.width, height: bounds.height).fill()
        }
    }

    override func drawSelection(in dirtyRect: NSRect) {
        if selectionHighlightStyle != .none {
            Theme.selection.setFill()
            bounds.fill()
        }
    }

    override func drawSeparator(in dirtyRect: NSRect) {
        guard let table = outline, table.gridStyleMask.contains(.solidHorizontalGridLineMask) else { return }
        Theme.gridLine.setFill()
        NSRect(x: bounds.minX, y: bounds.maxY - 1, width: bounds.width, height: 1).fill()
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard let table = outline else { return }
        let row = table.row(for: self)
        if row >= 0 { table.drawTreeDecorations(forRow: row, in: self) }
    }

    override func viewDidChangeEffectiveAppearance() { needsDisplay = true }
}

/// Header cell: flat, bottom + right hairlines, sorted column highlighted with a ▼/▲ indicator (WizTree look).
final class TreeHeaderCell: NSTableHeaderCell {
    var columnKey = ""

    override func copy(with zone: NSZone? = nil) -> Any {
        let c = TreeHeaderCell(textCell: stringValue)
        c.alignment = alignment
        c.columnKey = columnKey
        return c
    }

    private func sortState(in controlView: NSView) -> (sorted: Bool, ascending: Bool) {
        guard let tv = (controlView as? NSTableHeaderView)?.tableView, let d = tv.sortDescriptors.first, d.key == columnKey else { return (false, false) }
        return (true, d.ascending)
    }

    override func draw(withFrame cellFrame: NSRect, in controlView: NSView) {
        let state = sortState(in: controlView)
        (state.sorted ? Theme.gridHeaderSortedBackground : Theme.gridHeaderBackground).setFill()
        cellFrame.fill()
        Theme.gridHeaderBorder.setFill()
        NSRect(x: cellFrame.maxX - 1, y: cellFrame.minY, width: 1, height: cellFrame.height).fill()
        NSRect(x: cellFrame.minX, y: cellFrame.maxY - 1, width: cellFrame.width, height: 1).fill()
        drawInterior(withFrame: cellFrame, in: controlView)
    }

    override func highlight(_ flag: Bool, withFrame cellFrame: NSRect, in controlView: NSView) {
        draw(withFrame: cellFrame, in: controlView)
        if flag {
            Theme.selection.withAlphaComponent(0.15).setFill()
            cellFrame.fill()
        }
    }

    override func drawInterior(withFrame cellFrame: NSRect, in controlView: NSView) {
        let state = sortState(in: controlView)
        let title = stringValue
        let para = NSMutableParagraphStyle()
        para.alignment = alignment
        para.lineBreakMode = .byTruncatingTail
        let attrs: [NSAttributedString.Key: Any] = [.font: Theme.font, .foregroundColor: Theme.gridHeaderText, .paragraphStyle: para]
        var r = cellFrame.insetBy(dx: 4, dy: 0)
        if state.sorted { r.size.width -= 12 }   // room for the indicator at the right edge
        let size = (title as NSString).size(withAttributes: attrs)
        r.origin.y = floor(cellFrame.midY - size.height / 2)
        r.size.height = ceil(size.height)
        (title as NSString).draw(in: r, withAttributes: attrs)
        if state.sorted {
            let cx = cellFrame.maxX - 9
            let cy = cellFrame.midY
            let p = NSBezierPath()
            if state.ascending {
                p.move(to: NSPoint(x: cx - 4, y: cy + 2)); p.line(to: NSPoint(x: cx + 4, y: cy + 2)); p.line(to: NSPoint(x: cx, y: cy - 2))
            } else {
                p.move(to: NSPoint(x: cx - 4, y: cy - 2)); p.line(to: NSPoint(x: cx + 4, y: cy - 2)); p.line(to: NSPoint(x: cx, y: cy + 2))
            }
            p.close()
            Theme.secondaryText.setFill()
            p.fill()
        }
    }

    // the indicator is drawn by drawInterior (also when the sort was set programmatically)
    override func drawSortIndicator(withFrame cellFrame: NSRect, in controlView: NSView, ascending: Bool, priority: Int) { }
}

/// Icons for the tree rows: WizTree's yellow folder, the drive icon for the root and per-extension icons for files.
enum TreeIcons {
    /// Windows-style yellow folder, 16×16.
    static let folder: NSImage = {
        let img = NSImage(size: NSSize(width: 16, height: 16), flipped: false) { _ in
            // back (tab)
            let tab = NSBezierPath()
            tab.move(to: NSPoint(x: 1, y: 3))
            tab.line(to: NSPoint(x: 1, y: 12.5))
            tab.line(to: NSPoint(x: 6.5, y: 12.5))
            tab.line(to: NSPoint(x: 8, y: 11))
            tab.line(to: NSPoint(x: 15, y: 11))
            tab.line(to: NSPoint(x: 15, y: 3))
            tab.close()
            NSColor(srgbRed: 0.87, green: 0.62, blue: 0.16, alpha: 1).setFill()
            tab.fill()
            // front
            let front = NSBezierPath(roundedRect: NSRect(x: 1, y: 3, width: 14, height: 7.5), xRadius: 0.8, yRadius: 0.8)
            let g = NSGradient(starting: NSColor(srgbRed: 1.0, green: 0.86, blue: 0.40, alpha: 1),
                               ending: NSColor(srgbRed: 0.98, green: 0.76, blue: 0.22, alpha: 1))
            g?.draw(in: front, angle: -90)
            return true
        }
        img.isTemplate = false
        return img
    }()

    /// nil for synthetic rows (file group / free space): they are drawn without an icon.
    static func icon(for node: FSNode) -> NSImage? {
        switch node.kind {
        case .directory:
            if node.isRoot { return (AppModel.shared.scanResult?.isVolumeScan ?? false) ? IconCache.volume : folder }
            if node.flags.contains(.package) { return IconCache.icon(for: node) }
            return folder
        case .fileGroup, .freeSpace:
            return nil
        default:
            return IconCache.icon(for: node)
        }
    }
}
