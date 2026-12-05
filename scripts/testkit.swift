// Test helper for scripts/test.sh: real mouse input and Accessibility reads.
import AppKit

let args = Array(CommandLine.arguments.dropFirst())
func num(_ i: Int) -> Double { Double(args[i])! }
// Events need the HID state source: from no source, a release is sometimes lost, and the system
// keeps the button (or a modifier) held down until the next real press.
let hid = CGEventSource(stateID: .hidSystemState)
func post(_ type: CGEventType, _ p: CGPoint, clicks: Int64 = 1) {
    let e = CGEvent(mouseEventSource: hid, mouseType: type, mouseCursorPosition: p, mouseButton: .left)!
    e.setIntegerValueField(.mouseEventClickState, value: clicks)
    e.post(tap: .cghidEventTap)
}
func attr(_ e: AXUIElement, _ a: String) -> CFTypeRef? {
    var v: CFTypeRef?
    return AXUIElementCopyAttributeValue(e, a as CFString, &v) == .success ? v : nil
}
func all(_ e: AXUIElement) -> [AXUIElement] {
    let kids = attr(e, kAXChildrenAttribute) as? [AXUIElement] ?? []
    return [e] + kids.flatMap(all)
}
func app(_ name: String) -> AXUIElement? {
    NSWorkspace.shared.runningApplications.first { $0.localizedName == name }.map { AXUIElementCreateApplication($0.processIdentifier) }
}
/// The app's window whose title contains `title` (other windows of the app are the user's).
func window(_ name: String, _ title: String) -> AXUIElement? {
    (app(name).flatMap { attr($0, kAXWindowsAttribute) as? [AXUIElement] } ?? [])
        .first { (attr($0, kAXTitleAttribute) as? String)?.contains(title) == true }
}

switch args.first {
case "move":   // move X Y
    post(.mouseMoved, CGPoint(x: num(1), y: num(2)))
case "click":  // click X Y
    let p = CGPoint(x: num(1), y: num(2))
    post(.mouseMoved, p); usleep(30_000)
    post(.leftMouseDown, p); usleep(40_000)
    post(.leftMouseUp, p); usleep(50_000)
case "drag":   // drag X Y DX: press, move right DX in steps, release
    let p = CGPoint(x: num(1), y: num(2)), dx = num(3)
    post(.mouseMoved, p); usleep(30_000)
    post(.leftMouseDown, p); usleep(60_000)
    for i in 1...10 { post(.leftMouseDragged, CGPoint(x: p.x + dx * Double(i) / 10, y: p.y)); usleep(20_000) }
    usleep(30_000)
    post(.leftMouseUp, CGPoint(x: p.x + dx, y: p.y)); usleep(50_000)   // an event posted just before exit can be lost
case "scroll": // scroll X Y DY N
    let p = CGPoint(x: num(1), y: num(2))
    post(.mouseMoved, p)
    for _ in 0..<Int(num(4)) {
        let e = CGEvent(scrollWheelEvent2Source: hid, units: .pixel, wheelCount: 1, wheel1: Int32(num(3)), wheel2: 0, wheel3: 0)!
        e.location = p; e.post(tap: .cghidEventTap); usleep(16_000)
    }
case "key":    // key CODE [cmd] [shift] [ctrl] [alt]: press and release a key, with real modifier presses
    let mods: [(String, CGKeyCode, CGEventFlags)] = [("cmd", 55, .maskCommand), ("shift", 56, .maskShift), ("ctrl", 59, .maskControl), ("alt", 58, .maskAlternate)]
    let held = mods.filter { args.dropFirst(2).contains($0.0) }
    var flags = CGEventFlags(rawValue: 0x100)   // non-coalesced, like a real keyboard's
    let src = CGEventSource(stateID: .hidSystemState)
    func flagsEvent(_ code: CGKeyCode, _ down: Bool) { let e = CGEvent(keyboardEventSource: src, virtualKey: code, keyDown: down)!; e.type = .flagsChanged; e.flags = flags; e.post(tap: .cghidEventTap); usleep(15_000) }
    for m in held { flags.insert(m.2); flagsEvent(m.1, true) }
    for down in [true, false] {
        let e = CGEvent(keyboardEventSource: src, virtualKey: CGKeyCode(num(1)), keyDown: down)!
        e.flags = flags; e.post(tap: .cghidEventTap); usleep(30_000)
    }
    for m in held.reversed() { flags.remove(m.2); flagsEvent(m.1, false) }
case "release": // let go of every modifier and button the system thinks is held (a lost key-up
                // or button-up leaves it held system-wide). Only touches what's held. What
                // takes: a press and a release, a plain key-up, at the HID and the session level.
    let held = CGEventSource.flagsState(.hidSystemState)
    let keys: [(CGKeyCode, CGEventFlags)] = [(56, .maskShift), (60, .maskShift), (59, .maskControl), (62, .maskControl), (58, .maskAlternate), (61, .maskAlternate), (55, .maskCommand), (54, .maskCommand)]
    for tap in [CGEventTapLocation.cghidEventTap, .cgSessionEventTap] {
        for (key, flag) in keys where held.contains(flag) {
            let src = CGEventSource(stateID: .hidSystemState)
            let d = CGEvent(keyboardEventSource: src, virtualKey: key, keyDown: true)!; d.type = .flagsChanged; d.flags = [flag]; d.post(tap: tap); usleep(30_000)
            let u = CGEvent(keyboardEventSource: src, virtualKey: key, keyDown: false)!; u.type = .flagsChanged; u.flags = CGEventFlags(rawValue: 0x100); u.post(tap: tap); usleep(30_000)
            let k = CGEvent(keyboardEventSource: src, virtualKey: key, keyDown: false)!; k.flags = CGEventFlags(rawValue: 0x100); k.post(tap: tap); usleep(30_000)
        }
    }
    for (type, button) in [(CGEventType.leftMouseUp, CGMouseButton.left), (.rightMouseUp, .right)] where CGEventSource.buttonState(.hidSystemState, button: button) {
        let p = CGEvent(source: nil)?.location ?? .zero
        CGEvent(mouseEventSource: hid, mouseType: type, mouseCursorPosition: p, mouseButton: button)?.post(tap: .cghidEventTap); usleep(20_000)
    }
    usleep(50_000)
    print("released")
case "held":   // modifiers and buttons the system thinks are held ("none" when clean)
    let f = CGEventSource.flagsState(.hidSystemState)
    var h = [("shift", CGEventFlags.maskShift), ("ctrl", .maskControl), ("alt", .maskAlternate), ("cmd", .maskCommand)].filter { f.contains($0.1) }.map { $0.0 }
    if CGEventSource.buttonState(.hidSystemState, button: .left) { h.append("left button") }
    print(h.isEmpty ? "none" : h.joined(separator: " "))
case "switcher": // hold cmd, press tab: prints "shown" if the app switcher appears (or the front
                 // app changes when cmd is released). A synthetic cmd+tab is sometimes missed
                 // with nothing in the way: a missed one changes nothing, so it's tried twice.
    func dockWindows() -> Set<Int> {
        Set((CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] ?? [])
            .filter { ($0[kCGWindowOwnerName as String] as? String) == "Dock" }.compactMap { $0[kCGWindowNumber as String] as? Int })
    }
    let src = CGEventSource(stateID: .hidSystemState)
    func cmd(_ down: Bool) { let e = CGEvent(keyboardEventSource: src, virtualKey: 55, keyDown: down)!; e.type = .flagsChanged; e.flags = down ? .maskCommand : []; e.post(tap: .cghidEventTap) }
    func attempt() -> Bool {
        let before = dockWindows()
        let frontBefore = NSWorkspace.shared.frontmostApplication?.processIdentifier
        cmd(true); usleep(250_000)
        for down in [true, false] { let e = CGEvent(keyboardEventSource: src, virtualKey: 48, keyDown: down)!; e.flags = .maskCommand; e.post(tap: .cghidEventTap); usleep(60_000) }
        var shown = false
        for _ in 0..<30 where !shown { usleep(50_000); shown = !dockWindows().subtracting(before).isEmpty }
        cmd(false)
        for _ in 0..<20 where !shown {
            usleep(50_000)
            RunLoop.current.run(until: Date())   // NSWorkspace updates the front app on the run loop
            shown = NSWorkspace.shared.frontmostApplication?.processIdentifier != frontBefore
        }
        return shown
    }
    print(attempt() || attempt() ? "shown" : "not shown")
case "caret":  // caret TITLE: the selection (location length) in TextEdit's window titled TITLE
    for e in window("TextEdit", args[1]).map(all) ?? [] where (attr(e, kAXRoleAttribute) as? String) == kAXTextAreaRole {
        var r = CFRange(); if let v = attr(e, kAXSelectedTextRangeAttribute) { AXValueGetValue(v as! AXValue, .cfRange, &r) }
        print(r.location, r.length); break
    }
case "calc":   // the Calculator's display text
    let texts = app("Calculator").map(all)?.filter { (attr($0, kAXRoleAttribute) as? String) == kAXStaticTextRole }
        .compactMap { attr($0, kAXValueAttribute) as? String } ?? []
    print(texts.joined(separator: " | "))
case "selected": // selected text in TextEdit's window titled TITLE
    let s = window("TextEdit", args[1]).map(all)?.compactMap { attr($0, kAXSelectedTextAttribute) as? String }.first { !$0.isEmpty }
    print(s ?? "")
case "visible": // first visible character in TextEdit's window titled TITLE
    for e in window("TextEdit", args[1]).map(all) ?? [] where (attr(e, kAXRoleAttribute) as? String) == kAXTextAreaRole {
        var r = CFRange(); if let v = attr(e, kAXVisibleCharacterRangeAttribute) { AXValueGetValue(v as! AXValue, .cfRange, &r) }
        print(r.location); break
    }
case "text":   // text TITLE: the text in TextEdit's window titled TITLE (Accessibility, never hangs)
    for e in window("TextEdit", args[1]).map(all) ?? [] where (attr(e, kAXRoleAttribute) as? String) == kAXTextAreaRole {
        print((attr(e, kAXValueAttribute) as? String ?? "").prefix(200)); break
    }
case "frame":  // frame TITLE: X Y W H of the on-screen window whose title contains TITLE
    let infos = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] ?? []
    if let i = infos.first(where: { ($0[kCGWindowName as String] as? String)?.contains(args[1]) == true && ($0[kCGWindowLayer as String] as? Int) == 0 }),
       let r = CGRect(dictionaryRepresentation: i[kCGWindowBounds as String] as! CFDictionary) {
        print(Int(r.minX), Int(r.minY), Int(r.width), Int(r.height))
    }
case "displays": // how many of terminal-app's private displays are online
    var ids = [CGDirectDisplayID](repeating: 0, count: 32); var n: UInt32 = 0
    CGGetOnlineDisplayList(32, &ids, &n)
    print(ids.prefix(Int(n)).filter { CGDisplayVendorNumber($0) == 0x3758 }.count)
case "front":  // the frontmost app's name
    print(NSWorkspace.shared.frontmostApplication?.localizedName ?? "")
case "hotkeys": // whether cmd+tab (symbolic hot keys 1, 2) is on
    let h = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_LAZY)
    typealias IsFn = @convention(c) (Int32) -> Bool
    if let s = dlsym(h, "SLSIsSymbolicHotKeyEnabled") { let f = unsafeBitCast(s, to: IsFn.self); print(f(1) && f(2) ? "on" : "off") }
case "rex":    // Rex's main window: X Y W H
    let infos = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] ?? []
    let r = infos.filter { ($0[kCGWindowOwnerName as String] as? String) == "Rex" && ($0[kCGWindowLayer as String] as? Int) == 0 }
        .compactMap { CGRect(dictionaryRepresentation: $0[kCGWindowBounds as String] as! CFDictionary) }
        .max { $0.width * $0.height < $1.width * $1.height }
    if let r { print(Int(r.minX), Int(r.minY), Int(r.width), Int(r.height)) }
case "latency": // WindowServer hit-test latency, p50 and p90 in ms (slow = results mean nothing)
    let h = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_LAZY)
    typealias Main = @convention(c) () -> Int32
    typealias Find = @convention(c) (Int32, CGWindowID, Int32, CGWindowID, UnsafePointer<CGPoint>, UnsafeMutablePointer<CGPoint>, UnsafeMutablePointer<CGWindowID>, UnsafeMutablePointer<Int32>) -> CGError
    let cid = unsafeBitCast(dlsym(h, "SLSMainConnectionID")!, to: Main.self)()
    let find = unsafeBitCast(dlsym(h, "SLSFindWindowAndOwner")!, to: Find.self)
    var p = CGPoint(x: 400, y: 400), times: [Double] = []
    for _ in 0..<100 {
        var wp = CGPoint.zero, wid: CGWindowID = 0, owner: Int32 = 0
        let t = DispatchTime.now().uptimeNanoseconds
        _ = find(cid, 0, 1, 0, &p, &wp, &wid, &owner)
        times.append(Double(DispatchTime.now().uptimeNanoseconds - t) / 1e6); usleep(5_000)
    }
    times.sort()
    print(String(format: "%.2f %.2f", times[50], times[90]))
case "noop": break
default:
    print("usage: testkit move|click|drag|scroll|calc|selected|visible|rex ...")
}
