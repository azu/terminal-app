import AppKit
import ApplicationServices
import CoreGraphics
import Darwin
import Foundation

@_silgen_name("_AXUIElementGetWindow")
func _AXUIElementGetWindow(_ element: AXUIElement, _ id: UnsafeMutablePointer<CGWindowID>) -> AXError

/// Dynamically resolved SkyLight SPIs verified on macOS 27.2 (Apple Silicon, SIP enabled).
/// Never links directly against private frameworks and NEVER steals OS foreground focus
/// (zero `_SLPSSetFrontProcessWithOptions`, so Stage Manager never shelves the host terminal).
enum SkyLight {
    typealias ConnectionID = Int32

    private static let handle = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_LAZY)
    private static let appServices = dlopen("/System/Library/Frameworks/ApplicationServices.framework/ApplicationServices", RTLD_LAZY)

    private static func resolve<T>(_ lib: UnsafeMutableRawPointer?, _ name: String) -> T? {
        guard let lib, let sym = dlsym(lib, name) else { return nil }
        return unsafeBitCast(sym, to: T.self)
    }

    private typealias MainConnectionIDFn = @convention(c) () -> ConnectionID
    private typealias FindWindowAndOwnerFn = @convention(c) (
        ConnectionID, CGWindowID, Int32, CGWindowID,
        UnsafePointer<CGPoint>, UnsafeMutablePointer<CGPoint>,
        UnsafeMutablePointer<CGWindowID>, UnsafeMutablePointer<ConnectionID>
    ) -> CGError
    private typealias ConnectionGetPIDFn = @convention(c) (ConnectionID, UnsafeMutablePointer<pid_t>) -> CGError
    private typealias GetWindowBoundsFn = @convention(c) (ConnectionID, CGWindowID, UnsafeMutablePointer<CGRect>) -> CGError
    private typealias GetDisplayBoundsFn = @convention(c) (CGDirectDisplayID, UnsafeMutablePointer<CGRect>) -> CGError
    private typealias SetWindowLocationFn = @convention(c) (CGEvent, CGPoint) -> Void
    private typealias EventPostToPidFn = @convention(c) (pid_t, CGEvent) -> Void
    private typealias GetFrontProcessFn = @convention(c) (UnsafeMutablePointer<ProcessSerialNumber>) -> OSStatus
    private typealias GetProcessPIDFn = @convention(c) (UnsafePointer<ProcessSerialNumber>, UnsafeMutablePointer<pid_t>) -> OSStatus

    private static let mainConnectionIDFn: MainConnectionIDFn? = resolve(handle, "SLSMainConnectionID")
    private static let findWindowAndOwnerFn: FindWindowAndOwnerFn? = resolve(handle, "SLSFindWindowAndOwner")
    private static let connectionGetPIDFn: ConnectionGetPIDFn? = resolve(handle, "SLSConnectionGetPID")
    private static let getWindowBoundsFn: GetWindowBoundsFn? = resolve(handle, "SLSGetWindowBounds")
    private static let getDisplayBoundsFn: GetDisplayBoundsFn? = resolve(handle, "SLSGetDisplayBounds")
    private static let setWindowLocationFn: SetWindowLocationFn? = resolve(handle, "SLEventSetWindowLocation")
    private static let eventPostToPidFn: EventPostToPidFn? = resolve(handle, "SLEventPostToPid")
    private static let getFrontProcessFn: GetFrontProcessFn? = resolve(appServices, "GetFrontProcess")
    private static let getProcessPIDFn: GetProcessPIDFn? = resolve(appServices, "GetProcessPID")

    /// 19 µs always-live OS frontmost PID (works under CFRunLoopRun without an NSApplication run loop).
    static func frontmostPID() -> pid_t? {
        guard let getFront = getFrontProcessFn, let getPID = getProcessPIDFn else { return nil }
        var psn = ProcessSerialNumber()
        var pid: pid_t = 0
        guard getFront(&psn) == noErr, getPID(&psn, &pid) == noErr, pid > 0 else { return nil }
        return pid
    }

    static let cid: ConnectionID = mainConnectionIDFn?() ?? 0

    private typealias SetHotKeyFn = @convention(c) (Int32, Bool) -> CGError
    private typealias IsHotKeyFn = @convention(c) (Int32) -> Bool
    private static let setHotKeyFn: SetHotKeyFn? = resolve(handle, "SLSSetSymbolicHotKeyEnabled")
    private static let isHotKeyFn: IsHotKeyFn? = resolve(handle, "SLSIsSymbolicHotKeyEnabled")

    /// Whether the app switcher (cmd+tab, cmd+shift+tab: symbolic hot keys 1, 2) is on. terminal-app
    /// never turns it off any more; versions before the merge did, and one that crashed could leave it off.
    static func appSwitcherEnabled() -> Bool? {
        guard let f = isHotKeyFn else { return nil }
        return f(1) && f(2)
    }

    static func setAppSwitcher(enabled: Bool) {
        for key: Int32 in [1, 2] { _ = setHotKeyFn?(key, enabled) }
    }

    /// Private CGEvent field for the target window ID (`NSEvent.windowNumber`), verified via `NSEvent.cgEvent`.
    static let windowIDField = CGEventField(rawValue: 51)!

    /// 13.8 µs WindowServer hit-test returning the topmost window, its owner PID, and window-local CG point.
    static func findWindow(at screenPoint: CGPoint) -> (windowID: CGWindowID, pid: pid_t, windowPoint: CGPoint)? {
        guard let find = findWindowAndOwnerFn, let getPID = connectionGetPIDFn else { return nil }
        var pt = screenPoint
        var winPt = CGPoint.zero
        var wid: CGWindowID = 0
        var ownerCid: ConnectionID = 0
        guard find(cid, 0, 1, 0, &pt, &winPt, &wid, &ownerCid) == .success, wid != 0 else { return nil }
        var pid: pid_t = 0
        _ = getPID(ownerCid, &pid)
        return (wid, pid, winPt)
    }

    static func windowBounds(_ windowID: CGWindowID) -> CGRect? {
        guard let fn = getWindowBoundsFn else { return nil }
        var r = CGRect.zero
        return fn(cid, windowID, &r) == .success ? r : nil
    }

    /// Always-live display bounds straight from WindowServer (bypasses CoreGraphics's stale per-process cache
    /// when a CLI process runs under CFRunLoopRun without an NSApplication event loop).
    static func displayBounds(_ displayID: CGDirectDisplayID) -> CGRect {
        if let fn = getDisplayBoundsFn {
            var r = CGRect.zero
            if fn(displayID, &r) == .success, r.width > 0 { return r }
        }
        return CGDisplayBounds(displayID)
    }

    /// Flips `NSApp.isActive = true` and `window.isKeyWindow = true` locally inside `pid`
    /// WITHOUT changing the macOS foreground application — so Stage Manager never shelves the host terminal.
    static func silentActivate(pid: pid_t, windowID: CGWindowID, windowFrame: CGRect? = nil) {
        if let act = NSEvent.otherEvent(
            with: .appKitDefined,
            location: .zero,
            modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: Int(windowID),
            context: nil,
            subtype: 1, // NSApplicationActivatedEventType
            data1: 0,
            data2: 0
        )?.cgEvent {
            postRaw(act, toPid: pid)
        }
        // Harmless 1pt titlebar-corner click makes `windowID` key inside AppKit without hitting any control.
        let frame = windowFrame ?? windowBounds(windowID) ?? .zero
        guard frame.width > 0, frame.height > 0 else { return }
        let ts = ProcessInfo.processInfo.systemUptime
        for type: NSEvent.EventType in [.leftMouseDown, .leftMouseUp] {
            if let ev = NSEvent.mouseEvent(
                with: type,
                location: NSPoint(x: 1, y: frame.height - 1),
                modifierFlags: [],
                timestamp: ts,
                windowNumber: Int(windowID),
                context: nil,
                eventNumber: 0,
                clickCount: 1,
                pressure: type == .leftMouseUp ? 0 : 1
            )?.cgEvent {
                ev.location = CGPoint(x: frame.minX + 1, y: frame.minY + 1)
                ev.setIntegerValueField(windowIDField, value: Int64(windowID))
                setWindowLocationFn?(ev, CGPoint(x: 1, y: 1))
                postRaw(ev, toPid: pid)
            }
        }
    }

    /// Tells the app (locally) that it's the active app, without changing the real active app.
    /// AppKit's belief fades as the system sends it other notifications, and then it treats a
    /// click as a click into a background window and drops it: so this goes before every press.
    static func markActive(pid: pid_t, windowID: CGWindowID) {
        guard let act = NSEvent.otherEvent(
            with: .appKitDefined, location: .zero, modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: Int(windowID),
            context: nil, subtype: 1, data1: 0, data2: 0  // NSApplicationActivatedEventType
        )?.cgEvent else { return }
        postRaw(act, toPid: pid)
    }

    /// Posts a CGEvent directly to `pid` targeted at `windowID` with optional window-local CG coordinates.
    static func postEvent(_ event: CGEvent, toPid pid: pid_t, windowID: CGWindowID? = nil, windowLocation: CGPoint? = nil) {
        if let windowID, windowID != 0 {
            event.setIntegerValueField(windowIDField, value: Int64(windowID))
            // A copy of a real event still names the terminal's window as the one under the
            // pointer; the app would treat the click as meant for another window.
            event.setIntegerValueField(.mouseEventWindowUnderMousePointer, value: Int64(windowID))
            event.setIntegerValueField(.mouseEventWindowUnderMousePointerThatCanHandleThisEvent, value: Int64(windowID))
        }
        if let windowLocation {
            setWindowLocationFn?(event, windowLocation)
        }
        postRaw(event, toPid: pid)
    }

    private static func postRaw(_ event: CGEvent, toPid pid: pid_t) {
        if let fn = eventPostToPidFn {
            fn(pid, event)
        } else {
            event.postToPid(pid)
        }
    }
}
