import AppKit
import QuartzCore

/// The example floats in a mouse-transparent window. It has no interactive
/// switch and never reads or changes the permission represented by the example.
final class PermissionDemo: NSView {
    private let example = CALayer()
    private let toggle = CALayer()
    private let thumb = CALayer()
    private let outline = CALayer()
    private let origin: CGPoint
    private let drop: CGPoint
    private var steps: [CALayer] = []
    private let duration: CFTimeInterval = 3.2

    init(screen: NSScreen, settings: CGRect, placement: HintPlacement) {
        let frame = screen.frame
        let list = placement.list.offsetBy(dx: -frame.minX, dy: -frame.minY)
        origin = CGPoint(x: placement.frame.midX - frame.minX, y: placement.frame.maxY - frame.minY - 24)
        drop = CGPoint(x: list.midX + 18, y: list.midY + 9)
        super.init(frame: CGRect(origin: .zero, size: frame.size))
        wantsLayer = true
        setAccessibilityElement(false)

        let opening = settings.offsetBy(dx: -frame.minX, dy: -frame.minY)
        let shade = CAShapeLayer()
        shade.frame = bounds
        let path = CGMutablePath()
        path.addRect(bounds)
        let radius: CGFloat = ProcessInfo.processInfo.operatingSystemVersion.majorVersion >= 26 ? 22 : 10
        path.addRoundedRect(in: opening.insetBy(dx: -1, dy: -1), cornerWidth: radius, cornerHeight: radius)
        shade.path = path
        shade.fillRule = .evenOdd
        shade.fillColor = NSColor.black.withAlphaComponent(0.31).cgColor
        layer?.addSublayer(shade)

        let blue = NSColor.systemBlue.cgColor
        outline.frame = list
        let line = CAShapeLayer()
        line.path = CGPath(roundedRect: outline.bounds.insetBy(dx: 1, dy: 1), cornerWidth: 12, cornerHeight: 12, transform: nil)
        line.fillColor = blue.copy(alpha: 0.11)
        line.strokeColor = blue
        line.lineWidth = 2
        line.shadowColor = blue
        line.shadowRadius = 9
        line.shadowOpacity = 0.26
        line.shadowOffset = .zero
        let fade = CAGradientLayer()
        fade.frame = outline.bounds
        fade.startPoint = CGPoint(x: 0.5, y: 1)
        fade.endPoint = CGPoint(x: 0.5, y: 0)
        fade.colors = [NSColor.black.cgColor, NSColor.black.withAlphaComponent(0.86).cgColor,
                       NSColor.black.withAlphaComponent(0.12).cgColor]
        fade.locations = [0, 0.43, 1]
        outline.mask = fade
        outline.addSublayer(line)
        layer?.addSublayer(outline)

        example.bounds = CGRect(x: 0, y: 0, width: 86, height: 48)
        example.position = drop
        example.cornerRadius = 15
        example.cornerCurve = .continuous
        example.backgroundColor = NSColor(white: 0.235, alpha: 1).cgColor
        example.shadowOpacity = 0.20
        example.shadowRadius = 10
        example.shadowOffset = CGSize(width: 0, height: -4)
        example.opacity = 0
        let icon = CALayer()
        icon.frame = CGRect(x: 8, y: 8, width: 32, height: 32)
        icon.contentsScale = screen.backingScaleFactor
        icon.contents = NSApp.applicationIconImage.cgImage(forProposedRect: nil, context: nil, hints: nil)
        example.addSublayer(icon)

        let track = CALayer()
        track.frame = CGRect(x: 50, y: 15.5, width: 28, height: 17)
        track.cornerRadius = 8.5
        track.backgroundColor = NSColor(white: 0.48, alpha: 1).cgColor
        example.addSublayer(track)
        toggle.frame = track.bounds
        toggle.cornerRadius = track.cornerRadius
        toggle.backgroundColor = blue
        toggle.opacity = 0
        track.addSublayer(toggle)
        thumb.frame = CGRect(x: 2, y: 2, width: 13, height: 13)
        thumb.cornerRadius = 6.5
        thumb.backgroundColor = NSColor.white.cgColor
        track.addSublayer(thumb)
        layer?.addSublayer(example)
    }

    required init?(coder: NSCoder) { fatalError() }

    func demonstrate(steps: [CALayer]) {
        self.steps = steps
        let start = CACurrentMediaTime() + 0.4
        let lift = CGPoint(x: origin.x, y: origin.y + 15)
        let settle = CGPoint(x: drop.x, y: drop.y + 4)
        let points = [origin, lift, settle, drop, drop].map { NSValue(point: $0) }
        animate(example, "position", points, [0, 0.1, 0.43, 0.49, 1], start)
        animate(example, "opacity", [0, 1, 1, 0, 0], [0, 0.08, 0.72, 0.81, 1], start)
        animate(example, "transform.scale", [0.94, 1.04, 1, 1, 0.95, 0.95], [0, 0.11, 0.49, 0.72, 0.81, 1], start)
        animate(toggle, "opacity", [0, 0, 1, 1], [0, 0.51, 0.57, 1], start)
        animate(thumb, "position.x", [8.5, 8.5, 19.5, 19.5], [0, 0.51, 0.57, 1], start)
        for (index, dot) in steps.enumerated() {
            let a = index == 0 ? 0.83 : 0.35
            let b = index == 0 ? 0.35 : 0.83
            animate(dot, "opacity", [a, a, b, b, a, a], [0, 0.45, 0.51, 0.76, 0.82, 1], start)
        }
    }

    func setDragging(_ active: Bool) {
        example.isHidden = active
        if !active, !steps.isEmpty { demonstrate(steps: steps) }
    }

    private func animate(_ target: CALayer, _ key: String, _ values: [Any], _ times: [NSNumber], _ start: CFTimeInterval) {
        let animation = CAKeyframeAnimation(keyPath: key)
        animation.values = values
        animation.keyTimes = times
        animation.duration = duration
        animation.repeatCount = .infinity
        animation.beginTime = target.convertTime(start, from: nil)
        animation.timingFunctions = Array(repeating: CAMediaTimingFunction(name: .easeInEaseOut), count: values.count - 1)
        target.add(animation, forKey: key)
    }
}
