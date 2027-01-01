import AppKit
import QuartzCore

/// Screen coordinates in points. An app can't read another app's layout without
/// Accessibility access, so the list position comes from the window frame. The offsets
/// were measured in System Settings on macOS 26.6. Earlier versions are unmeasured.
struct HintPlacement {
    static let cardSize = CGSize(width: 320, height: 106)
    let frame: CGRect
    let list: CGRect
    /// Center of the row where the example lands.
    let drop: CGPoint
    static let rowHeight: CGFloat = 40

    init?(settings: CGRect, visible: CGRect) {
        let visibleWindow = settings.intersection(visible)
        guard visibleWindow.width >= 580, visibleWindow.height >= 420 else { return nil }

        // Align to the permission pane, leaving the sidebar and switch column usable.
        let left = settings.minX + 243
        let right = settings.maxX - 20
        let center = round((left + right) / 2)
        let y = max(settings.minY - 16 - Self.cardSize.height, visible.minY + 12)
        let card = CGRect(origin: CGPoint(x: center - Self.cardSize.width / 2, y: y), size: Self.cardSize)
        guard visible.contains(card), card.minX >= left + 38, card.maxX <= right - 46 else { return nil }

        // End on a row divider, so the outline never cuts through an app.
        let upper = settings.maxY - 121
        let rows = min(5, floor((upper - card.maxY - 18) / Self.rowHeight))
        guard rows >= 3 else { return nil }
        let destination = CGRect(x: left, y: upper - rows * Self.rowHeight, width: right - left, height: rows * Self.rowHeight)
        guard visible.contains(destination) else { return nil }
        frame = card
        list = destination
        drop = CGPoint(x: destination.midX + 18, y: upper - (floor(rows / 2) + 0.5) * Self.rowHeight)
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

/// Only the source row and close button take clicks. The demonstration never sends input to Settings.
@MainActor
final class DiskAccessHint {
    private let opened = ContinuousClock.now
    private var anchor = HintAnchor()
    private var timer: Timer?
    private var preview: NSPanel?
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
        preview?.orderOut(nil)
        source = nil
        preview = nil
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
        guard let screen = screens.max(by: {
            window.frame.intersection($0.frame).area < window.frame.intersection($1.frame).area
        }), let placement = HintPlacement(settings: window.frame, visible: screen.visibleFrame) else {
            dismiss()
            return
        }
        let illustration = panel(at: screen.frame)
        illustration.ignoresMouseEvents = true
        let canvas = PermissionDemo(screen: screen, settings: window.frame, placement: placement)
        illustration.contentView = canvas
        preview = illustration

        let handle = panel(at: placement.frame)
        let card = PermissionCard(frame: CGRect(origin: .zero, size: placement.frame.size))
        handle.contentView = card
        source = handle
        card.onDismiss = { [weak self] in self?.dismiss() }
        card.onDrag = { [weak canvas] active in canvas?.setDragging(active) }
        let reduced = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        for panel in [illustration, handle] {
            panel.alphaValue = reduced ? 1 : 0
            panel.orderFrontRegardless()
        }
        if !reduced {
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.18
                context.timingFunction = CAMediaTimingFunction(controlPoints: 0.23, 1, 0.32, 1)
                illustration.animator().alphaValue = 1
                handle.animator().alphaValue = 1
            }
            canvas.demonstrate()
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

private extension CGRect {
    var area: CGFloat { isNull ? 0 : width * height }
}
