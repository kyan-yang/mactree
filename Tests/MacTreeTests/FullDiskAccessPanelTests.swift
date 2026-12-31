import AppKit
import Testing
@testable import MacTree

struct FullDiskAccessPanelTests {
    private let screen = CGRect(x: 0, y: 40, width: 1024, height: 704)
    private let settings = CGRect(x: 112, y: 64, width: 800, height: 640)

    @Test func compactGuideFitsBesideSettingsOnSmallDisplay() throws {
        let placement = try #require(FullDiskAccessPlacement(beside: settings, visibleFrames: [screen]))
        #expect(screen.contains(placement.frame))
        #expect(placement.frame.minX > settings.maxX)
        #expect(placement.arrow == .left)
        #expect(placement.compact)
    }

    @Test func guidePointsRightWhenSettingsTouchesRightEdge() throws {
        let atRight = settings.offsetBy(dx: 112, dy: 0)
        let placement = try #require(FullDiskAccessPlacement(beside: atRight, visibleFrames: [screen]))
        #expect(screen.contains(placement.frame))
        #expect(placement.frame.maxX < atRight.minX)
        #expect(placement.arrow == .right)
        #expect(!placement.compact)
    }

    @Test func guideUsesDisplayWithMostOfSettingsAndAvoidsItsDock() throws {
        let left = CGRect(x: -1440, y: -120, width: 1440, height: 850)
        let acrossDisplays = CGRect(x: -680, y: -420, width: 800, height: 620)
        let placement = try #require(FullDiskAccessPlacement(beside: acrossDisplays, visibleFrames: [screen, left]))
        #expect(left.contains(placement.frame))
        #expect(placement.frame.maxX < acrossDisplays.minX)
    }

    @Test func noGuideWhenSettingsFillsOrLeavesTheDisplay() {
        #expect(FullDiskAccessPlacement(beside: screen, visibleFrames: [screen]) == nil)
        #expect(FullDiskAccessPlacement(beside: settings.offsetBy(dx: 1024, dy: 0), visibleFrames: [screen]) == nil)
        #expect(FullDiskAccessPlacement(beside: settings, visibleFrames: []) == nil)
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
        let result = try #require(SettingsWindow.find(in: windows, owner: 40, primaryTop: 768))
        #expect(result.id == 4)
        #expect(result.frame == CGRect(x: -800, y: 318, width: 700, height: 650))
    }

    @Test func guideWaitsForSettingsOnlyUntilDeadline() {
        let now = ContinuousClock.now
        let deadline = now + .seconds(5)
        let guide = FullDiskAccessGuide.searching(until: deadline)
        #expect(guide.updated(for: nil, visibleFrames: [screen], now: now) == guide)
        let expired = guide.updated(for: nil, visibleFrames: [screen], now: deadline)
        #expect(expired == .dismissed)
        let lateWindow = SettingsWindow(id: 7, frame: settings)
        #expect(expired.updated(for: lateWindow, visibleFrames: [screen]) == .dismissed)
        #expect(guide.updated(for: lateWindow, visibleFrames: [screen], now: deadline) == .dismissed)
    }

    @Test func guideFollowsOnlyTheOriginalWindowWhileItHasSpace() throws {
        let guide = FullDiskAccessGuide.searching(until: .now + .seconds(5))
        let first = guide.updated(for: SettingsWindow(id: 7, frame: settings), visibleFrames: [screen])
        let expected = try #require(FullDiskAccessPlacement(beside: settings, visibleFrames: [screen]))
        #expect(first == .showing(window: 7, placement: expected))

        let moved = SettingsWindow(id: 7, frame: settings.offsetBy(dx: 60, dy: 0))
        let next = first.updated(for: moved, visibleFrames: [screen])
        let afterMove = try #require(FullDiskAccessPlacement(beside: moved.frame, visibleFrames: [screen]))
        #expect(next == .showing(window: 7, placement: afterMove))
        #expect(afterMove.arrow == .right)
        #expect(first.updated(for: nil, visibleFrames: [screen]) == .dismissed)
        #expect(first.updated(for: SettingsWindow(id: 8, frame: settings), visibleFrames: [screen]) == .dismissed)
        #expect(first.updated(for: SettingsWindow(id: 7, frame: screen), visibleFrames: [screen]) == .dismissed)
    }
}
