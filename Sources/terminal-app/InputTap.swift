import AppKit
import ApplicationServices
import os

enum Focus {
    private static let systemWide: AXUIElement = {
        let s = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(s, 0.05)
        return s
    }()

    /// The app that has keyboard focus, read through Accessibility
    /// (NSWorkspace.frontmostApplication goes stale without an AppKit run loop).
    static func focusedPID() -> pid_t? {
        var v: CFTypeRef?
        guard AXUIElementCopyAttributeValue(systemWide, kAXFocusedApplicationAttribute as CFString, &v) == .success,
              let v else { return nil }
        var pid: pid_t = 0
        AXUIElementGetPid(v as! AXUIElement, &pid)
        return pid
    }

    /// Gives focus back to Rex's main window.
    static func activateRex() {
        guard let rex = RexLocator.rexWindow() else { return }
        SkyLight.setFront(pid: rex.pid, windowID: rex.id)
    }
}

/// Event taps that make the pane behave like the app's window.
///
/// - A press over the pane (where Rex's window is the one on top) is redirected in place
///   to the matching point on the pane's private display: its location is rewritten
///   before routing, so the app gets the real click (click count, pressure) and Rex never
///   sees it. The app is activated in the same callback, so the first click counts.
/// - Drags are rewritten after routing, so the cursor stays under the hand, on the pane.
/// - Presses on the window's frame (title bar, edges, minimize/zoom buttons) or on empty
///   pane only focus the app: the window can't move, resize, zoom or minimize.
/// - Scroll over the pane goes to the app the same way.
/// - Keys: while the app is frontmost, ctrl+q closes the pane, ctrl+esc gives the keyboard to Rex.
///
/// The pane's place on screen is learnt from Rex's mouse reports (`calibrate`).
final class InputTap {
    /// Where things are, in global points. The pane shows exactly `content` (same size, 1:1);
    /// `window` is the app's window inside it; `titleBand` its title bar + toolbar height.
    struct Layout {
        var content = CGRect.zero
        var window = CGRect.zero
        var titleBand: CGFloat = 28
        /// The window's close button: always works (it ends the pane).
        var closeButton = CGRect.null
    }

    struct Geometry {
        var rexWindow: CGWindowID = 0
        var offset: CGPoint?          // pane origin minus Rex window origin
        var layout = Layout()
    }

    private enum Gesture { case content, swallow }

    private let targetPID: pid_t
    private let targetWindowLock: OSAllocatedUnfairLock<CGWindowID>
    private var targetWindow: CGWindowID { targetWindowLock.withLock { $0 } }
    func setTargetWindow(_ id: CGWindowID) { targetWindowLock.withLock { $0 = id } }
    private let onClose: () -> Void
    private let onRelease: () -> Void
    private let onPress: () -> Void
    /// The window's close button was clicked.
    var onCloseButton: () -> Void = {}
    private var tap: CFMachPort?
    private var annotatedTap: CFMachPort?
    private let lock = OSAllocatedUnfairLock(initialState: Geometry())
    private let appAX: AXUIElement

    // Tap-thread state.
    private var captured: (button: Int64, kind: Gesture, rexOrigin: CGPoint)?
    private var scrollOK: (at: TimeInterval, rexOrigin: CGPoint?)?
    // Input-queue state (calibration).
    private var lastOffset: CGPoint?
    private var lastSample = Date.distantPast
    /// Called once, the first time the pane's position is known.
    var onCalibrated: (() -> Void)?

    init(targetPID: pid_t, targetWindow: CGWindowID,
         onClose: @escaping () -> Void, onRelease: @escaping () -> Void, onPress: @escaping () -> Void) {
        self.targetPID = targetPID
        targetWindowLock = OSAllocatedUnfairLock(initialState: targetWindow)
        self.onClose = onClose
        self.onRelease = onRelease
        self.onPress = onPress
        appAX = AXUIElementCreateApplication(targetPID)
        AXUIElementSetMessagingTimeout(appAX, 0.03)
    }

    var isCalibrated: Bool { lock.withLock { $0.offset != nil } }

    func setLayout(_ l: Layout) { lock.withLock { $0.layout = l } }

    /// The pane may have moved inside Rex: learn its position again.
    func invalidate() {
        lock.withLock { $0.offset = nil }
    }

    /// A mouse report from Rex at pane point `p` (points) while the cursor is at `cursor`.
    /// `exact` for presses, where the cursor is standing still. A hover report can be paired
    /// with a cursor that has moved on since, so it only counts when the next one agrees.
    /// Called on the input queue.
    func calibrate(panePoint p: CGPoint, cursor: CGPoint, exact: Bool) {
        if !exact, isCalibrated, Date().timeIntervalSince(lastSample) < 0.3 { return }
        lastSample = Date()
        guard let top = topWindow(at: cursor), top.owner == "Rex" else { return }
        let off = CGPoint(x: (cursor.x - p.x - top.origin.x).rounded(), y: (cursor.y - p.y - top.origin.y).rounded())
        defer { lastOffset = off }
        guard exact || lastOffset.map({ abs($0.x - off.x) <= 1 && abs($0.y - off.y) <= 1 }) == true else { return }
        let was = lock.withLock { g -> CGPoint? in
            let was = g.offset
            g.rexWindow = top.id; g.offset = off
            return was
        }
        if was != off, debugInput { log("pane calibrated: offset \(off) in Rex window \(top.id)") }
        if was == nil, let cb = onCalibrated { onCalibrated = nil; DispatchQueue.main.async(execute: cb) }
    }

    func start() {
        let t = Thread { [self] in
            var mask: CGEventMask = 1 << CGEventType.keyDown.rawValue
            for type: CGEventType in [.leftMouseDown, .leftMouseUp, .rightMouseDown, .rightMouseUp,
                                      .otherMouseDown, .otherMouseUp, .scrollWheel] {
                mask |= 1 << type.rawValue
            }
            var dragMask: CGEventMask = 0
            for type: CGEventType in [.leftMouseDragged, .rightMouseDragged, .otherMouseDragged] { dragMask |= 1 << type.rawValue }
            let refcon = Unmanaged.passUnretained(self).toOpaque()
            // Presses are redirected before routing (so they reach the app's window); drags after
            // routing (they already go to the app), so the cursor is never moved off the pane.
            guard let tap = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap,
                                              eventsOfInterest: mask, callback: { _, type, event, refcon in
                Unmanaged<InputTap>.fromOpaque(refcon!).takeUnretainedValue().handle(type, event)
            }, userInfo: refcon),
                  let drags = CGEvent.tapCreate(tap: .cgAnnotatedSessionEventTap, place: .headInsertEventTap, options: .defaultTap,
                                                eventsOfInterest: dragMask, callback: { _, type, event, refcon in
                Unmanaged<InputTap>.fromOpaque(refcon!).takeUnretainedValue().drag(type, event)
            }, userInfo: refcon) else {
                log("event taps unavailable: clicks go to Rex")
                return
            }
            self.tap = tap
            annotatedTap = drags
            for port in [tap, drags] {
                CFRunLoopAddSource(CFRunLoopGetCurrent(), CFMachPortCreateRunLoopSource(nil, port, 0), .commonModes)
                CGEvent.tapEnable(tap: port, enable: true)
            }
            CFRunLoopRun()
        }
        t.name = "terminal-app.input-tap"
        t.qualityOfService = .userInteractive
        t.start()
    }

    private func pass(_ e: CGEvent) -> Unmanaged<CGEvent>? { Unmanaged.passUnretained(e) }

    private func reenable() {
        if let tap { CGEvent.tapEnable(tap: tap, enable: true) }
        if let annotatedTap { CGEvent.tapEnable(tap: annotatedTap, enable: true) }
    }

    private func handle(_ type: CGEventType, _ event: CGEvent) -> Unmanaged<CGEvent>? {
        switch type {
        case .tapDisabledByTimeout, .tapDisabledByUserInput: reenable(); return pass(event)
        case .keyDown: return key(event)
        case .scrollWheel: return scroll(event)
        default: return mouse(type, event)
        }
    }

    // MARK: Mouse

    private func mouse(_ type: CGEventType, _ e: CGEvent) -> Unmanaged<CGEvent>? {
        let button = e.getIntegerValueField(.mouseEventButtonNumber)
        let isDown = type == .leftMouseDown || type == .rightMouseDown || type == .otherMouseDown

        if let c = captured {
            guard button == c.button else { return pass(e) }
            if !isDown { captured = nil } // up
            if c.kind == .swallow { return nil }
            let g = lock.withLock { $0 }
            if let off = g.offset { e.location = map(e.location, rexOrigin: c.rexOrigin, offset: off, g: g) }
            return pass(e)
        }
        guard isDown, let hit = hitPane(e.location) else {
            if isDown, debugInput {
                let g = lock.withLock { $0 }
                let top = topWindow(at: e.location)
                log("press at \(e.location) not on the pane: top \(top.map { "\($0.owner) \($0.id)" } ?? "-"), Rex window \(g.rexWindow), offset \(g.offset.map { "\($0)" } ?? "-")")
            }
            return pass(e)
        }
        if Focus.focusedPID() != targetPID {
            SkyLight.setFront(pid: targetPID, windowID: targetWindow)
        }
        DispatchQueue.main.async(execute: onPress)
        if lock.withLock({ $0.layout.closeButton }).insetBy(dx: -2, dy: -2).contains(hit.point) {
            // The close button: pressed through Accessibility. (Clicked, it doesn't respond: the
            // cursor never hovers over it, it's over Rex.) It ends the pane.
            captured = (button, .swallow, hit.rexOrigin)
            if type == .leftMouseDown { DispatchQueue.main.async(execute: onCloseButton) }
            return nil
        }
        if isFrame(hit.point) {
            // Title bar, edges, window buttons that would take it out of the pane, or nothing at
            // all: only focus the app. The pane is the window; it can't move, resize or zoom.
            captured = (button, .swallow, hit.rexOrigin)
            if debugInput { log("press on the frame: focus only") }
            return nil
        }
        captured = (button, .content, hit.rexOrigin)
        e.location = hit.point
        if debugInput { log("press -> \(hit.point)") }
        return pass(e)
    }

    /// Dragged events after routing: they already go to the app; give them the app's coordinates.
    private func drag(_ type: CGEventType, _ e: CGEvent) -> Unmanaged<CGEvent>? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput { reenable(); return pass(e) }
        guard let c = captured, c.kind == .content,
              e.getIntegerValueField(.eventTargetUnixProcessID) == Int64(targetPID) else { return pass(e) }
        let g = lock.withLock { $0 }
        guard let off = g.offset else { return pass(e) }
        let p = map(e.location, rexOrigin: c.rexOrigin, offset: off, g: g)
        e.location = p
        SkyLight.setWindowLocation(e, CGPoint(x: p.x - g.layout.window.minX, y: p.y - g.layout.window.minY))
        return pass(e)
    }

    private func isFrame(_ p: CGPoint) -> Bool {
        let l = lock.withLock { $0.layout }
        // Wallpaper (a click there would sweep the app's windows aside) or another app's window.
        guard topWindow(at: p)?.pid == targetPID else { return true }
        if l.window.contains(p), !l.window.insetBy(dx: 3, dy: 3).contains(p) { return true } // resize edge
        var el: AXUIElement?
        let err = AXUIElementCopyElementAtPosition(appAX, Float(p.x), Float(p.y), &el)
        if err == .cannotComplete { return false } // busy app: let the click through
        guard err == .success, let el else { return true }  // no window there
        func string(_ a: String) -> String? {
            var v: CFTypeRef?
            AXUIElementCopyAttributeValue(el, a as CFString, &v)
            return v as? String
        }
        let role = string(kAXRoleAttribute) ?? "", subrole = string(kAXSubroleAttribute) ?? ""
        if role == kAXApplicationRole { return true }
        if [kAXMinimizeButtonSubrole, kAXFullScreenButtonSubrole, kAXZoomButtonSubrole].contains(subrole) { return true }
        return (role == kAXWindowRole || role == kAXToolbarRole) && p.y < l.window.minY + l.titleBand
    }

    private func scroll(_ e: CGEvent) -> Unmanaged<CGEvent>? {
        let now = ProcessInfo.processInfo.systemUptime
        // The window-list lookup is cached briefly: scroll events come in fast.
        let origin: CGPoint?
        if let s = scrollOK, now - s.at < 0.25 {
            origin = s.rexOrigin
        } else {
            origin = paneHitOrigin(e.location)
            scrollOK = (now, origin)
        }
        let g = lock.withLock { $0 }
        if debugInput, now - lastScrollLog > 0.5, origin == nil || g.offset == nil { lastScrollLog = now; log("scroll not over the pane (origin \(origin.map { "\($0)" } ?? "-"), offset \(g.offset.map { "\($0)" } ?? "-"))") }
        guard let origin, let off = g.offset,
              CGRect(origin: CGPoint(x: origin.x + off.x, y: origin.y + off.y), size: g.layout.content.size).contains(e.location)
        else { return pass(e) }
        e.location = map(e.location, rexOrigin: origin, offset: off, g: g)
        if debugInput, now - lastScrollLog > 0.5 { lastScrollLog = now; log("scroll -> \(e.location)") }
        return pass(e)
    }
    private var lastScrollLog: TimeInterval = 0

    /// Rex's window origin if `p` is over the pane and Rex's window is the one on top there.
    private func paneHitOrigin(_ p: CGPoint) -> CGPoint? {
        let g = lock.withLock { $0 }
        guard let off = g.offset, g.layout.content.width > 0 else { return nil }
        guard let top = topWindow(at: p), top.id == g.rexWindow else { return nil }
        let pane = CGRect(origin: CGPoint(x: top.origin.x + off.x, y: top.origin.y + off.y), size: g.layout.content.size)
        return pane.contains(p) ? top.origin : nil
    }

    /// If `p` is over the pane: the matching point on the private display, and Rex's window origin.
    private func hitPane(_ p: CGPoint) -> (point: CGPoint, rexOrigin: CGPoint)? {
        guard let origin = paneHitOrigin(p) else { return nil }
        let g = lock.withLock { $0 }
        guard let off = g.offset else { return nil }
        return (map(p, rexOrigin: origin, offset: off, g: g), origin)
    }

    /// Screen point over the pane -> point on the private display (clamped to the pane).
    private func map(_ p: CGPoint, rexOrigin o: CGPoint, offset off: CGPoint, g: Geometry) -> CGPoint {
        let c = g.layout.content
        let x = min(max(p.x - o.x - off.x, 0), c.width - 1)
        let y = min(max(p.y - o.y - off.y, 0), c.height - 1)
        return CGPoint(x: c.minX + x, y: c.minY + y)
    }

    /// The front-most visible window under `p`.
    private func topWindow(at p: CGPoint) -> (id: CGWindowID, origin: CGPoint, owner: String, pid: pid_t)? {
        let infos = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        for i in infos {
            guard let layer = i[kCGWindowLayer as String] as? Int, layer < 1000,
                  (i[kCGWindowAlpha as String] as? Double ?? 1) > 0.01,
                  let d = i[kCGWindowBounds as String], let r = CGRect(dictionaryRepresentation: d as! CFDictionary),
                  r.contains(p), let id = i[kCGWindowNumber as String] as? CGWindowID else { continue }
            // Invisible full-screen overlays: the Dock keeps one over every display.
            let owner = i[kCGWindowOwnerName as String] as? String ?? ""
            if owner == "Window Server" || owner == "Dock" || owner == "WindowManager" { continue }
            return (id, r.origin, owner, i[kCGWindowOwnerPID as String] as? pid_t ?? 0)
        }
        return nil
    }

    // MARK: Keys

    /// While the app has the keyboard: ctrl+q closes the pane, ctrl+esc gives the keyboard to
    /// Rex, and minimize (cmd+M), hide (cmd+H) and full screen (ctrl+cmd+F) do nothing: the
    /// pane is the window. (The app switcher, cmd+tab, is handled before any event tap: see
    /// Session.updateAppSwitcher.)
    /// A key chord: modifiers and the character or key name, as Rex's keymap writes it.
    struct Chord: Hashable { let flags: UInt64; let key: String }
    /// Chords Rex's shortcuts start with (its leader key, the command palette): pressed while
    /// the app has the keyboard, they go to Rex instead.
    var rexChords: Set<Chord> = []
    /// Marks the key events we replay to Rex, so the tap lets them through.
    private static let replayMark: Int64 = 0x7465_6170

    static func chord(_ s: String) -> Chord? {
        var flags: CGEventFlags = []
        var key = ""
        for part in s.lowercased().split(separator: "+", omittingEmptySubsequences: false).map(String.init) {
            switch part {
            case "cmd", "command", "super": flags.insert(.maskCommand)
            case "ctrl", "control": flags.insert(.maskControl)
            case "alt", "opt", "option": flags.insert(.maskAlternate)
            case "shift": flags.insert(.maskShift)
            case "": key = "+"
            default: key = part
            }
        }
        // Rex's shortcuts that matter here always have a modifier; bare keys are typing.
        guard !key.isEmpty, !flags.intersection([.maskCommand, .maskControl, .maskAlternate]).isEmpty else { return nil }
        return Chord(flags: flags.rawValue, key: key)
    }

    private static let keyNames: [Int64: String] = [
        36: "enter", 48: "tab", 49: "space", 51: "backspace", 53: "esc", 123: "left", 124: "right", 125: "down", 126: "up",
    ]

    private func key(_ event: CGEvent) -> Unmanaged<CGEvent>? {
        if event.getIntegerValueField(.eventSourceUserData) == Self.replayMark { return pass(event) }
        let flags = event.flags.intersection([.maskControl, .maskAlternate, .maskCommand, .maskShift])
        let key = event.getIntegerValueField(.keyboardEventKeycode)
        if !rexChords.isEmpty, Focus.focusedPID() == targetPID {
            var length = 0
            var chars = [UniChar](repeating: 0, count: 4)
            event.keyboardGetUnicodeString(maxStringLength: 4, actualStringLength: &length, unicodeString: &chars)
            let name = Self.keyNames[key] ?? String(utf16CodeUnits: chars, count: length).lowercased()
            if rexChords.contains(Chord(flags: flags.rawValue, key: name)) {
                // Rex's shortcut: the keyboard goes back to Rex, then the key is pressed again there.
                let replay = event.copy()
                replay?.setIntegerValueField(.eventSourceUserData, value: Self.replayMark)
                DispatchQueue.main.async(execute: onRelease)
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.06) {
                    replay?.post(tap: .cghidEventTap)
                    if let up = replay?.copy() {
                        up.type = .keyUp
                        up.post(tap: .cghidEventTap)
                    }
                }
                return nil
            }
        }
        let action: (() -> Void)?
        switch (flags, key) {
        case (.maskControl, 12): action = onClose                     // ctrl+q
        case (.maskControl, 53): action = onRelease                   // ctrl+esc
        case (.maskCommand, 46), (.maskCommand, 4), ([.maskControl, .maskCommand], 3): action = nil // cmd+M, cmd+H, ctrl+cmd+F
        default: return pass(event)
        }
        guard Focus.focusedPID() == targetPID else { return pass(event) }
        if let action { DispatchQueue.main.async(execute: action) }
        return nil
    }
}
