import ApplicationServices
import Darwin
import Foundation

/// Private SkyLight helpers, resolved at runtime so nothing links against a private framework.
enum SkyLight {
    private typealias PostEventRecordTo = @convention(c) (UnsafePointer<ProcessSerialNumber>, UnsafePointer<UInt8>) -> CGError

    private static let handle = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_LAZY)

    private static let postEventRecordTo: PostEventRecordTo? = {
        guard let handle, let sym = dlsym(handle, "SLPSPostEventRecordTo") else { return nil }
        return unsafeBitCast(sym, to: PostEventRecordTo.self)
    }()

    private typealias GetProcessForPIDFn = @convention(c) (pid_t, UnsafeMutablePointer<ProcessSerialNumber>) -> OSStatus

    private static let getProcessForPID: GetProcessForPIDFn? = {
        guard let sym = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "GetProcessForPID") else { return nil }
        return unsafeBitCast(sym, to: GetProcessForPIDFn.self)
    }()

    private typealias SetWindowLocation = @convention(c) (CGEvent, CGPoint) -> Void

    private static let setWindowLocationFn: SetWindowLocation? = {
        guard let handle, let sym = dlsym(handle, "SLEventSetWindowLocation") else { return nil }
        return unsafeBitCast(sym, to: SetWindowLocation.self)
    }()

    /// Sets the event's window-relative location, which AppKit uses for locationInWindow.
    static func setWindowLocation(_ e: CGEvent, _ p: CGPoint) { setWindowLocationFn?(e, p) }

    private typealias SetFrontProcess = @convention(c) (UnsafePointer<ProcessSerialNumber>, CGWindowID, UInt32) -> CGError

    private static let setFrontProcessFn: SetFrontProcess? = {
        guard let handle, let sym = dlsym(handle, "_SLPSSetFrontProcessWithOptions") else { return nil }
        return unsafeBitCast(sym, to: SetFrontProcess.self)
    }()

    /// Activates `pid` with `windowID` as its key window (kCPSUserGenerated), the way yabai focuses windows.
    @discardableResult
    static func setFront(pid: pid_t, windowID: CGWindowID) -> Bool {
        guard let fn = setFrontProcessFn, var psn = psn(for: pid) else { return false }
        let r = fn(&psn, windowID, 0x200)
        makeKeyWindow(pid: pid, windowID: windowID)
        return r == .success
    }

    static func psn(for pid: pid_t) -> ProcessSerialNumber? {
        var psn = ProcessSerialNumber()
        guard let fn = getProcessForPID else { return nil }
        return fn(pid, &psn) == noErr ? psn : nil
    }

    private typealias SetSymbolicHotKeyEnabled = @convention(c) (Int32, Bool) -> CGError

    private static let setSymbolicHotKeyEnabled: SetSymbolicHotKeyEnabled? = {
        guard let handle, let sym = dlsym(handle, "SLSSetSymbolicHotKeyEnabled") else { return nil }
        return unsafeBitCast(sym, to: SetSymbolicHotKeyEnabled.self)
    }()

    /// Turns the system's app switcher (cmd+tab, cmd+shift+tab: symbolic hot keys 1 and 2) on
    /// or off for the whole login session. Whoever turns it off must turn it back on.
    static func setAppSwitcher(enabled: Bool) {
        for key: Int32 in [1, 2] { _ = setSymbolicHotKeyEnabled?(key, enabled) }
    }

    /// Makes `windowID` the key window inside its own process without activating
    /// the app or raising the window (the same event records yabai sends).
    @discardableResult
    static func makeKeyWindow(pid: pid_t, windowID: CGWindowID) -> Bool {
        guard let post = postEventRecordTo, var psn = psn(for: pid) else { return false }
        var bytes = [UInt8](repeating: 0, count: 0xf8)
        bytes[0x04] = 0xf8
        bytes[0x3a] = 0x10
        var wid = windowID
        withUnsafeBytes(of: &wid) { raw in for i in 0..<4 { bytes[0x3c + i] = raw[i] } }
        for i in 0x20..<0x30 { bytes[i] = 0xff }
        bytes[0x08] = 0x01
        let a = post(&psn, bytes)
        bytes[0x08] = 0x02
        let b = post(&psn, bytes)
        return a == .success && b == .success
    }
}
