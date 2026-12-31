import AppKit
import QuartzCore

/// The card stays still while the demonstration moves, so a drag can start at any point in the loop.
final class PermissionCard: NSView {
    var onDismiss: (() -> Void)?
    var onDrag: ((Bool) -> Void)?
    private(set) var steps: [CALayer] = []
    private let row = AppDragRow(frame: NSRect(x: 39, y: 74, width: 242, height: 48))
    private let close = NSButton(frame: NSRect(x: 288, y: 66, width: 26, height: 26))

    override init(frame: NSRect) {
        super.init(frame: frame)
        appearance = NSAppearance(named: .darkAqua)
        wantsLayer = true

        let base = NSVisualEffectView(frame: CGRect(x: 0, y: 0, width: 320, height: 98))
        base.material = .hudWindow
        base.blendingMode = .behindWindow
        base.state = .active
        base.wantsLayer = true
        base.layer?.cornerRadius = 22
        base.layer?.cornerCurve = .continuous
        base.layer?.masksToBounds = true
        addSubview(base)

        // A light Settings pane can wash out white text on the HUD material.
        let tint = NSView(frame: base.frame)
        tint.wantsLayer = true
        tint.layer?.cornerRadius = base.layer?.cornerRadius ?? 22
        tint.layer?.cornerCurve = .continuous
        tint.layer?.backgroundColor = NSColor(white: 0.105, alpha: 0.51).cgColor
        tint.setAccessibilityElement(false)
        addSubview(tint)

        let title = NSTextField(labelWithString: "Drag this into the list above")
        title.font = .systemFont(ofSize: 14, weight: .semibold)
        title.textColor = .white
        let caption = NSTextField(labelWithString: "Or turn on MacTree if it’s already listed")
        caption.font = .systemFont(ofSize: 12.5, weight: .medium)
        caption.textColor = NSColor.white.withAlphaComponent(0.80)
        for (field, y) in [(title, 44), (caption, 25)] {
            field.alignment = .center
            field.frame = NSRect(x: 10, y: y, width: 300, height: 20)
            addSubview(field)
        }
        close.isBordered = false
        close.title = ""
        close.image = NSImage(systemSymbolName: "xmark.circle.fill", accessibilityDescription: "Close guide")
        close.imagePosition = .imageOnly
        close.symbolConfiguration = .init(pointSize: 18, weight: .medium)
        close.contentTintColor = .secondaryLabelColor
        close.target = self
        close.action = #selector(dismissHint)
        close.toolTip = "Close guide"
        addSubview(close)
        row.onDrag = { [weak self] active in self?.onDrag?(active) }
        row.onDrop = { [weak self] in self?.onDismiss?() }
        addSubview(row)
        if !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            let indicators = NSView(frame: NSRect(x: 151, y: 9, width: 18, height: 6))
            indicators.wantsLayer = true
            indicators.setAccessibilityElement(false)
            addSubview(indicators)
            steps = [0, 12].map { x in
                let dot = CALayer()
                dot.frame = CGRect(x: x, y: 0, width: 6, height: 6)
                dot.cornerRadius = 3
                dot.backgroundColor = NSColor.white.cgColor
                dot.opacity = x == 0 ? 0.83 : 0.35
                indicators.layer?.addSublayer(dot)
                return dot
            }
        }
    }

    required init?(coder: NSCoder) { fatalError() }
    @objc private func dismissHint() { onDismiss?() }
}

/// A URL drag from anywhere on the row, including the label and the grip.
private final class AppDragRow: NSView, NSDraggingSource {
    private var press: NSEvent?
    var onDrop: (() -> Void)?
    var onDrag: ((Bool) -> Void)?

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.cornerRadius = 15
        layer?.cornerCurve = .continuous
        layer?.backgroundColor = NSColor(white: 0.235, alpha: 1).cgColor
        layer?.borderColor = NSColor.white.withAlphaComponent(0.42).cgColor
        layer?.borderWidth = 0.65
        let icon = NSImageView(frame: NSRect(x: 9, y: 8, width: 32, height: 32))
        icon.image = NSApp.applicationIconImage
        icon.imageScaling = .scaleProportionallyUpOrDown
        icon.setAccessibilityElement(false)
        addSubview(icon)
        let label = NSTextField(labelWithString: "MacTree")
        label.font = .systemFont(ofSize: 14, weight: .semibold)
        label.textColor = .white
        label.frame = NSRect(x: 49, y: 14, width: 155, height: 20)
        label.setAccessibilityElement(false)
        addSubview(label)
        for x in [220, 225] {
            for y in [17, 23, 29] {
                let dot = CALayer()
                dot.frame = CGRect(x: CGFloat(x), y: CGFloat(y), width: 2.5, height: 2.5)
                dot.cornerRadius = 1.25
                dot.backgroundColor = NSColor.white.withAlphaComponent(0.4).cgColor
                layer?.addSublayer(dot)
            }
        }
        setAccessibilityElement(true)
        setAccessibilityRole(.image)
        setAccessibilityLabel("MacTree")
        setAccessibilityHelp("Drag MacTree into Full Disk Access, or turn it on in System Settings.")
    }

    required init?(coder: NSCoder) { fatalError() }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func resetCursorRects() { addCursorRect(bounds, cursor: .openHand) }
    override func hitTest(_ point: NSPoint) -> NSView? { frame.contains(point) ? self : nil }
    override func mouseDown(with event: NSEvent) {
        press = event
        onDrag?(true)
        alphaValue = 0.78
    }

    override func mouseUp(with event: NSEvent) {
        press = nil
        alphaValue = 1
        onDrag?(false)
    }

    override func mouseDragged(with event: NSEvent) {
        guard let press else { return }
        let start = press.locationInWindow
        let point = event.locationInWindow
        guard hypot(point.x - start.x, point.y - start.y) >= 3 else { return }
        self.press = nil
        let item = NSDraggingItem(pasteboardWriter: Bundle.main.bundleURL as NSURL)
        let local = convert(start, from: nil)
        item.setDraggingFrame(NSRect(x: local.x - 23, y: local.y - 23, width: 46, height: 46),
                              contents: NSApp.applicationIconImage)
        let session = beginDraggingSession(with: [item], event: press, source: self)
        session.animatesToStartingPositionsOnCancelOrFail = !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    }

    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        context == .outsideApplication ? .generic : []
    }

    func draggingSession(_ session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) {
        alphaValue = 1
        if operation.isEmpty { onDrag?(false) } else { onDrop?() }
    }
}
