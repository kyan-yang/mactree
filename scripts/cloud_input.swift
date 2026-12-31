import AppKit
guard ProcessInfo.processInfo.environment["GITHUB_ACTIONS"] == "true", ProcessInfo.processInfo.environment["RUNNER_OS"] == "macOS" else { exit(77) }
let macTree = "com.kyanyang.mactree"
let settings = "com.apple.systempreferences"
let apps = NSWorkspace.shared.runningApplications.filter { [macTree,settings].contains($0.bundleIdentifier ?? "-") }
let front = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly,.excludeDesktopElements], kCGNullWindowID) as! [[String:Any]]
var guide: CGRect?
var target: CGRect?
var gate: CGRect?
var picker: CGRect?
for info in windows {
    guard let pid = info[kCGWindowOwnerPID as String] as? pid_t,
          let app = apps.first(where: { $0.processIdentifier == pid }),
          let rect = info[kCGWindowBounds as String] as? [String:Any],
          let frame = CGRect(dictionaryRepresentation: rect as CFDictionary) else {continue}
    print(app.bundleIdentifier!, frame,info[kCGWindowLayer as String] ?? "-",info[kCGWindowIsOnscreen as String] ?? "-")
    if app.bundleIdentifier == macTree && [88,132,168].contains(Int(frame.width)) { guide = frame }
    if app.bundleIdentifier == macTree && (330...435).contains(Int(frame.width)) { gate = frame }
    if app.bundleIdentifier == macTree && Int(frame.width) == 880 { picker = frame }
    if app.bundleIdentifier == settings && frame.width > 440, frame.height > 265 { target = frame }
}
print("foreground",front ?? "?", "input allowed", CGPreflightPostEventAccess(), "accessibility", AXIsProcessTrusted())
let action = CommandLine.arguments[1]
func key(_ code: CGKeyCode, _ flags: CGEventFlags = []) {
    for down in [true,false] {
        let event = CGEvent(keyboardEventSource:nil,virtualKey:code,keyDown:down)
        event?.flags = flags
        event?.post(tap:.cghidEventTap)
        usleep(65000)
    }
}
func move(_ start:CGPoint, to dest:CGPoint) {
    func post(_ type:CGEventType,_ at:CGPoint) {
        CGEvent(mouseEventSource:nil,mouseType:type,mouseCursorPosition:at,mouseButton:.left)?.post(tap:.cghidEventTap)
        usleep(27000)
    }
    post(.mouseMoved,start)
    post(.leftMouseDown,start)
    usleep(150000)
    for n in 1...25 {
        let t = CGFloat(n)/25
        post(.leftMouseDragged, CGPoint(x:start.x+(dest.x-start.x)*t,y:start.y+(dest.y-start.y)*t))
    }
    usleep(350000)
    post(.leftMouseUp,dest)
    print("drag",start,dest)
}
func click(_ point:CGPoint) {
    for type in [CGEventType.mouseMoved,.leftMouseDown,.leftMouseUp] {
        CGEvent(mouseEventSource:nil,mouseType:type,mouseCursorPosition:point,mouseButton:.left)?.post(tap:.cghidEventTap)
        usleep(52000)
    }
}
if action == "finder-open" && front == "com.apple.finder" && CGPreflightPostEventAccess() {
    key(31, .maskCommand)
} else if action == "try-scan" && front == macTree && CGPreflightPostEventAccess(), gate != nil {
    key(31, .maskCommand)
    key(15, .maskCommand)
    key(96)
    key(34, [.maskCommand,.maskAlternate])
} else if action == "shift-settings" && front == settings && CGPreflightPostEventAccess(), let target, let screen = NSScreen.screens.first {
    let pt = CGPoint(x:target.maxX-80,y:target.minY+23)
    move(pt, to:CGPoint(x:screen.frame.maxX-118-80,y:pt.y))
} else if action == "open-settings" && front == macTree && CGPreflightPostEventAccess(), let gate {
    click(CGPoint(x: gate.midX,y:gate.maxY-48))
} else if action == "cancel-picker" && front == macTree && CGPreflightPostEventAccess(), let picker {
    click(CGPoint(x:picker.maxX-135, y:picker.maxY-32))
} else if action == "close-gate" && front == macTree && CGPreflightPostEventAccess(), let gate {
    click(CGPoint(x:gate.minX+16,y:gate.minY+16))
} else if action == "confirm-export" && front == macTree && CGPreflightPostEventAccess() {
    let alert = windows.contains { info in
        guard let pid = info[kCGWindowOwnerPID as String] as? pid_t,
              apps.contains(where: { $0.processIdentifier == pid && $0.bundleIdentifier == macTree }),
              let layer = info[kCGWindowLayer as String] as? Int, layer > 0,
              let rect = info[kCGWindowBounds as String] as? [String:Any],
              let frame = CGRect(dictionaryRepresentation: rect as CFDictionary) else {return false}
        return (245...390).contains(Int(frame.width)) && (190...330).contains(Int(frame.height))
    }
    guard alert else {exit(1)}
    key(36)
} else if action == "app" {
    apps.first(where: { $0.bundleIdentifier == macTree })?.activate(options:[.activateIgnoringOtherApps])
} else if action == "exit" && front == macTree {
    apps.first(where: { $0.bundleIdentifier == macTree })?.terminate()
} else if action == "close" && front == settings {
    apps.first(where: { $0.bundleIdentifier == settings })?.terminate()
} else if (action == "drag" || action == "cancel") && front == settings && CGPreflightPostEventAccess(), let guide, let target {
    let compact = guide.width < 120
    let start = CGPoint(x: guide.midX+(guide.midX > target.midX ? 1 : -1)*(compact ? 12 : 18),y:guide.minY+(compact ? 45 : 50))
    let dest = action == "drag" ? CGPoint(x:target.midX+100,y:target.midY+8) : CGPoint(x:start.x,y:guide.maxY-20)
    move(start, to:dest)
} else if action == "escape" && front == macTree && CGPreflightPostEventAccess() {
    for down in [true,false] {
        CGEvent(keyboardEventSource:nil,virtualKey:53,keyDown:down)?.post(tap:.cghidEventTap)
    }
}
