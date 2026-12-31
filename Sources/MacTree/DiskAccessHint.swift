import AppKit
import QuartzCore

struct HintPlacement: Equatable {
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
        let gap: CGFloat = 12

        for direction in [Arrow.left, .right] {
            for narrow in [false, true] {
                let size = CGSize(width: narrow ? 88 : 144, height: 112)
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

struct SettingsWindow: Equatable {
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
                  var frame = CGRect(dictionaryRepresentation: bounds as CFDictionary) else { continue }

            // Front to back. A sheet in front of Settings owns the interaction, even
            // when the window behind it is still visible.
            guard frame.width >= 400, frame.height >= 300 else { return nil }

            // Quartz measures down from the primary display. AppKit measures up.
            frame.origin.y = primaryTop - frame.maxY
            return Self(id: id, frame: frame)
        }
        return nil
    }
}

/// Settings can move into its saved position after becoming visible. Only draw
/// beside a settled frame, and never follow a different window or an auth sheet.
struct HintAnchor {
    enum Action { case wait, show, hide, dismiss }
    private var previous: SettingsWindow?
    private var attached: CGWindowID?

    mutating func update(_ window: SettingsWindow?, elapsed: Duration) -> Action {
        guard elapsed < .seconds(20) else { return .dismiss }
        if let attached {
            guard window?.id == attached else { return .dismiss }
        } else if elapsed >= .seconds(5) {
            return .dismiss
        }
        defer { previous = window }
        guard let window else { return .wait }
        guard window == previous else { return .hide }
        attached = window.id
        return .show
    }
}

/// A drag source outside the system window. Never reads screen pixels or requires Accessibility.
@MainActor
final class DiskAccessHint {
    private let opened = ContinuousClock.now
    private var anchor = HintAnchor()
    private var timer: Timer?
    private var dimmer: NSPanel?
    private var source: NSPanel?

    init() {
        let timer = Timer(timeInterval: 0.12, repeats: true) { [weak self] timer in
            guard let self else { timer.invalidate(); return }
            MainActor.assumeIsolated { self.refresh() }
        }
        self.timer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    func dismiss() {
        timer?.invalidate()
        timer = nil
        hide()
    }

    private func hide() {
        source?.orderOut(nil)
        dimmer?.orderOut(nil)
        source = nil
        dimmer = nil
    }

    private func settingsWindow(on screens: [NSScreen]) -> SettingsWindow? {
        guard let app = NSWorkspace.shared.frontmostApplication,
              app.bundleIdentifier == SettingsWindow.bundleID,
              let top = screens.first?.frame.maxY,
              let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]]
        else { return nil }
        return SettingsWindow.find(in: windows, owner: app.processIdentifier, primaryTop: top)
    }

    private func refresh() {
        let screens = NSScreen.screens
        let current = settingsWindow(on: screens)
        switch anchor.update(current, elapsed: opened.duration(to: .now)) {
        case .dismiss: dismiss(); return
        case .hide: hide(); return
        case .wait: return
        case .show: break
        }
        guard source == nil, let window = current else { return }
        guard let placement = HintPlacement(beside: window.frame, visibleFrames: screens.map(\.visibleFrame)),
              let screen = screens.first(where: { $0.visibleFrame.contains(placement.frame) }) else { dismiss(); return }
        let mask = panel(at: screen.frame)
        mask.ignoresMouseEvents = true
        let effect = NSVisualEffectView(frame: NSRect(origin: .zero, size: screen.frame.size))
        effect.blendingMode = .behindWindow
        effect.material = .fullScreenUI
        effect.appearance = NSAppearance(named: .darkAqua)
        effect.state = .active
        let opening = window.frame.offsetBy(dx: -screen.frame.minX, dy: -screen.frame.minY)
        effect.maskImage = NSImage(size: screen.frame.size, flipped: false) { bounds in
            let path = NSBezierPath(rect: bounds)
            let radius: CGFloat = ProcessInfo.processInfo.operatingSystemVersion.majorVersion >= 26 ? 22 : 10
            path.append(NSBezierPath(roundedRect: opening.insetBy(dx: -1, dy: -1), xRadius: radius, yRadius: radius))
            path.windingRule = .evenOdd
            NSColor.black.setFill()
            path.fill()
            return true
        }
        mask.contentView = effect
        dimmer = mask

        let handle = panel(at: placement.frame)
        let view = DragHandle(frame: NSRect(origin: .zero, size: placement.frame.size))
        view.configure(placement)
        view.finished = { [weak self] in self?.dismiss() }
        handle.contentView = view
        source = handle
        for panel in [mask, handle] {
            panel.alphaValue = 0
            panel.orderFrontRegardless()
        }
        NSAnimationContext.runAnimationGroup { context in
            context.duration = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? 0 : 0.2
            mask.animator().alphaValue = 1
            handle.animator().alphaValue = 1
        }
    }

    private func panel(at frame: NSRect) -> NSPanel {
        let window = NSPanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = false
        window.hidesOnDeactivate = false
        window.isExcludedFromWindowsMenu = true
        window.level = .floating
        window.collectionBehavior = [.moveToActiveSpace, .ignoresCycle, .fullScreenAuxiliary]
        window.animationBehavior = .none
        window.setFrame(frame, display: false)
        return window
    }
}

private final class DragHandle: NSView, NSDraggingSource {
    var finished: (() -> Void)?
    private var press: NSEvent?
    private let icon = NSImageView()

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func resetCursorRects() { addCursorRect(bounds, cursor: .openHand) }

    func configure(_ placement: HintPlacement) {
        let left = placement.arrow == .left
        let compact = placement.compact
        let side: CGFloat = compact ? 56 : 76
        let center = bounds.midX + (left ? 1 : -1) * (compact ? 10 : 16)
        icon.frame = NSRect(x: center - side / 2, y: 66 - side / 2, width: side, height: side)
        icon.image = NSApp.applicationIconImage
        icon.imageScaling = .scaleProportionallyUpOrDown
        icon.setAccessibilityElement(false)
        addSubview(icon)
        let label = NSTextField(labelWithString: compact ? "Drag to list" : "Drag into list")
        label.font = .systemFont(ofSize: compact ? 11 : 13, weight: .semibold)
        label.textColor = .white
        label.sizeToFit()
        label.setFrameOrigin(NSPoint(x: round(center - label.frame.width / 2), y: compact ? 17 : 8))
        label.setAccessibilityElement(false)
        addSubview(label)
        setAccessibilityElement(true)
        setAccessibilityRole(.image)
        setAccessibilityLabel("Drag MacTree into the Full Disk Access list")
        for index in 0..<(compact ? 2 : 3) {
            let chevron = NSImageView()
            let width: CGFloat = compact ? 9 : 13
            let offset = side / 2 + 1 + CGFloat(index) * (width - 2)
            chevron.frame = NSRect(x: left ? center - offset - width : center + offset, y: 55, width: width, height: 22)
            chevron.image = NSImage(systemSymbolName: left ? "chevron.left" : "chevron.right", accessibilityDescription: nil)
            chevron.symbolConfiguration = .init(pointSize: compact ? 12 : 17, weight: .bold)
            chevron.contentTintColor = .white
            chevron.setAccessibilityElement(false)
            chevron.wantsLayer = true
            addSubview(chevron)
            chevron.alphaValue = 0.88 - CGFloat(index) * 0.23
            if !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
                let pulse = CAKeyframeAnimation(keyPath: "opacity")
                pulse.values = [0.34, 1, 0.34, 0.34]
                pulse.keyTimes = [0, 0.19, 0.42, 1]
                pulse.duration = 1.45
                pulse.beginTime = CACurrentMediaTime() + 0.32 + Double(index) * 0.12
                pulse.repeatCount = 3
                chevron.layer?.add(pulse, forKey: "direction")
            }
        }
    }

    override func hitTest(_ point: NSPoint) -> NSView? { bounds.contains(point) ? self : nil }
    override func mouseDown(with event: NSEvent) { press = event }
    override func mouseUp(with event: NSEvent) { press = nil }

    override func mouseDragged(with event: NSEvent) {
        guard let press, let image = icon.image else { return }
        let start = press.locationInWindow
        let point = event.locationInWindow
        guard hypot(point.x - start.x, point.y - start.y) >= 3 else { return }
        self.press = nil
        let item = NSDraggingItem(pasteboardWriter: Bundle.main.bundleURL as NSURL)
        item.setDraggingFrame(icon.frame, contents: image)
        let session = beginDraggingSession(with: [item], event: press, source: self)
        session.animatesToStartingPositionsOnCancelOrFail = !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    }

    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        context == .outsideApplication ? .generic : []
    }

    func draggingSession(_ session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) {
        if !operation.isEmpty { finished?() }
    }
}
