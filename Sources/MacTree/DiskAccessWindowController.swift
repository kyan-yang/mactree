import AppKit

final class DiskAccessWindowController: NSWindowController {
    private let message = NSTextField(wrappingLabelWithString: "")
    private let button = NSButton(title: "Open System Settings…", target: nil, action: nil)
    private let canDrag = DiskAccess.supportsDrag && Bundle.main.bundleURL.pathExtension == "app"
    private let openURL: (URL) -> Bool
    private var openedSettings = false

    init(access: DiskAccess, openURL: @escaping (URL) -> Bool = { NSWorkspace.shared.open($0) }) {
        self.openURL = openURL
        let window = MacTreeWindow(contentRect: NSRect(x: 0, y: 0, width: 378, height: 238),
                                   styleMask: [.titled, .closable, .fullSizeContentView], backing: .buffered, defer: false)
        window.title = "MacTree"
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.tabbingMode = .disallowed
        window.isMovableByWindowBackground = true
        window.isRestorable = false
        window.isReleasedWhenClosed = false
        window.center()
        super.init(window: window)
        let icon: NSImageView
        if canDrag {
            icon = DraggableAppIcon()
            let help = "Drag to the Full Disk Access list in System Settings"
            icon.toolTip = help
            icon.setAccessibilityLabel(Bundle.main.bundleURL.lastPathComponent)
            icon.setAccessibilityHelp(help)
        } else {
            icon = NSImageView()
            icon.setAccessibilityElement(false)
        }
        icon.image = NSApp.applicationIconImage
        icon.imageScaling = .scaleProportionallyUpOrDown
        let title = NSTextField(labelWithString: "MacTree needs Full Disk Access")
        title.font = .systemFont(ofSize: 17, weight: .semibold)
        message.alignment = .center
        message.font = .systemFont(ofSize: 13)
        message.preferredMaxLayoutWidth = 320
        button.bezelStyle = .rounded
        button.controlSize = .large
        button.keyEquivalent = "\r"
        button.target = self
        button.action = #selector(openSettings)
        let group = NSStackView(views: [icon, title, message, button])
        group.orientation = .vertical
        group.alignment = .centerX
        group.spacing = 6
        group.setCustomSpacing(16, after: message)
        group.translatesAutoresizingMaskIntoConstraints = false
        let content = window.contentView!
        content.addSubview(group)
        NSLayoutConstraint.activate([
            group.centerXAnchor.constraint(equalTo: content.centerXAnchor),
            group.centerYAnchor.constraint(equalTo: content.centerYAnchor, constant: -2),
            icon.widthAnchor.constraint(equalToConstant: 68),
            icon.heightAnchor.constraint(equalToConstant: 68),
            message.widthAnchor.constraint(equalToConstant: 320),
            button.widthAnchor.constraint(greaterThanOrEqualToConstant: 220)
        ])
        update(access)
    }

    required init?(coder: NSCoder) { fatalError() }

    func update(_ access: DiskAccess) {
        window?.hidesOnDeactivate = false
        if access == .unverified {
            message.stringValue = "MacTree couldn’t verify access. Check that it’s on in System Settings, then reopen MacTree."
        } else if !DiskAccess.supportsDrag {
            message.stringValue = "Turn on MacTree, or click + to add it.\nAccess to individual folders isn’t enough."
        } else if openedSettings {
            let add = canDrag ? "Drag the icon above to Full Disk Access or use +." : "Turn on MacTree, or click + to add it."
            message.stringValue = "\(add)\nIf it’s already on, quit and reopen MacTree."
        } else {
            message.stringValue = "Turn on MacTree to measure protected folders.\nIf MacTree isn’t listed, click + to add it."
        }
    }

    @objc private func openSettings() {
        window?.hidesOnDeactivate = true
        guard openURL(DiskAccess.settingsURL) else {
            window?.hidesOnDeactivate = false
            message.stringValue = "Open System Settings › Privacy & Security › Full Disk Access and turn on MacTree."
            return
        }
        openedSettings = true
    }
}

private final class DraggableAppIcon: NSImageView, NSDraggingSource {
    private var press: NSEvent?

    override var mouseDownCanMoveWindow: Bool { false }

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
    }
}
