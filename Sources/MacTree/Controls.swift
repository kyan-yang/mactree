import AppKit

// MARK: - Panels / boxes

/// A bordered panel like the three header boxes in WizTree.
final class PanelBox: NSView {
    override var isFlipped: Bool { true }
    override func draw(_ dirtyRect: NSRect) {
        Theme.panelBackground.setFill()
        bounds.fill()
        Theme.panelBorder.setStroke()
        let path = NSBezierPath(rect: bounds.insetBy(dx: 0.5, dy: 0.5))
        path.lineWidth = 1
        path.stroke()
    }
    override func viewDidChangeEffectiveAppearance() { needsDisplay = true }
}

/// 1 px bordered container (tab content area, treemap frame). Optionally fills its background.
final class BorderedBox: NSView {
    var borderColor: NSColor { didSet { needsDisplay = true } }
    var fillColor: NSColor? { didSet { needsDisplay = true } }
    /// Which edges to draw (all by default).
    var edges: NSRectEdgeSet = .all { didSet { needsDisplay = true } }
    struct NSRectEdgeSet: OptionSet {
        let rawValue: Int
        static let top = NSRectEdgeSet(rawValue: 1), bottom = NSRectEdgeSet(rawValue: 2), left = NSRectEdgeSet(rawValue: 4), right = NSRectEdgeSet(rawValue: 8)
        static let all: NSRectEdgeSet = [.top, .bottom, .left, .right]
    }
    init(border: NSColor = Theme.contentBorder, fill: NSColor? = nil) {
        borderColor = border; fillColor = fill
        super.init(frame: .zero)
    }
    required init?(coder: NSCoder) { fatalError() }
    override var isFlipped: Bool { true }
    override func draw(_ dirtyRect: NSRect) {
        if let f = fillColor { f.setFill(); bounds.fill() }
        borderColor.setFill()
        let b = bounds
        if edges.contains(.top) { NSRect(x: b.minX, y: b.minY, width: b.width, height: 1).fill() }
        if edges.contains(.bottom) { NSRect(x: b.minX, y: b.maxY - 1, width: b.width, height: 1).fill() }
        if edges.contains(.left) { NSRect(x: b.minX, y: b.minY, width: 1, height: b.height).fill() }
        if edges.contains(.right) { NSRect(x: b.maxX - 1, y: b.minY, width: 1, height: b.height).fill() }
    }
    override func viewDidChangeEffectiveAppearance() { needsDisplay = true }
}

/// Solid background view.
final class ColorView: NSView {
    var color: NSColor { didSet { needsDisplay = true } }
    init(color: NSColor) { self.color = color; super.init(frame: .zero) }
    required init?(coder: NSCoder) { fatalError() }
    override func draw(_ dirtyRect: NSRect) { color.setFill(); bounds.fill() }
    override func viewDidChangeEffectiveAppearance() { needsDisplay = true }
}

/// Window content view that accepts folders dropped onto it (anywhere in the window) and scans them.
final class DropTargetView: NSView {
    var onDropFolder: ((String) -> Void)?
    private var highlighted = false { didSet { needsDisplay = true } }

    override init(frame: NSRect) {
        super.init(frame: frame)
        registerForDraggedTypes([.fileURL])
    }
    required init?(coder: NSCoder) { fatalError() }

    override func draw(_ dirtyRect: NSRect) {
        Theme.windowBackground.setFill(); bounds.fill()
        if highlighted {
            Theme.selection.withAlphaComponent(0.9).setStroke()
            let p = NSBezierPath(rect: bounds.insetBy(dx: 1.5, dy: 1.5)); p.lineWidth = 3; p.stroke()
        }
    }
    override func viewDidChangeEffectiveAppearance() { needsDisplay = true }

    private func folder(in info: NSDraggingInfo) -> String? {
        guard let urls = info.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] else { return nil }
        for u in urls {
            var isDir: ObjCBool = false
            if FileManager.default.fileExists(atPath: u.path, isDirectory: &isDir), isDir.boolValue { return u.path }
        }
        return nil
    }
    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        let ok = folder(in: sender) != nil
        highlighted = ok
        return ok ? .copy : []
    }
    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation { folder(in: sender) != nil ? .copy : [] }
    override func draggingExited(_ sender: NSDraggingInfo?) { highlighted = false }
    override func draggingEnded(_ sender: NSDraggingInfo) { highlighted = false }
    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        highlighted = false
        guard let path = folder(in: sender) else { return false }
        onDropFolder?(path)
        return true
    }
}

// MARK: - Progress bar

/// Flat progress bar (WizTree's scan progress bar).
final class FlatProgressBar: NSView {
    var fraction: Double = 0 { didSet { needsDisplay = true } }
    var indeterminate = false { didSet { needsDisplay = true } }
    override func draw(_ dirtyRect: NSRect) {
        Theme.progressTrack.setFill(); bounds.fill()
        let inner = bounds.insetBy(dx: 1, dy: 1)
        let w = inner.width * CGFloat(max(0, min(1, fraction)))
        if w > 0 {
            Theme.progressFill.setFill()
            NSRect(x: inner.minX, y: inner.minY, width: w, height: inner.height).fill()
        }
        Theme.progressBorder.setStroke()
        NSBezierPath(rect: bounds.insetBy(dx: 0.5, dy: 0.5)).stroke()
    }
    override func viewDidChangeEffectiveAppearance() { needsDisplay = true }
}

// MARK: - Labels

/// Plain label helper.
func makeLabel(_ text: String, bold: Bool = false, size: CGFloat? = nil, color: NSColor = Theme.text, align: NSTextAlignment = .left) -> NSTextField {
    let l = NSTextField(labelWithString: text)
    l.font = bold ? NSFont.boldSystemFont(ofSize: size ?? Theme.fontSize) : NSFont.systemFont(ofSize: size ?? Theme.fontSize)
    l.textColor = color
    l.alignment = align
    l.lineBreakMode = .byTruncatingTail
    l.translatesAutoresizingMaskIntoConstraints = false
    return l
}

/// Clickable link label ("www.diskanalyzer.com").
final class LinkLabel: NSTextField {
    var url: URL?
    private var tracking: NSTrackingArea?
    convenience init(_ text: String, url: URL?, size: CGFloat? = nil) {
        self.init(labelWithString: text)
        self.url = url
        font = NSFont.systemFont(ofSize: size ?? Theme.fontSize)
        textColor = Theme.link
        lineBreakMode = .byTruncatingTail
        translatesAutoresizingMaskIntoConstraints = false
        toolTip = url?.absoluteString
    }
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let t = tracking { removeTrackingArea(t) }
        let t = NSTrackingArea(rect: bounds, options: [.cursorUpdate, .activeInKeyWindow, .inVisibleRect], owner: self, userInfo: nil)
        addTrackingArea(t); tracking = t
    }
    override func cursorUpdate(with event: NSEvent) { NSCursor.pointingHand.set() }
    override func mouseDown(with event: NSEvent) {
        if let u = url { NSWorkspace.shared.open(u) }
    }
}

// MARK: - Flat (Windows-style) controls

/// Flat push button cell: light/dark bordered rectangle, blue border when it is the default button.
final class FlatButtonCell: NSButtonCell {
    var showsDefaultLook = false
    override func draw(withFrame cellFrame: NSRect, in controlView: NSView) {
        let pressed = isHighlighted
        let enabled = isEnabled
        (pressed ? Theme.buttonPressed : Theme.buttonBackground).setFill()
        cellFrame.fill()
        let border = enabled && showsDefaultLook ? Theme.buttonDefaultBorder : Theme.buttonBorder
        border.setStroke()
        NSBezierPath(rect: cellFrame.insetBy(dx: 0.5, dy: 0.5)).stroke()
        if enabled && showsDefaultLook {
            NSBezierPath(rect: cellFrame.insetBy(dx: 1.5, dy: 1.5)).stroke()
        }
        drawInterior(withFrame: cellFrame, in: controlView)
    }
    override func drawInterior(withFrame cellFrame: NSRect, in controlView: NSView) {
        let para = NSMutableParagraphStyle(); para.alignment = .center; para.lineBreakMode = .byTruncatingTail
        let attrs: [NSAttributedString.Key: Any] = [.font: font ?? Theme.font, .foregroundColor: isEnabled ? Theme.text : Theme.secondaryText, .paragraphStyle: para]
        let size = (title as NSString).size(withAttributes: attrs)
        var r = cellFrame
        r.origin.y = cellFrame.midY - size.height / 2
        r.size.height = size.height
        (title as NSString).draw(in: r, withAttributes: attrs)
    }
    override func highlight(_ flag: Bool, withFrame cellFrame: NSRect, in controlView: NSView) {
        isHighlighted = flag
        controlView.needsDisplay = true
    }
}

/// Push button using FlatButtonCell.
final class FlatButton: NSButton {
    override class var cellClass: AnyClass? { get { FlatButtonCell.self } set {} }
    var showsDefaultLook: Bool {
        get { (cell as? FlatButtonCell)?.showsDefaultLook ?? false }
        set { (cell as? FlatButtonCell)?.showsDefaultLook = newValue; needsDisplay = true }
    }
    convenience init(title: String, target: AnyObject?, action: Selector?) {
        self.init(frame: .zero)
        self.title = title
        self.target = target
        self.action = action
        font = Theme.font
        isBordered = true
        focusRingType = .none
        translatesAutoresizingMaskIntoConstraints = false
        setButtonType(.momentaryPushIn)
    }
    override var intrinsicContentSize: NSSize {
        let w = (title as NSString).size(withAttributes: [.font: font ?? Theme.font]).width + 24
        return NSSize(width: max(72, ceil(w)), height: Theme.controlHeight)
    }
    override func viewDidChangeEffectiveAppearance() { needsDisplay = true }
}

/// Flat drop-down list cell (WizTree's drive combobox): bordered box, icon, title and a small chevron.
final class FlatPopUpCell: NSPopUpButtonCell {
    override func draw(withFrame cellFrame: NSRect, in controlView: NSView) {
        Theme.controlBackground.setFill(); cellFrame.fill()
        let focused = (controlView.window?.firstResponder === controlView) && (controlView.window?.isKeyWindow ?? false)
        (focused ? Theme.controlFocusBorder : Theme.controlBorder).setStroke()
        NSBezierPath(rect: cellFrame.insetBy(dx: 0.5, dy: 0.5)).stroke()
        var x = cellFrame.minX + 5
        let item = (controlView as? NSPopUpButton)?.selectedItem ?? selectedItem
        if let img = item?.image {
            let r = NSRect(x: x, y: cellFrame.midY - 8, width: 16, height: 16)
            img.draw(in: r, from: .zero, operation: .sourceOver, fraction: isEnabled ? 1 : 0.5, respectFlipped: true, hints: nil)
            x += 20
        }
        let para = NSMutableParagraphStyle(); para.lineBreakMode = .byTruncatingTail
        let attrs: [NSAttributedString.Key: Any] = [.font: font ?? Theme.font, .foregroundColor: isEnabled ? Theme.text : Theme.secondaryText, .paragraphStyle: para]
        let title = item?.title ?? ""
        let size = (title as NSString).size(withAttributes: attrs)
        (title as NSString).draw(in: NSRect(x: x, y: cellFrame.midY - size.height / 2, width: max(0, cellFrame.maxX - 20 - x), height: size.height), withAttributes: attrs)
        // chevron
        let cx = cellFrame.maxX - 11, cy = cellFrame.midY - 1
        let p = NSBezierPath()
        p.move(to: NSPoint(x: cx - 3.5, y: cy - 1.5)); p.line(to: NSPoint(x: cx, y: cy + 2)); p.line(to: NSPoint(x: cx + 3.5, y: cy - 1.5))
        p.lineWidth = 1.2
        Theme.secondaryText.setStroke(); p.stroke()
    }
}

/// NSPopUpButton drawn like WizTree's flat combobox.
final class FlatPopUpButton: NSPopUpButton {
    override class var cellClass: AnyClass? { get { FlatPopUpCell.self } set {} }
    override var intrinsicContentSize: NSSize { NSSize(width: NSView.noIntrinsicMetric, height: Theme.controlHeight) }
    override func viewDidChangeEffectiveAppearance() { needsDisplay = true }
    override var acceptsFirstResponder: Bool { true }
    override func becomeFirstResponder() -> Bool { needsDisplay = true; return super.becomeFirstResponder() }
    override func resignFirstResponder() -> Bool { needsDisplay = true; return super.resignFirstResponder() }
    override func keyDown(with event: NSEvent) {
        // Return / Enter scans (WizTree: Enter in the drive combobox starts the scan); space opens the list
        if event.keyCode == 36 || event.keyCode == 76 {
            NSApp.sendAction(#selector(MacTreeActions.mtScan(_:)), to: nil, from: self)
            return
        }
        super.keyDown(with: event)
    }
}

/// Combobox cell with vertically centred text and a single WizTree-style chevron instead of the
/// macOS up/down arrows (needed when the bezel is turned off).
final class FlatComboBoxCell: NSComboBoxCell {
    override func draw(withFrame cellFrame: NSRect, in controlView: NSView) {
        drawInterior(withFrame: cellFrame, in: controlView)
        let cx = cellFrame.maxX - 11, cy = cellFrame.midY - 1
        let p = NSBezierPath()
        p.move(to: NSPoint(x: cx - 3.5, y: cy - 1.5)); p.line(to: NSPoint(x: cx, y: cy + 2)); p.line(to: NSPoint(x: cx + 3.5, y: cy - 1.5))
        p.lineWidth = 1.2
        Theme.secondaryText.setStroke(); p.stroke()
    }
    override func drawingRect(forBounds rect: NSRect) -> NSRect {
        var r = super.drawingRect(forBounds: rect)
        let h = (font ?? Theme.font).ascender - (font ?? Theme.font).descender + 2
        if r.height > h {
            r.origin.y += floor((r.height - h) / 2)
            r.size.height = h
        }
        return r
    }
}

/// Editable combobox with history, drawn like WizTree's flat text field (bordered white/dark box).
final class FlatComboBox: NSComboBox {
    override class var cellClass: AnyClass? { get { FlatComboBoxCell.self } set {} }
    override init(frame: NSRect) {
        super.init(frame: frame)
        isBezeled = false
        isButtonBordered = false
        drawsBackground = false
        focusRingType = .none
        font = Theme.font
        completes = false
        translatesAutoresizingMaskIntoConstraints = false
        numberOfVisibleItems = 12
    }
    required init?(coder: NSCoder) { fatalError() }
    override var intrinsicContentSize: NSSize { NSSize(width: NSView.noIntrinsicMetric, height: Theme.controlHeight) }
    override func draw(_ dirtyRect: NSRect) {
        Theme.controlBackground.setFill(); bounds.fill()
        let focused = currentEditor() != nil && (window?.isKeyWindow ?? false)
        (focused ? Theme.controlFocusBorder : Theme.controlBorder).setStroke()
        NSBezierPath(rect: bounds.insetBy(dx: 0.5, dy: 0.5)).stroke()
        super.draw(dirtyRect)
    }
    override func becomeFirstResponder() -> Bool { needsDisplay = true; return super.becomeFirstResponder() }
    override func textDidEndEditing(_ notification: Notification) { super.textDidEndEditing(notification); needsDisplay = true }
    override func textDidBeginEditing(_ notification: Notification) { super.textDidBeginEditing(notification); needsDisplay = true }
    override func viewDidChangeEffectiveAppearance() { needsDisplay = true }

    /// Adds `value` to the top of the history list (no duplicates, max 20 entries).
    func remember(_ value: String) {
        let v = value.trimmingCharacters(in: .whitespaces)
        guard !v.isEmpty else { return }
        if let i = objectValues.firstIndex(where: { ($0 as? String) == v }) { removeItem(at: i) }
        insertItem(withObjectValue: v, at: 0)
        while numberOfItems > 20 { removeItem(at: numberOfItems - 1) }
    }
    var history: [String] { objectValues.compactMap { $0 as? String } }
}

/// Funnel (filter) icon button drawn like WizTree's.
final class FunnelButton: NSButton {
    override func draw(_ dirtyRect: NSRect) {
        let r = bounds.insetBy(dx: 3, dy: 3)
        let p = NSBezierPath()
        p.move(to: NSPoint(x: r.minX, y: r.minY))
        p.line(to: NSPoint(x: r.maxX, y: r.minY))
        p.line(to: NSPoint(x: r.midX + 1.5, y: r.midY + 0.5))
        p.line(to: NSPoint(x: r.midX + 1.5, y: r.maxY))
        p.line(to: NSPoint(x: r.midX - 1.5, y: r.maxY - 2))
        p.line(to: NSPoint(x: r.midX - 1.5, y: r.midY + 0.5))
        p.close()
        p.lineWidth = 1.2
        p.lineJoinStyle = .round
        let on = state == .on
        if on { Theme.link.withAlphaComponent(0.35).setFill(); p.fill() }
        (on ? Theme.link : Theme.secondaryText).setStroke()
        p.stroke()
    }
    override var isFlipped: Bool { true }
    override func viewDidChangeEffectiveAppearance() { needsDisplay = true }
}

// MARK: - Tab strip

/// Windows-style tab strip ("Tree View | File View | About"). The strip overlaps the content border by
/// 1 px so the active (raised) tab connects to the content area.
final class TabStripView: NSView {
    var titles: [String] = [] { didSet { needsDisplay = true } }
    var selectedIndex = 0 { didSet { needsDisplay = true } }
    var onSelect: ((Int) -> Void)?
    private var tabRects: [NSRect] = []

    override var isFlipped: Bool { true }
    override var intrinsicContentSize: NSSize { NSSize(width: NSView.noIntrinsicMetric, height: Theme.controlHeight + 2) }

    override func draw(_ dirtyRect: NSRect) {
        tabRects = []
        var x: CGFloat = 2
        let font = Theme.font
        let h = bounds.height
        // inactive tabs first, then the active one on top
        var order = Array(titles.indices)
        if titles.indices.contains(selectedIndex) { order.removeAll { $0 == selectedIndex }; order.append(selectedIndex) }
        var rects: [NSRect] = []
        for t in titles {
            let size = (t as NSString).size(withAttributes: [.font: font])
            let w = ceil(size.width) + 14
            rects.append(NSRect(x: x, y: 0, width: w, height: h))
            x += w
        }
        for i in order {
            let selected = i == selectedIndex
            let full = rects[i]
            let r = selected ? NSRect(x: full.minX - 1, y: 0, width: full.width + 2, height: h) : NSRect(x: full.minX, y: 2, width: full.width, height: h - 3)
            (selected ? Theme.tabActiveBackground : Theme.tabInactiveBackground).setFill()
            r.fill()
            (selected ? Theme.tabBorder : Theme.tabBorder.withAlphaComponent(0.7)).setStroke()
            let p = NSBezierPath()
            p.move(to: NSPoint(x: r.minX + 0.5, y: r.maxY))
            p.line(to: NSPoint(x: r.minX + 0.5, y: r.minY + 0.5))
            p.line(to: NSPoint(x: r.maxX - 0.5, y: r.minY + 0.5))
            p.line(to: NSPoint(x: r.maxX - 0.5, y: r.maxY))
            p.lineWidth = 1
            p.stroke()
            let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: Theme.text]
            let size = (titles[i] as NSString).size(withAttributes: attrs)
            let ty = selected ? (h - 1 - size.height) / 2 : r.minY + (r.height - size.height) / 2
            (titles[i] as NSString).draw(at: NSPoint(x: full.minX + 7, y: ty), withAttributes: attrs)
        }
        tabRects = rects
    }

    override func mouseDown(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        for (i, r) in tabRects.enumerated() where r.contains(p) {
            if i != selectedIndex {
                selectedIndex = i
                onSelect?(i)
            }
            return
        }
    }
    override func viewDidChangeEffectiveAppearance() { needsDisplay = true }
}

/// Container that shows one of several child views (tabless tab view).
final class SwitchView: NSView {
    private(set) var views: [NSView] = []
    var selectedIndex = 0 { didSet { updateVisibility() } }

    func setViews(_ v: [NSView]) {
        views.forEach { $0.removeFromSuperview() }
        views = v
        for view in v {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
            NSLayoutConstraint.activate([
                view.leadingAnchor.constraint(equalTo: leadingAnchor), view.trailingAnchor.constraint(equalTo: trailingAnchor),
                view.topAnchor.constraint(equalTo: topAnchor), view.bottomAnchor.constraint(equalTo: bottomAnchor),
            ])
        }
        updateVisibility()
    }
    private func updateVisibility() {
        for (i, v) in views.enumerated() { v.isHidden = i != selectedIndex }
    }
}

// MARK: - Grid cells

/// Value cell used in grids: right-aligned text with WizTree formatting.
final class GridTextCell: NSTableCellView {
    static func unreadable(in table: NSTableView, column: NSTableColumn) -> GridTextCell? {
        let key = column.identifier.rawValue
        switch key {
        case "percent", "size", "allocated", "items", "files", "folders": break
        default: return nil
        }
        let id = NSUserInterfaceItemIdentifier("unreadable." + key)
        let cell = table.makeView(withIdentifier: id, owner: nil) as? GridTextCell ?? GridTextCell(frame: .zero)
        cell.identifier = id
        cell.label.font = key == "percent" ? Theme.smallFont : Theme.font
        cell.label.alignment = key == "percent" ? .center : .right
        cell.label.stringValue = key == "percent" ? "Unreadable" : "—"
        cell.toolTip = "MacTree couldn’t read this folder. Its size and item counts are unknown."
        return cell
    }

    let label = NSTextField(labelWithString: "")
    override init(frame: NSRect) {
        super.init(frame: frame)
        label.translatesAutoresizingMaskIntoConstraints = false
        label.font = Theme.font
        label.lineBreakMode = .byTruncatingTail
        label.cell?.truncatesLastVisibleLine = true
        label.textColor = Theme.gridText
        addSubview(label)
        textField = label
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 4),
            label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -4),
            label.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }
    required init?(coder: NSCoder) { fatalError() }

    override var backgroundStyle: NSView.BackgroundStyle {
        didSet { label.textColor = backgroundStyle == .emphasized ? Theme.selectionText : Theme.gridText }
    }
}

/// Icon + text cell for name columns.
final class GridIconTextCell: NSTableCellView {
    let icon = NSImageView()
    let label = NSTextField(labelWithString: "")
    var leadingConstraint: NSLayoutConstraint!
    override init(frame: NSRect) {
        super.init(frame: frame)
        icon.translatesAutoresizingMaskIntoConstraints = false
        icon.imageScaling = .scaleProportionallyDown
        label.translatesAutoresizingMaskIntoConstraints = false
        label.font = Theme.font
        label.lineBreakMode = .byTruncatingTail
        label.cell?.truncatesLastVisibleLine = true
        label.textColor = Theme.gridText
        addSubview(icon); addSubview(label)
        imageView = icon; textField = label
        leadingConstraint = icon.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 2)
        NSLayoutConstraint.activate([
            leadingConstraint,
            icon.centerYAnchor.constraint(equalTo: centerYAnchor),
            icon.widthAnchor.constraint(equalToConstant: 16), icon.heightAnchor.constraint(equalToConstant: 16),
            label.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 4),
            label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -2),
            label.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }
    required init?(coder: NSCoder) { fatalError() }

    private var text: String?
    /// Change mark of the row: `.deleted` draws the name struck through in red, `.changed` in red.
    private(set) var mark: NodeFlags = []

    /// Sets the text together with its change mark (set the font before calling this).
    func setText(_ text: String, mark: NodeFlags = []) {
        self.text = text
        self.mark = mark.intersection(NodeFlags.changeMarks)
        applyStyle()
    }

    private func applyStyle() {
        let selected = backgroundStyle == .emphasized
        let resolvedText = text ?? label.stringValue
        if mark.isEmpty {
            if let t = text { label.stringValue = t }
            label.textColor = selected ? Theme.selectionText : Theme.gridText
            return
        }
        let para = NSMutableParagraphStyle()
        para.lineBreakMode = .byTruncatingTail
        let color = selected ? Theme.selectionText : Theme.changedText
        var attrs: [NSAttributedString.Key: Any] = [.font: label.font ?? Theme.font, .foregroundColor: color, .paragraphStyle: para]
        if mark.contains(.deleted) {
            attrs[.strikethroughStyle] = NSUnderlineStyle.single.rawValue
            attrs[.strikethroughColor] = color
        }
        label.attributedStringValue = NSAttributedString(string: resolvedText, attributes: attrs)
    }

    override var backgroundStyle: NSView.BackgroundStyle {
        didSet { applyStyle() }
    }
}

/// "% of Parent" bar cell: bordered box, filled proportionally, percent text right-aligned inside.
final class PercentBarCell: NSTableCellView {
    var percent: Double = 0 { didSet { needsDisplay = true } }
    var text: String = "" { didSet { needsDisplay = true } }
    var selected = false { didSet { needsDisplay = true } }

    override func draw(_ dirtyRect: NSRect) {
        let box = bounds.insetBy(dx: 3, dy: 3)
        guard box.width > 4 else { return }
        Theme.percentBarBackground.setFill()
        box.fill()
        let fillW = (box.width - 2) * CGFloat(max(0, min(100, percent)) / 100)
        if fillW > 0 {
            Theme.percentBarFill.setFill()
            NSRect(x: box.minX + 1, y: box.minY + 1, width: fillW, height: box.height - 2).fill()
        }
        Theme.percentBarBorder.setStroke()
        NSBezierPath(rect: box.insetBy(dx: 0.5, dy: 0.5)).stroke()
        let attrs: [NSAttributedString.Key: Any] = [.font: Theme.font, .foregroundColor: Theme.gridText]
        let size = (text as NSString).size(withAttributes: attrs)
        (text as NSString).draw(at: NSPoint(x: box.maxX - size.width - 4, y: box.midY - size.height / 2), withAttributes: attrs)
    }
    override var backgroundStyle: NSView.BackgroundStyle { didSet { needsDisplay = true } }
    override func viewDidChangeEffectiveAppearance() { needsDisplay = true }
}

/// Table header cell with WizTree colours (flat, bordered, sort triangle right after the title).
final class FlatHeaderCell: NSTableHeaderCell {
    /// The column this cell belongs to and whether it is the current sort column.
    private func sortState(in controlView: NSView) -> (sorted: Bool, ascending: Bool) {
        guard let header = controlView as? NSTableHeaderView, let table = header.tableView else { return (false, false) }
        guard let col = table.tableColumns.first(where: { $0.headerCell === self }) else { return (false, false) }
        guard let d = table.sortDescriptors.first, d.key == col.identifier.rawValue else { return (false, false) }
        return (true, d.ascending)
    }

    override func draw(withFrame cellFrame: NSRect, in controlView: NSView) {
        let (sorted, ascending) = sortState(in: controlView)
        (sorted ? Theme.gridHeaderSortedBackground : Theme.gridHeaderBackground).setFill()
        cellFrame.fill()
        Theme.gridHeaderBorder.setFill()
        NSRect(x: cellFrame.maxX - 1, y: cellFrame.minY, width: 1, height: cellFrame.height).fill()
        NSRect(x: cellFrame.minX, y: cellFrame.maxY - 1, width: cellFrame.width, height: 1).fill()
        var textFrame = cellFrame
        if sorted {
            textFrame.size.width -= 12
            drawSortIndicator(withFrame: cellFrame, in: controlView, ascending: ascending, priority: 0)
        }
        drawInterior(withFrame: textFrame, in: controlView)
    }

    override func drawInterior(withFrame cellFrame: NSRect, in controlView: NSView) {
        let title = stringValue
        let para = NSMutableParagraphStyle()
        para.alignment = alignment
        para.lineBreakMode = .byTruncatingTail
        let attrs: [NSAttributedString.Key: Any] = [.font: Theme.font, .foregroundColor: Theme.gridHeaderText, .paragraphStyle: para]
        var r = cellFrame.insetBy(dx: 4, dy: 0)
        let size = (title as NSString).size(withAttributes: attrs)
        r.origin.y = cellFrame.midY - size.height / 2
        r.size.height = size.height
        (title as NSString).draw(in: r, withAttributes: attrs)
    }

    override func drawSortIndicator(withFrame cellFrame: NSRect, in controlView: NSView, ascending: Bool, priority: Int) {
        // small triangle at the right edge like WizTree ("Allocated ▼")
        let cx = cellFrame.maxX - 9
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

    override func highlight(_ flag: Bool, withFrame cellFrame: NSRect, in controlView: NSView) {
        draw(withFrame: cellFrame, in: controlView)
    }
}

/// Header view that paints the empty area right of the last column in the header colour.
final class FlatHeaderView: NSTableHeaderView {
    override func draw(_ dirtyRect: NSRect) {
        Theme.gridHeaderBackground.setFill(); bounds.fill()
        Theme.gridHeaderBorder.setFill()
        NSRect(x: 0, y: bounds.maxY - 1, width: bounds.width, height: 1).fill()
        super.draw(dirtyRect)
    }
    override func viewDidChangeEffectiveAppearance() { needsDisplay = true }
}

extension NSTableView {
    /// Removes columns whose identifier duplicates an earlier column's. The "NSTableView Columns v3"
    /// autosave restore can re-add archived columns next to the programmatically created ones, which
    /// makes the grid grow by one column set per launch (and renders it blank).
    func removeDuplicateColumns() {
        var seen = Set<String>()
        for col in tableColumns where !seen.insert(col.identifier.rawValue).inserted {
            removeTableColumn(col)
        }
    }

    /// Applies WizTree's flat grid styling (call again after a theme / font-size / tweak change).
    func applyMacTreeStyle() {
        removeDuplicateColumns()
        backgroundColor = Theme.gridBackground
        usesAlternatingRowBackgroundColors = AppModel.shared.options.alternateRowColors
        gridStyleMask = AppModel.shared.options.gridHorizontalLines ? [.solidHorizontalGridLineMask] : []
        gridColor = Theme.gridLine
        rowHeight = Theme.rowHeight
        intercellSpacing = NSSize(width: 0, height: 0)
        if #available(macOS 11.0, *) { style = .plain }
        selectionHighlightStyle = .regular
        allowsColumnReordering = true
        allowsColumnResizing = true
        allowsMultipleSelection = true
        focusRingType = .none
        if headerView != nil && !(headerView is FlatHeaderView) {
            headerView = FlatHeaderView()
        }
        headerView?.wantsLayer = true
        if let h = headerView { h.frame.size.height = Theme.rowHeight }
        for col in tableColumns {
            if let existing = col.headerCell as? FlatHeaderCell {
                existing.stringValue = col.title
            } else {
                let cell = FlatHeaderCell(textCell: col.title)
                cell.alignment = col.headerCell.alignment
                col.headerCell = cell
            }
        }
        headerView?.needsDisplay = true
        enclosingScrollView?.backgroundColor = Theme.gridBackground
        enclosingScrollView?.tile()
    }
}

/// Row view drawing WizTree's selection colour (selection stays blue when the grid is not focused).
final class FlatRowView: NSTableRowView {
    override func drawSelection(in dirtyRect: NSRect) {
        if selectionHighlightStyle != .none {
            Theme.selection.setFill()
            bounds.fill()
        }
    }
    override func drawBackground(in dirtyRect: NSRect) {
        if isSelected {
            Theme.selection.setFill(); bounds.fill(); return
        }
        (isGroupRowStyle ? Theme.gridBackground : backgroundColor).setFill()
        bounds.fill()
        // sorted column gets a slightly different background (WizTree)
        if let table = superview as? NSTableView, let key = table.sortDescriptors.first?.key,
           let idx = table.tableColumns.firstIndex(where: { $0.identifier.rawValue == key && !$0.isHidden }) {
            let r = table.rect(ofColumn: idx)
            Theme.gridSortedColumn.setFill()
            NSRect(x: r.minX, y: 0, width: r.width, height: bounds.height).fill()
        }
    }
    override var isEmphasized: Bool { get { true } set {} }
    override func viewDidChangeEffectiveAppearance() { needsDisplay = true }
}
