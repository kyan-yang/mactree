import AppKit
import CoreGraphics
import QuartzCore

/// Native floating Full Disk Access helper:
/// - Step 1: Compact launch card with one button ("Open System Settings").
/// - Step 2: Opens System Settings to Full Disk Access, softly dims the rest of the screen with a
///   click-through spotlight scrim highlighting only System Settings + the docked drag card, and shows
///   a pure visual drag affordance (lifted draggable MacTree icon, pulsing directional chevrons, and
///   gliding ghost icon pointing straight into System Settings' drop zone).
final class FullDiskAccessPanel: NSPanel {
    private static var active: FullDiskAccessPanel?

    enum DockSide { case rightOfSettings, leftOfSettings }

    private let rootView = NSVisualEffectView()
    private let initialContainer = NSView()
    private let dragContainer = NSView()
    private let dragStage = DragAffordanceView()
    private let suppressCheck = NSButton(checkboxWithTitle: "Don't ask again", target: nil, action: nil)
    private var scrims: [SpotlightScrimWindow] = []

    private var pollTimer: Timer?
    private var trackTimer: Timer?
    private var inDragMode = false
    private var sawSystemSettings = false

    static func showIfNeeded(relativeTo parent: NSWindow?) {
        let model = AppModel.shared
        guard model.fullDiskAccessLikelyMissing,
              !UserDefaults.standard.bool(forKey: AppModel.suppressFullDiskAccessAlertKey) else { return }
        if let existing = active {
            existing.orderFront(nil)
            return
        }
        let panel = FullDiskAccessPanel()
        active = panel
        panel.positionNear(parent)
        panel.makeKeyAndOrderFront(nil)
    }

    static var appBundleURL: URL? {
        let u = Bundle.main.bundleURL
        if u.pathExtension == "app" { return u }
        let installed = URL(fileURLWithPath: "/Applications/MacTree.app")
        return FileManager.default.fileExists(atPath: installed.path) ? installed : nil
    }

    private init() {
        super.init(
            contentRect: NSRect(x: 0, y: 0, width: 372, height: 158),
            styleMask: [.titled, .closable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        title = ""
        titlebarAppearsTransparent = true
        isMovableByWindowBackground = true
        isReleasedWhenClosed = false
        hidesOnDeactivate = false
        level = .floating
        collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]

        buildUI()
    }

    override func close() {
        pollTimer?.invalidate(); pollTimer = nil
        trackTimer?.invalidate(); trackTimer = nil
        dragStage.stopAnimation()
        dismissScrims(animated: false)
        if suppressCheck.state == .on {
            UserDefaults.standard.set(true, forKey: AppModel.suppressFullDiskAccessAlertKey)
        }
        if FullDiskAccessPanel.active === self { FullDiskAccessPanel.active = nil }
        super.close()
    }

    private func positionNear(_ parent: NSWindow?) {
        if let w = parent {
            let f = w.frame
            setFrameOrigin(NSPoint(x: round(f.midX - frame.width / 2), y: round(f.midY - frame.height / 2 + 40)))
        } else {
            center()
        }
    }

    private func buildUI() {
        rootView.frame = contentRect(forFrameRect: frame)
        rootView.autoresizingMask = [.width, .height]
        rootView.material = .hudWindow
        rootView.blendingMode = .behindWindow
        rootView.state = .active
        contentView = rootView

        buildInitialView()
        buildDragView()

        initialContainer.translatesAutoresizingMaskIntoConstraints = false
        dragContainer.translatesAutoresizingMaskIntoConstraints = false
        dragContainer.isHidden = true

        rootView.addSubview(initialContainer)
        rootView.addSubview(dragContainer)
        NSLayoutConstraint.activate([
            initialContainer.leadingAnchor.constraint(equalTo: rootView.leadingAnchor),
            initialContainer.trailingAnchor.constraint(equalTo: rootView.trailingAnchor),
            initialContainer.topAnchor.constraint(equalTo: rootView.topAnchor),
            initialContainer.bottomAnchor.constraint(equalTo: rootView.bottomAnchor),

            dragContainer.leadingAnchor.constraint(equalTo: rootView.leadingAnchor),
            dragContainer.trailingAnchor.constraint(equalTo: rootView.trailingAnchor),
            dragContainer.topAnchor.constraint(equalTo: rootView.topAnchor),
            dragContainer.bottomAnchor.constraint(equalTo: rootView.bottomAnchor),
        ])
    }

    private func buildInitialView() {
        let icon = NSImageView()
        icon.translatesAutoresizingMaskIntoConstraints = false
        icon.image = NSApp.applicationIconImage
        icon.imageScaling = .scaleProportionallyUpOrDown

        let title = NSTextField(labelWithString: "Allow Full Disk Access")
        title.translatesAutoresizingMaskIntoConstraints = false
        title.font = NSFont.systemFont(ofSize: 15, weight: .semibold)
        title.textColor = .labelColor

        let subtitle = NSTextField(wrappingLabelWithString: "One grant scans your whole Mac without per-folder permission popups.")
        subtitle.translatesAutoresizingMaskIntoConstraints = false
        subtitle.font = NSFont.systemFont(ofSize: 12.5)
        subtitle.textColor = .secondaryLabelColor
        subtitle.maximumNumberOfLines = 2
        subtitle.preferredMaxLayoutWidth = 264

        suppressCheck.translatesAutoresizingMaskIntoConstraints = false
        suppressCheck.font = NSFont.systemFont(ofSize: 11.5)

        let later = NSButton(title: "Not Now", target: self, action: #selector(dismissPanel(_:)))
        later.translatesAutoresizingMaskIntoConstraints = false
        later.bezelStyle = .rounded
        later.keyEquivalent = "\u{1b}"

        let open = NSButton(title: "Open System Settings", target: self, action: #selector(openSettings(_:)))
        open.translatesAutoresizingMaskIntoConstraints = false
        open.bezelStyle = .rounded
        open.keyEquivalent = "\r"

        for v: NSView in [icon, title, subtitle, suppressCheck, later, open] {
            initialContainer.addSubview(v)
        }
        NSLayoutConstraint.activate([
            icon.leadingAnchor.constraint(equalTo: initialContainer.leadingAnchor, constant: 20),
            icon.topAnchor.constraint(equalTo: initialContainer.topAnchor, constant: 32),
            icon.widthAnchor.constraint(equalToConstant: 52),
            icon.heightAnchor.constraint(equalToConstant: 52),

            title.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 14),
            title.trailingAnchor.constraint(equalTo: initialContainer.trailingAnchor, constant: -20),
            title.topAnchor.constraint(equalTo: initialContainer.topAnchor, constant: 32),

            subtitle.leadingAnchor.constraint(equalTo: title.leadingAnchor),
            subtitle.trailingAnchor.constraint(equalTo: initialContainer.trailingAnchor, constant: -20),
            subtitle.topAnchor.constraint(equalTo: title.bottomAnchor, constant: 5),

            suppressCheck.leadingAnchor.constraint(equalTo: initialContainer.leadingAnchor, constant: 20),
            suppressCheck.bottomAnchor.constraint(equalTo: initialContainer.bottomAnchor, constant: -17),

            open.trailingAnchor.constraint(equalTo: initialContainer.trailingAnchor, constant: -18),
            open.bottomAnchor.constraint(equalTo: initialContainer.bottomAnchor, constant: -13),

            later.trailingAnchor.constraint(equalTo: open.leadingAnchor, constant: -8),
            later.centerYAnchor.constraint(equalTo: open.centerYAnchor),
        ])
    }

    private func buildDragView() {
        dragStage.translatesAutoresizingMaskIntoConstraints = false
        dragStage.bundleURL = FullDiskAccessPanel.appBundleURL
        dragStage.onDragBegan = { [weak self] in
            self?.setDropZoneActive(true)
        }
        dragStage.onDragCompleted = { [weak self] droppedOutside in
            guard let self = self else { return }
            self.setDropZoneActive(false)
            if droppedOutside {
                // Immediately clear the spotlight scrim so Touch ID and macOS's Quit & Reopen sheet sit unobstructed.
                self.dismissScrims(animated: true)
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
                self?.checkGranted()
            }
        }

        let caption = NSTextField(labelWithString: "Drag into System Settings")
        caption.translatesAutoresizingMaskIntoConstraints = false
        caption.font = NSFont.systemFont(ofSize: 13, weight: .semibold)
        caption.textColor = .labelColor
        caption.alignment = .center

        dragContainer.addSubview(dragStage)
        dragContainer.addSubview(caption)
        NSLayoutConstraint.activate([
            dragStage.leadingAnchor.constraint(equalTo: dragContainer.leadingAnchor, constant: 16),
            dragStage.trailingAnchor.constraint(equalTo: dragContainer.trailingAnchor, constant: -16),
            dragStage.topAnchor.constraint(equalTo: dragContainer.topAnchor, constant: 28),
            dragStage.heightAnchor.constraint(equalToConstant: 86),

            caption.leadingAnchor.constraint(equalTo: dragContainer.leadingAnchor, constant: 14),
            caption.trailingAnchor.constraint(equalTo: dragContainer.trailingAnchor, constant: -14),
            caption.topAnchor.constraint(equalTo: dragStage.bottomAnchor, constant: 8),
        ])
    }

    @objc private func openSettings(_ sender: Any?) {
        // Trigger silent probe so macOS registers MacTree in Full Disk Access.
        _ = AppModel.shared.fullDiskAccessLikelyMissing
        AppModel.shared.openFullDiskAccessSettings()
        enterDragMode()
    }

    @objc private func dismissPanel(_ sender: Any?) {
        close()
    }

    private func enterDragMode() {
        guard !inDragMode else { return }
        inDragMode = true
        initialContainer.isHidden = true
        dragContainer.isHidden = false

        let targetSize = NSSize(width: 264, height: 152)
        var f = frame
        f.origin.y += (f.size.height - targetSize.height)
        f.size = targetSize
        setFrame(f, display: true, animate: false)

        showScrims()
        dockAndUpdateSpotlight()
        dragStage.startAnimation()
        startTrackingSettings()
        startPolling()
    }

    private func showScrims() {
        dismissScrims(animated: false)
        for scr in NSScreen.screens {
            let s = SpotlightScrimWindow(screen: scr)
            s.alphaValue = 0
            s.orderFront(nil)
            scrims.append(s)
        }
        // Keep our floating drag card above every scrim.
        orderFront(nil)
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.24
            ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
            for s in scrims { s.animator().alphaValue = 1 }
        }
    }

    private func dismissScrims(animated: Bool) {
        let current = scrims
        scrims = []
        guard !current.isEmpty else { return }
        if !animated {
            current.forEach { $0.orderOut(nil); $0.close() }
            return
        }
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.18
            ctx.timingFunction = CAMediaTimingFunction(name: .easeIn)
            for s in current { s.animator().alphaValue = 0 }
        }, completionHandler: {
            current.forEach { $0.orderOut(nil); $0.close() }
        })
    }

    private func setDropZoneActive(_ active: Bool) {
        for s in scrims { s.setDropHighlightActive(active) }
    }

    /// Finds the main on-screen System Settings window in AppKit screen coordinates (bottom-left origin).
    private static func systemSettingsFrame() -> NSRect? {
        guard let primaryH = NSScreen.screens.first?.frame.maxY else { return nil }
        let opts: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
        guard let list = CGWindowListCopyWindowInfo(opts, kCGNullWindowID) as? [[String: Any]] else { return nil }
        var best: NSRect?
        var bestArea: CGFloat = 0
        for w in list {
            guard let owner = w[kCGWindowOwnerName as String] as? String,
                  owner == "System Settings" || owner == "System Preferences",
                  let layer = w[kCGWindowLayer as String] as? Int, layer == 0,
                  let dict = w[kCGWindowBounds as String] as? [String: Any],
                  let x = (dict["X"] as? NSNumber)?.doubleValue,
                  let y = (dict["Y"] as? NSNumber)?.doubleValue,
                  let width = (dict["Width"] as? NSNumber)?.doubleValue,
                  let height = (dict["Height"] as? NSNumber)?.doubleValue,
                  width >= 400, height >= 300 else { continue }
            let area = CGFloat(width * height)
            if area > bestArea {
                bestArea = area
                best = NSRect(x: x, y: Double(primaryH) - y - height, width: width, height: height)
            }
        }
        return best
    }

    private func dockAndUpdateSpotlight() {
        let gap: CGFloat = 14
        let w = frame.width, h = frame.height
        let sf = FullDiskAccessPanel.systemSettingsFrame()

        if let sf = sf {
            sawSystemSettings = true
            let scr = NSScreen.screens.first(where: { $0.frame.intersects(sf) }) ?? NSScreen.main
            let vis = scr?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)

            let side: DockSide
            let x: CGFloat
            if sf.maxX + gap + w <= vis.maxX - 8 {
                side = .rightOfSettings
                x = sf.maxX + gap
            } else if sf.minX - gap - w >= vis.minX + 8 {
                side = .leftOfSettings
                x = sf.minX - gap - w
            } else {
                side = .rightOfSettings
                x = vis.maxX - w - 16
            }
            let targetY = min(vis.maxY - h - 20, max(vis.minY + 20, sf.maxY - h - 130))
            let newOrigin = NSPoint(x: round(x), y: round(targetY))
            dragStage.dockSide = side
            if hypot(newOrigin.x - frame.origin.x, newOrigin.y - frame.origin.y) > 2 {
                setFrameOrigin(newOrigin)
            }

            // Compute the right-hand Full Disk Access pane inside System Settings (sidebar is ~215 pt wide).
            let sidebarW: CGFloat = min(220, sf.width * 0.30)
            let dropPane = NSRect(
                x: sf.minX + sidebarW + 8,
                y: sf.minY + 14,
                width: max(180, sf.width - sidebarW - 22),
                height: max(160, sf.height - 64)
            )
            // Keep both the Full Disk Access pane and our drag card brightly lit (with the sidebar softly shaded).
            for s in scrims {
                s.updateCutouts(dropZone: dropPane, panelFrame: frame)
            }
        } else {
            if sawSystemSettings {
                // User closed System Settings: fade out the scrim so the desktop is never left dimmed.
                dismissScrims(animated: true)
                return
            }
            if let vis = (screen ?? NSScreen.main)?.visibleFrame {
                dragStage.dockSide = .rightOfSettings
                setFrameOrigin(NSPoint(x: round(vis.maxX - w - 28), y: round(vis.maxY - h - 120)))
            }
            for s in scrims {
                s.updateCutouts(dropZone: nil, panelFrame: frame)
            }
        }
        orderFront(nil)
    }

    private func startTrackingSettings() {
        trackTimer?.invalidate()
        trackTimer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            self?.dockAndUpdateSpotlight()
        }
    }

    private func startPolling() {
        pollTimer?.invalidate()
        pollTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            self?.checkGranted()
        }
    }

    private func checkGranted() {
        if !AppModel.shared.fullDiskAccessLikelyMissing {
            close()
        }
    }
}

/// Full-screen click-through scrim that softly darkens the rest of the screen while cutting out and
/// framing only the System Settings Full Disk Access drop zone and MacTree's floating drag card.
private final class SpotlightScrimWindow: NSWindow {
    private let scrimView: SpotlightScrimView

    init(screen: NSScreen) {
        scrimView = SpotlightScrimView(frame: NSRect(origin: .zero, size: screen.frame.size))
        super.init(contentRect: screen.frame, styleMask: .borderless, backing: .buffered, defer: false)
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        ignoresMouseEvents = true   // 100% click-through and drag-through
        isReleasedWhenClosed = false
        level = NSWindow.Level(rawValue: NSWindow.Level.floating.rawValue - 1)
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        contentView = scrimView
    }

    func updateCutouts(dropZone: NSRect?, panelFrame: NSRect) {
        let localDrop = dropZone.map { NSRect(x: $0.minX - frame.minX, y: $0.minY - frame.minY, width: $0.width, height: $0.height) }
        let localPanel = NSRect(x: panelFrame.minX - frame.minX, y: panelFrame.minY - frame.minY, width: panelFrame.width, height: panelFrame.height)
        scrimView.update(dropZone: localDrop, panelFrame: localPanel)
    }

    func setDropHighlightActive(_ active: Bool) {
        scrimView.dropActive = active
    }
}

private final class SpotlightScrimView: NSView {
    private var dropZone: NSRect?
    private var panelFrame: NSRect = .zero
    var dropActive = false { didSet { if oldValue != dropActive { needsDisplay = true } } }

    func update(dropZone: NSRect?, panelFrame: NSRect) {
        if self.dropZone != dropZone || self.panelFrame != panelFrame {
            self.dropZone = dropZone
            self.panelFrame = panelFrame
            needsDisplay = true
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        ctx.clear(bounds)

        // Even-odd fill path: entire screen minus the lit cutouts.
        let maskPath = CGMutablePath()
        maskPath.addRect(bounds)

        if let dz = dropZone, bounds.intersects(dz) {
            maskPath.addRoundedRect(in: dz, cornerWidth: 14, cornerHeight: 14)
        }
        if bounds.intersects(panelFrame) {
            maskPath.addRoundedRect(in: panelFrame, cornerWidth: 14, cornerHeight: 14)
        }

        ctx.saveGState()
        ctx.addPath(maskPath)
        ctx.setFillColor(CGColor(gray: 0, alpha: 0.56))
        ctx.fillPath(using: .evenOdd)
        ctx.restoreGState()

        // Luminous focus frame around the Full Disk Access drop zone in System Settings.
        if let dz = dropZone, bounds.intersects(dz) {
            let glow = NSColor.controlAccentColor
            let ring = NSBezierPath(roundedRect: dz.insetBy(dx: 1, dy: 1), xRadius: 14, yRadius: 14)
            if dropActive {
                glow.withAlphaComponent(0.14).setFill()
                ring.fill()
            }
            ctx.saveGState()
            ctx.setShadow(
                offset: .zero,
                blur: dropActive ? 16 : 9,
                color: glow.withAlphaComponent(dropActive ? 0.85 : 0.55).cgColor
            )
            glow.withAlphaComponent(dropActive ? 0.95 : 0.72).setStroke()
            ring.lineWidth = dropActive ? 2.5 : 1.75
            if !dropActive { ring.setLineDash([7, 5], count: 2, phase: 0) }
            ring.stroke()
            ctx.restoreGState()
        }
    }
}

/// Visual drag-to-Settings stage:
/// Lifted draggable MacTree app icon, three sequentially pulsing directional chevrons, and a soft
/// dashed drop target on the edge facing System Settings—plus a subtle gliding ghost icon.
private final class DragAffordanceView: NSView, NSDraggingSource {
    var bundleURL: URL?
    var onDragBegan: (() -> Void)?
    var onDragCompleted: ((Bool) -> Void)?
    var dockSide: FullDiskAccessPanel.DockSide = .rightOfSettings {
        didSet { if oldValue != dockSide { layoutVisuals(); restartAnimationIfActive() } }
    }

    private let tileLayer = CALayer()
    private let iconLayer = CALayer()
    private let ghostLayer = CALayer()
    private let targetLayer = CAShapeLayer()
    private var chevronLayers: [CAShapeLayer] = []

    private var iconFrame: CGRect = .zero
    private var targetFrame: CGRect = .zero
    private var animating = false
    private var hoveringIcon = false
    private var mouseDownPoint: NSPoint = .zero
    private var dragStarted = false
    private var cursorPushed = false
    private var trackingArea: NSTrackingArea?

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.masksToBounds = false

        targetLayer.fillColor = NSColor.controlAccentColor.withAlphaComponent(0.08).cgColor
        targetLayer.strokeColor = NSColor.controlAccentColor.withAlphaComponent(0.45).cgColor
        targetLayer.lineWidth = 1.5
        targetLayer.lineDashPattern = [5, 4]
        layer?.addSublayer(targetLayer)

        for _ in 0..<3 {
            let c = CAShapeLayer()
            c.fillColor = nil
            c.strokeColor = NSColor.controlAccentColor.cgColor
            c.lineWidth = 2.4
            c.lineCap = .round
            c.lineJoin = .round
            c.opacity = 0.25
            layer?.addSublayer(c)
            chevronLayers.append(c)
        }

        ghostLayer.contentsGravity = .resizeAspect
        ghostLayer.opacity = 0
        layer?.addSublayer(ghostLayer)

        tileLayer.cornerRadius = 15
        tileLayer.borderWidth = 1
        tileLayer.shadowColor = NSColor.black.cgColor
        tileLayer.shadowOpacity = 0.28
        tileLayer.shadowRadius = 8
        tileLayer.shadowOffset = CGSize(width: 0, height: -3)
        layer?.addSublayer(tileLayer)

        iconLayer.contentsGravity = .resizeAspect
        tileLayer.addSublayer(iconLayer)

        updateIconContents()
    }
    required init?(coder: NSCoder) { fatalError() }

    private func updateIconContents() {
        let img = NSApp.applicationIconImage
        let cg = img?.cgImage(forProposedRect: nil, context: nil, hints: nil)
        iconLayer.contents = cg
        ghostLayer.contents = cg
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let ta = trackingArea { removeTrackingArea(ta) }
        trackingArea = NSTrackingArea(rect: bounds, options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways], owner: self, userInfo: nil)
        addTrackingArea(trackingArea!)
    }

    override func layout() {
        super.layout()
        layoutVisuals()
        restartAnimationIfActive()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyColors()
    }

    private func applyColors() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let isDark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            tileLayer.backgroundColor = (isDark ? NSColor(white: 1, alpha: 0.08) : NSColor(white: 1, alpha: 0.85)).cgColor
            tileLayer.borderColor = (isDark ? NSColor(white: 1, alpha: 0.18) : NSColor(white: 0, alpha: 0.10)).cgColor
            targetLayer.fillColor = NSColor.controlAccentColor.withAlphaComponent(isDark ? 0.12 : 0.08).cgColor
            targetLayer.strokeColor = NSColor.controlAccentColor.withAlphaComponent(isDark ? 0.55 : 0.45).cgColor
            for c in chevronLayers { c.strokeColor = NSColor.controlAccentColor.cgColor }
        }
    }

    private func layoutVisuals() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        applyColors()

        let w = bounds.width, h = bounds.height
        let tileSize: CGFloat = 68
        let targetSize: CGFloat = 54
        let cy = h / 2

        let pointingLeft = (dockSide == .rightOfSettings)
        if pointingLeft {
            targetFrame = CGRect(x: 6, y: round(cy - targetSize / 2), width: targetSize, height: targetSize)
            iconFrame = CGRect(x: round(w - tileSize - 6), y: round(cy - tileSize / 2), width: tileSize, height: tileSize)
        } else {
            iconFrame = CGRect(x: 6, y: round(cy - tileSize / 2), width: tileSize, height: tileSize)
            targetFrame = CGRect(x: round(w - targetSize - 6), y: round(cy - targetSize / 2), width: targetSize, height: targetSize)
        }

        targetLayer.frame = targetFrame
        targetLayer.path = CGPath(roundedRect: CGRect(origin: .zero, size: targetFrame.size), cornerWidth: 13, cornerHeight: 13, transform: nil)

        tileLayer.frame = iconFrame
        iconLayer.frame = tileLayer.bounds.insetBy(dx: 6, dy: 6)
        ghostLayer.frame = iconFrame.insetBy(dx: 10, dy: 10)

        let leftX = min(iconFrame.maxX, targetFrame.maxX) + 14
        let rightX = max(iconFrame.minX, targetFrame.minX) - 14
        let span = max(24, rightX - leftX)
        let cw: CGFloat = 7, ch: CGFloat = 14
        for i in 0..<3 {
            let frac = CGFloat(i) / 2.0
            let cx = pointingLeft ? (rightX - frac * span) : (leftX + frac * span)
            let p = CGMutablePath()
            if pointingLeft {
                p.move(to: CGPoint(x: cw, y: 0))
                p.addLine(to: CGPoint(x: 0, y: ch / 2))
                p.addLine(to: CGPoint(x: cw, y: ch))
            } else {
                p.move(to: CGPoint(x: 0, y: 0))
                p.addLine(to: CGPoint(x: cw, y: ch / 2))
                p.addLine(to: CGPoint(x: 0, y: ch))
            }
            chevronLayers[i].frame = CGRect(x: round(cx - cw / 2), y: round(cy - ch / 2), width: cw, height: ch)
            chevronLayers[i].path = p
        }
        CATransaction.commit()
    }

    func startAnimation() {
        animating = true
        applyAnimations()
    }

    func stopAnimation() {
        animating = false
        ghostLayer.removeAllAnimations()
        ghostLayer.opacity = 0
        for c in chevronLayers { c.removeAllAnimations(); c.opacity = 0.45 }
    }

    private func restartAnimationIfActive() {
        if animating && !hoveringIcon { applyAnimations() }
    }

    private func applyAnimations() {
        guard animating, bounds.width > 40 else { return }
        ghostLayer.removeAllAnimations()
        for c in chevronLayers { c.removeAllAnimations() }

        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            ghostLayer.opacity = 0
            for (i, c) in chevronLayers.enumerated() { c.opacity = Float(0.35 + Double(i) * 0.25) }
            return
        }

        let cycle: CFTimeInterval = 1.65

        for (i, c) in chevronLayers.enumerated() {
            let pulse = CAKeyframeAnimation(keyPath: "opacity")
            pulse.values = [0.22, 0.95, 0.22, 0.22]
            pulse.keyTimes = [0.0, 0.22, 0.55, 1.0]
            pulse.duration = cycle
            pulse.beginTime = CACurrentMediaTime() + Double(i) * 0.16
            pulse.repeatCount = .infinity
            pulse.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            c.add(pulse, forKey: "wave")
        }

        let startCenter = CGPoint(x: iconFrame.midX, y: iconFrame.midY)
        let endCenter = CGPoint(x: targetFrame.midX, y: targetFrame.midY)

        let move = CAKeyframeAnimation(keyPath: "position")
        move.values = [startCenter, startCenter, endCenter, endCenter]
        move.keyTimes = [0.0, 0.12, 0.72, 1.0]
        move.duration = cycle
        move.repeatCount = .infinity
        move.timingFunctions = [
            CAMediaTimingFunction(name: .linear),
            CAMediaTimingFunction(controlPoints: 0.22, 0.85, 0.30, 1.0),
            CAMediaTimingFunction(name: .linear),
        ]

        let fade = CAKeyframeAnimation(keyPath: "opacity")
        fade.values = [0.0, 0.58, 0.45, 0.0, 0.0]
        fade.keyTimes = [0.0, 0.14, 0.58, 0.76, 1.0]
        fade.duration = cycle
        fade.repeatCount = .infinity

        let scale = CAKeyframeAnimation(keyPath: "transform.scale")
        scale.values = [0.96, 1.02, 0.84, 0.84]
        scale.keyTimes = [0.0, 0.16, 0.74, 1.0]
        scale.duration = cycle
        scale.repeatCount = .infinity

        let group = CAAnimationGroup()
        group.animations = [move, fade, scale]
        group.duration = cycle
        group.repeatCount = .infinity
        ghostLayer.add(group, forKey: "glide")
    }

    private func setHovering(_ hover: Bool) {
        guard hover != hoveringIcon else { return }
        hoveringIcon = hover
        CATransaction.begin()
        CATransaction.setAnimationDuration(0.14)
        tileLayer.transform = hover ? CATransform3DMakeScale(1.05, 1.05, 1) : CATransform3DIdentity
        tileLayer.shadowRadius = hover ? 12 : 8
        tileLayer.shadowOpacity = hover ? 0.38 : 0.28
        CATransaction.commit()
        if hover {
            ghostLayer.removeAllAnimations()
            ghostLayer.opacity = 0
        } else if animating {
            applyAnimations()
        }
        window?.invalidateCursorRects(for: self)
    }

    override func resetCursorRects() {
        if bundleURL != nil { addCursorRect(bounds, cursor: .openHand) }
    }

    override func mouseMoved(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        setHovering(iconFrame.insetBy(dx: -8, dy: -8).contains(p))
    }

    override func mouseExited(with event: NSEvent) {
        setHovering(false)
    }

    override func mouseDown(with event: NSEvent) {
        mouseDownPoint = convert(event.locationInWindow, from: nil)
        dragStarted = false
        if bundleURL != nil && !cursorPushed { NSCursor.closedHand.push(); cursorPushed = true }
    }

    override func mouseUp(with event: NSEvent) {
        if cursorPushed { NSCursor.pop(); cursorPushed = false }
    }

    override func mouseDragged(with event: NSEvent) {
        guard !dragStarted, let url = bundleURL else { return }
        let p = convert(event.locationInWindow, from: nil)
        if hypot(p.x - mouseDownPoint.x, p.y - mouseDownPoint.y) < 3 { return }
        dragStarted = true
        onDragBegan?()

        let item = NSDraggingItem(pasteboardWriter: url as NSURL)
        let icon = NSApp.applicationIconImage ?? NSWorkspace.shared.icon(forFile: url.path)
        item.setDraggingFrame(iconFrame.insetBy(dx: 4, dy: 4), contents: icon)
        beginDraggingSession(with: [item], event: event, source: self)
    }

    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        context == .outsideApplication ? [.copy, .generic, .link] : []
    }

    func draggingSession(_ session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) {
        if cursorPushed { NSCursor.pop(); cursorPushed = false }
        setHovering(false)
        onDragCompleted?(operation != [])
    }
}
