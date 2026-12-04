import AppKit
import CoreGraphics
import Darwin
import Foundation

/// Locates the host terminal window (Rex, Ghostty, or kitty), its backing scale, display bounds, and refresh rate.
enum HostTerminal {
    enum Kind: String {
        case rex = "Rex"
        case ghostty = "Ghostty"
        case kitty = "kitty"
        case unknown = "Terminal"
    }

    struct HostWindow {
        let kind: Kind
        let owner: String
        let pid: pid_t
        let id: CGWindowID
        let frame: CGRect
    }

    static let detectedKind: Kind = {
        let env = ProcessInfo.processInfo.environment
        if env["REX_BLOCK"] != nil || env["REX_SESSION"] != nil || env["REX_SOCKET"] != nil { return .rex }
        let prog = (env["TERM_PROGRAM"] ?? "").lowercased()
        if prog.contains("ghostty") { return .ghostty }
        if prog.contains("rex") { return .rex }
        if prog.contains("kitty") || env["KITTY_WINDOW_ID"] != nil { return .kitty }

        var pid = getppid()
        for _ in 0..<10 where pid > 1 {
            if let bundle = NSRunningApplication(processIdentifier: pid)?.bundleIdentifier?.lowercased() {
                if bundle.contains("rex") { return .rex }
                if bundle.contains("ghostty") { return .ghostty }
                if bundle.contains("kitty") { return .kitty }
            }
            var info = kinfo_proc()
            var size = MemoryLayout<kinfo_proc>.size
            var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
            if sysctl(&mib, 4, &info, &size, nil, 0) == 0 {
                let next = info.kp_eproc.e_ppid
                if next == pid || next <= 1 { break }
                pid = next
            } else {
                break
            }
        }
        return .unknown
    }()

    static func matchesOwner(_ owner: String) -> Bool {
        switch detectedKind {
        case .rex: return owner == "Rex"
        case .ghostty: return owner == "Ghostty"
        case .kitty: return owner.caseInsensitiveCompare("kitty") == .orderedSame
        case .unknown: return owner == "Rex" || owner == "Ghostty" || owner.caseInsensitiveCompare("kitty") == .orderedSame
        }
    }

    static func matchesPID(_ pid: pid_t) -> Bool {
        guard let name = NSRunningApplication(processIdentifier: pid)?.localizedName else { return false }
        return matchesOwner(name)
    }

    /// The terminal's front-most on-screen window: the one the command was just typed into.
    /// (Rex can have several windows; one on another Space or minimized isn't the pane's.)
    static func window() -> HostWindow? {
        let infos = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []

        for info in infos {
            guard let owner = info[kCGWindowOwnerName as String] as? String,
                  matchesOwner(owner),
                  (info[kCGWindowLayer as String] as? Int) == 0,
                  let pid = info[kCGWindowOwnerPID as String] as? pid_t,
                  let wid = info[kCGWindowNumber as String] as? CGWindowID,
                  let bounds = info[kCGWindowBounds as String],
                  let rect = CGRect(dictionaryRepresentation: bounds as! CFDictionary),
                  rect.width > 200, rect.height > 200 else { continue }

            let kind: Kind = owner == "Rex" ? .rex : (owner == "Ghostty" ? .ghostty : (owner.lowercased() == "kitty" ? .kitty : detectedKind))
            return HostWindow(kind: kind, owner: owner, pid: pid, id: wid, frame: rect)   // front to back
        }
        return nil
    }

    /// Whether Rex has this pane (REX_BLOCK) focused right now; nil outside Rex or if it can't tell.
    /// A pane started with `rex split --focus=false` doesn't have the keyboard until it's focused.
    static func rexPaneFocused() -> Bool? {
        guard detectedKind == .rex, let block = ProcessInfo.processInfo.environment["REX_BLOCK"] else { return nil }
        let p = Process()
        let bundled = "/Applications/Rex.app/Contents/Helpers/Rex Server.rex/Contents/MacOS/rex"
        if FileManager.default.isExecutableFile(atPath: bundled) {
            p.executableURL = URL(fileURLWithPath: bundled)
            p.arguments = ["window", "ls", "--json"]
        } else {
            p.executableURL = URL(fileURLWithPath: "/usr/bin/env")
            p.arguments = ["rex", "window", "ls", "--json"]
        }
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return nil }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let windows = root["windows"] as? [[String: Any]] else { return nil }
        let active = root["active_window_id"] as? String
        return windows.contains { ($0["window_id"] as? String) == active && ($0["focused_block_id"] as? String) == block }
    }

    static func displayID(forWindow windowID: CGWindowID = 0) -> CGDirectDisplayID {
        var id = CGMainDisplayID()
        var count: UInt32 = 1
        if windowID != 0, let rect = SkyLight.windowBounds(windowID), rect.width > 50, rect.height > 50 {
            CGGetDisplaysWithPoint(CGPoint(x: rect.midX, y: rect.midY), 1, &id, &count)
            return id
        }
        if let host = window() {
            CGGetDisplaysWithPoint(CGPoint(x: host.frame.midX, y: host.frame.midY), 1, &id, &count)
        }
        return id
    }

    static func displayBounds(forWindow windowID: CGWindowID = 0) -> CGRect {
        SkyLight.displayBounds(displayID(forWindow: windowID))
    }

    /// Backing scale (1 or 2) of the display hosting the terminal (correctly detects scaled HiDPI displays).
    static func scale(forWindow windowID: CGWindowID = 0) -> Int? {
        guard let m = CGDisplayCopyDisplayMode(displayID(forWindow: windowID)), m.width > 0 else { return nil }
        return m.pixelWidth > m.width ? 2 : 1
    }

    static func refreshRate(forWindow windowID: CGWindowID = 0) -> Int {
        guard let m = CGDisplayCopyDisplayMode(displayID(forWindow: windowID)) else { return 60 }
        let hz = Int(m.refreshRate.rounded())
        if hz >= 100 { return 120 }
        if hz >= 50 { return hz }
        return 60
    }
}
