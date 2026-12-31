import AppKit
import Testing
@testable import MacTree

struct DiskAccessHintTests {
    private let screen = CGRect(x: 0, y: 40, width: 1024, height: 704)
    private let settings = CGRect(x: 112, y: 64, width: 800, height: 640)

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

    @Test func compactGuideFitsBesideSettingsOnSmallDisplay() throws {
        let placement = try #require(HintPlacement(beside: settings, visibleFrames: [screen]))
        #expect(screen.contains(placement.frame))
        #expect(placement.frame.minX > settings.maxX)
        #expect(placement.arrow == .left)
        #expect(placement.compact)
    }

    @Test func guidePointsRightWhenSettingsTouchesRightEdge() throws {
        let atRight = settings.offsetBy(dx: 112, dy: 0)
        let placement = try #require(HintPlacement(beside: atRight, visibleFrames: [screen]))
        #expect(screen.contains(placement.frame))
        #expect(placement.frame.maxX < atRight.minX)
        #expect(placement.arrow == .right)
        #expect(!placement.compact)
    }

    @Test func guideUsesDisplayWithMostOfSettingsAndAvoidsItsDock() throws {
        let left = CGRect(x: -1440, y: -120, width: 1440, height: 850)
        let acrossDisplays = CGRect(x: -680, y: -420, width: 800, height: 620)
        let placement = try #require(HintPlacement(beside: acrossDisplays, visibleFrames: [screen, left]))
        #expect(left.contains(placement.frame))
        #expect(placement.frame.maxX < acrossDisplays.minX)
    }

    @Test func noGuideWhenSettingsFillsOrLeavesTheDisplay() {
        #expect(HintPlacement(beside: screen, visibleFrames: [screen]) == nil)
        #expect(HintPlacement(beside: settings.offsetBy(dx: 1024, dy: 0), visibleFrames: [screen]) == nil)
        #expect(HintPlacement(beside: settings, visibleFrames: []) == nil)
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
