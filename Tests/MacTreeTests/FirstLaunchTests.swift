import AppKit
import Testing
@testable import MacTree

@MainActor
struct FirstLaunchTests {
    @Test func firstLaunchOffersAFolderWithoutRequiringDiskAccess() throws {
        _ = NSApplication.shared
        MenuBuilder.installMainMenu()
        let controller = MainWindowController()
        let content = try #require(controller.window?.contentView)
        content.layoutSubtreeIfNeeded()
        let buttons = visibleButtons(in: content)
        #expect(buttons.contains { $0.title == "Choose Folder…" && $0.isEnabled })
        #expect(buttons.contains { $0.title.hasPrefix("Scan") && $0.isEnabled })
        #expect(NSApp.mainMenu?.items.first?.submenu?.item(withTitle: "Full Disk Access…") != nil)
        #expect(controller.model.root == nil)
        #expect(!controller.model.isScanning)
    }

    private func visibleButtons(in view: NSView) -> [NSButton] {
        if view.isHidden { return [] }
        if let button = view as? NSButton { return [button] }
        return view.subviews.flatMap { visibleButtons(in: $0) }
    }
}
