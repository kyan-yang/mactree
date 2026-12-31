import AppKit

struct FullDiskAccessPlacement: Equatable {
    enum Arrow { case left, right }
    let frame: CGRect
    let arrow: Arrow
    let compact: Bool

    init?(beside settings: CGRect, visibleFrames: [CGRect]) {
        func overlap(_ screen: CGRect) -> CGFloat {
            let visible = screen.intersection(settings)
            return visible.width * visible.height
        }
        guard let screen = visibleFrames.max(by: { overlap($0) < overlap($1) }),
              overlap(screen) > 0 else { return nil }
        let available = screen.insetBy(dx: 6, dy: 6)
        let gap: CGFloat = 8

        for direction in [Arrow.left, .right] {
            for narrow in [false, true] {
                let size = CGSize(width: narrow ? 88 : 132, height: 144)
                let x = direction == .left ? ceil(settings.maxX + gap) : floor(settings.minX - gap - size.width)
                let y = min(available.maxY - size.height, max(available.minY, round(settings.midY - size.height / 2)))
                let candidate = CGRect(origin: CGPoint(x: x, y: y), size: size)
                guard available.contains(candidate) else { continue }
                frame = candidate
                arrow = direction
                compact = narrow
                return
            }
        }
        return nil
    }
}

struct SettingsWindow {
    static let bundleID = "com.apple.systempreferences"

    let id: CGWindowID
    let frame: CGRect

    static func find(in windows: [[String: Any]], owner: pid_t, primaryTop: CGFloat) -> Self? {
        for window in windows {
            guard window[kCGWindowOwnerPID as String] as? pid_t == owner,
                  window[kCGWindowLayer as String] as? Int == 0,
                  window[kCGWindowIsOnscreen as String] as? Bool == true,
                  let alpha = window[kCGWindowAlpha as String] as? Double, alpha > 0,
                  let id = window[kCGWindowNumber as String] as? CGWindowID,
                  let bounds = window[kCGWindowBounds as String] as? [String: Any],
                  var frame = CGRect(dictionaryRepresentation: bounds as CFDictionary),
                  frame.width >= 400, frame.height >= 300 else { continue }

            // Quartz measures down from the primary display. AppKit measures up.
            frame.origin.y = primaryTop - frame.maxY
            return Self(id: id, frame: frame)
        }
        return nil
    }
}

enum FullDiskAccessGuide: Equatable {
    case searching(until: ContinuousClock.Instant)
    case showing(window: CGWindowID, placement: FullDiskAccessPlacement)
    case dismissed

    func updated(for settings: SettingsWindow?, visibleFrames: [CGRect], now: ContinuousClock.Instant = .now) -> Self {
        switch self {
        case .searching(let deadline):
            guard now < deadline else { return .dismissed }
            if settings == nil { return self }
        case .showing(let id, _):
            guard settings?.id == id else { return .dismissed }
        case .dismissed:
            return self
        }
        guard let settings, let placement = FullDiskAccessPlacement(beside: settings.frame, visibleFrames: visibleFrames)
        else { return .dismissed }
        return .showing(window: settings.id, placement: placement)
    }
}

final class FullDiskAccessPanel: NSPanel {
    private static var active: FullDiskAccessPanel?
    private var guide = FullDiskAccessGuide.searching(until: .now + .seconds(5))
    private var timer: Timer?

    private let icon = DraggableAppIcon()
    private let arrow = NSImageView()
    private let caption = NSTextField(wrappingLabelWithString: "Turn on MacTree")
    private let hint = NSTextField(wrappingLabelWithString: "Not listed?\nDrag to add.")
    private let closeButton = NSButton()

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    static func show() {
        dismiss()
        guard Bundle.main.bundleURL.pathExtension == "app" else { return }
        let panel = FullDiskAccessPanel()
        active = panel
        NSWorkspace.shared.notificationCenter.addObserver(
            panel, selector: #selector(didDeactivate(_:)), name: NSWorkspace.didDeactivateApplicationNotification, object: nil
        )
        panel.timer = Timer.scheduledTimer(timeInterval: 0.25, target: panel, selector: #selector(refresh), userInfo: nil, repeats: true)
        panel.refresh()
    }

    static func dismiss() {
        active?.close()
    }

    override func close() {
        guide = .dismissed
        timer?.invalidate()
        timer = nil
        NSWorkspace.shared.notificationCenter.removeObserver(self)
        if Self.active === self { Self.active = nil }
        super.close()
    }

    @objc private func didDeactivate(_ notification: Notification) {
        let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
        if app?.bundleIdentifier == SettingsWindow.bundleID { close() }
    }

    private func foregroundSettings(on screens: [NSScreen]) -> SettingsWindow? {
        guard let app = NSWorkspace.shared.frontmostApplication, app.bundleIdentifier == SettingsWindow.bundleID,
              let primary = screens.first else { return nil }

        let windows: CFArray?
        if case .showing(let id, _) = guide {
            windows = CGWindowListCopyWindowInfo(.optionIncludingWindow, id)
        } else {
            windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
        }
        guard let windows = windows as? [[String: Any]] else { return nil }
        return SettingsWindow.find(in: windows, owner: app.processIdentifier, primaryTop: primary.frame.maxY)
    }

    @objc private func refresh() {
        let screens = NSScreen.screens
        let next = guide.updated(for: foregroundSettings(on: screens), visibleFrames: screens.map(\.visibleFrame))
        guard next != guide else { return }
        guide = next
        switch next {
        case .searching: break
        case .dismissed: close()
        case .showing(_, let placement):
            place(placement)
            if !isVisible { orderFrontRegardless() }
        }
    }

    private init() {
        super.init(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        isReleasedWhenClosed = false
        hidesOnDeactivate = false
        isExcludedFromWindowsMenu = true
        collectionBehavior = [.moveToActiveSpace, .ignoresCycle, .fullScreenAuxiliary]
        level = .floating
        animationBehavior = .none
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true

        let background = NSVisualEffectView()
        background.blendingMode = .behindWindow
        background.material = .popover
        background.state = .active
        background.wantsLayer = true
        background.layer?.cornerRadius = 16
        background.layer?.cornerCurve = .continuous
        background.layer?.masksToBounds = true
        contentView = background

        closeButton.image = NSImage(systemSymbolName: "xmark.circle.fill", accessibilityDescription: "Close guide")
        closeButton.imagePosition = .imageOnly
        closeButton.symbolConfiguration = .init(pointSize: 16, weight: .medium)
        closeButton.contentTintColor = .secondaryLabelColor
        closeButton.isBordered = false
        closeButton.toolTip = "Close guide"
        closeButton.target = self
        closeButton.action = #selector(close)

        icon.image = NSApp.applicationIconImage
        icon.imageScaling = .scaleProportionallyUpOrDown
        icon.setAccessibilityLabel(Bundle.main.bundleURL.lastPathComponent)
        icon.setAccessibilityHelp("Turn on MacTree in System Settings under Full Disk Access. If MacTree isn’t listed, drag this icon to the list.")
        arrow.contentTintColor = .controlAccentColor
        arrow.setAccessibilityElement(false)
        hint.alignment = .center
        caption.alignment = .center
        for view in [closeButton, icon, arrow, caption, hint] { background.addSubview(view) }
    }

    private func place(_ placement: FullDiskAccessPlacement) {
        setFrame(placement.frame, display: false)
        let width = placement.frame.width
        let height = placement.frame.height
        let compact = placement.compact
        let pointsLeft = placement.arrow == .left
        let iconSize: CGFloat = compact ? 48 : 58
        let arrowSize: CGFloat = compact ? 20 : 26
        let spacing: CGFloat = compact ? 4 : 8
        let inset = (width - iconSize - spacing - arrowSize) / 2
        let iconX = pointsLeft ? inset + arrowSize + spacing : inset
        let arrowX = pointsLeft ? inset : inset + iconSize + spacing
        closeButton.frame = CGRect(x: 4, y: height - 28, width: 24, height: 24)
        icon.frame = CGRect(x: iconX, y: height - 21 - iconSize, width: iconSize, height: iconSize)
        arrow.frame = CGRect(x: arrowX, y: icon.frame.midY - arrowSize / 2, width: arrowSize, height: arrowSize)
        arrow.image = NSImage(systemSymbolName: pointsLeft ? "arrow.left" : "arrow.right", accessibilityDescription: nil)
        arrow.symbolConfiguration = .init(pointSize: compact ? 16 : 22, weight: .bold)

        caption.font = .systemFont(ofSize: compact ? 12 : 13, weight: .semibold)
        hint.font = .systemFont(ofSize: compact ? 11 : 12)
        var bottom: CGFloat = 10
        for label in [hint, caption] {
            label.preferredMaxLayoutWidth = width - 8
            label.frame = CGRect(x: 4, y: bottom, width: width - 8, height: label.intrinsicContentSize.height)
            bottom = label.frame.maxY + 2
        }
    }
}

private final class DraggableAppIcon: NSImageView, NSDraggingSource {
    private var press: NSEvent?

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .openHand)
    }

    override func mouseDown(with event: NSEvent) {
        press = event
        alphaValue = 0.65
    }

    override func mouseUp(with event: NSEvent) {
        press = nil
        alphaValue = 1
    }

    override func mouseDragged(with event: NSEvent) {
        guard let press, let image else { return }
        let start = press.locationInWindow
        let point = event.locationInWindow
        guard hypot(point.x - start.x, point.y - start.y) >= 3 else { return }
        self.press = nil
        let item = NSDraggingItem(pasteboardWriter: Bundle.main.bundleURL as NSURL)
        item.setDraggingFrame(bounds, contents: image)
        let session = beginDraggingSession(with: [item], event: press, source: self)
        session.animatesToStartingPositionsOnCancelOrFail = !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    }

    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        context == .outsideApplication ? .generic : []
    }

    func draggingSession(_ session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) {
        alphaValue = 1
        if !operation.isEmpty { window?.close() }
    }
}
