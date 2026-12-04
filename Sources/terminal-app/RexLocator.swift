import CoreGraphics

/// Finds Rex's main window.
enum RexLocator {
    struct RexWindow { let pid: pid_t; let id: CGWindowID; let frame: CGRect }

    static func rexWindow() -> RexWindow? {
        let infos = CGWindowListCopyWindowInfo([.optionAll, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        var best: RexWindow?
        for info in infos {
            guard (info[kCGWindowOwnerName as String] as? String) == "Rex",
                  (info[kCGWindowLayer as String] as? Int) == 0,
                  let pid = info[kCGWindowOwnerPID as String] as? pid_t,
                  let wid = info[kCGWindowNumber as String] as? CGWindowID,
                  let bounds = info[kCGWindowBounds as String],
                  let rect = CGRect(dictionaryRepresentation: bounds as! CFDictionary),
                  rect.width > 200, rect.height > 200 else { continue }
            if best == nil || rect.width * rect.height > best!.frame.width * best!.frame.height {
                best = RexWindow(pid: pid, id: wid, frame: rect)
            }
        }
        return best
    }

    /// Backing scale (1 or 2) of the display Rex's window is on: pane pixels per point.
    /// nil if that can't be told right now.
    static func scale() -> Int? {
        // Rex's screen; if its window can't be found right now, the main screen's.
        var id = CGMainDisplayID(), count: UInt32 = 1
        if let rex = rexWindow() { CGGetDisplaysWithPoint(CGPoint(x: rex.frame.midX, y: rex.frame.midY), 1, &id, &count) }
        guard count > 0, let m = CGDisplayCopyDisplayMode(id), m.width > 0 else { return nil }
        return m.pixelWidth >= m.width * 2 ? 2 : 1
    }
}
