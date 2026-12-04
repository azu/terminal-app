import AppKit
import ApplicationServices
import ScreenCaptureKit

@_silgen_name("_AXUIElementGetWindow")
private func _AXUIElementGetWindow(_ element: AXUIElement, _ id: UnsafeMutablePointer<CGWindowID>) -> AXError

/// One window of a running app: where it is, how to resize it, which display shows it.
final class WindowTarget {
    let pid: pid_t
    let windowID: CGWindowID
    private(set) var ax: AXUIElement?
    private(set) var originalSize: CGSize?
    private(set) var originalOrigin: CGPoint?
    private var cache: (rect: CGRect, at: TimeInterval)?

    private let initialFrame: CGRect

    init(pid: pid_t, windowID: CGWindowID, bounds: CGRect) {
        self.pid = pid
        self.windowID = windowID
        initialFrame = bounds
        refreshAX()
        // The window's own frame: the window list shows a window in Stage Manager's strip at
        // its thumbnail's.
        let f = ax.flatMap(axFrame) ?? frame(fresh: true)
        originalSize = f.size
        originalOrigin = f.origin
    }

    /// The app opened this window for the pane (asked for one, or opened it while the pane
    /// ran): closing the pane closes it.
    var openedForPane = false

    /// Where its close button is (global points), if it has one.
    func closeButtonFrame() -> CGRect {
        guard let ax else { return .null }
        var b: CFTypeRef?
        guard AXUIElementCopyAttributeValue(ax, kAXCloseButtonAttribute as CFString, &b) == .success, let b else { return .null }
        return axFrame(b as! AXUIElement) ?? .null
    }

    /// Presses its close button.
    func close() {
        guard let ax else { return }
        var b: CFTypeRef?
        if AXUIElementCopyAttributeValue(ax, kAXCloseButtonAttribute as CFString, &b) == .success, let b {
            AXUIElementPerformAction(b as! AXUIElement, kAXPressAction as CFString)
        }
    }

    /// Finds the window's Accessibility element, by window id only: nothing is ever done to
    /// another window. A hidden app lists no windows, but its main and focused windows are
    /// still reachable.
    func refreshAX() {
        ax = nil
        let app = AXUIElementCreateApplication(pid)
        var candidates: [AXUIElement] = []
        for attr in [kAXWindowsAttribute, kAXMainWindowAttribute, kAXFocusedWindowAttribute] {
            var v: CFTypeRef?
            guard AXUIElementCopyAttributeValue(app, attr as CFString, &v) == .success, let v else { continue }
            if let list = v as? [AXUIElement] { candidates += list } else if CFGetTypeID(v) == AXUIElementGetTypeID() { candidates.append(v as! AXUIElement) }
        }
        for w in candidates {
            var id: CGWindowID = 0
            if _AXUIElementGetWindow(w, &id) == .success, id == windowID {
                AXUIElementSetMessagingTimeout(w, 0.25) // a busy app mustn't stall us
                ax = w
                return
            }
        }
    }

    func axFrame(_ w: AXUIElement) -> CGRect? {
        var pv: CFTypeRef?, sv: CFTypeRef?
        guard AXUIElementCopyAttributeValue(w, kAXPositionAttribute as CFString, &pv) == .success,
              AXUIElementCopyAttributeValue(w, kAXSizeAttribute as CFString, &sv) == .success, let pv, let sv else { return nil }
        var p = CGPoint.zero, s = CGSize.zero
        AXValueGetValue(pv as! AXValue, .cgPoint, &p)
        AXValueGetValue(sv as! AXValue, .cgSize, &s)
        return CGRect(origin: p, size: s)
    }

    func info() -> [String: Any]? {
        (CGWindowListCopyWindowInfo([.optionIncludingWindow], windowID) as? [[String: Any]])?.first
    }

    /// Window bounds in global display coordinates (points, top-left origin).
    func frame(fresh: Bool = false) -> CGRect {
        let now = Date().timeIntervalSinceReferenceDate
        if !fresh, let c = cache, now - c.at < 0.25 { return c.rect }
        guard let dict = info()?[kCGWindowBounds as String] as! CFDictionary?,
              let rect = CGRect(dictionaryRepresentation: dict) else { return cache?.rect ?? initialFrame }
        cache = (rect, now)
        return rect
    }

    @discardableResult
    func setSize(_ size: CGSize) -> Bool {
        guard let ax else { return false }
        var s = size
        guard let v = AXValueCreate(.cgSize, &s) else { return false }
        cache = nil
        return AXUIElementSetAttributeValue(ax, kAXSizeAttribute as CFString, v) == .success
    }

    @discardableResult
    func setPosition(_ point: CGPoint) -> Bool {
        guard let ax else { return false }
        var p = point
        guard let v = AXValueCreate(.cgPoint, &p) else { return false }
        cache = nil
        return AXUIElementSetAttributeValue(ax, kAXPositionAttribute as CFString, v) == .success
    }

    /// Height of the window's title bar and toolbar, from its close button and toolbar.
    func titleBandHeight() -> CGFloat {
        guard let ax else { return 28 }
        let top = frame().minY
        var band: CGFloat = 28
        var kids: CFTypeRef?
        AXUIElementCopyAttributeValue(ax, kAXChildrenAttribute as CFString, &kids)
        for k in (kids as? [AXUIElement]) ?? [] {
            var role: CFTypeRef?
            AXUIElementCopyAttributeValue(k, kAXRoleAttribute as CFString, &role)
            guard (role as? String) == kAXToolbarRole, let f = axFrame(k) else { continue }
            band = max(band, f.maxY - top)
        }
        var close: CFTypeRef?
        if AXUIElementCopyAttributeValue(ax, kAXCloseButtonAttribute as CFString, &close) == .success, let close,
           let f = axFrame(close as! AXUIElement) {
            band = max(band, f.maxY + 6 - top)
        }
        return band
    }

    /// Waits (up to `timeout`) until the window's frame satisfies `done`.
    @discardableResult
    func waitForFrame(timeout: TimeInterval = 0.15, _ done: (CGRect) -> Bool) -> CGRect {
        let deadline = Date().addingTimeInterval(timeout)
        var f = frame(fresh: true)
        while !done(f), Date() < deadline {
            usleep(10_000)
            f = frame(fresh: true)
        }
        return f
    }

    func unminimize() {
        guard let ax else { return }
        AXUIElementSetAttributeValue(ax, kAXMinimizedAttribute as CFString, kCFBooleanFalse)
    }

    enum State { case gone, minimized, hidden, fullScreen, shelved, normal }

    /// What the user (or the app) did to the window, from Accessibility: animations
    /// (minimizing, going full screen) don't look like moves or resizes.
    func state() -> State {
        guard let app = NSRunningApplication(processIdentifier: pid), !app.isTerminated else { return .gone }
        guard let ax else { return info() == nil ? .gone : .normal }
        var v: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(ax, kAXMinimizedAttribute as CFString, &v)
        if err == .invalidUIElement {
            // Stale element (the app recreated it).
            refreshAX()
            return info() == nil ? .gone : .normal
        }
        if (v as? Bool) == true { return .minimized }
        if app.isHidden { return .hidden }
        v = nil
        if AXUIElementCopyAttributeValue(ax, "AXFullScreen" as CFString, &v) == .success, (v as? Bool) == true { return .fullScreen }
        // In Stage Manager's strip (off screen, or drawn as a small thumbnail): the window list's
        // frame is the thumbnail's, Accessibility's is the window's.
        guard let info = info() else { return .gone }
        guard (info[kCGWindowIsOnscreen as String] as? Bool) == true else { return .shelved }
        if let shown = (info[kCGWindowBounds as String] as! CFDictionary?).flatMap(CGRect.init(dictionaryRepresentation:)),
           let real = axFrame(ax), shown.width < real.width - 4 || shown.height < real.height - 4 { return .shelved }
        return .normal
    }

    func leaveFullScreen() {
        if let ax { AXUIElementSetAttributeValue(ax, "AXFullScreen" as CFString, kCFBooleanFalse) }
    }

    /// Back where it was; a window that started out inside `avoiding` (the pane's display,
    /// about to go away) goes to the main screen instead.
    func restoreFrame(avoiding r: CGRect) {
        // Position first: a size larger than the pane's display would be cut down to it.
        guard var o = originalOrigin else { return }
        if r.contains(o) {
            let main = CGDisplayBounds(CGMainDisplayID())
            o = CGPoint(x: (main.midX - (originalSize?.width ?? 0) / 2).rounded(), y: main.minY + 80)
        }
        setPosition(o)
        waitForFrame(timeout: 0.5) { abs($0.minX - o.x) < 2 && abs($0.minY - o.y) < 2 }
        if let s = originalSize { setSize(s) }
    }

    /// The app's ordinary window ids, front to back.
    static func windowIDs(pid: pid_t) -> [CGWindowID] {
        let infos = CGWindowListCopyWindowInfo([.optionAll, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        return infos.compactMap { i in
            (i[kCGWindowOwnerPID as String] as? pid_t) == pid && (i[kCGWindowLayer as String] as? Int) == 0 ? i[kCGWindowNumber as String] as? CGWindowID : nil
        }
    }

    /// The app's front-most window that isn't in `excluding`, that Accessibility can reach
    /// (so it's really open), that is a real window (not a dialog's sliver) and that opened on
    /// `display` (the pane's): a window anywhere else, another pane's say, isn't this pane's.
    static func frontWindow(pid: pid_t, excluding: Set<CGWindowID>, on display: CGRect) -> WindowTarget? {
        for id in windowIDs(pid: pid) where !excluding.contains(id) {
            let t = WindowTarget(pid: pid, windowID: id, bounds: .zero)
            if let ax = t.ax, let f = t.axFrame(ax), f.width >= 120, f.height >= 80,
               display.contains(CGPoint(x: f.midX, y: f.minY + 10)) { return t }
        }
        return nil
    }

    /// Titled, on-screen, large windows first.
    private static func score(_ w: SCWindow) -> (Int, Int, CGFloat) {
        ((w.title ?? "").isEmpty ? 0 : 1, w.isOnScreen ? 1 : 0, w.frame.width * w.frame.height)
    }

    /// The app's window to show, and only one Accessibility can reach: closed windows can
    /// linger in the window list. (A hidden app's windows are reached once it's shown.)
    /// An app with no window is asked for one: first as a click on its Dock icon does, then
    /// with its File > New (cmd+N), both without activating it.
    static func find(pid: pid_t, title: String? = nil) async throws -> WindowTarget {
        let before = Set(windowIDs(pid: pid))
        var asked = 0
        for attempt in 0..<40 {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
            let windows = content.windows
                .filter { $0.owningApplication?.processID == pid && $0.windowLayer == 0 }
                .filter { title == nil || ($0.title ?? "").localizedCaseInsensitiveContains(title!) }
                .sorted { score($0) > score($1) }
            var targets = windows.map { WindowTarget(pid: pid, windowID: $0.windowID, bounds: $0.frame) }
            // Windows opened since we asked: ScreenCaptureKit's list can lag behind, the window server's doesn't.
            if asked > 0 {
                targets += windowIDs(pid: pid).filter { !before.contains($0) }.map { WindowTarget(pid: pid, windowID: $0, bounds: .zero) }
            }
            let app = NSRunningApplication(processIdentifier: pid)
            // Real size from Accessibility: a window in Stage Manager's strip is listed at its thumbnail's.
            let reachable = targets.filter { t in t.ax.flatMap { t.axFrame($0) }.map { $0.width >= 120 && $0.height >= 80 } ?? false }
            let hiddenOK = app?.isHidden == true ? targets.first(where: { $0.frame().width >= 120 }) : nil
            if let t = reachable.first ?? hiddenOK {
                t.openedForPane = asked > 0 && !before.contains(t.windowID)
                t.unminimize()
                return t
            }
            if attempt == 0 { log("no window yet for pid \(pid), waiting") }
            if title == nil, app?.isFinishedLaunching == true {
                if asked == 0, attempt >= 3, let url = app?.bundleURL {
                    asked = 1
                    log("no window: reopening \(url.lastPathComponent)")
                    let p = Process()
                    p.executableURL = URL(fileURLWithPath: "/usr/bin/open")
                    p.arguments = ["-g", url.path]
                    try? p.run()
                    p.waitUntilExit()
                } else if asked == 1, attempt >= 10 {
                    asked = 2
                    log("still no window: File > New")
                    pressNewMenuItem(pid: pid)
                }
            }
            try await Task.sleep(nanoseconds: 200_000_000)
        }
        throw AppError("the app has no open window\(title.map { " titled \"\($0)\"" } ?? "") and didn't open one")
    }

    /// Presses the app's cmd+N menu item (File > New) through Accessibility.
    private static func pressNewMenuItem(pid: pid_t) {
        func attr(_ e: AXUIElement, _ a: String) -> CFTypeRef? {
            var v: CFTypeRef?
            return AXUIElementCopyAttributeValue(e, a as CFString, &v) == .success ? v : nil
        }
        func kids(_ e: AXUIElement) -> [AXUIElement] { attr(e, kAXChildrenAttribute) as? [AXUIElement] ?? [] }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 1)
        guard let bar = attr(app, kAXMenuBarAttribute) else { return }
        for top in kids(bar as! AXUIElement) {
            for menu in kids(top) {
                for item in kids(menu) where (attr(item, kAXMenuItemCmdCharAttribute) as? String)?.uppercased() == "N"
                    && (attr(item, kAXMenuItemCmdModifiersAttribute) as? Int ?? 0) == 0
                    && (attr(item, kAXEnabledAttribute) as? Bool ?? false) {
                    AXUIElementPerformAction(item, kAXPressAction as CFString)
                    return
                }
            }
        }
    }
}

func normalize(_ s: String) -> String { s.lowercased().filter { !$0.isWhitespace } }

/// Finds a running app by name or bundle id (exact, then prefix), launching it in the background if needed.
/// Returns the app and whether this call launched it.
func resolveApp(_ query: String, launchHidden: Bool = false) async throws -> (app: NSRunningApplication, launched: Bool) {
    let q = normalize(query)
    func names(_ app: NSRunningApplication) -> [String] {
        [app.bundleIdentifier, app.localizedName, app.bundleURL?.deletingPathExtension().lastPathComponent].compactMap { $0 }.map(normalize)
    }
    let regular = NSWorkspace.shared.runningApplications.filter { $0.activationPolicy == .regular }
    if let app = regular.first(where: { names($0).contains(q) }) ?? regular.first(where: { names($0).contains { $0.hasPrefix(q) } }) {
        return (app, false)
    }

    var url: URL?
    if query.hasSuffix(".app") { url = URL(fileURLWithPath: query) }
    if url == nil { url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: query) }
    if url == nil { url = spotlightApp(query) }
    guard let url else { throw AppError("no app named \"\(query)\" is running or installed") }

    let cfg = NSWorkspace.OpenConfiguration()
    cfg.activates = false
    // Hidden, so its first window never shows on the desktop; the pane unhides it on its own display.
    cfg.hides = launchHidden
    let app = try await NSWorkspace.shared.openApplication(at: url, configuration: cfg)
    return (app, true)
}

/// Exact app name first, then name prefix ("Sublime" -> "Sublime Text.app"), shortest match wins.
private func spotlightApp(_ name: String) -> URL? {
    let escaped = name.replacingOccurrences(of: "'", with: "")
    for pattern in ["\(escaped).app", "\(escaped.replacingOccurrences(of: " ", with: "")).app", "\(escaped)*.app"] {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/mdfind")
        p.arguments = ["kMDItemContentType == 'com.apple.application-bundle' && kMDItemFSName == '\(pattern)'cd"]
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = FileHandle.nullDevice
        try? p.run()
        let out = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        p.waitUntilExit()
        let paths = out.split(separator: "\n").map(String.init)
            .filter { !$0.contains("/Library/Developer/") && !$0.contains(".app/Contents/") || $0.hasPrefix("/Applications/Xcode.app/Contents/Applications/") }
        if let best = paths.min(by: { $0.count < $1.count }) { return URL(fileURLWithPath: best) }
    }
    return nil
}
