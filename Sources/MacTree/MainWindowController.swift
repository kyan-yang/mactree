import AppKit
import UniformTypeIdentifiers

/// Main window: Return anywhere outside a text field starts the scan (WizTree: Enter in the combobox / window).
final class MacTreeWindow: NSWindow {
    /// Headless verification parks the window off-screen; allow that frame.
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect {
        if AppDelegate.headless { return frameRect }
        return super.constrainFrameRect(frameRect, to: screen)
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if (event.keyCode == 36 || event.keyCode == 76), event.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty {
            if firstResponder is NSTextView || firstResponder is NSTextField { return super.performKeyEquivalent(with: event) }
            if let wc = windowController as? MainWindowController, wc.handleReturnKey() { return true }
        }
        return super.performKeyEquivalent(with: event)
    }
}

/// The main MacTree window: header (Select/Scan, selection info, about box), optional filter rows,
/// tab strip (Tree View / File View / About), the views, and the status bar.
final class MainWindowController: NSWindowController, NSWindowDelegate, MacTreeActions, NSMenuItemValidation {
    let model = AppModel.shared
    private let firstScan = FirstScanView()
    private let workspace = NSView()
    private let scanNotice = NSStackView()
    private let noticeText = makeLabel("")
    private let reviewAccess = NSButton(title: "Full Disk Access…", target: nil, action: nil)

    // Header — left panel
    private let selectLabel = makeLabel("Select:")
    private let drivePopup = FlatPopUpButton(frame: .zero, pullsDown: false)
    private let scanButton = FlatButton(title: "Scan", target: nil, action: nil)
    private let scanStatusLabel = makeLabel("")
    private let funnelButton = FunnelButton(frame: .zero)
    private let progressBar = FlatProgressBar()
    private var leftPanel: PanelBox!
    // Header — middle panel
    private let selectionValue = makeLabel("", bold: true)
    private let totalValue = makeLabel("", bold: true, align: .right)
    private let usedValue = makeLabel("", bold: true, align: .right)
    private let usedPercent = makeLabel("", bold: true)
    private let freeValue = makeLabel("", bold: true, align: .right)
    private let freePercent = makeLabel("", bold: true)
    private var midLabels: [NSTextField] = []
    // Header — right panel
    private let aboutTitle = makeLabel(AboutInfo.title, bold: true, size: Theme.fontSize + 4)
    private var aboutLines: [NSTextField] = []
    private var headerHeight: NSLayoutConstraint!

    // Filter rows
    private let filterBar = NSView()
    private var filterBarHeight: NSLayoutConstraint!
    private let includeLabel = makeLabel("Include Filter:")
    private let excludeLabel = makeLabel("Exclude Filter:")
    private let includeField = FlatComboBox()
    private let excludeField = FlatComboBox()
    private let matchNameRadio = NSButton(radioButtonWithTitle: "Match file name only", target: nil, action: nil)
    private let matchPathRadio = NSButton(radioButtonWithTitle: "Match entire path", target: nil, action: nil)
    private let clearFilterButton = FlatButton(title: "Clear", target: nil, action: nil)
    private let applyFilterButton = FlatButton(title: "Apply Filter", target: nil, action: nil)
    private var filterRowConstraints: [NSLayoutConstraint] = []

    // Tabs & content
    private let tabStrip = TabStripView()
    private let contentBox = BorderedBox(border: Theme.contentBorder, fill: Theme.windowBackground)
    private let switchView = SwitchView()
    let treeViewController = TreeViewController()
    let fileTypesViewController = FileTypesViewController()
    let fileViewController = FileViewController()
    let treemapView = TreemapView()
    private let treemapLabel = makeLabel("", align: .center)
    private let treemapContainer = NSView()
    private let treemapFrame = BorderedBox(border: Theme.treemapBorder, fill: nil)
    private let aboutView = AboutView()
    private var verticalSplit: NSSplitView!
    private var horizontalSplit: NSSplitView!
    private var tabStripHeight: NSLayoutConstraint!

    // Status bar
    private let statusBar = ColorView(color: Theme.statusBackground)
    private let statusLeft = makeLabel("")
    private let statusRight = makeLabel("", align: .right)
    private var statusHeight: NSLayoutConstraint!

    private var observers: [NSObjectProtocol] = []
    private var wheelMonitor: Any?
    private var wheelAccumulator: CGFloat = 0

    init() {
        let window = MacTreeWindow(contentRect: NSRect(x: 0, y: 0, width: 1192, height: 620),
                                   styleMask: [.titled, .closable, .miniaturizable, .resizable],
                                   backing: .buffered, defer: false)
        window.title = "MacTree"
        window.minSize = NSSize(width: 900, height: 480)
        window.center()
        window.setFrameAutosaveName("MacTreeMainWindow")
        window.backgroundColor = Theme.windowBackground
        window.tabbingMode = .disallowed
        super.init(window: window)
        window.delegate = self
        buildUI()
        for t in [treeViewController.outlineView, fileViewController.tableView, fileTypesViewController.tableView] { t.removeDuplicateColumns() }
        observe()
        refreshDriveList()
        updateHeader()
        updateStatusBar()
        applyOptionsToLayout()
        installWheelMonitor()
        showFirstScan(.ready)
    }

    required init?(coder: NSCoder) { fatalError() }

    deinit {
        observers.forEach { NotificationCenter.default.removeObserver($0) }
        if let m = wheelMonitor { NSEvent.removeMonitor(m) }
    }

    override func showWindow(_ sender: Any?) {
        super.showWindow(sender)
        window?.layoutIfNeeded()
        applyInitialSplitPositions()
    }

    /// First launch: tree grid ≈ 60% of the height, file types panel ≈ 270 px wide (like WizTree's defaults).
    private func applyInitialSplitPositions() {
        let d = UserDefaults.standard
        if d.object(forKey: "NSSplitView Subview Frames MacTreeVSplit") == nil {
            let h = verticalSplit.bounds.height
            if h > 100 { verticalSplit.setPosition(floor(h * 0.60), ofDividerAt: 0) }
        }
        if d.object(forKey: "NSSplitView Subview Frames MacTreeHSplit") == nil {
            let w = horizontalSplit.bounds.width
            if w > 400 { horizontalSplit.setPosition(w - 272, ofDividerAt: 0) }
        }
    }

    // MARK: - UI construction

    private func buildUI() {
        guard let window = window else { return }
        let root = DropTargetView(frame: window.contentView?.bounds ?? .zero)
        root.onDropFolder = { [weak self] path in self?.scanDroppedFolder(path) }
        window.contentView = root
        root.wantsLayer = true
        for view in [workspace, firstScan] {
            view.translatesAutoresizingMaskIntoConstraints = false
            root.addSubview(view)
            NSLayoutConstraint.activate([
                view.leadingAnchor.constraint(equalTo: root.leadingAnchor),
                view.trailingAnchor.constraint(equalTo: root.trailingAnchor),
                view.topAnchor.constraint(equalTo: root.topAnchor),
                view.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            ])
        }
        firstScan.diskPicker.target = self
        firstScan.diskPicker.action = #selector(driveChanged(_:))
        firstScan.scan.target = self
        firstScan.scan.action = #selector(mtScan(_:))
        firstScan.folder.target = self
        firstScan.folder.action = #selector(mtSelectFolder(_:))
        firstScan.settings.target = self
        firstScan.settings.action = #selector(mtDiskAccess(_:))
        firstScan.cancel.target = self
        firstScan.cancel.action = #selector(mtCancelScan(_:))
        let content = workspace

        let header = buildHeader()
        let filter = buildFilterBar()
        let tabs = buildTabs()
        let status = buildStatusBar()

        for v in [header, filter, tabs, status] {
            v.translatesAutoresizingMaskIntoConstraints = false
            content.addSubview(v)
        }
        headerHeight = header.heightAnchor.constraint(equalToConstant: 82)
        statusHeight = status.heightAnchor.constraint(equalToConstant: 22)
        NSLayoutConstraint.activate([
            header.topAnchor.constraint(equalTo: content.topAnchor, constant: 4),
            header.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 6),
            header.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -6),
            headerHeight,

            filter.topAnchor.constraint(equalTo: header.bottomAnchor, constant: 2),
            filter.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 6),
            filter.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -6),

            tabs.topAnchor.constraint(equalTo: filter.bottomAnchor, constant: 2),
            tabs.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 6),
            tabs.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -6),
            tabs.bottomAnchor.constraint(equalTo: status.topAnchor, constant: -3),

            status.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            status.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            status.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            statusHeight,
        ])
    }

    private func buildHeader() -> NSView {
        let container = NSView()

        // --- Left panel: Select / Scan / status / progress
        let left = PanelBox()
        leftPanel = left
        drivePopup.translatesAutoresizingMaskIntoConstraints = false
        drivePopup.font = Theme.font
        drivePopup.target = self
        drivePopup.action = #selector(driveChanged(_:))
        drivePopup.toolTip = "Select the drive or folder to scan"
        scanButton.target = self
        scanButton.action = #selector(mtScan(_:))
        scanButton.showsDefaultLook = true
        scanStatusLabel.font = Theme.font
        funnelButton.translatesAutoresizingMaskIntoConstraints = false
        funnelButton.isBordered = false
        funnelButton.title = ""
        funnelButton.setButtonType(.toggle)
        funnelButton.target = self
        funnelButton.action = #selector(mtToggleFilterBar(_:))
        funnelButton.toolTip = "Filter Scan Results (⌃⇧F)"
        progressBar.translatesAutoresizingMaskIntoConstraints = false
        for v in [selectLabel, drivePopup, scanButton, scanStatusLabel, funnelButton, progressBar] { left.addSubview(v) }
        NSLayoutConstraint.activate([
            selectLabel.leadingAnchor.constraint(equalTo: left.leadingAnchor, constant: 7),
            selectLabel.centerYAnchor.constraint(equalTo: drivePopup.centerYAnchor),
            drivePopup.leadingAnchor.constraint(equalTo: left.leadingAnchor, constant: 80),
            drivePopup.topAnchor.constraint(equalTo: left.topAnchor, constant: 9),
            drivePopup.trailingAnchor.constraint(equalTo: scanButton.leadingAnchor, constant: -6),
            scanButton.trailingAnchor.constraint(equalTo: left.trailingAnchor, constant: -6),
            scanButton.centerYAnchor.constraint(equalTo: drivePopup.centerYAnchor),
            scanButton.widthAnchor.constraint(equalToConstant: 68),
            scanButton.heightAnchor.constraint(equalTo: drivePopup.heightAnchor),
            scanStatusLabel.leadingAnchor.constraint(equalTo: left.leadingAnchor, constant: 7),
            scanStatusLabel.centerYAnchor.constraint(equalTo: left.topAnchor, constant: 49),
            scanStatusLabel.trailingAnchor.constraint(lessThanOrEqualTo: funnelButton.leadingAnchor, constant: -4),
            funnelButton.trailingAnchor.constraint(equalTo: left.trailingAnchor, constant: -8),
            funnelButton.centerYAnchor.constraint(equalTo: left.topAnchor, constant: 45),
            funnelButton.widthAnchor.constraint(equalToConstant: 20), funnelButton.heightAnchor.constraint(equalToConstant: 20),
            progressBar.leadingAnchor.constraint(equalTo: left.leadingAnchor, constant: 6),
            progressBar.trailingAnchor.constraint(equalTo: left.trailingAnchor, constant: -6),
            progressBar.bottomAnchor.constraint(equalTo: left.bottomAnchor, constant: -6),
            progressBar.heightAnchor.constraint(equalToConstant: 14),
        ])

        // --- Middle panel: Selection / Total / Used / Free
        let mid = PanelBox()
        let l1 = makeLabel("Selection:"), l2 = makeLabel("Total Space:"), l3 = makeLabel("Space Used:"), l4 = makeLabel("Space Free:")
        midLabels = [l1, l2, l3, l4]
        for v in [l1, l2, l3, l4, selectionValue, totalValue, usedValue, usedPercent, freeValue, freePercent] { mid.addSubview(v) }
        let rowY: [CGFloat] = [13, 32, 51, 70]   // row centres (WizTree: 19 px apart)
        for (i, l) in midLabels.enumerated() {
            NSLayoutConstraint.activate([
                l.leadingAnchor.constraint(equalTo: mid.leadingAnchor, constant: 8),
                l.centerYAnchor.constraint(equalTo: mid.topAnchor, constant: rowY[i]),
            ])
        }
        // values are right-aligned to one edge (x = 192), the percent column starts at x = 202
        let valueLeft: CGFloat = 112, valueRight: CGFloat = 192, percentLeft: CGFloat = 202
        selectionValue.lineBreakMode = .byTruncatingMiddle
        NSLayoutConstraint.activate([
            selectionValue.leadingAnchor.constraint(equalTo: mid.leadingAnchor, constant: valueLeft),
            selectionValue.trailingAnchor.constraint(lessThanOrEqualTo: mid.trailingAnchor, constant: -6),
            selectionValue.centerYAnchor.constraint(equalTo: l1.centerYAnchor),
        ])
        for (v, l) in [(totalValue, l2), (usedValue, l3), (freeValue, l4)] {
            NSLayoutConstraint.activate([
                v.leadingAnchor.constraint(equalTo: mid.leadingAnchor, constant: valueLeft),
                v.trailingAnchor.constraint(equalTo: mid.leadingAnchor, constant: valueRight),
                v.centerYAnchor.constraint(equalTo: l.centerYAnchor),
            ])
        }
        for (p, l) in [(usedPercent, l3), (freePercent, l4)] {
            NSLayoutConstraint.activate([
                p.leadingAnchor.constraint(equalTo: mid.leadingAnchor, constant: percentLeft),
                p.centerYAnchor.constraint(equalTo: l.centerYAnchor),
            ])
        }

        // --- Right panel: icon + version
        let right = PanelBox()
        let icon = NSImageView()
        icon.translatesAutoresizingMaskIntoConstraints = false
        icon.image = NSApp.applicationIconImage
        icon.imageScaling = .scaleProportionallyUpOrDown
        let line3 = LinkLabel(AboutInfo.website, url: URL(string: "https://" + AboutInfo.website), size: Theme.fontSize - 1)
        let line4 = makeLabel(AboutInfo.license, size: Theme.fontSize - 1)
        aboutLines = [line3, line4]
        for v in [aboutTitle, line3, line4] {
            v.setContentCompressionResistancePriority(.required, for: .horizontal)
            v.setContentHuggingPriority(.required, for: .horizontal)
        }
        for v in [icon, aboutTitle, line3, line4] { right.addSubview(v) }
        NSLayoutConstraint.activate([
            icon.leadingAnchor.constraint(equalTo: right.leadingAnchor, constant: 4),
            icon.topAnchor.constraint(equalTo: right.topAnchor, constant: 6),
            icon.widthAnchor.constraint(equalToConstant: 60), icon.heightAnchor.constraint(equalToConstant: 60),
            aboutTitle.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 8),
            aboutTitle.topAnchor.constraint(equalTo: right.topAnchor, constant: 14),
            aboutTitle.trailingAnchor.constraint(lessThanOrEqualTo: right.trailingAnchor, constant: -6),
            line3.leadingAnchor.constraint(equalTo: aboutTitle.leadingAnchor), line3.topAnchor.constraint(equalTo: aboutTitle.bottomAnchor, constant: 3),
            line3.trailingAnchor.constraint(lessThanOrEqualTo: right.trailingAnchor, constant: -6),
            line4.leadingAnchor.constraint(equalTo: right.leadingAnchor, constant: 5), line4.bottomAnchor.constraint(equalTo: right.bottomAnchor, constant: -4),
            line4.trailingAnchor.constraint(lessThanOrEqualTo: right.trailingAnchor, constant: -6),
        ])

        for p in [left, mid, right] { p.translatesAutoresizingMaskIntoConstraints = false; container.addSubview(p) }
        let rightWidth = right.widthAnchor.constraint(equalToConstant: 244)
        rightWidth.priority = .defaultHigh   // grows when the text needs more room (nothing may be truncated)
        NSLayoutConstraint.activate([
            left.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            left.topAnchor.constraint(equalTo: container.topAnchor), left.bottomAnchor.constraint(equalTo: container.bottomAnchor),
            left.widthAnchor.constraint(equalToConstant: 366),
            mid.leadingAnchor.constraint(equalTo: left.trailingAnchor, constant: 3),
            mid.topAnchor.constraint(equalTo: container.topAnchor), mid.bottomAnchor.constraint(equalTo: container.bottomAnchor),
            right.leadingAnchor.constraint(equalTo: mid.trailingAnchor, constant: 3),
            right.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            right.topAnchor.constraint(equalTo: container.topAnchor), right.bottomAnchor.constraint(equalTo: container.bottomAnchor),
            rightWidth,
            right.widthAnchor.constraint(greaterThanOrEqualToConstant: 244),
        ])
        return container
    }

    private func buildFilterBar() -> NSView {
        filterBar.translatesAutoresizingMaskIntoConstraints = false
        filterBarHeight = filterBar.heightAnchor.constraint(equalToConstant: 0)
        filterBarHeight.isActive = true
        filterBar.clipsToBounds = true
        for f in [includeField, excludeField] {
            f.target = self
            f.action = #selector(applyFilter(_:))
        }
        includeField.toolTip = "Only files/folders matching this filter are shown.\nWildcards * ? — space = AND, | = OR, ! = NOT, >100m (size), a>1g (allocated), >2024/01/01 (date), =folder, /regex"
        excludeField.toolTip = "Files/folders matching this filter are hidden"
        let d = UserDefaults.standard
        (d.stringArray(forKey: "mactree.filterHistory.include") ?? []).reversed().forEach { includeField.remember($0) }
        (d.stringArray(forKey: "mactree.filterHistory.exclude") ?? []).reversed().forEach { excludeField.remember($0) }
        for r in [matchNameRadio, matchPathRadio] {
            r.translatesAutoresizingMaskIntoConstraints = false
            r.font = Theme.font
            r.target = self; r.action = #selector(matchModeChanged(_:))
            r.focusRingType = .none
        }
        matchNameRadio.state = .on
        clearFilterButton.target = self; clearFilterButton.action = #selector(clearFilter(_:))
        applyFilterButton.target = self; applyFilterButton.action = #selector(applyFilter(_:))
        applyFilterButton.showsDefaultLook = true
        for v in [includeLabel, excludeLabel, includeField, excludeField, matchNameRadio, matchPathRadio, clearFilterButton, applyFilterButton] { filterBar.addSubview(v) }
        NSLayoutConstraint.activate([
            includeLabel.leadingAnchor.constraint(equalTo: filterBar.leadingAnchor, constant: 6),
            includeLabel.centerYAnchor.constraint(equalTo: includeField.centerYAnchor),
            excludeLabel.leadingAnchor.constraint(equalTo: filterBar.leadingAnchor, constant: 6),
            excludeLabel.centerYAnchor.constraint(equalTo: excludeField.centerYAnchor),
            includeField.leadingAnchor.constraint(equalTo: filterBar.leadingAnchor, constant: 110),
            includeField.topAnchor.constraint(equalTo: filterBar.topAnchor, constant: 2),
            includeField.trailingAnchor.constraint(equalTo: matchNameRadio.leadingAnchor, constant: -10),
            excludeField.leadingAnchor.constraint(equalTo: includeField.leadingAnchor),
            excludeField.topAnchor.constraint(equalTo: includeField.bottomAnchor, constant: 3),
            excludeField.trailingAnchor.constraint(equalTo: includeField.trailingAnchor),
            matchNameRadio.centerYAnchor.constraint(equalTo: includeField.centerYAnchor),
            matchNameRadio.trailingAnchor.constraint(equalTo: clearFilterButton.leadingAnchor, constant: -16),
            matchNameRadio.widthAnchor.constraint(greaterThanOrEqualToConstant: 150),
            matchPathRadio.centerYAnchor.constraint(equalTo: excludeField.centerYAnchor),
            matchPathRadio.leadingAnchor.constraint(equalTo: matchNameRadio.leadingAnchor),
            clearFilterButton.trailingAnchor.constraint(equalTo: filterBar.trailingAnchor, constant: -2),
            clearFilterButton.centerYAnchor.constraint(equalTo: includeField.centerYAnchor),
            clearFilterButton.widthAnchor.constraint(equalToConstant: 92),
            clearFilterButton.heightAnchor.constraint(equalTo: includeField.heightAnchor),
            applyFilterButton.trailingAnchor.constraint(equalTo: filterBar.trailingAnchor, constant: -2),
            applyFilterButton.centerYAnchor.constraint(equalTo: excludeField.centerYAnchor),
            applyFilterButton.widthAnchor.constraint(equalToConstant: 92),
            applyFilterButton.heightAnchor.constraint(equalTo: excludeField.heightAnchor),
        ])
        return filterBar
    }

    private func buildTabs() -> NSView {
        let container = NSView()
        tabStrip.translatesAutoresizingMaskIntoConstraints = false
        tabStrip.titles = ["Tree View", "File View", "About"]
        tabStrip.onSelect = { [weak self] i in self?.model.activeTab = MainTab(rawValue: i) ?? .treeView }
        contentBox.translatesAutoresizingMaskIntoConstraints = false
        switchView.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(contentBox)
        container.addSubview(tabStrip)   // on top: the active tab covers the content's top border
        contentBox.addSubview(switchView)

        let retry = NSButton(title: "Rescan", target: self, action: #selector(rescanDisplayedResult))
        reviewAccess.target = self
        reviewAccess.action = #selector(mtDiskAccess(_:))
        scanNotice.translatesAutoresizingMaskIntoConstraints = false
        scanNotice.spacing = 8
        scanNotice.alignment = .centerY
        let warning = NSImageView()
        warning.image = NSImage(systemSymbolName: "exclamationmark.triangle.fill", accessibilityDescription: "Incomplete scan")
        warning.contentTintColor = .systemOrange
        scanNotice.addArrangedSubview(warning)
        scanNotice.addArrangedSubview(noticeText)
        for button in [reviewAccess, retry] {
            button.bezelStyle = .rounded
            button.controlSize = .small
            scanNotice.addArrangedSubview(button)
        }
        scanNotice.isHidden = true
        container.addSubview(scanNotice)
        tabStripHeight = tabStrip.heightAnchor.constraint(equalToConstant: Theme.controlHeight + 2)
        NSLayoutConstraint.activate([
            tabStrip.topAnchor.constraint(equalTo: container.topAnchor),
            tabStrip.leadingAnchor.constraint(equalTo: container.leadingAnchor), tabStrip.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            tabStripHeight,
            scanNotice.centerYAnchor.constraint(equalTo: tabStrip.centerYAnchor),
            scanNotice.trailingAnchor.constraint(equalTo: tabStrip.trailingAnchor, constant: -4),
            contentBox.topAnchor.constraint(equalTo: tabStrip.bottomAnchor, constant: -1),
            contentBox.leadingAnchor.constraint(equalTo: container.leadingAnchor), contentBox.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            contentBox.bottomAnchor.constraint(equalTo: container.bottomAnchor),
            switchView.topAnchor.constraint(equalTo: contentBox.topAnchor, constant: 1),
            switchView.leadingAnchor.constraint(equalTo: contentBox.leadingAnchor, constant: 1),
            switchView.trailingAnchor.constraint(equalTo: contentBox.trailingAnchor, constant: -1),
            switchView.bottomAnchor.constraint(equalTo: contentBox.bottomAnchor, constant: -1),
        ])

        // Tree View tab: [tree | file types] over treemap
        horizontalSplit = NSSplitView()
        horizontalSplit.isVertical = true
        horizontalSplit.dividerStyle = .thin
        horizontalSplit.addArrangedSubview(treeViewController.view)
        horizontalSplit.addArrangedSubview(fileTypesViewController.view)
        horizontalSplit.setHoldingPriority(NSLayoutConstraint.Priority(260), forSubviewAt: 1)
        horizontalSplit.autosaveName = "MacTreeHSplit"

        treemapContainer.translatesAutoresizingMaskIntoConstraints = false
        treemapLabel.font = Theme.font
        treemapFrame.translatesAutoresizingMaskIntoConstraints = false
        treemapView.translatesAutoresizingMaskIntoConstraints = false
        treemapContainer.addSubview(treemapLabel)
        treemapContainer.addSubview(treemapFrame)
        treemapFrame.addSubview(treemapView)
        NSLayoutConstraint.activate([
            treemapLabel.topAnchor.constraint(equalTo: treemapContainer.topAnchor, constant: 2),
            treemapLabel.leadingAnchor.constraint(equalTo: treemapContainer.leadingAnchor, constant: 4),
            treemapLabel.trailingAnchor.constraint(equalTo: treemapContainer.trailingAnchor, constant: -4),
            treemapFrame.topAnchor.constraint(equalTo: treemapLabel.bottomAnchor, constant: 2),
            treemapFrame.leadingAnchor.constraint(equalTo: treemapContainer.leadingAnchor, constant: 2),
            treemapFrame.trailingAnchor.constraint(equalTo: treemapContainer.trailingAnchor, constant: -2),
            treemapFrame.bottomAnchor.constraint(equalTo: treemapContainer.bottomAnchor, constant: -2),
            treemapView.topAnchor.constraint(equalTo: treemapFrame.topAnchor, constant: 1),
            treemapView.leadingAnchor.constraint(equalTo: treemapFrame.leadingAnchor, constant: 1),
            treemapView.trailingAnchor.constraint(equalTo: treemapFrame.trailingAnchor, constant: -1),
            treemapView.bottomAnchor.constraint(equalTo: treemapFrame.bottomAnchor, constant: -1),
        ])

        verticalSplit = NSSplitView()
        verticalSplit.isVertical = false
        verticalSplit.dividerStyle = .thin
        verticalSplit.addArrangedSubview(horizontalSplit)
        verticalSplit.addArrangedSubview(treemapContainer)
        verticalSplit.setHoldingPriority(NSLayoutConstraint.Priority(260), forSubviewAt: 1)
        verticalSplit.autosaveName = "MacTreeVSplit"

        switchView.setViews([verticalSplit, fileViewController.view, aboutView])
        switchView.selectedIndex = 0
        return container
    }

    private func buildStatusBar() -> NSView {
        let bar = statusBar
        let line = ColorView(color: Theme.statusBorder)
        line.translatesAutoresizingMaskIntoConstraints = false
        statusLeft.font = Theme.font
        statusRight.font = Theme.font
        statusLeft.lineBreakMode = .byTruncatingMiddle
        bar.addSubview(line); bar.addSubview(statusLeft); bar.addSubview(statusRight)
        NSLayoutConstraint.activate([
            line.topAnchor.constraint(equalTo: bar.topAnchor), line.leadingAnchor.constraint(equalTo: bar.leadingAnchor), line.trailingAnchor.constraint(equalTo: bar.trailingAnchor), line.heightAnchor.constraint(equalToConstant: 1),
            statusLeft.leadingAnchor.constraint(equalTo: bar.leadingAnchor, constant: 7),
            statusLeft.centerYAnchor.constraint(equalTo: bar.centerYAnchor),
            statusLeft.trailingAnchor.constraint(lessThanOrEqualTo: statusRight.leadingAnchor, constant: -12),
            statusRight.trailingAnchor.constraint(equalTo: bar.trailingAnchor, constant: -8),
            statusRight.centerYAnchor.constraint(equalTo: bar.centerYAnchor),
        ])
        statusRight.setContentCompressionResistancePriority(.required, for: .horizontal)
        statusLeft.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return bar
    }

    // MARK: - Observing the model

    private func observe() {
        let nc = NotificationCenter.default
        observers.append(nc.addObserver(forName: .scanDidStart, object: nil, queue: .main) { [weak self] _ in
            guard let self else { return }
            FullDiskAccessPanel.dismiss()
            _ = DiskAccess.takeTarget()
            self.scanNotice.isHidden = true
            if self.model.activeTab == .about { self.model.activeTab = .treeView }
            self.refreshDriveList()
            if !self.firstScan.isHidden { self.showFirstScan(.scanning) }
            self.updateHeader()
            self.updateStatusBar()
            self.updateTreemapLabel()
        })
        observers.append(nc.addObserver(forName: .scanProgress, object: nil, queue: .main) { [weak self] _ in self?.updateProgress() })
        observers.append(nc.addObserver(forName: .scanDidFinish, object: nil, queue: .main) { [weak self] _ in
            guard let self else { return }
            self.presentScanResult()
            self.updateHeader()
            self.updateStatusBar()
            self.updateTreemapLabel()
        })
        observers.append(nc.addObserver(forName: .selectionDidChange, object: nil, queue: .main) { [weak self] _ in self?.updateHeader(); self?.updateStatusBar() })
        observers.append(nc.addObserver(forName: .hoverDidChange, object: nil, queue: .main) { [weak self] _ in self?.updateStatusBar() })
        observers.append(nc.addObserver(forName: .treemapZoomDidChange, object: nil, queue: .main) { [weak self] _ in self?.updateTreemapLabel() })
        observers.append(nc.addObserver(forName: .optionsDidChange, object: nil, queue: .main) { [weak self] _ in self?.applyOptionsToLayout() })
        observers.append(nc.addObserver(forName: .filterDidChange, object: nil, queue: .main) { [weak self] _ in self?.syncFilterBar() })
        observers.append(nc.addObserver(forName: .activeTabDidChange, object: nil, queue: .main) { [weak self] _ in self?.syncActiveTab() })
        observers.append(nc.addObserver(forName: .treeDidChange, object: nil, queue: .main) { [weak self] _ in self?.updateHeader(); self?.updateStatusBar() })
        observers.append(nc.addObserver(forName: .fileViewStatusDidChange, object: nil, queue: .main) { [weak self] _ in self?.updateStatusBar() })
        observers.append(nc.addObserver(forName: .volumesDidChange, object: nil, queue: .main) { [weak self] note in
            guard let self, note.object as? AppModel === self.model else { return }
            self.refreshDriveList()
            self.updateHeader()
            if !self.firstScan.isHidden { self.showFirstScan(self.firstScan.step) }
        })
    }

    /// Ctrl+wheel over the grids changes the font size (WizTree). The treemap keeps ctrl+wheel for zooming.
    private func installWheelMonitor() {
        wheelMonitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
            guard let self = self, let window = self.window, event.window === window,
                  event.modifierFlags.contains(.control), !event.modifierFlags.contains(.command) else { return event }
            let p = window.contentView?.convert(event.locationInWindow, from: nil) ?? .zero
            var hit = window.contentView?.hitTest(p)
            while let v = hit { if v is TreemapView { return event }; hit = v.superview }
            let delta = event.hasPreciseScrollingDeltas ? event.scrollingDeltaY : event.scrollingDeltaY * 10
            self.wheelAccumulator += delta
            if self.wheelAccumulator >= 10 { self.wheelAccumulator = 0; self.mtFontLarger(nil) }
            else if self.wheelAccumulator <= -10 { self.wheelAccumulator = 0; self.mtFontSmaller(nil) }
            return nil
        }
    }

    // MARK: - Header updates

    private var customFolderPath: String?

    private func refreshDriveList() {
        let current = model.selectedScanPath
        if !model.volumes.contains(where: { $0.path == current }) && current != "<select-folder>" { customFolderPath = current }
        drivePopup.removeAllItems()
        for v in model.volumes {
            let item = NSMenuItem(title: v.displayName, action: nil, keyEquivalent: "")
            item.representedObject = v.path
            item.image = IconCache.volume
            drivePopup.menu?.addItem(item)
        }
        if let folder = customFolderPath {
            let item = NSMenuItem(title: folder, action: nil, keyEquivalent: "")
            item.representedObject = folder
            item.image = IconCache.folder
            drivePopup.menu?.addItem(item)
        }
        drivePopup.menu?.addItem(.separator())
        let sel = NSMenuItem(title: "Select Folder…", action: nil, keyEquivalent: "")
        sel.representedObject = "<select-folder>"
        drivePopup.menu?.addItem(sel)
        if let idx = drivePopup.itemArray.firstIndex(where: { ($0.representedObject as? String) == current }) {
            drivePopup.selectItem(at: idx)
        } else {
            drivePopup.selectItem(at: 0)
            model.selectedScanPath = (drivePopup.selectedItem?.representedObject as? String) ?? "/"
        }
        drivePopup.needsDisplay = true
    }

    @objc private func driveChanged(_ sender: Any?) {
        guard let picker = sender as? NSPopUpButton,
              let path = picker.selectedItem?.representedObject as? String else { return }
        if path == "<select-folder>" {
            // restore previous selection, then ask for a folder
            if let idx = drivePopup.itemArray.firstIndex(where: { ($0.representedObject as? String) == model.selectedScanPath }) {
                drivePopup.selectItem(at: idx)
            }
            mtSelectFolder(sender)
            return
        }
        model.selectedScanPath = path
        if picker === firstScan.diskPicker {
            refreshDriveList()
            showFirstScan(DiskAccess.shouldSuggestSetup(for: path) ? .offerAccess : .ready)
        }
        updateHeader()
    }

    /// "[/]  Macintosh HD" with the short name right-aligned to the value column (WizTree layout).
    private func selectionText(short: String, name: String) -> NSAttributedString {
        let para = NSMutableParagraphStyle()
        para.lineBreakMode = .byTruncatingTail
        let attrs: [NSAttributedString.Key: Any] = [.font: Theme.boldFont, .foregroundColor: Theme.text, .paragraphStyle: para]
        // "[D:]  Local Disk": the short drive name sits in a right-aligned column when it fits (WizTree),
        // long mount paths ("[/Volumes/My Disk]") just precede the name with a gap.
        let shortWidth = (short as NSString).size(withAttributes: [.font: Theme.boldFont]).width
        if shortWidth <= 76 {
            para.tabStops = [NSTextTab(type: .rightTabStopType, location: 80), NSTextTab(type: .leftTabStopType, location: 90)]
            return NSAttributedString(string: "\t\(short)\t\(name)", attributes: attrs)
        }
        return NSAttributedString(string: "\(short)  \(name)", attributes: attrs)
    }

    private func updateHeader() {
        window?.title = model.windowTitle
        scanStatusLabel.stringValue = model.scanStatusText
        scanStatusLabel.toolTip = model.scanStatusText
        progressBar.fraction = model.scanFraction
        scanButton.title = model.isScanning ? "Cancel" : "Scan"
        let v: VolumeInfo
        let isVolume: Bool
        let path: String
        if let res = model.scanResult {
            v = res.volume; isVolume = res.isVolumeScan; path = res.rootPath
        } else {
            path = model.selectedScanPath
            v = model.volumes.first(where: { $0.path == path }) ?? Volumes.info(forPath: path)
            isVolume = model.volumes.contains(where: { $0.path == path })
        }
        if isVolume {
            selectionValue.attributedStringValue = selectionText(short: v.shortName, name: v.name)
        } else {
            selectionValue.attributedStringValue = NSAttributedString(string: path, attributes: [.font: Theme.boldFont, .foregroundColor: Theme.text])
        }
        totalValue.stringValue = Format.size(v.total)
        usedValue.stringValue = Format.size(v.used)
        usedPercent.stringValue = Format.percentParen(v.usedPercent)
        freeValue.stringValue = Format.size(v.free)
        freePercent.stringValue = Format.percentParen(v.freePercent)
    }

    private func updateProgress() {
        scanStatusLabel.stringValue = model.scanStatusText
        progressBar.fraction = model.scanFraction
        if model.isImporting { showWorkspace() }
        if !firstScan.isHidden { firstScan.updateProgress(model.scanStatusText) }
        if model.isScanning { updateStatusBar() }
    }

    private func updateTreemapLabel() {
        if let r = model.effectiveTreemapRoot {
            treemapLabel.stringValue = "[\(r.displayPath)]"
        } else {
            treemapLabel.stringValue = ""
        }
    }

    func updateStatusBar() {
        switch model.activeTab {
        case .fileView:
            statusLeft.stringValue = model.hoveredNode?.path ?? ""
            statusRight.stringValue = fileViewController.statusText
        case .about:
            statusLeft.stringValue = ""
            statusRight.stringValue = ""
        case .treeView:
            statusRight.stringValue = ""
            if let h = model.hoveredNode {
                statusLeft.stringValue = h.kind == .freeSpace ? "Free Space  \(Format.size(h.allocated))" : "\(h.path)  \(Format.size(h.allocated))"
            } else if model.isScanning {
                let p = model.lastProgress
                statusLeft.stringValue = "Scanning…  \(Format.count(p.files)) files, \(Format.count(p.folders)) folders"
            } else if !model.selectedNodes.isEmpty {
                var files = 0; var size: Int64 = 0; var alloc: Int64 = 0
                for s in model.selectedNodes {
                    files += s.isDirectory ? Int(s.fileCount) : (s.kind == .freeSpace ? 0 : 1)
                    size += s.size; alloc += s.allocated
                }
                statusLeft.stringValue = "Selected Files: \(Format.count(files))  Total Size: \(Format.size(size))  Allocated: \(Format.size(alloc))"
            } else {
                statusLeft.stringValue = ""
            }
        }
    }

    private func syncActiveTab() {
        tabStrip.selectedIndex = model.activeTab.rawValue
        switchView.selectedIndex = model.activeTab.rawValue
        updateStatusBar()
        if model.activeTab == .about {
            showWorkspace()
        } else if model.scanResult == nil && !model.isImporting {
            showFirstScan(model.isScanning ? .scanning : firstScan.step)
            return
        }
        if model.activeTab == .treeView { window?.makeFirstResponder(treeViewController.outlineView) }
        if model.activeTab == .fileView { fileViewController.becomeActive() }
        if model.activeTab == .about { aboutView.becomeActive() }
    }

    /// Applies options that affect layout / fonts / theme (Options menu, Tweaks, font size, colours).
    private func applyOptionsToLayout() {
        let o = model.options
        treemapContainer.isHidden = !o.showTreemap
        fileTypesViewController.view.isHidden = !o.showFileTypes
        verticalSplit.adjustSubviews()
        horizontalSplit.adjustSubviews()
        treeViewController.optionsChanged()
        applyFonts()
        aboutView.rebuild()
        window?.backgroundColor = Theme.windowBackground
        window?.contentView?.setNeedsDisplayRecursively()
        window?.invalidateShadow()
    }

    /// Re-applies Theme.font to every label/control in the chrome (font size changes live).
    private func applyFonts() {
        let f = Theme.font
        let small = Theme.smallFont
        for l in [selectLabel, scanStatusLabel, statusLeft, statusRight, treemapLabel, includeLabel, excludeLabel] + midLabels { l.font = f }
        for l in [totalValue, usedValue, usedPercent, freeValue, freePercent] { l.font = Theme.boldFont }
        aboutTitle.font = NSFont.boldSystemFont(ofSize: Theme.fontSize + 4)
        for l in aboutLines { l.font = small }
        drivePopup.font = f
        scanButton.font = f
        includeField.font = f; excludeField.font = f
        matchNameRadio.font = f; matchPathRadio.font = f
        clearFilterButton.font = f; applyFilterButton.font = f
        drivePopup.invalidateIntrinsicContentSize(); includeField.invalidateIntrinsicContentSize(); excludeField.invalidateIntrinsicContentSize()
        scanButton.invalidateIntrinsicContentSize(); clearFilterButton.invalidateIntrinsicContentSize(); applyFilterButton.invalidateIntrinsicContentSize()
        let extra = max(0, Theme.fontSize - Theme.defaultFontSize)
        headerHeight.constant = 82 + extra * 4
        statusHeight.constant = 22 + extra
        tabStripHeight.constant = Theme.controlHeight + 2
        filterBarHeight.constant = model.filterBarVisible ? Theme.controlHeight * 2 + 8 : 0
        updateHeader()
        tabStrip.needsDisplay = true
    }

    private func syncFilterBar() {
        let visible = model.filterBarVisible
        filterBarHeight.constant = visible ? Theme.controlHeight * 2 + 8 : 0
        funnelButton.state = visible ? .on : .off
        if includeField.stringValue != model.filter.include { includeField.stringValue = model.filter.include }
        if excludeField.stringValue != model.filter.exclude { excludeField.stringValue = model.filter.exclude }
        matchNameRadio.state = model.filter.matchEntirePath ? .off : .on
        matchPathRadio.state = model.filter.matchEntirePath ? .on : .off
        updateStatusBar()
    }

    @objc private func applyFilter(_ sender: Any?) {
        // NSComboBox sends its action when an item is picked from the list too; commit the field editor first
        var f = model.filter
        f.include = includeField.stringValue
        f.exclude = excludeField.stringValue
        f.matchEntirePath = matchPathRadio.state == .on
        model.filter = f
        includeField.remember(f.include)
        excludeField.remember(f.exclude)
        UserDefaults.standard.set(includeField.history, forKey: "mactree.filterHistory.include")
        UserDefaults.standard.set(excludeField.history, forKey: "mactree.filterHistory.exclude")
    }

    @objc private func clearFilter(_ sender: Any?) {
        includeField.stringValue = ""
        excludeField.stringValue = ""
        model.filter = FilterSpec(include: "", exclude: "", matchEntirePath: model.filter.matchEntirePath)
    }

    @objc private func matchModeChanged(_ sender: Any?) {
        matchNameRadio.state = (sender as AnyObject) === matchNameRadio ? .on : .off
        matchPathRadio.state = (sender as AnyObject) === matchPathRadio ? .on : .off
        applyFilter(sender)
    }

    /// Return pressed outside a text field: starts (or cancels) the scan like WizTree's default button.
    func handleReturnKey() -> Bool {
        guard let w = window, w.isKeyWindow, w.attachedSheet == nil else { return false }
        if !firstScan.isHidden { return false }
        if let fr = w.firstResponder as? NSView, fr.isDescendant(of: treeViewController.outlineView) || fr.isDescendant(of: fileViewController.tableView) || fr.isDescendant(of: fileTypesViewController.tableView) {
            return false   // Return in a grid is left to the grid (open / expand)
        }
        scanButton.performClick(nil)
        return true
    }

    func saveWindowState() {
        window?.saveFrame(usingName: "MacTreeMainWindow")
    }

    private func scanDroppedFolder(_ path: String) {
        if model.volumes.contains(where: { $0.path == path }) {
            model.selectedScanPath = path
        } else {
            customFolderPath = path
            model.selectedScanPath = path
        }
        refreshDriveList()
        model.startScan(path: path)
    }

    // MARK: - First scan

    func beginLaunch(folder: String?, restore: Bool) {
        let pending = DiskAccess.takeTarget()
        if let folder {
            model.startScan(path: folder)
        } else if let pending {
            model.selectedScanPath = pending
            model.freshScanTarget = pending
            refreshDriveList()
            showFirstScan(DiskAccess.hint() == .restricted ? .settings : .ready)
        } else if !restore || !model.restoreLastScan() {
            showFirstScan(DiskAccess.shouldSuggestSetup(for: model.selectedScanPath) ? .offerAccess : .ready)
        }
    }

    private func showFirstScan(_ step: FirstScanView.Step) {
        workspace.isHidden = true
        firstScan.isHidden = false
        firstScan.display(step, path: model.selectedScanPath, volumes: model.volumes)
        firstScan.updateProgress(model.scanStatusText)
    }

    private func showWorkspace() {
        firstScan.isHidden = true
        workspace.isHidden = false
    }

    private func presentScanResult() {
        if let result = model.scanResult {
            showWorkspace()
            refreshDriveList()
            scanNotice.isHidden = !result.cancelled && result.errorCount == 0
            reviewAccess.isHidden = result.cancelled
            if result.cancelled {
                noticeText.stringValue = "Scan cancelled. Results are incomplete."
            } else if result.errorCount > 0 {
                let noun = result.errorCount == 1 ? "folder" : "folders"
                noticeText.stringValue = "\(Format.count(result.errorCount)) unreadable \(noun). Totals may be low."
            }
            if model.activeTab == .treeView { window?.makeFirstResponder(treeViewController.outlineView) }
        } else if case .cannotOpen(_, let code) = model.scanFailure {
            showFirstScan(.failed(code))
        } else {
            showFirstScan(.ready)
        }
    }

    @objc private func rescanDisplayedResult() {
        guard let result = model.scanResult else { return }
        model.startScan(path: result.rootPath, forceFull: result.cancelled)
    }

    @objc func mtDiskAccess(_ sender: Any?) {
        let path = (sender as? NSButton === reviewAccess ? model.scanResult?.rootPath : nil) ?? model.selectedScanPath
        if NSWorkspace.shared.open(DiskAccess.settingsURL) {
            DiskAccess.rememberTarget(path)
            model.freshScanTarget = path
            if !firstScan.isHidden { showFirstScan(.settings) }
            FullDiskAccessPanel.show()
        } else if !firstScan.isHidden {
            showFirstScan(.settingsUnavailable)
        } else if let window {
            let alert = NSAlert()
            alert.messageText = "Open Full Disk Access manually"
            alert.informativeText = "Go to \(DiskAccess.settingsPath). Turn on MacTree or click + and select MacTree.app. Then scan again."
            alert.beginSheetModal(for: window)
        }
    }

    func returnedToApp() {
        FullDiskAccessPanel.dismiss()
        if !firstScan.isHidden, firstScan.step == .settings, DiskAccess.hint() == .readable {
            showFirstScan(.ready)
        }
    }

    // MARK: - Actions (MacTreeActions)

    @objc func mtScan(_ sender: Any?) {
        if model.isScanning { model.cancelScan(); return }
        window?.makeFirstResponder(nil)
        model.startScan(path: model.selectedScanPath)
    }

    @objc func mtCancelScan(_ sender: Any?) { model.cancelScan() }

    @objc func mtSelectFolder(_ sender: Any?) {
        guard let w = window else { return }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = "Scan"
        panel.message = "Select a drive or folder to scan"
        panel.directoryURL = URL(fileURLWithPath: model.selectedScanPath)
        panel.beginSheetModal(for: w) { [weak self] resp in
            guard let self = self, resp == .OK, let url = panel.url else { return }
            self.scanDroppedFolder(url.path)
        }
    }

    @objc func mtRescan(_ sender: Any?) {
        if model.isScanning { return }
        model.rescan()
    }

    @objc func mtFullRescan(_ sender: Any?) {
        if model.isScanning { return }
        model.rescan(full: true)
    }

    private func exportBaseName() -> String {
        if let r = model.scanResult {
            if r.isVolumeScan { return r.volume.name.replacingOccurrences(of: "/", with: "-") }
            let last = (r.rootPath as NSString).lastPathComponent
            return last.isEmpty ? "root" : last
        }
        return "MacTree"
    }

    @objc func mtExportCSV(_ sender: Any?) {
        guard let root = model.root, let w = window else { NSSound.beep(); return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [UTType.commaSeparatedText]
        panel.nameFieldStringValue = "MacTree_\(exportBaseName()).csv"
        panel.beginSheetModal(for: w) { resp in
            guard resp == .OK, let url = panel.url else { return }
            CSVExport.exportTree(root: root, to: url, window: self.window)
        }
    }

    @objc func mtExportFileTypesCSV(_ sender: Any?) {
        guard model.root != nil, let w = window else { NSSound.beep(); return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [UTType.commaSeparatedText]
        panel.nameFieldStringValue = "MacTree_\(exportBaseName())_FileTypes.csv"
        panel.beginSheetModal(for: w) { resp in
            guard resp == .OK, let url = panel.url else { return }
            CSVExport.exportFileTypes(self.model.fileTypeStats, to: url, window: self.window)
        }
    }

    @objc func mtExportTreemapImage(_ sender: Any?) {
        guard model.root != nil, let w = window else { NSSound.beep(); return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [UTType.png]
        panel.nameFieldStringValue = "MacTree_\(exportBaseName())_Treemap.png"
        panel.beginSheetModal(for: w) { resp in
            guard resp == .OK, let url = panel.url else { return }
            let size = NSSize(width: max(1920, self.treemapView.bounds.width * 2), height: max(1080, self.treemapView.bounds.height * 2))
            if let data = self.treemapView.exportPNG(size: size) {
                do { try data.write(to: url) } catch { NSAlert(error: error).beginSheetModal(for: w) }
            }
        }
    }

    @objc func mtImportCSV(_ sender: Any?) {
        guard let w = window else { return }
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [UTType.commaSeparatedText, UTType.plainText]
        panel.message = "Select a MacTree or WizTree CSV file to import"
        panel.beginSheetModal(for: w) { resp in
            guard resp == .OK, let url = panel.url else { return }
            CSVExport.importCSV(from: url, window: self.window)
        }
    }

    @objc func mtResetConfiguration(_ sender: Any?) {
        guard let w = window else { return }
        let alert = NSAlert()
        alert.messageText = "Reset configuration to default values?"
        alert.informativeText = "All options, column widths, splitter positions and the filter history will be reset."
        alert.addButton(withTitle: "Reset")
        alert.addButton(withTitle: "Cancel")
        alert.beginSheetModal(for: w) { [weak self] resp in
            guard let self = self, resp == .alertFirstButtonReturn else { return }
            let d = UserDefaults.standard
            for key in ["NSSplitView Subview Frames MacTreeHSplit", "NSSplitView Subview Frames MacTreeVSplit",
                        "NSTableView Columns MacTreeTreeView", "NSTableView Columns MacTreeFileView2", "NSTableView Columns MacTreeFileTypes",
                        "NSTableView Sort Ordering MacTreeTreeView", "NSTableView Sort Ordering MacTreeFileView2", "NSTableView Sort Ordering MacTreeFileTypes",
                        "mactree.filterHistory.include", "mactree.filterHistory.exclude"] {
                d.removeObject(forKey: key)
            }
            self.includeField.removeAllItems(); self.excludeField.removeAllItems()
            self.model.filter = FilterSpec()
            self.model.options = Options()
            if let w = self.window {
                self.verticalSplit.setPosition(floor(self.verticalSplit.bounds.height * 0.60), ofDividerAt: 0)
                self.horizontalSplit.setPosition(self.horizontalSplit.bounds.width - 272, ofDividerAt: 0)
                w.setContentSize(NSSize(width: 1192, height: 620))
                w.center()
            }
        }
    }

    @objc func mtToggleFilterBar(_ sender: Any?) {
        model.filterBarVisible.toggle()
        if model.filterBarVisible {
            window?.makeFirstResponder(includeField)
        } else if model.filter.isActive {
            clearFilter(nil)
        } else if model.activeTab == .treeView {
            window?.makeFirstResponder(treeViewController.outlineView)
        }
    }

    @objc func mtToggleOption(_ sender: Any?) {
        guard let item = sender as? NSMenuItem, let raw = item.representedObject as? String, let key = OptionKey(rawValue: raw) else { return }
        var o = model.options
        key.set(&o, !key.get(o))
        model.options = o
    }

    @objc func mtSetColorTheme(_ sender: Any?) {
        guard let item = sender as? NSMenuItem, let t = ColorTheme(rawValue: item.tag) else { return }
        var o = model.options; o.colorTheme = t; model.options = o
    }

    @objc func mtSetDecimalPlaces(_ sender: Any?) {
        guard let item = sender as? NSMenuItem else { return }
        var o = model.options; o.decimalPlaces = item.tag; model.options = o
        model.treeStructureDidChange()
    }

    @objc func mtSetFileGroupMinSize(_ sender: Any?) {
        guard let item = sender as? NSMenuItem else { return }
        var o = model.options; o.fileGroupMinSize = item.tag; model.options = o
        FileGroupCache.shared.removeAll()
        model.treeStructureDidChange()
    }

    @objc func mtFontLarger(_ sender: Any?) { var o = model.options; o.fontSize = min(24, o.fontSize + 1); model.options = o }
    @objc func mtFontSmaller(_ sender: Any?) { var o = model.options; o.fontSize = max(9, o.fontSize - 1); model.options = o }
    @objc func mtFontReset(_ sender: Any?) { var o = model.options; o.fontSize = Theme.defaultFontSize; model.options = o }

    @objc func mtShowTab(_ sender: Any?) {
        guard let item = sender as? NSMenuItem, let tab = MainTab(rawValue: item.tag) else { return }
        model.activeTab = tab
    }

    @objc func mtSelectParent(_ sender: Any?) { treeViewController.selectParent() }
    @objc func mtReselectChild(_ sender: Any?) { treeViewController.reselectChild() }
    @objc func mtResetTreeExpansion(_ sender: Any?) { treeViewController.resetExpansion() }

    @objc func mtShowHelp(_ sender: Any?) { model.activeTab = .about }
    @objc func mtShowAbout(_ sender: Any?) {
        window?.makeKeyAndOrderFront(nil)
        model.activeTab = .about
    }
    @objc func mtCheckForUpdates(_ sender: Any?) {
        UpdateChecker.check(window: window)
    }
    @objc func mtOpenWebsite(_ sender: Any?) {
        if let url = URL(string: "https://" + AboutInfo.website) { NSWorkspace.shared.open(url) }
    }

    // MARK: - Menu validation

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        let o = model.options
        guard let action = menuItem.action else { return true }
        switch action {
        case #selector(mtToggleOption(_:)):
            if let raw = menuItem.representedObject as? String, let key = OptionKey(rawValue: raw) {
                menuItem.state = key.get(o) ? .on : .off
            }
            return true
        case #selector(mtSetColorTheme(_:)):
            menuItem.state = menuItem.tag == o.colorTheme.rawValue ? .on : .off
            return true
        case #selector(mtSetDecimalPlaces(_:)):
            menuItem.state = menuItem.tag == o.decimalPlaces ? .on : .off
            return true
        case #selector(mtSetFileGroupMinSize(_:)):
            menuItem.state = menuItem.tag == o.fileGroupMinSize ? .on : .off
            return true
        case #selector(mtShowTab(_:)):
            menuItem.state = menuItem.tag == model.activeTab.rawValue ? .on : .off
            return true
        case #selector(mtToggleFilterBar(_:)):
            menuItem.state = model.filterBarVisible ? .on : .off
            return true
        case #selector(mtCancelScan(_:)):
            return model.isScanning
        case #selector(mtScan(_:)):
            menuItem.title = model.isScanning ? "Cancel Scan" : "Scan"
            return true
        case #selector(mtRescan(_:)), #selector(mtFullRescan(_:)), #selector(mtDiskAccess(_:)):
            return !model.isScanning && !model.isImporting
        case #selector(mtSelectFolder(_:)), #selector(mtImportCSV(_:)):
            return !model.isScanning
        case #selector(mtExportCSV(_:)), #selector(mtExportFileTypesCSV(_:)):
            return model.root != nil && !model.isScanning
        case #selector(mtExportTreemapImage(_:)):
            return model.root != nil && !model.isScanning && o.showTreemap
        case #selector(mtSelectParent(_:)):
            return model.root != nil && model.selectedNode?.parent != nil && model.activeTab == .treeView
        case #selector(mtReselectChild(_:)):
            return model.root != nil && (model.selectedNode?.isDirectory ?? false) && model.activeTab == .treeView
        case #selector(mtResetTreeExpansion(_:)):
            return model.root != nil && model.activeTab == .treeView
        case #selector(mtFontLarger(_:)):
            return o.fontSize < 24
        case #selector(mtFontSmaller(_:)):
            return o.fontSize > 9
        case #selector(mtFontReset(_:)):
            return o.fontSize != Theme.defaultFontSize
        default:
            return true
        }
    }

    // MARK: - NSWindowDelegate

    func windowDidBecomeKey(_ notification: Notification) {
        if firstScan.isHidden, model.activeTab == .treeView, window?.firstResponder === window {
            window?.makeFirstResponder(treeViewController.outlineView)
        }
    }

    func windowDidChangeBackingProperties(_ notification: Notification) {
        window?.contentView?.setNeedsDisplayRecursively()
    }
}

/// Text shown in the header box and About tab.
enum AboutInfo {
    static let version = "1.0.0"
    static let title = "MacTree v\(version)"
    static let website = "github.com/kyan-yang/mactree"
    static let license = "MIT License — Native macOS disk analyzer"
}

extension Notification.Name {
    /// Posted by FileViewController when its status text ("(1,000 files  Total Size: …)") changes.
    static let fileViewStatusDidChange = Notification.Name("mactree.fileViewStatusDidChange")
}
