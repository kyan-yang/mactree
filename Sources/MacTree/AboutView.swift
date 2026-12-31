import AppKit

/// "About" tab: icon + title block at the top (like WizTree's About tab), then the sections
/// "What is MacTree?", "How does it work?", "Some folders could not be read?", keyboard shortcuts,
/// filter syntax and the attributes legend. Links are clickable, colours follow the theme.
///
/// The text view is the scroll view's document (it sizes itself); the icon/title block sits inside
/// the text view over a fixed-height spacer paragraph, so no manual height bookkeeping is needed.
final class AboutView: NSView {
    private let scroll = NSScrollView()
    private let text = NSTextView()
    private let icon = NSImageView()
    private let title = makeLabel(AboutInfo.title, bold: true, size: Theme.fontSize + 6)
    private let line3 = LinkLabel(AboutInfo.website, url: URL(string: "https://" + AboutInfo.website))
    private let line4 = makeLabel(AboutInfo.license, color: Theme.secondaryText)
    private static let headerHeight: CGFloat = 86

    override init(frame: NSRect) {
        super.init(frame: frame)
        scroll.translatesAutoresizingMaskIntoConstraints = false
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = false
        scroll.autohidesScrollers = false
        scroll.drawsBackground = true
        scroll.backgroundColor = Theme.gridBackground
        scroll.borderType = .noBorder
        addSubview(scroll)
        NSLayoutConstraint.activate([
            scroll.leadingAnchor.constraint(equalTo: leadingAnchor), scroll.trailingAnchor.constraint(equalTo: trailingAnchor),
            scroll.topAnchor.constraint(equalTo: topAnchor), scroll.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])

        text.isEditable = false
        text.isSelectable = true
        text.drawsBackground = false
        text.textContainerInset = NSSize(width: 14, height: 12)
        text.isAutomaticLinkDetectionEnabled = false
        text.isVerticallyResizable = true
        text.isHorizontallyResizable = false
        text.autoresizingMask = [.width]
        text.minSize = NSSize(width: 0, height: 0)
        text.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        text.textContainer?.widthTracksTextView = true
        text.textContainer?.lineFragmentPadding = 0
        text.frame = NSRect(x: 0, y: 0, width: 900, height: 100)
        scroll.documentView = text
        // keep the wrap width in sync with the visible width (the document view does not always track it)
        scroll.contentView.postsBoundsChangedNotifications = true
        scroll.contentView.postsFrameChangedNotifications = true
        NotificationCenter.default.addObserver(self, selector: #selector(clipDidResize), name: NSView.frameDidChangeNotification, object: scroll.contentView)

        icon.translatesAutoresizingMaskIntoConstraints = false
        icon.image = NSApp.applicationIconImage
        icon.imageScaling = .scaleProportionallyUpOrDown
        for v in [icon, title, line3, line4] { text.addSubview(v) }
        NSLayoutConstraint.activate([
            icon.leadingAnchor.constraint(equalTo: text.leadingAnchor, constant: 14),
            icon.topAnchor.constraint(equalTo: text.topAnchor, constant: 14),
            icon.widthAnchor.constraint(equalToConstant: 64), icon.heightAnchor.constraint(equalToConstant: 64),
            title.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 12),
            title.topAnchor.constraint(equalTo: text.topAnchor, constant: 18),
            title.trailingAnchor.constraint(lessThanOrEqualTo: text.trailingAnchor, constant: -14),
            line3.leadingAnchor.constraint(equalTo: title.leadingAnchor), line3.topAnchor.constraint(equalTo: title.bottomAnchor, constant: 4),
            line4.leadingAnchor.constraint(equalTo: title.leadingAnchor), line4.topAnchor.constraint(equalTo: line3.bottomAnchor, constant: 3),
            line4.trailingAnchor.constraint(lessThanOrEqualTo: text.trailingAnchor, constant: -14),
        ])
        rebuild()
    }
    required init?(coder: NSCoder) { fatalError() }

    func becomeActive() {
        window?.makeFirstResponder(text)
        clipDidResize()
    }

    @objc private func clipDidResize() {
        let w = scroll.contentView.bounds.width
        guard w > 50 else { return }
        if abs(text.frame.width - w) > 0.5 { text.setFrameSize(NSSize(width: w, height: text.frame.height)) }
        text.textContainer?.containerSize = NSSize(width: w - text.textContainerInset.width * 2, height: CGFloat.greatestFiniteMagnitude)
        if let lm = text.layoutManager, let tc = text.textContainer { lm.ensureLayout(for: tc) }
        text.sizeToFit()
    }

    override func layout() {
        super.layout()
        clipDidResize()
    }

    override func viewDidChangeEffectiveAppearance() {
        rebuild()
    }

    /// Re-applies fonts/colours (theme or font-size change) and rebuilds the text.
    func rebuild() {
        scroll.backgroundColor = Theme.gridBackground
        text.linkTextAttributes = [.foregroundColor: Theme.link, .underlineStyle: NSUnderlineStyle.single.rawValue, .cursor: NSCursor.pointingHand]
        title.font = NSFont.boldSystemFont(ofSize: Theme.fontSize + 6)
        title.textColor = Theme.text
        line3.font = Theme.font; line3.textColor = Theme.link
        line4.font = Theme.smallFont; line4.textColor = Theme.secondaryText
        text.textStorage?.setAttributedString(AboutView.content())
        text.sizeToFit()
    }

    // MARK: - Content

    static func content() -> NSAttributedString {
        let s = NSMutableAttributedString()
        let base = Theme.fontSize
        let body = NSFont.systemFont(ofSize: base)
        let bold = NSFont.boldSystemFont(ofSize: base)
        let heading = NSFont.boldSystemFont(ofSize: base + 2)
        let mono = NSFont.monospacedSystemFont(ofSize: base - 1, weight: .regular)

        func para(spacingBefore: CGFloat = 0, spacingAfter: CGFloat = 0, tabs: [CGFloat] = []) -> NSParagraphStyle {
            let p = NSMutableParagraphStyle()
            p.paragraphSpacingBefore = spacingBefore
            p.paragraphSpacing = spacingAfter
            p.lineSpacing = 1
            if !tabs.isEmpty { p.tabStops = tabs.map { NSTextTab(type: .leftTabStopType, location: $0) } }
            return p
        }
        func add(_ str: String, font: NSFont = body, color: NSColor = Theme.text, style: NSParagraphStyle = para(), link: String? = nil) {
            var attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: color, .paragraphStyle: style]
            if let l = link, let u = URL(string: l) { attrs[.link] = u }
            s.append(NSAttributedString(string: str, attributes: attrs))
        }
        // spacer paragraph under the icon / title block
        let spacer = NSMutableParagraphStyle()
        spacer.minimumLineHeight = headerHeight - 12
        spacer.maximumLineHeight = headerHeight - 12
        s.append(NSAttributedString(string: "\n", attributes: [.font: NSFont.systemFont(ofSize: 4), .paragraphStyle: spacer]))
        func section(_ title: String) {
            add(title + "\n", font: heading, style: para(spacingBefore: 12, spacingAfter: 4))
        }
        func row(_ key: String, _ desc: String, _ key2: String = "", _ desc2: String = "") {
            let st = para(tabs: [110, 320, 420])
            add(key, font: bold, style: st)
            add("\t" + desc, style: st)
            if !key2.isEmpty { add("\t", style: st); add(key2, font: bold, style: st); add("\t" + desc2, style: st) }
            add("\n", style: st)
        }

        section("What is MacTree?")
        add("MacTree is a native macOS disk space analyzer. It scans your entire volume or folder and shows which files and folders use the most disk space, quickly, so you can locate and clean up large space hogs.\n")
        add("WARNING: Take care not to remove any files that are required for the correct operation of your Mac!\n", font: bold)

        section("How does it work?")
        add("MacTree reads directory contents in bulk directly from the file system (getattrlistbulk) across parallel worker threads, scanning an entire APFS volume with millions of files in seconds. \"Size\" is the logical file size; \"Allocated\" is the space actually occupied on disk (compressed and sparse files take less than their logical size).\n")

        section("Some folders could not be read?")
        add("macOS protects folders such as Mail, Messages, Safari, Photos and Time Machine backups, and marks them with a ")
        add("!", font: bold)
        add(" in the Attributes column. To let MacTree see everything, grant it Full Disk Access: ")
        add("System Settings ▸ Privacy & Security ▸ Full Disk Access", font: bold)
        add(", add MacTree with the + button and enable it, then rescan (F5). ")
        add("Open Full Disk Access settings", link: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles")
        add("\n")

        section("Keyboard shortcuts")
        row("F3 / ⌘O", "Select drive or folder", "⌘R", "Scan")
        row("F5 / ⌘⇧R", "Rescan", "⌘.", "Cancel scan")
        row("F4 / ⌘E", "Reset tree expansion", "⇧F4 / ⌘⇧E", "Expand all")
        row("F6 / ⌘↑", "Select parent", "F7 / ⌘↓", "Reselect child")
        row("F8 / ⌘⇧T", "Show / hide File Types", "F9 / ⌘⇧M", "Show / hide Treemap")
        row("F10 / ⌘⇧↓", "Zoom treemap to selected folder", "F11 / ⌘⇧↑", "Unzoom treemap")
        row("F2 / ⌘⌥R", "Rename", "⌘⌫", "Move to Trash")
        row("⌘C", "Copy files", "⌘⌥C", "Copy path")
        row("⌘⌥E", "Export to CSV", "⌃⇧F", "Filter scan results")
        row("⌘1 / ⌘2 / ⌘3", "Tree View / File View / About", "⌘+ / ⌘−", "Font size (also ⌃ + mouse wheel)")
        add("On a Mac keyboard the F-keys may need the fn key unless \"Use F1, F2, etc. keys as standard function keys\" is enabled in System Settings ▸ Keyboard.\n", font: Theme.smallFont, color: Theme.secondaryText, style: para(spacingBefore: 4))

        section("Filter syntax (Include / Exclude filter and File View search)")
        let f = para(tabs: [170])
        func syntax(_ k: String, _ d: String) { add(k, font: mono, style: f); add("\t" + d + "\n", style: f) }
        syntax("*  ?", "wildcards; a plain word matches anywhere in the name (*word*)")
        syntax("space   |   !", "space = AND, | = OR, ! = NOT, \"quoted terms\" keep spaces")
        syntax(">100m  >=1g  <500k  =0", "size (k / m / g / t suffixes); a>100m = allocated size")
        syntax(">2024/01/01  <today-7", "modified date (also now-2h, today-30)")
        syntax("namelen>100  pathlen>200", "name / path length")
        syntax("=folder   =file", "only folders / only files")
        syntax("/regex", "regular expression")
        add("Tree View: folders that contain a matching item stay visible; File View lists only matching items. \"Match file name only\" tests the name, \"Match entire path\" the full path.\n", style: para(spacingBefore: 4))

        section("Attributes")
        let a = para(tabs: [30])
        for (k, d) in [("H", "hidden"), ("R", "read-only (locked)"), ("S", "system (SIP protected)"), ("C", "compressed (APFS)"), ("L", "symbolic link"), ("P", "package / application bundle"), ("!", "folder could not be read (no permission)")] {
            add(k, font: bold, style: a); add("\t" + d + "\n", style: a)
        }

        add("\nMacTree is an independent, open-source macOS disk space analyzer (MIT License), inspired by WizTree (", font: Theme.smallFont, color: Theme.secondaryText, style: para(spacingBefore: 8))
        add("www.diskanalyzer.com", font: Theme.smallFont, style: para(spacingBefore: 8), link: "https://www.diskanalyzer.com")
        add(", a trademark of Antibody Software).\n", font: Theme.smallFont, color: Theme.secondaryText, style: para(spacingBefore: 8))
        return s
    }
}
