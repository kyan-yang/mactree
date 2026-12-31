import AppKit

/// Colour theme. Light values match WizTree's default Windows look, dark values match its "Dark Mode"
/// theme. All colours are dynamic and follow the window's
/// effective appearance, so switching NSApp.appearance repaints everything that uses them.
enum Theme {
    private static func dyn(_ name: String, light: NSColor, dark: NSColor) -> NSColor {
        NSColor(name: NSColor.Name(name)) { appearance in
            let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            return isDark ? dark : light
        }
    }
    static func rgb(_ hex: UInt32, _ alpha: CGFloat = 1) -> NSColor {
        NSColor(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255, blue: CGFloat(hex & 0xFF) / 255, alpha: alpha)
    }

    /// True when the app currently renders in the dark theme.
    static var isDark: Bool {
        (NSApp.appearance ?? NSApp.effectiveAppearance).bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
    }

    // Window / panels
    static let windowBackground   = dyn("mactree.window",      light: rgb(0xF0F0F0), dark: rgb(0x2B2B2B))
    static let panelBackground    = dyn("mactree.panel",       light: rgb(0xF0F0F0), dark: rgb(0x2D2D2D))
    static let panelBorder        = dyn("mactree.panelBorder", light: rgb(0xD5D5D5), dark: rgb(0x555555))
    static let text               = dyn("mactree.text",        light: rgb(0x000000), dark: rgb(0xE6E6E6))
    static let secondaryText      = dyn("mactree.text2",       light: rgb(0x505050), dark: rgb(0xA8A8A8))
    static let link               = dyn("mactree.link",        light: rgb(0x0066CC), dark: rgb(0x4DA3FF))

    // Controls (flat Windows-style combobox / buttons / text fields)
    static let controlBackground  = dyn("mactree.control",     light: rgb(0xFFFFFF), dark: rgb(0x1E1E1E))
    static let controlBorder      = dyn("mactree.controlBorder", light: rgb(0xABADB3), dark: rgb(0x5A5A5A))
    static let controlFocusBorder = dyn("mactree.controlFocus", light: rgb(0x0078D7), dark: rgb(0x2A7FD5))
    static let buttonBackground   = dyn("mactree.button",      light: rgb(0xE1E1E1), dark: rgb(0x474747))
    static let buttonHover        = dyn("mactree.buttonHover", light: rgb(0xE5F1FB), dark: rgb(0x525252))
    static let buttonPressed      = dyn("mactree.buttonPressed", light: rgb(0xCCE4F7), dark: rgb(0x5E5E5E))
    static let buttonBorder       = dyn("mactree.buttonBorder", light: rgb(0xADADAD), dark: rgb(0x666666))
    static let buttonDefaultBorder = dyn("mactree.buttonDefault", light: rgb(0x0078D7), dark: rgb(0x2A7FD5))
    static let progressFill       = dyn("mactree.progress",    light: rgb(0x06B025), dark: rgb(0x2A7FD5))
    static let progressTrack      = dyn("mactree.progressTrack", light: rgb(0xE6E6E6), dark: rgb(0x1E1E1E))
    static let progressBorder     = dyn("mactree.progressBorder", light: rgb(0xBCBCBC), dark: rgb(0x4A4A4A))

    // Tab strip
    static let tabStripBackground = dyn("mactree.tabStrip",    light: rgb(0xF0F0F0), dark: rgb(0x2B2B2B))
    static let tabActiveBackground = dyn("mactree.tabActive",  light: rgb(0xFFFFFF), dark: rgb(0x3A3A3A))
    static let tabInactiveBackground = dyn("mactree.tabInactive", light: rgb(0xF0F0F0), dark: rgb(0x2B2B2B))
    static let tabBorder          = dyn("mactree.tabBorder",   light: rgb(0xD9D9D9), dark: rgb(0x555555))
    /// 1 px border around the tab content area.
    static let contentBorder      = dyn("mactree.contentBorder", light: rgb(0xD9D9D9), dark: rgb(0x555555))

    // Grids
    static let gridBackground     = dyn("mactree.grid",        light: rgb(0xFFFFFF), dark: rgb(0x1E1E1E))
    static let gridAlternateRow   = dyn("mactree.gridAlt",     light: rgb(0xF5F5F5), dark: rgb(0x252525))
    static let gridLine           = dyn("mactree.gridLine",    light: rgb(0xE5E5E5), dark: rgb(0x3A3A3A))
    static let gridText           = dyn("mactree.gridText",    light: rgb(0x000000), dark: rgb(0xE6E6E6))
    /// Entries that vanished or changed after the scan (WizTree shows them in red, deleted ones struck through).
    static let changedText        = dyn("mactree.changedText", light: rgb(0xD00000), dark: rgb(0xFF6464))
    static let gridHeaderBackground = dyn("mactree.gridHeader", light: rgb(0xFFFFFF), dark: rgb(0x2D2D2D))
    static let gridHeaderBorder   = dyn("mactree.gridHeaderBorder", light: rgb(0xE5E5E5), dark: rgb(0x4A4A4A))
    static let gridHeaderText     = dyn("mactree.gridHeaderText", light: rgb(0x000000), dark: rgb(0xE6E6E6))
    static let gridHeaderSortedBackground = dyn("mactree.gridHeaderSorted", light: rgb(0xF4F4F4), dark: rgb(0x383838))
    static let gridSortedColumn   = dyn("mactree.gridSortedCol", light: rgb(0xF4F4F4), dark: rgb(0x2A2A2A))
    static let selection          = dyn("mactree.selection",   light: rgb(0x0078D7), dark: rgb(0x0A64C8))
    static let selectionInactive  = dyn("mactree.selectionInactive", light: rgb(0xCCCCCC), dark: rgb(0x4A4A4A))
    static let selectionText      = dyn("mactree.selectionText", light: rgb(0xFFFFFF), dark: rgb(0xFFFFFF))
    static let treeLine           = dyn("mactree.treeLine",    light: rgb(0xA0A0A0), dark: rgb(0x808080))
    static let expanderBorder     = dyn("mactree.expander",    light: rgb(0x919191), dark: rgb(0xA0A0A0))
    static let expanderBackground = dyn("mactree.expanderBg",  light: rgb(0xFFFFFF), dark: rgb(0x1E1E1E))

    // "% of Parent" bars
    static let percentBarFill     = dyn("mactree.barFill",     light: rgb(0x8AA1EC), dark: rgb(0x6E6E6E))
    static let percentBarBorder   = dyn("mactree.barBorder",   light: rgb(0xC4C4C4), dark: rgb(0x555555))
    static let percentBarBackground = dyn("mactree.barBg",     light: rgb(0xFFFFFF), dark: rgb(0x1E1E1E))

    // Treemap
    static let treemapBackground  = dyn("mactree.map",         light: rgb(0x000000), dark: rgb(0x000000))
    static let treemapFrame       = dyn("mactree.mapFrame",    light: rgb(0x000000), dark: rgb(0x000000))
    static let treemapLabel       = dyn("mactree.mapLabel",    light: rgb(0xFFFFFF), dark: rgb(0xFFFFFF))
    static let treemapSelection   = dyn("mactree.mapSel",      light: rgb(0xFFFFFF), dark: rgb(0xFFFFFF))
    static let treemapHover       = dyn("mactree.mapHover",    light: rgb(0xFFFF80), dark: rgb(0xFFFF80))
    static let treemapBorder      = dyn("mactree.mapBorder",   light: rgb(0xA0A0A0), dark: rgb(0x555555))

    // Status bar
    static let statusBackground   = dyn("mactree.status",      light: rgb(0xF0F0F0), dark: rgb(0x2B2B2B))
    static let statusBorder       = dyn("mactree.statusBorder", light: rgb(0xD0D0D0), dark: rgb(0x444444))

    // Fonts (WizTree uses Segoe UI 9pt ≈ 12px)
    static let defaultFontSize: CGFloat = 12
    static var fontSize: CGFloat = 12
    static var font: NSFont { NSFont.systemFont(ofSize: fontSize) }
    static var boldFont: NSFont { NSFont.boldSystemFont(ofSize: fontSize) }
    static var smallFont: NSFont { NSFont.systemFont(ofSize: max(9, fontSize - 1)) }
    static var titleFont: NSFont { NSFont.boldSystemFont(ofSize: fontSize + 4) }
    static var headingFont: NSFont { NSFont.boldSystemFont(ofSize: fontSize + 1) }
    static var rowHeight: CGFloat { (fontSize + 10).rounded() }
    /// Height of flat text controls (combobox, buttons) in the header and filter rows.
    static var controlHeight: CGFloat { (fontSize + 10).rounded() }
}

/// Which appearance the app uses (Options ▸ Colors).
enum ColorTheme: Int {
    case system = 0, light = 1, dark = 2

    var appearance: NSAppearance? {
        switch self {
        case .system: return nil
        case .light: return NSAppearance(named: .aqua)
        case .dark: return NSAppearance(named: .darkAqua)
        }
    }
}

extension NSView {
    /// Marks this view and every descendant as needing display (used after a theme / font change so
    /// custom-drawn views repaint with the new colours).
    func setNeedsDisplayRecursively() {
        needsDisplay = true
        for v in subviews { v.setNeedsDisplayRecursively() }
    }
}
