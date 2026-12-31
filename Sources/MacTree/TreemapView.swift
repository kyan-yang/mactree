import AppKit

/// Cushion treemap of the scanned tree (WizTree / WinDirStat / SequoiaView style).
///
/// * Layout: squarified treemap per folder. Folders are dark-gray framed regions that reserve a label
///   strip at the top when they are large enough; files are cushion-shaded rectangles coloured by
///   extension with a 1 px dark grid between them. Everything below ~0.5 px² is not laid out
///   individually: the remaining area of a folder is filled with small "residue" cells so that no
///   region is left as a flat gray hole (WizTree shows the same fine texture there).
/// * Rendering happens on a background queue into a BGRA pixel buffer at the backing scale of the
///   window. Labels, hover and selection outlines are drawn on top on the main thread.
/// * Geometry for hit-testing lives in a `TreemapLayout` produced by the same pass as the image, so a
///   render in flight, a zoom, or an export at a different size can never leave stale rectangles
///   behind. `FSNode.mapRect` is still filled for laid-out nodes (advisory only).
final class TreemapView: NSView {
    let model = AppModel.shared

    /// One finished render: the image, its geometry and the labels to draw over it.
    private final class RenderResult {
        let image: CGImage
        let pixelSize: CGSize
        let scale: CGFloat
        let labels: [(FSNode, TreemapLayout.PxRect)]
        let layout: TreemapLayout
        var root: FSNode { layout.root }
        init(image: CGImage, pixelSize: CGSize, scale: CGFloat, labels: [(FSNode, TreemapLayout.PxRect)], layout: TreemapLayout) {
            self.image = image; self.pixelSize = pixelSize; self.scale = scale; self.labels = labels; self.layout = layout
        }
    }

    private var result: RenderResult?
    private let renderQueue = DispatchQueue(label: "MacTree.Treemap", qos: .userInteractive)
    /// Bumped whenever the *content* changes (root, zoom, colours, options). A finished render whose
    /// generation is older is discarded; a plain size change keeps the generation so that an image
    /// rendered for the previous size is still shown (stretched) until the new one is ready.
    private var contentGeneration = 0
    private var renderInFlight = false
    private var renderRequested = false
    private var lastRenderSeconds: Double = 0
    private var observers: [NSObjectProtocol] = []
    private var trackingArea: NSTrackingArea?
    private var hoverNode: FSNode?
    private var wheelAccumulator: CGFloat = 0
    private var wheelLockedUntil: TimeInterval = 0
    private var magnifyAccumulator: CGFloat = 0
    private var magnifyLocked = false

    // Cushion parameters (squarified cushion shading tuned for light and dark themes)
    private let cushionHeight = 0.50      // height of a file cushion (independent of nesting depth)
    private let folderRidge = 0.40        // ridge of a top-level folder; nested folders add smaller ridges
    private let scaleFactor = 0.55        // folder ridge height falls off by this factor per nesting level (sum ≤ 0.9)
    private let ambientLight = 0.20
    private let brightness = 1.12
    private let lightX = -1.0, lightY = -1.0, lightZ = 6.0   // light from the top-left

    private static let timingEnabled: Bool = {
        #if DEBUG
        return true
        #else
        return ProcessInfo.processInfo.environment["MACTREE_TREEMAP_TIMING"] != nil
        #endif
    }()

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.cgColor
        let nc = NotificationCenter.default
        for name in [Notification.Name.scanDidStart, .scanDidFinish, .treeDidChange, .treemapZoomDidChange, .fileTypeSelectionDidChange, .optionsDidChange] {
            observers.append(nc.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in self?.contentDidChange() })
        }
        observers.append(nc.addObserver(forName: .selectionDidChange, object: nil, queue: .main) { [weak self] _ in self?.needsDisplay = true })
        observers.append(nc.addObserver(forName: .hoverDidChange, object: nil, queue: .main) { [weak self] _ in self?.needsDisplay = true })
        if ProcessInfo.processInfo.environment["MACTREE_TREEMAP_TEST"] != nil {
            observers.append(nc.addObserver(forName: .scanDidFinish, object: nil, queue: .main) { [weak self] _ in self?.runTestHooks() })
        }
    }

    /// Debug helper (like the SIGUSR1 screenshot hook): `MACTREE_TREEMAP_TEST="zoom=/path;select=/path;ext=3;hover=x,y;export=/out.png"`
    /// drives the treemap after a scan so that zoom / selection / hover / export can be verified from a script.
    private func runTestHooks() {
        guard let spec = ProcessInfo.processInfo.environment["MACTREE_TREEMAP_TEST"], let root = model.root else { return }
        let parts = spec.split(separator: ";").map { $0.split(separator: "=", maxSplits: 1).map(String.init) }.filter { $0.count == 2 }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
            guard let self = self else { return }
            for kv in parts {
                switch kv[0] {
                case "zoom": if let n = root.node(atPath: kv[1]) { self.model.zoomTreemap(to: n) }
                case "select": if let n = root.node(atPath: kv[1]) { self.model.select(n, source: nil) }
                case "ext": if let i = Int32(kv[1]) { self.model.selectFileType(i) }
                case "resize":
                    let wh = kv[1].split(separator: "x").compactMap { Double($0) }
                    if wh.count == 2, let w = self.window { w.setContentSize(NSSize(width: wh[0], height: wh[1])) }
                default: break
                }
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { [weak self] in
            guard let self = self else { return }
            for kv in parts {
                switch kv[0] {
                case "hover":
                    let xy = kv[1].split(separator: ",").compactMap { Double($0) }
                    guard xy.count == 2 else { continue }
                    let p = NSPoint(x: xy[0], y: xy[1])
                    let t0 = CFAbsoluteTimeGetCurrent()
                    let n = self.node(at: p)
                    let dt = (CFAbsoluteTimeGetCurrent() - t0) * 1e6
                    FileHandle.standardError.write("[test] hover \(p) -> \(n?.path ?? "nil") (\(n.map { Format.size($0.allocated) } ?? "")) in \(Int(dt)) µs\n".data(using: .utf8)!)
                    self.hoverNode = n
                    self.model.setHovered(n)
                case "bench":
                    let wh = kv[1].split(separator: "x").compactMap { Int($0) }
                    guard wh.count == 2, let root = self.model.effectiveTreemapRoot else { continue }
                    let params = self.makeParams(width: wh[0], height: wh[1], scale: 1, root: root, highlight: false, writeRects: false)
                    let t0 = CFAbsoluteTimeGetCurrent()
                    let out = TreemapRenderer(params: params).render(root: root)
                    let dt = (CFAbsoluteTimeGetCurrent() - t0) * 1000
                    FileHandle.standardError.write(String(format: "[test] bench %dx%d px: layout+render %.1f ms, %d rects, %d labels, %d residue cells\n", wh[0], wh[1], dt, out.layout.count, out.labels.count, out.residueCells).data(using: .utf8)!)
                case "export":
                    let t0 = CFAbsoluteTimeGetCurrent()
                    if let d = self.exportPNG(size: NSSize(width: 1920, height: 1080)) {
                        try? d.write(to: URL(fileURLWithPath: kv[1]))
                        FileHandle.standardError.write("[test] export 1920x1080 \(d.count) bytes in \(Int((CFAbsoluteTimeGetCurrent() - t0) * 1000)) ms\n".data(using: .utf8)!)
                    }
                default: break
                }
            }
        }
    }
    required init?(coder: NSCoder) { fatalError() }
    deinit { observers.forEach { NotificationCenter.default.removeObserver($0) } }

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let t = trackingArea { removeTrackingArea(t) }
        let t = NSTrackingArea(rect: bounds, options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self, userInfo: nil)
        addTrackingArea(t)
        trackingArea = t
    }

    override func layout() {
        super.layout()
        if result == nil || result!.pixelSize != pixelSize() { scheduleRender() }
    }

    override func viewDidEndLiveResize() {
        super.viewDidEndLiveResize()
        scheduleRender()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        scheduleRender()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        scheduleRender()
    }

    /// Options ▸ Show Treemap hides our container; nothing is rendered while hidden and a render is
    /// scheduled as soon as the view becomes visible again.
    override func viewDidUnhide() {
        super.viewDidUnhide()
        scheduleRender()
    }

    private var isEffectivelyVisible: Bool { window != nil && !isHiddenOrHasHiddenAncestor }

    private func pixelSize() -> CGSize {
        let s = window?.backingScaleFactor ?? 2
        return CGSize(width: floor(bounds.width * s), height: floor(bounds.height * s))
    }

    // MARK: - Rendering pipeline

    private func contentDidChange() {
        contentGeneration += 1
        if model.isScanning || model.root == nil {
            result = nil
            needsDisplay = true
        }
        scheduleRender()
    }

    /// Requests a render. Requests are coalesced: at most one render runs at a time and at most one
    /// more is queued behind it, so a burst of resize/option events produces only the renders needed.
    func scheduleRender() {
        renderRequested = true
        if !renderInFlight {
            DispatchQueue.main.async { [weak self] in self?.startRenderIfNeeded() }
        }
    }

    private func startRenderIfNeeded() {
        guard renderRequested, !renderInFlight else { return }
        guard isEffectivelyVisible else { return }                    // keep the request pending until visible
        guard let root = model.effectiveTreemapRoot, !model.isScanning else {
            renderRequested = false
            result = nil
            needsDisplay = true
            return
        }
        let size = pixelSize()
        guard size.width >= 8, size.height >= 8 else { renderRequested = false; return }
        // slow renders (huge scans) are skipped while the user drags a splitter; the last image is stretched instead
        if inLiveResize && lastRenderSeconds > 0.12 { return }
        renderRequested = false
        renderInFlight = true
        let gen = contentGeneration
        let scale = window?.backingScaleFactor ?? 2
        let params = makeParams(width: Int(size.width), height: Int(size.height), scale: scale, root: root, highlight: true, writeRects: true)
        let t0 = CFAbsoluteTimeGetCurrent()
        renderQueue.async { [weak self] in
            let renderer = TreemapRenderer(params: params)
            let out = renderer.render(root: root)
            let elapsed = CFAbsoluteTimeGetCurrent() - t0
            if TreemapView.timingEnabled {
                let msg = String(format: "[treemap] %dx%d px @%.0fx: layout+render %.1f ms, %d rects, %d labels, %d residue cells\n",
                                 params.width, params.height, Double(scale), out.renderSeconds * 1000, out.layout.count, out.labels.count, out.residueCells)
                FileHandle.standardError.write(msg.data(using: .utf8)!)
            }
            if let dump = ProcessInfo.processInfo.environment["MACTREE_TREEMAP_DUMP"] {
                let rep = NSBitmapImageRep(cgImage: out.image)
                try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: dump))
            }
            DispatchQueue.main.async {
                guard let self = self else { return }
                self.renderInFlight = false
                self.lastRenderSeconds = elapsed
                if gen == self.contentGeneration {
                    self.result = RenderResult(image: out.image, pixelSize: size, scale: scale, labels: out.labels, layout: out.layout)
                    self.needsDisplay = true
                } else {
                    self.renderRequested = true          // content changed meanwhile: render again
                }
                self.startRenderIfNeeded()
            }
        }
    }

    /// WizTree draws treemap labels in a slightly smaller font than the grids (Segoe UI 9 pt ≈ 12 px).
    private var labelFont: NSFont { NSFont.systemFont(ofSize: max(9, Theme.fontSize - 2)) }

    private func makeParams(width: Int, height: Int, scale: CGFloat, root: FSNode, highlight: Bool, writeRects: Bool) -> RenderParams {
        let options = model.options
        let font = labelFont
        let attrs: [NSAttributedString.Key: Any] = [.font: font]
        let lineHeight = ceil(font.ascender - font.descender + font.leading)
        let labelH = Int((lineHeight + 2) * scale)
        // a label is only worth a strip when at least ~3 characters of the name plus the size fit ("The… (55.3 GB)")
        let probe = "abc… (\(Format.size(123_456_789_012)))"
        let minLabelW = Int(ceil((probe as NSString).size(withAttributes: attrs).width + 8) * scale)
        let free = (model.showsFreeSpaceOnTreemap && root === model.root) ? model.freeSpaceNode : nil
        return RenderParams(width: width, height: height, scale: Double(scale),
                            labelHeight: labelH, minLabelWidth: minLabelW,
                            border: max(2, Int((3 * scale).rounded())), frameInset: max(1, Int((2 * scale).rounded())),
                            showNames: options.showNamesInTreemap, gradient: options.gradientTreemap,
                            colors: model.extensionColors, highlightExt: highlight ? model.selectedExtIndex : -1,
                            freeSpace: free, writeRects: writeRects,
                            cushionHeight: cushionHeight, folderRidge: folderRidge, scaleFactor: scaleFactor, ambient: ambientLight, brightness: brightness,
                            lightX: lightX, lightY: lightY, lightZ: lightZ)
    }

    /// Renders the treemap (with labels) to a PNG of the given pixel size — File ▸ Export Treemap Image.
    /// The export uses its own layout and never touches the on-screen geometry.
    func exportPNG(size: NSSize) -> Data? {
        guard let root = model.effectiveTreemapRoot else { return nil }
        let w = max(8, Int(size.width)), h = max(8, Int(size.height))
        let params = makeParams(width: w, height: h, scale: 1, root: root, highlight: false, writeRects: false)
        let out = TreemapRenderer(params: params).render(root: root)
        guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: w, pixelsHigh: h, bitsPerSample: 8, samplesPerPixel: 4,
                                         hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
              let gctx = NSGraphicsContext(bitmapImageRep: rep) else { return nil }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = gctx
        let ctx = gctx.cgContext
        ctx.draw(out.image, in: CGRect(x: 0, y: 0, width: w, height: h))
        // flip so the label code (written for a flipped view) can be reused
        ctx.saveGState()
        ctx.translateBy(x: 0, y: CGFloat(h)); ctx.scaleBy(x: 1, y: -1)
        let flipped = NSGraphicsContext(cgContext: ctx, flipped: true)
        NSGraphicsContext.current = flipped
        drawLabels(out.labels, scale: 1)
        ctx.restoreGState()
        NSGraphicsContext.restoreGraphicsState()
        return rep.representation(using: .png, properties: [:])
    }

    // MARK: - Drawing

    override func draw(_ dirtyRect: NSRect) {
        Theme.treemapBackground.setFill()
        bounds.fill()
        guard let r = result, let ctx = NSGraphicsContext.current?.cgContext else {
            if model.isScanning {
                let text = "Scanning…"
                let attrs: [NSAttributedString.Key: Any] = [.font: Theme.font, .foregroundColor: Theme.secondaryText]
                let size = (text as NSString).size(withAttributes: attrs)
                (text as NSString).draw(at: NSPoint(x: bounds.midX - size.width / 2, y: bounds.midY - size.height / 2), withAttributes: attrs)
            }
            return
        }
        let drawSize = CGSize(width: r.pixelSize.width / r.scale, height: r.pixelSize.height / r.scale)
        // while a re-render for a new size is pending, the previous image is stretched to the bounds
        let sx = bounds.width / drawSize.width, sy = bounds.height / drawSize.height
        let stretched = abs(sx - 1) > 0.001 || abs(sy - 1) > 0.001
        ctx.saveGState()
        if stretched { ctx.scaleBy(x: sx, y: sy) }
        ctx.saveGState()
        ctx.interpolationQuality = stretched ? .low : .none
        ctx.translateBy(x: 0, y: drawSize.height)      // CGContext draws images un-flipped
        ctx.scaleBy(x: 1, y: -1)
        ctx.draw(r.image, in: CGRect(origin: .zero, size: drawSize))
        ctx.restoreGState()

        drawLabels(r.labels, scale: r.scale)

        // hover outline (thin, translucent)
        if let h = model.hoveredNode, h !== model.selectedNode, let px = r.layout.rect(for: h) {
            let rect = viewRect(px, scale: r.scale)
            Theme.treemapHover.withAlphaComponent(0.55).setStroke()
            let p = NSBezierPath(rect: rect.insetBy(dx: 0.5, dy: 0.5)); p.lineWidth = 1; p.stroke()
        }
        // selection outline: white, 2 px, exactly around the node's rectangle — only while the
        // selected node is inside the rendered (zoomed) root and was laid out
        if let s = model.selectedNode, let px = r.layout.rect(for: s) {
            let rect = viewRect(px, scale: r.scale)
            Theme.treemapSelection.setStroke()
            let p = NSBezierPath(rect: rect.insetBy(dx: 1, dy: 1)); p.lineWidth = 2; p.stroke()
        }
        ctx.restoreGState()
    }

    private func viewRect(_ px: TreemapLayout.PxRect, scale: CGFloat) -> NSRect {
        NSRect(x: CGFloat(px.x) / scale, y: CGFloat(px.y) / scale, width: CGFloat(px.w) / scale, height: CGFloat(px.h) / scale)
    }

    private func drawLabels(_ labels: [(FSNode, TreemapLayout.PxRect)], scale: CGFloat) {
        guard !labels.isEmpty else { return }
        let font = labelFont
        let shadow = NSShadow()
        shadow.shadowColor = NSColor.black.withAlphaComponent(0.85)
        shadow.shadowBlurRadius = 1.5
        shadow.shadowOffset = NSSize(width: 0, height: -1)
        let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: Theme.treemapLabel, .shadow: shadow]
        func width(_ s: String) -> CGFloat { (s as NSString).size(withAttributes: attrs).width }
        let lineH = ceil(font.ascender - font.descender + font.leading)
        for (node, px) in labels {
            let r = viewRect(px, scale: scale)
            let name: String
            if node.kind == .freeSpace { name = "Free Space" }
            else if node.isRoot { name = model.displayName(for: node) }
            else { name = node.name + "/" }
            let suffix = " (\(Format.size(node.allocated)))"
            let maxW = r.width - 4
            var text = name + suffix
            if width(text) > maxW {
                // truncate the name with an ellipsis like WizTree ("The… (55.3 GB)"); binary search the length
                let chars = Array(name)
                var lo = 0, hi = chars.count
                while lo < hi {
                    let mid = (lo + hi + 1) / 2
                    if width(String(chars[0..<mid]) + "…" + suffix) <= maxW { lo = mid } else { hi = mid - 1 }
                }
                if lo < 1 { continue }      // not even one character fits: draw nothing
                text = String(chars[0..<lo]) + "…" + suffix
            }
            (text as NSString).draw(at: NSPoint(x: r.minX + 2, y: r.minY + (r.height - lineH) / 2), withAttributes: attrs)
        }
    }

    // MARK: - Hit testing & mouse

    private func node(at point: NSPoint) -> FSNode? {
        guard let r = result else { return nil }
        let drawSize = CGSize(width: r.pixelSize.width / r.scale, height: r.pixelSize.height / r.scale)
        let sx = drawSize.width / max(1, bounds.width), sy = drawSize.height / max(1, bounds.height)
        return r.layout.node(atX: Int(point.x * sx * r.scale), y: Int(point.y * sy * r.scale))
    }

    override func mouseMoved(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        let n = node(at: p)
        if n !== hoverNode {
            hoverNode = n
            model.setHovered(n)
            if let n = n {
                toolTip = n.kind == .freeSpace ? "Free Space\n\(Format.size(n.allocated))" : "\(n.displayPath)\n\(Format.size(n.allocated))"
            } else {
                toolTip = nil
            }
        }
    }

    override func mouseExited(with event: NSEvent) {
        hoverNode = nil
        toolTip = nil
        model.setHovered(nil)
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        let p = convert(event.locationInWindow, from: nil)
        guard let n = node(at: p) else { return }
        if event.clickCount == 2 {
            // double-click zooms into the folder (a file zooms into its parent folder)
            if n.kind == .freeSpace { return }
            zoomIn(from: n)
            return
        }
        model.select(n, source: self)
    }

    override func rightMouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        let p = convert(event.locationInWindow, from: nil)
        guard let n = node(at: p) else { return }
        model.select(n, source: self)
        let menu = FileActions.contextMenu(for: [n], target: self)
        NSMenu.popUpContextMenu(menu, with: event, for: self)
    }

    /// Zooms into `node` if it is a folder, otherwise into its (real) parent folder.
    private func zoomIn(from node: FSNode) {
        var t = node
        if !t.isDirectory, let p = t.parent { t = p }
        while t.isSynthetic, let p = t.parent { t = p }
        model.zoomTreemap(to: t)
    }

    private func zoomOut() {
        if let z = model.treemapZoomRoot { model.zoomTreemap(to: z.parent) }
    }

    override func scrollWheel(with event: NSEvent) {
        // ctrl+wheel (or cmd+wheel): zoom in on the hovered folder / out to the parent
        guard event.modifierFlags.contains(.control) || event.modifierFlags.contains(.command) else {
            super.scrollWheel(with: event)
            return
        }
        let now = CFAbsoluteTimeGetCurrent()
        if event.phase == .began || event.phase == .ended || event.phase == .cancelled { wheelAccumulator = 0 }
        if now < wheelLockedUntil { return }
        wheelAccumulator += event.hasPreciseScrollingDeltas ? event.scrollingDeltaY : event.scrollingDeltaY * 10
        if wheelAccumulator > 6 {
            if let n = hoverNode ?? model.selectedNode { zoomIn(from: n) }
        } else if wheelAccumulator < -6 {
            zoomOut()
        } else {
            return
        }
        wheelAccumulator = 0
        wheelLockedUntil = now + 0.3
    }

    override func magnify(with event: NSEvent) {
        if event.phase == .began { magnifyAccumulator = 0; magnifyLocked = false }
        magnifyAccumulator += event.magnification
        if !magnifyLocked {
            if magnifyAccumulator > 0.2 {
                magnifyLocked = true
                if let n = hoverNode ?? model.selectedNode { zoomIn(from: n) }
            } else if magnifyAccumulator < -0.2 {
                magnifyLocked = true
                zoomOut()
            }
        }
        if event.phase == .ended || event.phase == .cancelled { magnifyAccumulator = 0; magnifyLocked = false }
    }

    override func keyDown(with event: NSEvent) {
        switch event.keyCode {
        case 51, 117: wtDelete(nil)
        case 53: zoomOut()          // escape
        default: super.keyDown(with: event)
        }
    }
}

// MARK: - Context menu actions

extension TreemapView: NodeActionResponder {
    private var target: FSNode? { model.selectedNode }
    @objc func wtOpen(_ sender: Any?) { if let n = target { FileActions.open(n) } }
    @objc func wtReveal(_ sender: Any?) { if let n = target { FileActions.revealInFinder(n) } }
    @objc func wtTerminal(_ sender: Any?) { if let n = target { FileActions.openTerminal(n) } }
    @objc func wtZoomIn(_ sender: Any?) {
        guard let n = target else { return }
        var t = n
        if !t.isDirectory, let p = t.parent { t = p }
        while t.isSynthetic, let p = t.parent { t = p }
        model.zoomTreemap(to: t)
    }
    @objc func wtZoomOut(_ sender: Any?) { if let z = model.treemapZoomRoot { model.zoomTreemap(to: z.parent) } }
    @objc func wtCopy(_ sender: Any?) { if let n = target { FileActions.copyFiles([n]) } }
    @objc func wtCopyPath(_ sender: Any?) { if let n = target { FileActions.copyPath([n]) } }
    @objc func wtCopyName(_ sender: Any?) { if let n = target { FileActions.copyName([n]) } }
    @objc func wtCopyListing(_ sender: Any?) { if let n = target { FileActions.copyListing(n) } }
    @objc func wtRename(_ sender: Any?) { (window?.windowController as? MainWindowController)?.treeViewController.wtRename(sender) }
    @objc func wtDelete(_ sender: Any?) { if let n = target, !n.isRoot { FileActions.moveToTrash([n], window: window) } }
    @objc func wtExpandAll(_ sender: Any?) { (window?.windowController as? MainWindowController)?.treeViewController.wtExpandAll(sender) }
    @objc func wtCollapseAll(_ sender: Any?) { (window?.windowController as? MainWindowController)?.treeViewController.wtCollapseAll(sender) }
    @objc func wtProperties(_ sender: Any?) { if let n = target { FileActions.showProperties(n, window: window) } }
}

// MARK: - Layout index

/// Rectangles (device pixels) of every node laid out by one render pass, plus, for every folder, the
/// index range of its laid-out children. Children are stored in size order, so the laid-out children
/// of a folder are always a prefix of `FSNode.children` and hit-testing is O(depth × visible children).
final class TreemapLayout {
    struct PxRect {
        var x: Int32, y: Int32, w: Int32, h: Int32
        @inline(__always) func contains(_ px: Int, _ py: Int) -> Bool {
            px >= Int(x) && px < Int(x) + Int(w) && py >= Int(y) && py < Int(y) + Int(h)
        }
    }
    let root: FSNode
    private(set) var rootRect = PxRect(x: 0, y: 0, w: 0, h: 0)
    private var nodes: [FSNode] = []
    private var rects: [PxRect] = []
    private var childRange: [ObjectIdentifier: Range<Int>] = [:]

    init(root: FSNode) { self.root = root; nodes.reserveCapacity(4096); rects.reserveCapacity(4096) }

    var count: Int { nodes.count }

    func setRootRect(_ r: PxRect) { rootRect = r }

    @inline(__always) func append(_ node: FSNode, _ rect: PxRect) { nodes.append(node); rects.append(rect) }
    func setChildren(of folder: FSNode, range: Range<Int>) { childRange[ObjectIdentifier(folder)] = range }
    func children(of folder: FSNode) -> Range<Int> { childRange[ObjectIdentifier(folder)] ?? 0..<0 }
    func node(at index: Int) -> FSNode { nodes[index] }
    func rect(at index: Int) -> PxRect { rects[index] }

    /// Deepest laid-out node containing the device pixel (x, y); nil outside the root.
    func node(atX x: Int, y: Int) -> FSNode? {
        guard rootRect.contains(x, y) else { return nil }
        var cur = root
        while true {
            let range = children(of: cur)
            var hit = -1
            for i in range where rects[i].contains(x, y) { hit = i; break }
            if hit < 0 { return cur }
            let n = nodes[hit]
            if n.kind != .directory { return n }
            cur = n
        }
    }

    /// Rectangle of `node` if it was laid out by this pass (walks the ancestor chain from the root).
    func rect(for node: FSNode) -> PxRect? {
        if node === root { return rootRect }
        var chain: [FSNode] = []
        var n: FSNode? = node
        var found = false
        while let c = n {
            if c === root { found = true; break }
            chain.append(c)
            n = c.parent
        }
        guard found else { return nil }
        var cur = root
        var rect: PxRect? = nil
        for c in chain.reversed() {
            let range = children(of: cur)
            var idx = -1
            for i in range where nodes[i] === c { idx = i; break }
            if idx < 0 { return nil }
            rect = rects[idx]
            cur = c
        }
        return rect
    }
}

// MARK: - Renderer

struct RenderParams {
    let width: Int
    let height: Int
    let scale: Double            // device pixels per point
    let labelHeight: Int         // px
    let minLabelWidth: Int       // px — region width needed before a label strip is reserved
    let border: Int              // px black margin around the root region
    let frameInset: Int          // px gray frame inside every folder region
    let showNames: Bool
    let gradient: Bool
    let colors: [UInt32]
    let highlightExt: Int32
    let freeSpace: FSNode?
    let writeRects: Bool
    let cushionHeight: Double
    let folderRidge: Double
    let scaleFactor: Double
    let ambient: Double
    let brightness: Double
    let lightX: Double, lightY: Double, lightZ: Double
}

struct RenderOutput {
    let image: CGImage
    let layout: TreemapLayout
    let labels: [(FSNode, TreemapLayout.PxRect)]
    let renderSeconds: Double
    let residueCells: Int
}

/// Off-screen treemap renderer: squarified layout + cushion shading into a BGRA pixel buffer.
final class TreemapRenderer {
    let p: RenderParams
    private let width: Int, height: Int
    private var pixels: UnsafeMutablePointer<UInt32>
    private var labels: [(FSNode, TreemapLayout.PxRect)] = []
    private var layout: TreemapLayout!
    private let lx: Double, ly: Double, lz: Double
    private var residueCells = 0

    private static let folderColor: UInt32 = 0xFF3A3A3A     // dark-gray folder frame (tuned for readability)
    private static let gridColor: UInt32 = 0xFF161616       // 1 px separator between files
    private static let freeColor: UInt32 = 0xFF4A4A4A       // flat "Free Space" block
    private static let minArea = 0.5                        // px² — smaller items are not laid out individually
    private static let residueTargetArea = 2.0              // pt² — size of the cells that fill the residue (scaled to device px)
    private var residueArea: Double { TreemapRenderer.residueTargetArea * p.scale * p.scale }

    init(params: RenderParams) {
        p = params
        width = max(1, params.width); height = max(1, params.height)
        pixels = UnsafeMutablePointer<UInt32>.allocate(capacity: width * height)
        pixels.initialize(repeating: 0xFF000000, count: width * height)
        let len = (params.lightX * params.lightX + params.lightY * params.lightY + params.lightZ * params.lightZ).squareRoot()
        lx = params.lightX / len; ly = params.lightY / len; lz = params.lightZ / len
    }

    private struct Rect { var x: Double; var y: Double; var w: Double; var h: Double
        var area: Double { w * h }
    }
    private typealias Surface = (ax: Double, bx: Double, ay: Double, by: Double)

    func render(root: FSNode) -> RenderOutput {
        let t0 = CFAbsoluteTimeGetCurrent()
        layout = TreemapLayout(root: root)
        let b = Double(p.border)
        let full = Rect(x: b, y: b, w: Double(width) - 2 * b, h: Double(height) - 2 * b)
        let rootPx = pxRect(full)
        layout.setRootRect(rootPx)
        if p.writeRects { setMapRect(root, rootPx) }
        renderFolder(root, rect: full, surface: (0, 0, 0, 0), level: 0, isRoot: true)
        let total = CFAbsoluteTimeGetCurrent() - t0

        // hand the pixel buffer to CoreGraphics without copying
        let byteCount = width * height * 4
        let provider = CGDataProvider(dataInfo: nil, data: pixels, size: byteCount, releaseData: { _, data, _ in
            UnsafeMutableRawPointer(mutating: data).assumingMemoryBound(to: UInt32.self).deallocate()
        })!
        let image = CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
                            space: CGColorSpaceCreateDeviceRGB(),
                            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue),
                            provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)!
        pixels = UnsafeMutablePointer<UInt32>.allocate(capacity: 1)   // ownership moved to the image
        return RenderOutput(image: image, layout: layout, labels: labels, renderSeconds: total, residueCells: residueCells)
    }

    deinit { pixels.deallocate() }

    // MARK: Layout

    @inline(__always) private func pxRect(_ r: Rect) -> TreemapLayout.PxRect {
        let x1 = Int32(r.x.rounded()), y1 = Int32(r.y.rounded())
        let x2 = Int32((r.x + r.w).rounded()), y2 = Int32((r.y + r.h).rounded())
        return TreemapLayout.PxRect(x: x1, y: y1, w: max(0, x2 - x1), h: max(0, y2 - y1))
    }

    private func setMapRect(_ n: FSNode, _ r: TreemapLayout.PxRect) {
        n.mapX = UInt16(max(0, min(65535, Int(r.x))))
        n.mapY = UInt16(max(0, min(65535, Int(r.y))))
        n.mapW = UInt16(max(0, min(65535, Int(r.w))))
        n.mapH = UInt16(max(0, min(65535, Int(r.h))))
    }

    private func renderFolder(_ node: FSNode, rect: Rect, surface: Surface, level: Int, isRoot: Bool) {
        let px = pxRect(rect)
        guard px.w > 0, px.h > 0 else { return }
        // folders too small to show anything inside are drawn as one cell in the colour of their largest file
        if !isRoot && (px.w < 3 || px.h < 3 || Double(px.w) * Double(px.h) < 6) {
            renderCell(px, color: dominantColor(of: node), surface: surface, level: level)
            return
        }
        fillRect(Int(px.x), Int(px.y), Int(px.x + px.w), Int(px.y + px.h), TreemapRenderer.folderColor)

        // inner area: gray frame all around (thinner for small regions, none below ~10 px where a 1 px
        // grid line separates the folder from its neighbours); label strip at the top when big enough
        let side = min(rect.w, rect.h)
        var inset = min(Double(p.frameInset), floor(side / 24))
        var inner: Rect
        if inset >= 1 {
            inner = Rect(x: rect.x + inset, y: rect.y + inset, w: rect.w - 2 * inset, h: rect.h - 2 * inset)
        } else {
            inset = 0
            let gx = Double(px.w) > 2 ? 1.0 : 0.0, gy = Double(px.h) > 2 ? 1.0 : 0.0
            if gx > 0 { fillRect(Int(px.x + px.w) - 1, Int(px.y), Int(px.x + px.w), Int(px.y + px.h), TreemapRenderer.gridColor) }
            if gy > 0 { fillRect(Int(px.x), Int(px.y + px.h) - 1, Int(px.x + px.w), Int(px.y + px.h), TreemapRenderer.gridColor) }
            inner = Rect(x: Double(px.x), y: Double(px.y), w: Double(px.w) - gx, h: Double(px.h) - gy)
        }
        let labelH = Double(p.labelHeight)
        if p.showNames && inset >= 1 && inner.w >= Double(p.minLabelWidth) && inner.h >= labelH * 2 {
            labels.append((node, pxRect(Rect(x: inner.x, y: inner.y, w: inner.w, h: labelH))))
            inner.y += labelH
            inner.h -= labelH
        }
        guard inner.w >= 1, inner.h >= 1 else { return }

        var surf = surface
        if p.gradient && !isRoot { addRidge(&surf, rect, height: p.folderRidge * pow(p.scaleFactor, Double(level - 1))) }

        // children (sorted by allocated desc) + the free-space block at the root of a volume scan
        var items: [FSNode] = node.children
        var total = node.allocated
        if isRoot, let free = p.freeSpace, free.allocated > 0 {
            items.append(free)
            total += free.allocated
            items.sort { $0.allocated > $1.allocated }
        }
        guard total > 0, !items.isEmpty else { return }

        let start = layout.count
        let res = squarify(count: items.count, total: total, in: inner, bytes: { items[$0].allocated }) { i, r in
            let pr = self.pxRect(r)
            self.layout.append(items[i], pr)
            if self.p.writeRects { self.setMapRect(items[i], pr) }
        }
        let end = layout.count
        layout.setChildren(of: node, range: start..<end)
        if p.writeRects {
            // children that were laid out by an earlier pass but not by this one must not keep a rectangle;
            // earlier passes also laid out a prefix, so stop at the first child that is already clear
            var k = res.used
            while k < items.count, items[k].mapW != 0 || items[k].mapH != 0 { items[k].mapW = 0; items[k].mapH = 0; k += 1 }
        }
        for i in start..<end {
            let n = layout.node(at: i)
            let r = layout.rect(at: i)
            let dr = Rect(x: Double(r.x), y: Double(r.y), w: Double(r.w), h: Double(r.h))
            if n.kind == .directory {
                renderFolder(n, rect: dr, surface: surf, level: level + 1, isRoot: false)
            } else if n.kind == .freeSpace {
                fillRect(Int(r.x), Int(r.y), Int(r.x + r.w), Int(r.y + r.h), TreemapRenderer.freeColor)
                if p.showNames && Double(r.w) >= Double(p.minLabelWidth) && Double(r.h) >= labelH * 1.5 {
                    labels.append((n, TreemapLayout.PxRect(x: r.x + Int32(p.frameInset), y: r.y + Int32(p.frameInset), w: r.w - 2 * Int32(p.frameInset), h: Int32(labelH))))
                }
            } else {
                renderCell(r, color: color(for: n), surface: surf, level: level + 1)
            }
        }

        // residue: the sub-pixel tail of the children fills the remaining area with small cells
        if res.remainingBytes > 0 && res.remaining.area >= 1 && res.remaining.w >= 1 && res.remaining.h >= 1 {
            renderResidue(items, from: res.used, bytes: res.remainingBytes, in: res.remaining, pixelsPerByte: inner.area / Double(total),
                          surface: surf, level: level + 1)
        }
    }

    /// Colour of the largest file reachable through the largest children (children are sorted by size).
    private func dominantColor(of dir: FSNode) -> UInt32 {
        var n = dir
        var depth = 0
        while n.kind == .directory, depth < 64 {
            var next: FSNode? = nil
            for c in n.children.prefix(3) where c.kind != .directory { return color(for: c) }
            if let f = n.children.first { next = f }
            guard let nx = next else { break }
            n = nx; depth += 1
        }
        return n.kind == .directory ? (p.highlightExt >= 0 ? dim(TreemapPalette.gray.packed) : TreemapPalette.gray.packed) : color(for: n)
    }

    @inline(__always) private func color(for node: FSNode) -> UInt32 {
        var color = node.extIndex >= 0 && Int(node.extIndex) < p.colors.count ? p.colors[Int(node.extIndex)] : TreemapPalette.gray.packed
        if p.highlightExt >= 0 && node.extIndex != p.highlightExt { color = dim(color) }
        return color
    }

    /// Files of other types are dimmed to ~30 % while a file type is selected in the File Types panel.
    @inline(__always) private func dim(_ color: UInt32) -> UInt32 {
        let r = (color >> 16) & 0xFF, g = (color >> 8) & 0xFF, b = color & 0xFF
        return ((r * 3 / 10) << 16) | ((g * 3 / 10) << 8) | (b * 3 / 10)
    }

    private struct SquarifyResult { var used: Int; var remaining: Rect; var remainingBytes: Int64 }

    /// Squarified layout of `count` items (sorted by size descending) into `rect`. Items below
    /// `minArea` are not placed; the loop stops at the first one, so nodes below the cut-off are never touched.
    private func squarify(count n: Int, total: Int64, in rect: Rect, bytes: (Int) -> Int64, place: (Int, Rect) -> Void) -> SquarifyResult {
        let scale = rect.area / Double(total)          // pixels per byte
        var remaining = rect
        var remainingBytes = total
        var i = 0
        while i < n && remaining.w >= 1 && remaining.h >= 1 && remainingBytes > 0 {
            let first = bytes(i)
            if Double(first) * scale < TreemapRenderer.minArea { break }
            // build one row along the short side
            let shortSide = min(remaining.w, remaining.h)
            let s2 = shortSide * shortSide
            var rowBytes: Int64 = 0
            let rowStart = i
            var worst = Double.infinity
            var rowMin = Double.infinity, rowMax = 0.0
            while i < n {
                let a = Double(bytes(i)) * scale
                if a < TreemapRenderer.minArea { break }
                let newBytes = rowBytes + bytes(i)
                let newMin = min(rowMin, a), newMax = max(rowMax, a)
                let rowArea = Double(newBytes) * scale
                let newWorst = max(s2 * newMax / (rowArea * rowArea), (rowArea * rowArea) / (s2 * newMin))
                if newWorst <= worst || rowStart == i {
                    worst = newWorst; rowBytes = newBytes; rowMin = newMin; rowMax = newMax
                    i += 1
                } else {
                    break
                }
            }
            if rowBytes == 0 { break }
            let rowArea = Double(rowBytes) * scale
            let horizontalStrip = remaining.w < remaining.h   // row spans the width, stacked top→bottom
            let thickness = horizontalStrip ? min(remaining.h, rowArea / remaining.w) : min(remaining.w, rowArea / remaining.h)
            let span = horizontalStrip ? remaining.w : remaining.h
            var offset = 0.0
            for k in rowStart..<i {
                let len = span * Double(bytes(k)) / Double(rowBytes)
                let r: Rect = horizontalStrip
                    ? Rect(x: remaining.x + offset, y: remaining.y, w: len, h: thickness)
                    : Rect(x: remaining.x, y: remaining.y + offset, w: thickness, h: len)
                offset += len
                place(k, r)
            }
            remainingBytes -= rowBytes
            if horizontalStrip { remaining.y += thickness; remaining.h -= thickness }
            else { remaining.x += thickness; remaining.w -= thickness }
        }
        return SquarifyResult(used: i, remaining: remaining, remainingBytes: max(0, remainingBytes))
    }

    /// Fills the area left over after the squarified pass with small cushion cells. Consecutive
    /// sub-pixel items are merged into cells of ~`residueTargetArea` px² (coloured like their largest
    /// member); the number of nodes examined is bounded by the area, whatever is left beyond that
    /// budget is drawn as gray cells.
    private func renderResidue(_ items: [FSNode], from start: Int, bytes remainingBytes: Int64, in rect: Rect, pixelsPerByte: Double, surface: Surface, level: Int) {
        let targetBytes = max(1, Int64(residueArea / pixelsPerByte))
        var cellBytes: [Int64] = []
        var cellColors: [UInt32] = []
        let maxCells = Int(rect.area / residueArea) + 2
        cellBytes.reserveCapacity(min(maxCells, 256)); cellColors.reserveCapacity(min(maxCells, 256))
        let budget = min(items.count - start, maxCells * 3 + 16)
        var examined: Int64 = 0
        var cur: Int64 = 0
        var curColor: UInt32 = 0
        var k = start
        let stop = start + budget
        while k < stop {
            let n = items[k]
            let b = n.allocated
            if cur == 0 {
                curColor = n.kind == .directory ? TreemapRenderer.folderColor & 0xFFFFFF : color(for: n)
            }
            cur += b; examined += b
            if cur >= targetBytes { cellBytes.append(cur); cellColors.append(curColor); cur = 0 }
            k += 1
        }
        if cur > 0 { cellBytes.append(cur); cellColors.append(curColor) }
        var left = remainingBytes - examined
        if left > 0 {
            // not examined: split evenly into gray cells
            let gray = p.highlightExt >= 0 ? dim(TreemapPalette.gray.packed) : TreemapPalette.gray.packed
            let cells = max(1, min(Int(left / targetBytes), max(1, maxCells - cellBytes.count)))
            let each = left / Int64(cells)
            for _ in 0..<cells { cellBytes.append(each); cellColors.append(gray) }
            left = 0
        }
        guard !cellBytes.isEmpty else { return }
        // cells are merged in size order so they are already roughly descending; sort anyway for squarify
        let order = cellBytes.indices.sorted { cellBytes[$0] > cellBytes[$1] }
        let total = cellBytes.reduce(0, +)
        guard total > 0 else { return }
        _ = squarify(count: order.count, total: total, in: rect, bytes: { cellBytes[order[$0]] }) { i, r in
            let pr = self.pxRect(r)
            guard pr.w > 0, pr.h > 0 else { return }
            self.residueCells += 1
            self.renderCell(pr, color: cellColors[order[i]], surface: surface, level: level)
        }
    }

    /// Draws one file cell: 1 px dark grid on the right/bottom edge + cushion.
    private func renderCell(_ r: TreemapLayout.PxRect, color: UInt32, surface: Surface, level: Int) {
        let ix = Int(r.x), iy = Int(r.y), ix2 = ix + Int(r.w), iy2 = iy + Int(r.h)

        guard ix2 > ix, iy2 > iy else { return }
        let gx2 = ix2 - ix > 2 ? ix2 - 1 : ix2
        let gy2 = iy2 - iy > 2 ? iy2 - 1 : iy2
        if gx2 < ix2 { fillRect(gx2, iy, ix2, iy2, TreemapRenderer.gridColor) }
        if gy2 < iy2 { fillRect(ix, gy2, gx2, iy2, TreemapRenderer.gridColor) }
        if p.gradient {
            var surf = surface
            addRidge(&surf, Rect(x: Double(ix), y: Double(iy), w: Double(gx2 - ix), h: Double(gy2 - iy)), height: p.cushionHeight)
            drawCushion(ix, iy, gx2, gy2, surf, color)
        } else {
            fillRect(ix, iy, gx2, gy2, 0xFF000000 | color)
        }
    }

    // MARK: Pixels

    @inline(__always)
    private func fillRect(_ x1: Int, _ y1: Int, _ x2: Int, _ y2: Int, _ color: UInt32) {
        let cx1 = max(0, x1), cy1 = max(0, y1), cx2 = min(width, x2), cy2 = min(height, y2)
        guard cx2 > cx1, cy2 > cy1 else { return }
        for y in cy1..<cy2 {
            let row = pixels + y * width
            row.advanced(by: cx1).update(repeating: color, count: cx2 - cx1)
        }
    }

    /// Adds a parabolic ridge of the given height over `r` to the surface (WinDirStat cushion model).
    @inline(__always)
    private func addRidge(_ s: inout Surface, _ r: Rect, height h: Double) {
        if r.w > 0 {
            s.ax -= 4 * h / r.w
            s.bx += 4 * h * (r.x + r.x + r.w) / r.w
        }
        if r.h > 0 {
            s.ay -= 4 * h / r.h
            s.by += 4 * h * (r.y + r.y + r.h) / r.h
        }
    }

    private func drawCushion(_ x1: Int, _ y1: Int, _ x2: Int, _ y2: Int, _ s: Surface, _ color: UInt32) {
        let cx1 = max(0, x1), cy1 = max(0, y1), cx2 = min(width, x2), cy2 = min(height, y2)
        guard cx2 > cx1, cy2 > cy1 else { return }
        let ia = p.ambient
        let iS = 1 - ia
        let gain = p.brightness
        let r0 = Double((color >> 16) & 0xFF), g0 = Double((color >> 8) & 0xFF), b0 = Double(color & 0xFF)
        let ax2 = 2 * s.ax, ay2 = 2 * s.ay
        for y in cy1..<cy2 {
            let ny = -(ay2 * (Double(y) + 0.5) + s.by)
            let nyly = ny * ly + lz
            let ny2 = ny * ny + 1
            let row = pixels + y * width
            for x in cx1..<cx2 {
                let nx = -(ax2 * (Double(x) + 0.5) + s.bx)
                var cosa = (nx * lx + nyly) / (nx * nx + ny2).squareRoot()
                if cosa < 0 { cosa = 0 }
                let intensity = (ia + iS * cosa) * gain
                var r = r0 * intensity, g = g0 * intensity, b = b0 * intensity
                // spread channel overflow into the other channels (towards white) like WinDirStat
                let m = max(r, max(g, b))
                if m > 255 {
                    let excess = (m - 255) / 3
                    r = min(255, r * 255 / m + excess); g = min(255, g * 255 / m + excess); b = min(255, b * 255 / m + excess)
                }
                row[x] = 0xFF000000 | (UInt32(r) << 16) | (UInt32(g) << 8) | UInt32(b)
            }
        }
    }
}
