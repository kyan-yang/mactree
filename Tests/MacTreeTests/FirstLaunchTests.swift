import AppKit
import Testing
@testable import MacTree

@Suite(.serialized)
@MainActor
struct FirstLaunchTests {
    @Test func setupOnlyOpensSettings() throws {
        _ = NSApplication.shared
        MenuBuilder.installSetupMenu()
        #expect(NSApp.mainMenu?.items.count == 1)
        for status in [DiskAccess.required, .unverified] {
            let gate = DiskAccessWindowController(access: status)
            let content = try #require(gate.window?.contentView)
            content.layoutSubtreeIfNeeded()
            let buttons = visibleButtons(in: content)
            #expect(buttons.map(\.title) == ["Open System Settings…"])
            #expect(buttons.first?.keyEquivalent == "\r")
            #expect(!(content is DropTargetView))
            #expect(buttons.allSatisfy { content.bounds.contains($0.convert($0.bounds, to: content)) })
        }
    }

    @Test func oneClickOpensFullDiskAccessAndReturningWithoutAccessKeepsSetup() throws {
        _ = NSApplication.shared
        var opened: [String] = []
        let gate = DiskAccessWindowController(access: .required) { url in
            opened.append(url.absoluteString)
            return true
        }
        defer { gate.close() }
        let window = try #require(gate.window)
        let content = try #require(window.contentView)
        let button = try #require(visibleButtons(in: content).first)
        button.performClick(nil)
        #expect(opened == ["x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?Privacy_AllFiles"])
        #expect(window.hidesOnDeactivate)
        #expect(window.attachedSheet == nil)

        gate.update(.required)
        #expect(!window.hidesOnDeactivate)
        #expect(visibleButtons(in: content).map(\.title) == ["Open System Settings…"])
        #expect(button.isEnabled)
    }

    @Test func failedSettingsLaunchLeavesTheButtonAvailableForRetry() throws {
        _ = NSApplication.shared
        var attempts = 0
        let gate = DiskAccessWindowController(access: .unverified) { _ in
            attempts += 1
            return attempts > 1
        }
        defer { gate.close() }
        let window = try #require(gate.window)
        let content = try #require(window.contentView)
        let button = try #require(visibleButtons(in: content).first)
        button.performClick(nil)
        #expect(!window.hidesOnDeactivate)
        button.performClick(nil)
        #expect(attempts == 2)
        #expect(window.hidesOnDeactivate)
    }

    @Test func protectedFileMustOpenBeforeMacTreeCanRun() {
        #expect(DiskAccess.check(macOSMajor: 26) { _ in 0 } == .granted)
        #expect(DiskAccess.check(macOSMajor: 26) { _ in EPERM } == .required)
        #expect(DiskAccess.check(macOSMajor: 26) { _ in EACCES } == .unverified)
        #expect(DiskAccess.check(macOSMajor: 26) { _ in ENOENT } == .unverified)
        #expect(DiskAccess.check(macOSMajor: 26) { _ in EIO } == .unverified)
        #expect(DiskAccess.check(macOSMajor: 26) { $0.hasPrefix("/Library/") ? EPERM : 0 } == .required)
        #expect(DiskAccess.check(macOSMajor: 26) { $0.hasPrefix("/Library/") ? 0 : EPERM } == .required)
        #expect(DiskAccess.check(macOSMajor: 26) { $0.hasPrefix("/Library/") ? EACCES : 0 } == .granted)
        #expect(DiskAccess.check(macOSMajor: 26) { $0.hasPrefix("/Library/") ? 0 : EIO } == .unverified)
    }

    @Test func macOS27DoesNotTreatTheUnavailableUserDatabaseAsADenial() {
        let system = "/Library/Application Support/com.apple.TCC/TCC.db"
        #expect(DiskAccess.check(macOSMajor: 27) { $0 == system ? 0 : EPERM } == .granted)
        #expect(DiskAccess.check(macOSMajor: 27) { $0 == system ? EPERM : 0 } == .required)
        #expect(DiskAccess.check(macOSMajor: 27) { $0 == system ? ENOENT : 0 } == .unverified)
    }

    @Test func losingAccessStopsNewScansImportsAndRestores() {
        _ = NSApplication.shared
        let model = AppModel.shared
        let previousCheck = model.requireDiskAccess
        defer { model.requireDiskAccess = previousCheck }
        var checks = 0
        model.requireDiskAccess = { checks += 1; return false }
        let initialPath = model.selectedScanPath
        model.startScan(path: "/missing-test-folder")
        #expect(!model.isScanning)
        #expect(model.selectedScanPath == initialPath)
        #expect(!model.restoreLastScan())
        #expect(model.beginImport(name: "fixture.csv") == nil)
        #expect(!model.isImporting)
        #expect(checks == 3)
    }

    @Test func losingAccessCancelsAnImportBeforeAnotherCanStart() throws {
        _ = NSApplication.shared
        let model = AppModel.shared
        let previousCheck = model.requireDiskAccess
        defer { model.requireDiskAccess = previousCheck }
        model.requireDiskAccess = { true }
        let first = try #require(model.beginImport(name: "old.csv"))
        #expect(!first.isCancelled)
        model.suspendForDiskAccess()
        #expect(first.isCancelled)
        #expect(!model.isImporting)
        #expect(model.beginImport(name: "new.csv") == nil)
        let missing = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let result = CSVImporter.parse(url: missing, token: first, progress: { _, _ in })
        guard case .failure(let error) = result, error is CancellationError else {
            Issue.record("The cancelled import tried to open its file.")
            return
        }
    }

    @Test func setupNeverEnablesScanShortcuts() {
        _ = NSApplication.shared
        MenuBuilder.installSetupMenu()
        let items = NSApp.mainMenu?.items.flatMap { $0.submenu?.items ?? [] } ?? []
        let shortcuts = items.filter { !$0.isSeparatorItem }.map(\.keyEquivalent)
        #expect(shortcuts == ["h", "w", "q"])
    }

    @Test func authorizedStartupShowsTheWorkspaceWithoutScanning() throws {
        _ = NSApplication.shared
        let controller = MainWindowController()
        defer { controller.close() }
        let window = try #require(controller.window)
        let content = try #require(window.contentView)
        window.setContentSize(NSSize(width: 900, height: 440))
        content.layoutSubtreeIfNeeded()

        let buttons = visibleButtons(in: content)
        let labels = visibleViews(in: content).compactMap { ($0 as? NSTextField)?.stringValue }
        for text in ["Select:", "Total Space:", "Space Used:", "Space Free:", "Select a drive or folder and press Scan"] {
            #expect(labels.contains(text))
        }
        let scans = buttons.filter { $0.title == "Scan" }
        #expect(scans.count == 1)
        let scan = try #require(scans.first)
        #expect(scan.isEnabled)
        #expect(content.bounds.contains(scan.convert(scan.bounds, to: content)))
        let pickers = buttons.compactMap { $0 as? NSPopUpButton }
        #expect(pickers.count == 1)
        let picker = try #require(pickers.first)
        #expect(picker.selectedItem?.representedObject as? String == "/")
        #expect(picker.itemTitles.contains("Select Folder…"))
        #expect(!controller.treeViewController.outlineView.isHiddenOrHasHiddenAncestor)
        #expect(controller.fileTypesViewController.view.isHiddenOrHasHiddenAncestor == !controller.model.options.showFileTypes)
        #expect(controller.treemapView.isHiddenOrHasHiddenAncestor == !controller.model.options.showTreemap)
        #expect(!controller.model.isScanning)
    }

    @Test func unreadableFolderDoesNotLookEmpty() throws {
        _ = NSApplication.shared
        let controller = TreeViewController()
        _ = controller.view
        let folder = FSNode(name: "Protected", parent: nil, kind: .directory)
        folder.flags.insert(.accessDenied)
        for id in ["percent", "size", "allocated", "items", "files", "folders"] {
            let column = try #require(controller.outlineView.tableColumns.first { $0.identifier.rawValue == id })
            let cell = try #require(controller.outlineView(controller.outlineView, viewFor: column, item: folder) as? GridTextCell)
            #expect(cell.label.stringValue == (id == "percent" ? "Unreadable" : "—"))
            let width = column.width - controller.outlineView.intercellSpacing.width
            cell.frame = NSRect(x: 0, y: 0, width: width, height: controller.outlineView.rowHeight)
            cell.layoutSubtreeIfNeeded()
            #expect(cell.label.intrinsicContentSize.width <= cell.label.bounds.width)
        }
    }

    @Test func returnInTheEmptyTreeScansAndFailureLeavesTheSameButtonReadyToRetry() async throws {
        _ = NSApplication.shared
        let model = AppModel.shared
        let previousCheck = model.requireDiskAccess
        let missing = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).path
        model.selectedScanPath = missing
        model.requireDiskAccess = { model.selectedScanPath == missing }
        let controller = MainWindowController()
        defer {
            controller.close()
            model.suspendForDiskAccess()
            model.requireDiskAccess = previousCheck
        }
        let window = try #require(controller.window)
        let content = try #require(window.contentView)
        let scan = try #require(visibleButtons(in: content).first { $0.title == "Scan" })
        let outline = controller.treeViewController.outlineView
        #expect(window.initialFirstResponder === outline)
        #expect(window.makeFirstResponder(outline))

        var finished = NotificationCenter.default.notifications(named: .scanDidFinish).makeAsyncIterator()
        try #require(controller.handleReturnKey())
        try #require(model.isScanning)
        #expect(scan.title == "Cancel")
        #expect(scan.keyEquivalent == "\u{1b}")
        #expect(!outline.isHiddenOrHasHiddenAncestor)
        _ = await finished.next()

        #expect(!outline.isHiddenOrHasHiddenAncestor)
        #expect(visibleButtons(in: content).contains(scan))
        #expect(scan.title == "Scan")
        #expect(scan.isEnabled)
        #expect(scan.keyEquivalent.isEmpty)
        #expect(visibleViews(in: content).contains { ($0 as? NSTextField)?.stringValue.hasPrefix("Scan failed") == true })
        scan.performClick(nil)
        #expect(model.scanner?.rootPath == missing)
    }

    private func visibleViews(in view: NSView) -> [NSView] {
        if view.isHidden { return [] }
        return [view] + view.subviews.flatMap { visibleViews(in: $0) }
    }

    private func visibleButtons(in view: NSView) -> [NSButton] {
        visibleViews(in: view).compactMap { $0 as? NSButton }
    }
}
