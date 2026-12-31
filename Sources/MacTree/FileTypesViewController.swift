import AppKit

/// "File Types" panel (right of the tree): colour swatch | Extension | File Type | Percent | Size | Allocated ▼ | Files.
/// Selecting a row highlights the files of that type in the treemap; the context menu's "Select" filters the
/// File View by that extension.
final class FileTypesViewController: NSViewController, NSTableViewDataSource, NSTableViewDelegate, NSMenuDelegate {
    let model = AppModel.shared
    let tableView = FileTypesTableView()
    private let scrollView = NSScrollView()
    private var rows: [FileTypeStat] = []
    private var observers: [NSObjectProtocol] = []
    private var sortKey = "allocated"
    private var sortAscending = false
    private var suppressSelection = false

    init() { super.init(nibName: nil, bundle: nil) }
    required init?(coder: NSCoder) { fatalError() }
    deinit { observers.forEach { NotificationCenter.default.removeObserver($0) } }

    override func loadView() {
        let columns: [(String, String, CGFloat, NSTextAlignment)] = [
            ("color", "", 22, .left), ("ext", "Extension", 72, .left), ("type", "File Type", 100, .left),
            ("percent", "Percent", 64, .right), ("size", "Size", 74, .right), ("allocated", "Allocated", 74, .right), ("files", "Files", 66, .right),
        ]
        for (id, title, width, align) in columns {
            let col = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(id))
            col.title = title
            col.width = width
            col.minWidth = id == "color" ? 22 : 24
            if id == "color" { col.maxWidth = 22; col.resizingMask = [] }
            col.headerCell.alignment = align
            if id != "color" { col.sortDescriptorPrototype = NSSortDescriptor(key: id, ascending: id == "ext" || id == "type") }
            tableView.addTableColumn(col)
        }
        tableView.controller = self
        tableView.dataSource = self
        tableView.delegate = self
        tableView.headerView = FlatHeaderView()
        tableView.applyMacTreeStyle()
        tableView.allowsMultipleSelection = false
        tableView.allowsEmptySelection = true
        tableView.columnAutoresizingStyle = .noColumnAutoresizing
        tableView.sortDescriptors = [NSSortDescriptor(key: "allocated", ascending: false)]
        tableView.menu = NSMenu()
        tableView.menu?.delegate = self
        tableView.autosaveTableColumns = true
        tableView.autosaveName = "MacTreeFileTypes"
        tableView.target = self
        tableView.doubleAction = #selector(doubleClicked(_:))
        scrollView.documentView = tableView
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = true
        scrollView.autohidesScrollers = false
        scrollView.borderType = .noBorder
        scrollView.backgroundColor = Theme.gridBackground
        scrollView.drawsBackground = true
        view = scrollView
        view.widthAnchor.constraint(greaterThanOrEqualToConstant: 120).isActive = true

        let nc = NotificationCenter.default
        observers.append(nc.addObserver(forName: .scanDidStart, object: nil, queue: .main) { [weak self] _ in self?.reload() })
        observers.append(nc.addObserver(forName: .scanDidFinish, object: nil, queue: .main) { [weak self] _ in self?.reload() })
        observers.append(nc.addObserver(forName: .treeDidChange, object: nil, queue: .main) { [weak self] _ in self?.reload() })
        observers.append(nc.addObserver(forName: .fileTypeSelectionDidChange, object: nil, queue: .main) { [weak self] _ in self?.syncSelectionFromModel() })
        observers.append(nc.addObserver(forName: .optionsDidChange, object: nil, queue: .main) { [weak self] _ in
            guard let self = self else { return }
            self.tableView.applyMacTreeStyle()
            self.scrollView.backgroundColor = Theme.gridBackground
            self.tableView.reloadData()
        })
    }

    private func reload() {
        rows = model.fileTypeStats
        sortRows()
        suppressSelection = true
        tableView.reloadData()
        suppressSelection = false
        syncSelectionFromModel()
    }

    private func sortRows() {
        let asc = sortAscending
        func cmp<T: Comparable>(_ a: T, _ b: T) -> Bool { asc ? a < b : a > b }
        switch sortKey {
        case "ext": rows.sort { $0.ext != $1.ext ? cmp($0.ext, $1.ext) : $0.allocated > $1.allocated }
        case "type": rows.sort { $0.displayType != $1.displayType ? cmp($0.displayType.lowercased(), $1.displayType.lowercased()) : $0.allocated > $1.allocated }
        case "size": rows.sort { $0.size != $1.size ? cmp($0.size, $1.size) : $0.ext < $1.ext }
        case "files": rows.sort { $0.files != $1.files ? cmp($0.files, $1.files) : $0.ext < $1.ext }
        default: rows.sort { $0.allocated != $1.allocated ? cmp($0.allocated, $1.allocated) : $0.ext < $1.ext }
        }
    }

    private func syncSelectionFromModel() {
        let ext = model.selectedExtIndex
        suppressSelection = true
        defer { suppressSelection = false }
        if ext < 0 {
            if tableView.selectedRow >= 0 { tableView.deselectAll(nil) }
        } else if let i = rows.firstIndex(where: { $0.extIndex == ext }) {
            if tableView.selectedRow != i {
                tableView.selectRowIndexes(IndexSet(integer: i), byExtendingSelection: false)
                tableView.scrollRowToVisible(i)
            }
        }
    }

    // MARK: - Table

    func numberOfRows(in tableView: NSTableView) -> Int { rows.count }

    func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? { FlatRowView() }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard let col = tableColumn, row < rows.count else { return nil }
        let s = rows[row]
        switch col.identifier.rawValue {
        case "color":
            let cell = (tableView.makeView(withIdentifier: col.identifier, owner: nil) as? ColorSwatchCell) ?? ColorSwatchCell(frame: .zero)
            cell.identifier = col.identifier
            cell.color = TreemapPalette.color(forRank: s.rank).nsColor
            return cell
        case "ext":
            let cell = (tableView.makeView(withIdentifier: col.identifier, owner: nil) as? GridIconTextCell) ?? GridIconTextCell(frame: .zero)
            cell.identifier = col.identifier
            cell.icon.image = IconCache.icon(forExtension: s.ext)
            cell.label.font = Theme.font
            cell.setText(s.displayExtension)
            return cell
        case "percent":
            let cell = (tableView.makeView(withIdentifier: col.identifier, owner: nil) as? PercentBarCell) ?? PercentBarCell(frame: .zero)
            cell.identifier = col.identifier
            cell.percent = s.percent
            cell.text = Format.percent(s.percent)
            return cell
        default:
            let cell = (tableView.makeView(withIdentifier: col.identifier, owner: nil) as? GridTextCell) ?? GridTextCell(frame: .zero)
            cell.identifier = col.identifier
            cell.label.font = Theme.font
            cell.label.alignment = col.headerCell.alignment
            switch col.identifier.rawValue {
            case "type": cell.label.stringValue = s.displayType
            case "size": cell.label.stringValue = Format.size(s.size)
            case "allocated": cell.label.stringValue = Format.size(s.allocated)
            case "files": cell.label.stringValue = Format.count(s.files)
            default: cell.label.stringValue = ""
            }
            return cell
        }
    }

    func tableView(_ tableView: NSTableView, sortDescriptorsDidChange oldDescriptors: [NSSortDescriptor]) {
        guard let d = tableView.sortDescriptors.first, let k = d.key else { return }
        sortKey = k; sortAscending = d.ascending
        sortRows()
        suppressSelection = true
        tableView.reloadData()
        suppressSelection = false
        syncSelectionFromModel()
        tableView.headerView?.needsDisplay = true
    }

    func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool { true }

    func tableViewSelectionDidChange(_ notification: Notification) {
        guard !suppressSelection else { return }
        let r = tableView.selectedRow
        model.selectFileType(r >= 0 && r < rows.count ? rows[r].extIndex : -1)
    }

    func tableView(_ tableView: NSTableView, toolTipFor cell: NSCell, rect: NSRectPointer, tableColumn: NSTableColumn?, row: Int, mouseLocation: NSPoint) -> String {
        guard row < rows.count else { return "" }
        let s = rows[row]
        return "\(s.displayExtension.isEmpty ? "(No Extension)" : s.displayExtension) — \(s.displayType)\n\(Format.count(s.files)) files, \(Format.size(s.allocated)) allocated (\(Format.percent(s.percent)))"
    }

    // MARK: - Actions

    /// Clicking the selected row again clears the type highlight (like WizTree).
    func rowClicked(_ row: Int, wasSelected: Bool) {
        if wasSelected && row >= 0 {
            tableView.deselectAll(nil)
            model.selectFileType(-1)
        }
    }

    @objc private func doubleClicked(_ sender: Any?) {
        let r = tableView.clickedRow
        guard r >= 0, r < rows.count else { return }
        selectInFileView(rows[r].ext)
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let r = tableView.clickedRow
        guard r >= 0, r < rows.count else { return }
        let s = rows[r]
        let select = NSMenuItem(title: "Select", action: #selector(showInFileView(_:)), keyEquivalent: "")
        select.target = self; select.representedObject = s.ext
        select.toolTip = "Show the \(s.displayExtension.isEmpty ? "(No Extension)" : s.displayExtension) files in the File View"
        menu.addItem(select)
        menu.addItem(.separator())
        let copy = NSMenuItem(title: "Copy", action: #selector(copyRow(_:)), keyEquivalent: "")
        copy.target = self; copy.representedObject = r
        menu.addItem(copy)
        let copyAll = NSMenuItem(title: "Copy File Types Data to Clipboard", action: #selector(copyAll(_:)), keyEquivalent: "")
        copyAll.target = self
        menu.addItem(copyAll)
    }

    private func selectInFileView(_ ext: String) {
        var f = model.filter
        f.include = ext.isEmpty ? "!*.*" : "*\(ext)"
        f.matchEntirePath = false
        model.filter = f
        model.activeTab = .fileView
    }

    @objc private func showInFileView(_ sender: NSMenuItem) {
        guard let ext = sender.representedObject as? String else { return }
        selectInFileView(ext)
    }

    private func line(_ s: FileTypeStat) -> String {
        "\(s.displayExtension)\t\(s.displayType)\t\(Format.percent(s.percent))\t\(Format.size(s.size))\t\(Format.size(s.allocated))\t\(Format.count(s.files))"
    }

    @objc private func copyRow(_ sender: NSMenuItem) {
        guard let r = sender.representedObject as? Int, r < rows.count else { return }
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(line(rows[r]), forType: .string)
    }

    @objc private func copyAll(_ sender: Any?) {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString((["Extension\tFile Type\tPercent\tSize\tAllocated\tFiles"] + rows.map(line)).joined(separator: "\n"), forType: .string)
    }

    /// ⌘C in the panel copies the selected row.
    @objc func copy(_ sender: Any?) {
        let r = tableView.selectedRow
        guard r >= 0, r < rows.count else { NSSound.beep(); return }
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(line(rows[r]), forType: .string)
    }
}

/// Table view for the File Types panel: clicking the selected row again deselects it.
final class FileTypesTableView: NSTableView {
    weak var controller: FileTypesViewController?
    override func mouseDown(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        let row = self.row(at: p)
        let wasSelected = row >= 0 && selectedRowIndexes.contains(row)
        super.mouseDown(with: event)
        if event.clickCount == 1 && event.modifierFlags.intersection([.command, .shift]).isEmpty {
            controller?.rowClicked(row, wasSelected: wasSelected)
        }
    }
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        backgroundColor = Theme.gridBackground
        gridColor = Theme.gridLine
        needsDisplay = true
    }
    @objc func copy(_ sender: Any?) { controller?.copy(sender) }
}

/// Colour square shown in the first column of the File Types grid.
final class ColorSwatchCell: NSTableCellView {
    var color: NSColor = .gray { didSet { needsDisplay = true } }
    override func draw(_ dirtyRect: NSRect) {
        let side = min(16, bounds.height - 4)
        let r = NSRect(x: 3, y: (bounds.height - side) / 2, width: side, height: side)
        color.setFill()
        r.fill()
        NSColor.black.withAlphaComponent(0.45).setStroke()
        NSBezierPath(rect: r.insetBy(dx: 0.5, dy: 0.5)).stroke()
    }
}
