import AppKit

/// Selectors handled by MainWindowController (responder chain).
@objc protocol MacTreeActions: AnyObject {
    @objc func mtScan(_ sender: Any?)
    @objc func mtCancelScan(_ sender: Any?)
    @objc func mtSelectFolder(_ sender: Any?)
    @objc func mtRescan(_ sender: Any?)
    @objc func mtFullRescan(_ sender: Any?)
    @objc func mtExportCSV(_ sender: Any?)
    @objc func mtExportFileTypesCSV(_ sender: Any?)
    @objc func mtExportTreemapImage(_ sender: Any?)
    @objc func mtImportCSV(_ sender: Any?)
    @objc func mtResetConfiguration(_ sender: Any?)
    @objc func mtToggleFilterBar(_ sender: Any?)
    @objc func mtToggleOption(_ sender: Any?)
    @objc func mtSetColorTheme(_ sender: Any?)
    @objc func mtSetDecimalPlaces(_ sender: Any?)
    @objc func mtSetFileGroupMinSize(_ sender: Any?)
    @objc func mtFontLarger(_ sender: Any?)
    @objc func mtFontSmaller(_ sender: Any?)
    @objc func mtFontReset(_ sender: Any?)
    @objc func mtShowTab(_ sender: Any?)
    @objc func mtSelectParent(_ sender: Any?)
    @objc func mtReselectChild(_ sender: Any?)
    @objc func mtResetTreeExpansion(_ sender: Any?)
    @objc func mtShowHelp(_ sender: Any?)
    @objc func mtOpenWebsite(_ sender: Any?)
    @objc func mtShowAbout(_ sender: Any?)
    @objc func mtCheckForUpdates(_ sender: Any?)
}

/// Option identifiers used by the "Options" menu check items.
enum OptionKey: String {
    case showFreeSpaceOnTree, showFreeSpaceOnTreemap, showAllocatedColumn, showTreemap, showFileTypes, showNamesInTreemap
    case openFileOnDoubleClick, gridHorizontalLines, alternateRowColors, gradientTreemap, showMaxModifiedDate, enableRename, deleteToTrash
    case useScanCache

    func get(_ o: Options) -> Bool {
        switch self {
        case .showFreeSpaceOnTree: return o.showFreeSpaceOnTree
        case .showFreeSpaceOnTreemap: return o.showFreeSpaceOnTreemap
        case .showAllocatedColumn: return o.showAllocatedColumn
        case .showTreemap: return o.showTreemap
        case .showFileTypes: return o.showFileTypes
        case .showNamesInTreemap: return o.showNamesInTreemap
        case .openFileOnDoubleClick: return o.openFileOnDoubleClick
        case .gridHorizontalLines: return o.gridHorizontalLines
        case .alternateRowColors: return o.alternateRowColors
        case .gradientTreemap: return o.gradientTreemap
        case .showMaxModifiedDate: return o.showMaxModifiedDate
        case .enableRename: return o.enableRename
        case .deleteToTrash: return o.deleteToTrash
        case .useScanCache: return o.useScanCache
        }
    }

    func set(_ o: inout Options, _ v: Bool) {
        switch self {
        case .showFreeSpaceOnTree: o.showFreeSpaceOnTree = v
        case .showFreeSpaceOnTreemap: o.showFreeSpaceOnTreemap = v
        case .showAllocatedColumn: o.showAllocatedColumn = v
        case .showTreemap: o.showTreemap = v
        case .showFileTypes: o.showFileTypes = v
        case .showNamesInTreemap: o.showNamesInTreemap = v
        case .openFileOnDoubleClick: o.openFileOnDoubleClick = v
        case .gridHorizontalLines: o.gridHorizontalLines = v
        case .alternateRowColors: o.alternateRowColors = v
        case .gradientTreemap: o.gradientTreemap = v
        case .showMaxModifiedDate: o.showMaxModifiedDate = v
        case .enableRename: o.enableRename = v
        case .deleteToTrash: o.deleteToTrash = v
        case .useScanCache: o.useScanCache = v
        }
    }
}

/// Builds the menu bar. WizTree's F-key shortcuts are kept (they need fn on most Mac keyboards unless
/// "Use F1, F2… as standard function keys" is on), and every one of them also has a ⌘-based alternate
/// (hidden menu items whose key equivalents stay active).
enum MenuBuilder {
    // Function-key key equivalents
    static let F2 = String(UnicodeScalar(NSF2FunctionKey)!)
    static let F3 = String(UnicodeScalar(NSF3FunctionKey)!)
    static let F4 = String(UnicodeScalar(NSF4FunctionKey)!)
    static let F5 = String(UnicodeScalar(NSF5FunctionKey)!)
    static let F6 = String(UnicodeScalar(NSF6FunctionKey)!)
    static let F7 = String(UnicodeScalar(NSF7FunctionKey)!)
    static let F8 = String(UnicodeScalar(NSF8FunctionKey)!)
    static let F9 = String(UnicodeScalar(NSF9FunctionKey)!)
    static let F10 = String(UnicodeScalar(NSF10FunctionKey)!)
    static let F11 = String(UnicodeScalar(NSF11FunctionKey)!)
    static let F12 = String(UnicodeScalar(NSF12FunctionKey)!)
    static let upArrow = String(UnicodeScalar(NSUpArrowFunctionKey)!)
    static let downArrow = String(UnicodeScalar(NSDownArrowFunctionKey)!)

    @discardableResult
    static func item(_ menu: NSMenu, _ title: String, _ action: Selector?, _ key: String = "", _ mods: NSEvent.ModifierFlags = [], tag: Int = 0, represented: Any? = nil) -> NSMenuItem {
        let it = NSMenuItem(title: title, action: action, keyEquivalent: key)
        it.keyEquivalentModifierMask = mods
        it.tag = tag
        it.representedObject = represented
        menu.addItem(it)
        return it
    }

    /// Hidden duplicate of `original` with a second key equivalent (⌘-based alternate for an F-key).
    @discardableResult
    static func alternate(_ menu: NSMenu, of original: NSMenuItem, _ key: String, _ mods: NSEvent.ModifierFlags) -> NSMenuItem {
        let it = NSMenuItem(title: original.title, action: original.action, keyEquivalent: key)
        it.keyEquivalentModifierMask = mods
        it.tag = original.tag
        it.representedObject = original.representedObject
        it.isHidden = true
        it.allowsKeyEquivalentWhenHidden = true
        menu.addItem(it)
        return it
    }

    static func installSetupMenu() {
        NSApp.windowsMenu = nil
        NSApp.helpMenu = nil
        let main = NSMenu()
        let appMenu = NSMenu()
        item(appMenu, "Hide MacTree", #selector(NSApplication.hide(_:)), "h", [.command])
        item(appMenu, "Close", #selector(NSWindow.performClose(_:)), "w", [.command])
        appMenu.addItem(.separator())
        item(appMenu, "Quit MacTree", #selector(NSApplication.terminate(_:)), "q", [.command])
        let appItem = NSMenuItem()
        appItem.submenu = appMenu
        main.addItem(appItem)
        NSApp.mainMenu = main
    }

    static func installMainMenu() {
        let main = NSMenu()

        // Application menu
        let appMenu = NSMenu()
        item(appMenu, "About MacTree", #selector(MacTreeActions.mtShowAbout(_:)))
        item(appMenu, "Check for Updates…", #selector(MacTreeActions.mtCheckForUpdates(_:)))
        appMenu.addItem(.separator())
        item(appMenu, "Hide MacTree", #selector(NSApplication.hide(_:)), "h", [.command])
        item(appMenu, "Hide Others", #selector(NSApplication.hideOtherApplications(_:)), "h", [.command, .option])
        item(appMenu, "Show All", #selector(NSApplication.unhideAllApplications(_:)))
        appMenu.addItem(.separator())
        item(appMenu, "Quit MacTree", #selector(NSApplication.terminate(_:)), "q", [.command])
        let appItem = NSMenuItem(); appItem.submenu = appMenu; main.addItem(appItem)

        // File
        let file = NSMenu(title: "File")
        let selectItem = item(file, "Select Drive / Folder…", #selector(MacTreeActions.mtSelectFolder(_:)), F3)
        alternate(file, of: selectItem, "o", [.command])
        item(file, "Scan", #selector(MacTreeActions.mtScan(_:)), "r", [.command])
        let rescanItem = item(file, "Rescan", #selector(MacTreeActions.mtRescan(_:)), F5)
        alternate(file, of: rescanItem, "r", [.command, .shift])
        item(file, "Full Rescan", #selector(MacTreeActions.mtFullRescan(_:)), F5, [.shift])
        item(file, "Cancel Scan", #selector(MacTreeActions.mtCancelScan(_:)), ".", [.command])
        file.addItem(.separator())
        item(file, "Export to CSV File…", #selector(MacTreeActions.mtExportCSV(_:)), "e", [.command, .option])
        item(file, "Export File Types to CSV File…", #selector(MacTreeActions.mtExportFileTypesCSV(_:)))
        item(file, "Export Treemap Image…", #selector(MacTreeActions.mtExportTreemapImage(_:)))
        item(file, "Import CSV File…", #selector(MacTreeActions.mtImportCSV(_:)), "i", [.command, .option])
        file.addItem(.separator())
        item(file, "Copy", #selector(NodeActionResponder.wtCopy(_:)), "c", [.command])
        item(file, "Copy Path", #selector(NodeActionResponder.wtCopyPath(_:)), "c", [.command, .option])
        item(file, "Copy File/Folder Data to Clipboard", #selector(NodeActionResponder.wtCopyListing(_:)), "c", [.command, .shift])
        let renameItem = item(file, "Rename…", #selector(NodeActionResponder.wtRename(_:)), F2)
        alternate(file, of: renameItem, "r", [.command, .option])
        item(file, "Move to Trash", #selector(NodeActionResponder.wtDelete(_:)), "\u{8}", [.command])
        file.addItem(.separator())
        item(file, "Reset Configuration to Default Values", #selector(MacTreeActions.mtResetConfiguration(_:)))
        file.addItem(.separator())
        item(file, "Close Window", #selector(NSWindow.performClose(_:)), "w", [.command])
        let fileItem = NSMenuItem(); fileItem.submenu = file; main.addItem(fileItem)

        // Edit (text fields: undo/cut/copy/paste/select all — ⌘C on a grid is handled by File ▸ Copy above)
        let edit = NSMenu(title: "Edit")
        item(edit, "Undo", Selector(("undo:")), "z", [.command])
        item(edit, "Redo", Selector(("redo:")), "z", [.command, .shift])
        edit.addItem(.separator())
        item(edit, "Cut", #selector(NSText.cut(_:)), "x", [.command])
        item(edit, "Copy", #selector(NSText.copy(_:)), "c", [.command])
        item(edit, "Paste", #selector(NSText.paste(_:)), "v", [.command])
        item(edit, "Delete", #selector(NSText.delete(_:)))
        item(edit, "Select All", #selector(NSText.selectAll(_:)), "a", [.command])
        let editItem = NSMenuItem(); editItem.submenu = edit; main.addItem(editItem)

        // Options
        let options = NSMenu(title: "Options")
        options.autoenablesItems = true
        item(options, "Filter Scan Results", #selector(MacTreeActions.mtToggleFilterBar(_:)), "f", [.control, .shift])
        options.addItem(.separator())
        @discardableResult
        func opt(_ title: String, _ key: OptionKey, _ k: String = "", _ m: NSEvent.ModifierFlags = []) -> NSMenuItem {
            item(options, title, #selector(MacTreeActions.mtToggleOption(_:)), k, m, represented: key.rawValue)
        }
        opt("Show Free Space on Tree View", .showFreeSpaceOnTree)
        opt("Show Free Space on Treemap", .showFreeSpaceOnTreemap)
        opt("Show Allocated Space on Tree View", .showAllocatedColumn)
        opt("Show File and Folder Names in Treemap", .showNamesInTreemap)
        options.addItem(.separator())
        let fileTypesItem = opt("Show File Types", .showFileTypes, F8)
        alternate(options, of: fileTypesItem, "t", [.command, .shift])
        let treemapItem = opt("Show Treemap", .showTreemap, F9)
        alternate(options, of: treemapItem, "m", [.command, .shift])
        options.addItem(.separator())

        let colors = NSMenu(title: "Colors")
        item(colors, "Follow System Appearance", #selector(MacTreeActions.mtSetColorTheme(_:)), tag: ColorTheme.system.rawValue)
        item(colors, "Default (Light)", #selector(MacTreeActions.mtSetColorTheme(_:)), tag: ColorTheme.light.rawValue)
        item(colors, "Dark Mode", #selector(MacTreeActions.mtSetColorTheme(_:)), tag: ColorTheme.dark.rawValue)
        let colorsItem = NSMenuItem(title: "Colors", action: nil, keyEquivalent: ""); colorsItem.submenu = colors; options.addItem(colorsItem)

        let font = NSMenu(title: "Font Size")
        let larger = item(font, "Larger", #selector(MacTreeActions.mtFontLarger(_:)), "+", [.command])
        alternate(font, of: larger, "=", [.command])
        item(font, "Smaller", #selector(MacTreeActions.mtFontSmaller(_:)), "-", [.command])
        item(font, "Reset", #selector(MacTreeActions.mtFontReset(_:)), "0", [.command])
        let fontItem = NSMenuItem(title: "Font Size", action: nil, keyEquivalent: ""); fontItem.submenu = font; options.addItem(fontItem)

        let tweaks = NSMenu(title: "Tweaks")
        func tweak(_ title: String, _ key: OptionKey) {
            item(tweaks, title, #selector(MacTreeActions.mtToggleOption(_:)), represented: key.rawValue)
        }
        tweak("Open File on Double Click", .openFileOnDoubleClick)
        tweak("Grid Horizontal Lines", .gridHorizontalLines)
        tweak("Alternate Row Colors", .alternateRowColors)
        tweak("Gradient Colors in Treemap", .gradientTreemap)
        tweak("Show Newest Modified Date for Folders", .showMaxModifiedDate)
        tweak("Remember Scans for Fast Rescans", .useScanCache)
        tweak("Enable Rename", .enableRename)
        tweaks.addItem(.separator())
        let decimals = NSMenu(title: "Number of Decimal Places")
        for n in 0...3 { item(decimals, "\(n)", #selector(MacTreeActions.mtSetDecimalPlaces(_:)), tag: n) }
        let decItem = NSMenuItem(title: "Number of Decimal Places", action: nil, keyEquivalent: ""); decItem.submenu = decimals; tweaks.addItem(decItem)
        let groups = NSMenu(title: "File Group Minimum Size")
        item(groups, "Never group files", #selector(MacTreeActions.mtSetFileGroupMinSize(_:)), tag: 0)
        for n in [2, 3, 5, 10, 20, 50, 100] { item(groups, "\(n) files", #selector(MacTreeActions.mtSetFileGroupMinSize(_:)), tag: n) }
        let grpItem = NSMenuItem(title: "File Group Minimum Size", action: nil, keyEquivalent: ""); grpItem.submenu = groups; tweaks.addItem(grpItem)
        let tweaksItem = NSMenuItem(title: "Tweaks", action: nil, keyEquivalent: ""); tweaksItem.submenu = tweaks; options.addItem(tweaksItem)
        let optionsItem = NSMenuItem(); optionsItem.submenu = options; main.addItem(optionsItem)

        // View
        let view = NSMenu(title: "View")
        item(view, "Tree View", #selector(MacTreeActions.mtShowTab(_:)), "1", [.command], tag: MainTab.treeView.rawValue)
        item(view, "File View", #selector(MacTreeActions.mtShowTab(_:)), "2", [.command], tag: MainTab.fileView.rawValue)
        item(view, "About", #selector(MacTreeActions.mtShowTab(_:)), "3", [.command], tag: MainTab.about.rawValue)
        view.addItem(.separator())
        let parentItem = item(view, "Select Parent", #selector(MacTreeActions.mtSelectParent(_:)), F6)
        alternate(view, of: parentItem, upArrow, [.command])
        let childItem = item(view, "Reselect Child", #selector(MacTreeActions.mtReselectChild(_:)), F7)
        alternate(view, of: childItem, downArrow, [.command])
        let expandItem = item(view, "Expand All", #selector(NodeActionResponder.wtExpandAll(_:)), F4, [.shift])
        alternate(view, of: expandItem, "e", [.command, .shift])
        let resetItem = item(view, "Reset Tree Expansion", #selector(MacTreeActions.mtResetTreeExpansion(_:)), F4)
        alternate(view, of: resetItem, "e", [.command])
        view.addItem(.separator())
        let zoomIn = item(view, "Zoom Treemap to Selected Folder", #selector(NodeActionResponder.wtZoomIn(_:)), F10)
        alternate(view, of: zoomIn, downArrow, [.command, .shift])
        let zoomOut = item(view, "Unzoom Treemap to Parent", #selector(NodeActionResponder.wtZoomOut(_:)), F11)
        alternate(view, of: zoomOut, upArrow, [.command, .shift])
        let viewItem = NSMenuItem(); viewItem.submenu = view; main.addItem(viewItem)

        // Window
        let window = NSMenu(title: "Window")
        item(window, "Minimize", #selector(NSWindow.performMiniaturize(_:)), "m", [.command])
        item(window, "Zoom", #selector(NSWindow.performZoom(_:)))
        window.addItem(.separator())
        item(window, "Bring All to Front", #selector(NSApplication.arrangeInFront(_:)))
        let windowItem = NSMenuItem(); windowItem.submenu = window; main.addItem(windowItem)
        NSApp.windowsMenu = window

        // Help
        let help = NSMenu(title: "Help")
        item(help, "MacTree Help", #selector(MacTreeActions.mtShowHelp(_:)), "?", [.command])
        item(help, "github.com/kyan-yang/mactree", #selector(MacTreeActions.mtOpenWebsite(_:)))
        let helpItem = NSMenuItem(); helpItem.submenu = help; main.addItem(helpItem)
        NSApp.helpMenu = help

        NSApp.mainMenu = main
    }
}
