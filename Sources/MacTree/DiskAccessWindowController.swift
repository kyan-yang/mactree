import AppKit

final class DiskAccessWindowController: NSWindowController {
    private let message = NSTextField(wrappingLabelWithString: "")
    private let button = NSButton(title: "Open System Settings…", target: nil, action: nil)
    private var openedSettings = false

    init(access: DiskAccess) {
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
        let icon = NSImageView()
        icon.image = NSApp.applicationIconImage
        icon.imageScaling = .scaleProportionallyUpOrDown
        icon.setAccessibilityElement(false)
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
            message.stringValue = "Choose MacTree and allow Full Disk Access. Access to individual folders won’t unlock MacTree."
        } else if openedSettings {
            message.stringValue = "Turn on MacTree in Full Disk Access. Use + if it’s missing. If it’s on, quit and reopen MacTree."
        } else {
            message.stringValue = "Turn on MacTree to measure protected folders.\nIf MacTree isn’t listed, click + to add it."
        }
    }

    @objc private func openSettings() {
        window?.hidesOnDeactivate = true
        guard NSWorkspace.shared.open(DiskAccess.settingsURL) else {
            window?.hidesOnDeactivate = false
            message.stringValue = "Open System Settings › Privacy & Security › Full Disk Access and turn on MacTree."
            return
        }
        openedSettings = true
        if DiskAccess.supportsDrag { FullDiskAccessPanel.show() }
    }
}
