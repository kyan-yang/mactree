import AppKit
import Testing
@testable import MacTree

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

    @Test func protectedFileMustOpenBeforeMacTreeCanRun() {
        #expect(DiskAccess.check { _ in 0 } == .granted)
        #expect(DiskAccess.check { _ in EPERM } == .required)
        #expect(DiskAccess.check { _ in EACCES } == .unverified)
        #expect(DiskAccess.check { _ in ENOENT } == .unverified)
        #expect(DiskAccess.check { _ in EIO } == .unverified)
        #expect(DiskAccess.check { $0.hasPrefix("/Library/") ? EPERM : 0 } == .required)
        #expect(DiskAccess.check { $0.hasPrefix("/Library/") ? 0 : EPERM } == .required)
        #expect(DiskAccess.check { $0.hasPrefix("/Library/") ? EACCES : 0 } == .granted)
        #expect(DiskAccess.check { $0.hasPrefix("/Library/") ? 0 : EIO } == .unverified)
    }

    @Test func setupNeverEnablesScanShortcuts() {
        _ = NSApplication.shared
        MenuBuilder.installSetupMenu()
        let items = NSApp.mainMenu?.items.flatMap { $0.submenu?.items ?? [] } ?? []
        let shortcuts = items.filter { !$0.isSeparatorItem }.map(\.keyEquivalent)
        #expect(shortcuts == ["h", "w", "q"])
    }

    @Test func authorizedStartupDoesNotAutomaticallyScanTheDisk() throws {
        _ = NSApplication.shared
        let controller = MainWindowController()
        let content = try #require(controller.window?.contentView)
        content.layoutSubtreeIfNeeded()
        let buttons = visibleButtons(in: content)
        #expect(buttons.contains { $0.title == "Choose Folder…" && $0.isEnabled })
        #expect(buttons.contains { $0.title == "Scan Disk" && $0.isEnabled })
        #expect(!controller.model.isScanning)
    }

    @Test func choicesStayVisibleAndHaveOneDefaultAtMinimumSize() throws {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 440),
                              styleMask: .titled, backing: .buffered, defer: false)
        let view = FirstScanView(frame: window.contentView!.bounds)
        window.contentView = view
        let longName = String(repeating: "媒体 & Photos ", count: 12)
        let volume = VolumeInfo(name: longName, path: "/", total: 2_000_000_000_000, free: 42)
        let states: [FirstScanView.Step] = [.ready, .failed(EPERM), .failed(ENOENT), .scanning]
        for step in states {
            view.display(step, path: "/", volumes: [volume])
            window.layoutIfNeeded()
            let visible = visibleButtons(in: view)
            let defaults = visible.filter { $0.keyEquivalent == "\r" }
            if step == .scanning {
                #expect(defaults.isEmpty)
                #expect(visible.contains(view.cancel))
                #expect(!visible.contains(view.scan))
            } else {
                #expect(defaults.count == 1)
                #expect(defaults.first === view.scan)
                #expect(visible.contains(view.folder))
                #expect(visible.contains(view.scan))
            }
            let frames = visible.map { $0.convert($0.bounds, to: view) }
            for (i, frame) in frames.enumerated() {
                #expect(!frame.isEmpty)
                #expect(view.bounds.contains(frame))
                #expect(!frames.dropFirst(i + 1).contains { $0.intersects(frame) })
            }
        }
    }

    private func visibleButtons(in view: NSView) -> [NSButton] {
        if view.isHidden { return [] }
        if let button = view as? NSButton { return [button] }
        return view.subviews.flatMap { visibleButtons(in: $0) }
    }
}
