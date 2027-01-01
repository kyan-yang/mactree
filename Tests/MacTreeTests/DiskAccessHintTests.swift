import AppKit
import Testing
@testable import MacTree

struct DiskAccessHintTests {
    private let screen = CGRect(x: 0, y: 40, width: 1024, height: 704)
    private let settings = CGRect(x: 112, y: 64, width: 800, height: 640)

    @Test @MainActor func iconTitleAndGripStartTheSameDrag() throws {
        _ = NSApplication.shared
        let card = PermissionCard(frame: NSRect(origin: .zero, size: HintPlacement.cardSize))
        let icon = try #require(card.hitTest(CGPoint(x: 62, y: 82)))
        #expect(icon is NSDraggingSource)
        #expect(card.hitTest(CGPoint(x: 105, y: 82)) === icon)
        #expect(card.hitTest(CGPoint(x: 260, y: 82)) === icon)
        let close = try #require(card.hitTest(CGPoint(x: 300, y: 63)) as? NSButton)
        var dismissed = false
        card.onDismiss = { dismissed = true }
        close.performClick(nil)
        #expect(dismissed)
    }

    @Test @MainActor func guideShowsOnlyOneInstructionAndTheReasonForAccess() {
        _ = NSApplication.shared
        let card = PermissionCard(frame: NSRect(origin: .zero, size: HintPlacement.cardSize))
        let lines = card.subviews.compactMap { $0 as? NSTextField }
        #expect(lines.map(\.stringValue) == ["Drag this into the list above", "Give MacTree access to scan your disk"])
        for line in lines {
            #expect(line.intrinsicContentSize.width <= line.bounds.width)
            #expect(card.bounds.contains(line.frame))
        }
    }

    @Test func hintSettlesAfterSettingsMovesAndLeavesForAuthentication() {
        var anchor = HintAnchor()
        let first = SettingsWindow(id: 42, frame: settings)
        let restored = SettingsWindow(id: 42, frame: settings.offsetBy(dx: 0, dy: 72))
        #expect(anchor.update(first, elapsed: .milliseconds(120)) == .hide)
        #expect(anchor.update(first, elapsed: .milliseconds(240)) == .show)
        #expect(anchor.update(restored, elapsed: .milliseconds(360)) == .hide)
        #expect(anchor.update(restored, elapsed: .milliseconds(480)) == .show)
        #expect(anchor.update(nil, elapsed: .milliseconds(600)) == .dismiss)
    }

    @Test func hintDoesNotFollowAnUnrelatedWindow() {
        var anchor = HintAnchor()
        let first = SettingsWindow(id: 10, frame: settings)
        _ = anchor.update(first, elapsed: .milliseconds(120))
        _ = anchor.update(first, elapsed: .milliseconds(240))
        #expect(anchor.update(SettingsWindow(id: 11, frame: settings), elapsed: .seconds(1)) == .dismiss)
    }

    @Test func guideHangsBelowTheRightPaneOnATallDisplay() throws {
        let display = CGRect(x: 0, y: 50, width: 1512, height: 900)
        let window = CGRect(x: 280, y: 250, width: 723, height: 610)
        let guide = try #require(HintPlacement(settings: window, visible: display))
        #expect(display.contains(guide.frame))
        #expect(!window.intersects(guide.frame))
        #expect(abs(guide.frame.midX - guide.list.midX) <= 0.5)
        #expect(window.contains(guide.list))
        #expect(guide.list.minX > window.minX + 226)
        #expect(guide.frame.maxY == window.minY - 16)
    }

    /// Frames read from System Settings on macOS 26.6 through Accessibility.
    @Test func outlineMatchesTheMeasuredListAndEndsOnARow() throws {
        let window = CGRect(x: 721, y: 281, width: 723, height: 625)
        let p = try #require(HintPlacement(settings: window, visible: CGRect(x: 0, y: 33, width: 1512, height: 916)))
        #expect(p.list == CGRect(x: 964, y: 585, width: 460, height: 200))
        #expect(p.drop.y == 685) // center of the third row
    }

    @Test func onAShortDisplayTheCardClearsTheDropAreaAndTheSwitches() throws {
        let screen = CGRect(x: 0, y: 72, width: 1280, height: 700)
        let settings = CGRect(x: 150, y: 0, width: 723, height: 610)
        let p = try #require(HintPlacement(settings: settings, visible: screen))
        #expect(screen.contains(p.frame))
        #expect(p.frame.maxY < p.list.minY)
        #expect(p.frame.maxX < settings.maxX - 65)
        #expect(p.frame.minX > settings.minX + 266)
        #expect(p.list.contains(CGPoint(x: 610, y: 425)))
    }

    @Test func guideStaysOnTheDisplayWithSettings() throws {
        let secondary = CGRect(x: -1440, y: -120, width: 1440, height: 850)
        let settings = CGRect(x: -1160, y: 15, width: 723, height: 610)
        let p = try #require(HintPlacement(settings: settings, visible: secondary))
        #expect(secondary.contains(p.frame))
        #expect(secondary.contains(p.list))
        #expect(HintPlacement(settings: settings, visible: screen) == nil)
    }

    @Test func leaveTheControlsAloneWhenThePaneIsClipped() {
        #expect(HintPlacement(settings: settings.offsetBy(dx: 400, dy: 0), visible: screen) == nil)
        #expect(HintPlacement(settings: CGRect(x: 0, y: 0, width: 723, height: 320), visible: screen) == nil)
    }

    @Test func onlyVisibleWindowsOfTheForegroundProcessQualify() throws {
        func window(id: CGWindowID, pid: pid_t, layer: Int = 0, visible: Bool = true) -> [String: Any] {
            [
                kCGWindowNumber as String: NSNumber(value: id),
                kCGWindowOwnerPID as String: NSNumber(value: pid),
                kCGWindowLayer as String: layer,
                kCGWindowIsOnscreen as String: visible,
                kCGWindowAlpha as String: 1.0,
                kCGWindowBounds as String: CGRect(x: -800, y: -200, width: 700, height: 650).dictionaryRepresentation
            ]
        }
        let unrelated = [window(id: 1, pid: 99), window(id: 2, pid: 40, layer: 3), window(id: 3, pid: 40, visible: false)]
        #expect(SettingsWindow.find(in: unrelated, owner: 40, primaryTop: 768) == nil)
        let windows = unrelated + [window(id: 4, pid: 40)]
        var prompt = window(id: 6, pid: 40)
        prompt[kCGWindowBounds as String] = CGRect(x: -580, y: 0, width: 260, height: 373).dictionaryRepresentation
        #expect(SettingsWindow.find(in: [prompt] + windows, owner: 40, primaryTop: 768) == nil)
        let result = try #require(SettingsWindow.find(in: windows, owner: 40, primaryTop: 768))
        #expect(result.id == 4)
        #expect(result.frame == CGRect(x: -800, y: 318, width: 700, height: 650))
    }
}
