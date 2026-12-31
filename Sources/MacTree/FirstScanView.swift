import AppKit

final class FirstScanView: NSView {
    enum Step: Equatable {
        case ready, offerAccess, settings, settingsUnavailable
        case failed(Int32)
        case scanning
    }

    let diskPicker = NSPopUpButton(frame: .zero, pullsDown: false)
    let scan = NSButton(title: "Scan Disk", target: nil, action: nil)
    let settings = NSButton(title: "Open System Settings…", target: nil, action: nil)
    let folder = NSButton(title: "Choose Folder…", target: nil, action: nil)
    let cancel = NSButton(title: "Cancel Scan", target: nil, action: nil)

    private let title = NSTextField(labelWithString: "")
    private let detail = NSTextField(wrappingLabelWithString: "")
    private let capacity = NSTextField(labelWithString: "")
    private let disk = NSImageView()
    private let spinner = NSProgressIndicator()
    private let progress = NSTextField(labelWithString: "")
    private let footer = NSStackView()
    private let actions = NSStackView()
    private let busy = NSStackView()
    private let separator = NSBox()
    private let group = NSStackView()
    private(set) var step: Step = .ready

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        let icon = NSImageView()
        icon.image = NSApp.applicationIconImage
        icon.imageScaling = .scaleProportionallyUpOrDown
        icon.setAccessibilityElement(false)
        title.font = .systemFont(ofSize: 23, weight: .bold)
        title.alignment = .center
        detail.font = .systemFont(ofSize: 14)
        detail.textColor = .secondaryLabelColor
        detail.alignment = .center
        detail.preferredMaxLayoutWidth = 440
        detail.maximumNumberOfLines = 0

        disk.imageScaling = .scaleProportionallyUpOrDown
        disk.setAccessibilityElement(false)
        diskPicker.controlSize = .large
        diskPicker.font = .systemFont(ofSize: 15, weight: .medium)
        diskPicker.setAccessibilityLabel("Disk or folder to scan")
        diskPicker.cell?.lineBreakMode = .byTruncatingMiddle
        diskPicker.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        capacity.font = .systemFont(ofSize: 12)
        capacity.textColor = .secondaryLabelColor
        capacity.lineBreakMode = .byTruncatingMiddle
        let info = NSStackView(views: [diskPicker, capacity])
        info.orientation = .vertical
        info.alignment = .leading
        info.spacing = 4
        let destination = NSStackView(views: [disk, info])
        destination.spacing = 12
        destination.alignment = .centerY

        for button in [scan, settings, folder, cancel] {
            button.bezelStyle = .rounded
            button.controlSize = .large
            button.font = .systemFont(ofSize: 14, weight: .medium)
        }
        actions.spacing = 10
        actions.distribution = .fill
        actions.setHuggingPriority(.required, for: .horizontal)
        actions.addArrangedSubview(scan)
        actions.addArrangedSubview(settings)

        separator.boxType = .separator
        let drop = NSTextField(labelWithString: "or drop a folder here")
        drop.font = .systemFont(ofSize: 13)
        drop.textColor = .secondaryLabelColor
        folder.image = NSImage(systemSymbolName: "folder", accessibilityDescription: nil)
        folder.imagePosition = .imageLeading
        folder.imageHugsTitle = true
        footer.spacing = 8
        footer.addArrangedSubview(folder)
        footer.addArrangedSubview(drop)
        spinner.style = .spinning
        spinner.controlSize = .small
        busy.spacing = 8
        progress.lineBreakMode = .byTruncatingMiddle
        busy.addArrangedSubview(spinner)
        busy.addArrangedSubview(progress)

        group.orientation = .vertical
        group.alignment = .centerX
        group.spacing = 16
        group.translatesAutoresizingMaskIntoConstraints = false
        addSubview(group)
        for view in [icon, title, destination, detail, actions, busy, cancel, separator, footer] {
            group.addArrangedSubview(view)
        }
        group.setCustomSpacing(5, after: icon)
        group.setCustomSpacing(20, after: title)
        group.setCustomSpacing(22, after: actions)
        NSLayoutConstraint.activate([
            group.centerXAnchor.constraint(equalTo: centerXAnchor),
            group.centerYAnchor.constraint(equalTo: centerYAnchor, constant: -4),
            group.widthAnchor.constraint(equalToConstant: 480),
            icon.widthAnchor.constraint(equalToConstant: 78),
            icon.heightAnchor.constraint(equalToConstant: 78),
            disk.widthAnchor.constraint(equalToConstant: 44),
            disk.heightAnchor.constraint(equalToConstant: 44),
            diskPicker.widthAnchor.constraint(equalToConstant: 280),
            capacity.widthAnchor.constraint(lessThanOrEqualTo: diskPicker.widthAnchor),
            detail.widthAnchor.constraint(equalToConstant: 440),
            progress.widthAnchor.constraint(lessThanOrEqualToConstant: 410),
            separator.widthAnchor.constraint(equalToConstant: 392),
        ])
    }
    required init?(coder: NSCoder) { fatalError() }

    func display(_ step: Step, path: String, volumes: [VolumeInfo]) {
        diskPicker.removeAllItems()
        for volume in volumes {
            let item = NSMenuItem(title: volume.name, action: nil, keyEquivalent: "")
            item.representedObject = volume.path
            item.toolTip = volume.path
            diskPicker.menu?.addItem(item)
        }
        let volume = volumes.first { $0.path == path }
        if let volume {
            capacity.stringValue = volume.total > 0 ? "\(Format.size(volume.used)) used of \(Format.size(volume.total))" : volume.path
        } else {
            let item = NSMenuItem(title: (path as NSString).lastPathComponent, action: nil, keyEquivalent: "")
            item.representedObject = path
            diskPicker.menu?.addItem(item)
            capacity.stringValue = path
        }
        if let selected = diskPicker.itemArray.first(where: { $0.representedObject as? String == path }) {
            diskPicker.select(selected)
        }
        diskPicker.toolTip = path
        capacity.toolTip = path
        disk.image = NSWorkspace.shared.icon(forFile: path)
        scan.title = volume == nil ? "Scan Folder" : "Scan Disk"

        self.step = step
        let isScanning = step == .scanning
        diskPicker.isEnabled = !isScanning
        busy.isHidden = !isScanning
        cancel.isHidden = !isScanning
        footer.isHidden = isScanning
        separator.isHidden = isScanning
        actions.isHidden = isScanning
        if isScanning { spinner.startAnimation(nil) } else { spinner.stopAnimation(nil) }
        settings.isHidden = false
        settings.title = "Open System Settings…"
        switch step {
        case .ready:
            title.stringValue = "See what’s taking up space"
            detail.stringValue = "MacTree reads file names and sizes on this Mac. Scanning doesn’t change or delete your files."
            settings.isHidden = true
        case .offerAccess:
            title.stringValue = "Scan your Mac"
            detail.stringValue = "Full Disk Access lets MacTree measure protected folders like Mail and Messages. If you scan now, macOS may ask for access one folder at a time."
            scan.title = "Scan Now"
        case .settings, .settingsUnavailable:
            title.stringValue = step == .settings ? "Turn on MacTree in Full Disk Access" : "Open Full Disk Access manually"
            detail.stringValue = "\(DiskAccess.settingsPath)\nIf MacTree isn’t listed, click + and select MacTree.app. Choose Quit & Reopen if prompted, then start your scan."
            settings.title = "Open Settings Again…"
            scan.title = "Scan with Current Access"
        case .failed(let error):
            title.stringValue = "MacTree couldn’t start the scan"
            settings.isHidden = true
            switch error {
            case EACCES, EPERM:
                detail.stringValue = "MacTree can’t read this location. Check its permissions in Finder or turn on Full Disk Access for protected folders."
                settings.isHidden = false
            case ENOENT, ENOTDIR:
                detail.stringValue = "This location is unavailable. Reconnect the disk or choose another folder."
            default:
                detail.stringValue = String(cString: strerror(error))
            }
            scan.title = "Try Again"
        case .scanning:
            title.stringValue = "Scanning…"
            detail.stringValue = ""
        }
        detail.isHidden = detail.stringValue.isEmpty
        scan.keyEquivalent = !isScanning && step != .offerAccess ? "\r" : ""
        settings.keyEquivalent = step == .offerAccess ? "\r" : ""
        cancel.keyEquivalent = isScanning ? "\u{1b}" : ""
        needsLayout = true
    }

    func updateProgress(_ text: String) {
        progress.stringValue = text
    }
}
