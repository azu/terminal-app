import AppKit
import UniformTypeIdentifiers

/// Commands for agents (and scripts) to use the app running in a pane, the way simulator
/// tools drive a simulator: list panes, screenshot, read the UI, press, tap, type, keys,
/// scroll. Through Accessibility: nothing moves the user's mouse or takes their keyboard
/// (except keys that aren't menu shortcuts, which need the app to be active).
enum Agent {
    // MARK: Registry: each pane writes one file while it runs.

    struct Pane: Codable {
        let pid: pid_t          // terminal-app's
        let appPID: pid_t
        let app: String
        let windowID: CGWindowID
        let block: String?      // Rex pane (REX_BLOCK)
    }

    static let registry = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Caches/terminal-app/panes")
    static func register(_ p: Pane) {
        try? FileManager.default.createDirectory(at: registry, withIntermediateDirectories: true)
        try? JSONEncoder().encode(p).write(to: registry.appendingPathComponent("\(p.pid).json"))
    }
    static func unregister() { try? FileManager.default.removeItem(at: registry.appendingPathComponent("\(getpid()).json")) }

    static func panes() -> [Pane] {
        let files = (try? FileManager.default.contentsOfDirectory(at: registry, includingPropertiesForKeys: nil)) ?? []
        return files.compactMap { url in
            guard let p = try? JSONDecoder().decode(Pane.self, from: Data(contentsOf: url)) else { return nil }
            if kill(p.pid, 0) != 0 { try? FileManager.default.removeItem(at: url); return nil }   // gone
            return p
        }.sorted { $0.pid < $1.pid }
    }

    // MARK: Commands

    static let usage = """
    terminal-app ls [--json]                 panes running an app
    terminal-app screenshot [FILE.png]       the app's window (default: a temporary file; prints the path)
    terminal-app ui [--json]                 the window's controls: id, role, label, frame (window points)
    terminal-app press LABEL|#ID             press a control (button, checkbox, menu item…)
    terminal-app tap X Y                     press the control at window point X Y (a text field gets focus)
    terminal-app type TEXT                   type into the focused text field (or, if there's none Accessibility can
                                             reach, as keystrokes: activates the app)
    terminal-app key KEYS                    cmd+s (its menu item), return, esc, tab, up… (activates the app)
    terminal-app scroll up|down|top|bottom   scroll the window's scroll area
      --pane NAME|BLOCK|PID                  which pane (default: the only one, or the newest)
    """

    /// Runs `args` if it's an agent command; nil if it isn't one.
    static func run(_ args: [String]) async -> Int32? {
        var args = args
        var paneSel: String?
        if let i = args.firstIndex(of: "--pane"), i + 1 < args.count { paneSel = args[i + 1]; args.removeSubrange(i...(i + 1)) }
        guard let cmd = args.first, ["ls", "screenshot", "ui", "press", "tap", "type", "key", "scroll"].contains(cmd) else { return nil }
        let rest = Array(args.dropFirst())
        do {
            if cmd == "ls" { list(json: rest.contains("--json")); return 0 }
            let pane = try select(paneSel)
            let w = try window(pane)
            switch cmd {
            case "screenshot": try await screenshot(pane, path: rest.first)
            case "ui": printTree(w, json: rest.contains("--json"))
            case "press":
                guard let q = rest.first else { throw AppError(usage) }
                guard let el = find(w, q) else { throw AppError("no control \"\(q)\" (see terminal-app ui)") }
                try perform(el)
            case "tap":
                guard rest.count == 2, let x = Double(rest[0]), let y = Double(rest[1]) else { throw AppError(usage) }
                try tap(pane, w, CGPoint(x: x, y: y))
            case "type":
                guard let text = rest.first else { throw AppError(usage) }
                try type(pane, text: rest.joined(separator: " ").isEmpty ? text : rest.joined(separator: " "))
            case "key":
                guard let k = rest.first else { throw AppError(usage) }
                try key(pane, k)
            case "scroll":
                try scroll(w, rest.first ?? "down")
            default: break
            }
            return 0
        } catch {
            FileHandle.standardError.write(Data("terminal-app: \(error)\n".utf8))
            return 1
        }
    }

    private static func list(json: Bool) {
        let ps = panes()
        if json {
            let data = (try? JSONEncoder().encode(ps)) ?? Data("[]".utf8)
            print(String(decoding: data, as: UTF8.self)); return
        }
        if ps.isEmpty { print("no panes running an app"); return }
        for p in ps { print("\(p.app)\tpid \(p.appPID)\twindow \(p.windowID)\t\(p.block ?? "")") }
    }

    private static func select(_ sel: String?) throws -> Pane {
        let ps = panes()
        guard !ps.isEmpty else { throw AppError("no panes running an app: start one with terminal-app open APP") }
        guard let sel else { return ps.last! }
        if let p = ps.first(where: { $0.block == sel || "\($0.appPID)" == sel || "\($0.pid)" == sel || $0.app.localizedCaseInsensitiveCompare(sel) == .orderedSame }) { return p }
        throw AppError("no pane \"\(sel)\" (see terminal-app ls)")
    }

    // MARK: Accessibility

    private static func attr(_ e: AXUIElement, _ a: String) -> CFTypeRef? {
        var v: CFTypeRef?
        return AXUIElementCopyAttributeValue(e, a as CFString, &v) == .success ? v : nil
    }
    private static func children(_ e: AXUIElement) -> [AXUIElement] { attr(e, kAXChildrenAttribute) as? [AXUIElement] ?? [] }
    private static func frame(_ e: AXUIElement) -> CGRect? {
        guard let pv = attr(e, kAXPositionAttribute), let sv = attr(e, kAXSizeAttribute) else { return nil }
        var p = CGPoint.zero, s = CGSize.zero
        AXValueGetValue(pv as! AXValue, .cgPoint, &p); AXValueGetValue(sv as! AXValue, .cgSize, &s)
        return CGRect(origin: p, size: s)
    }
    private static func label(_ e: AXUIElement) -> String {
        for a in [kAXTitleAttribute, kAXDescriptionAttribute, "AXIdentifier", kAXHelpAttribute] {
            if let s = attr(e, a) as? String, !s.isEmpty { return s }
        }
        return ""
    }
    private static func value(_ e: AXUIElement) -> String? {
        guard let v = attr(e, kAXValueAttribute) else { return nil }
        if let s = v as? String { return s.count > 60 ? String(s.prefix(60)) + "…" : s }
        if let n = v as? NSNumber { return n.stringValue }
        return nil
    }
    private static func actions(_ e: AXUIElement) -> [String] {
        var names: CFArray?
        AXUIElementCopyActionNames(e, &names)
        return (names as? [String] ?? []).filter { !$0.hasPrefix("AXShowMenu") && !$0.contains("Scroll") }
    }

    private static func window(_ p: Pane) throws -> AXUIElement {
        let app = AXUIElementCreateApplication(p.appPID)
        AXUIElementSetMessagingTimeout(app, 2)
        for w in attr(app, kAXWindowsAttribute) as? [AXUIElement] ?? [] {
            var id: CGWindowID = 0
            if _AXUIElementGetWindow(w, &id) == .success, id == p.windowID { return w }
        }
        throw AppError("\(p.app)'s window isn't reachable through Accessibility")
    }

    /// Every element with its id (child indices from the window, e.g. 0.3.1).
    private static func walk(_ e: AXUIElement, _ id: String, _ depth: Int, _ f: (AXUIElement, String, Int) -> Void) {
        f(e, id, depth)
        guard depth < 40 else { return }
        for (i, k) in children(e).enumerated() { walk(k, id.isEmpty ? "\(i)" : "\(id).\(i)", depth + 1, f) }
    }

    private static func printTree(_ w: AXUIElement, json: Bool) {
        let origin = frame(w)?.origin ?? .zero
        var rows: [[String: Any]] = []
        walk(w, "", 0) { e, id, depth in
            let role = (attr(e, kAXRoleAttribute) as? String ?? "?").replacingOccurrences(of: "AX", with: "")
            let l = label(e), v = value(e), acts = actions(e)
            // Skip unlabelled layout groups with nothing to do.
            if l.isEmpty && v == nil && acts.isEmpty && ["Group", "SplitGroup", "ScrollArea", "LayoutArea", "Unknown"].contains(role) && depth > 0 { return }
            var row: [String: Any] = ["id": "#" + (id.isEmpty ? "w" : id), "role": role]
            if !l.isEmpty { row["label"] = l }
            if let v { row["value"] = v }
            if let f = frame(e) { row["frame"] = [Int(f.minX - origin.x), Int(f.minY - origin.y), Int(f.width), Int(f.height)] }
            if !acts.isEmpty { row["actions"] = acts.map { $0.replacingOccurrences(of: "AX", with: "").lowercased() } }
            row["depth"] = depth
            rows.append(row)
        }
        if json {
            let data = (try? JSONSerialization.data(withJSONObject: rows, options: [.sortedKeys])) ?? Data()
            print(String(decoding: data, as: UTF8.self)); return
        }
        for r in rows {
            var line = String(repeating: "  ", count: min(r["depth"] as! Int, 12)) + "[\(r["id"]!)] \(r["role"]!)"
            if let l = r["label"] as? String { line += " \"\(l)\"" }
            if let v = r["value"] as? String { line += " = \"\(v)\"" }
            if let f = r["frame"] as? [Int] { line += " (\(f[0]),\(f[1]) \(f[2])x\(f[3]))" }
            if let a = r["actions"] as? [String] { line += " " + a.joined(separator: ",") }
            print(line)
        }
    }

    /// `#id` from `ui`, else the first control whose label (or value) is `q`.
    private static func find(_ w: AXUIElement, _ q: String) -> AXUIElement? {
        var byID: AXUIElement?, byLabel: AXUIElement?, byValue: AXUIElement?
        let wantID = q.hasPrefix("#") ? String(q.dropFirst()) : nil
        walk(w, "", 0) { e, id, _ in
            if let wantID, id == wantID || (wantID == "w" && id.isEmpty) { byID = byID ?? e }
            if byLabel == nil, label(e).localizedCaseInsensitiveCompare(q) == .orderedSame, !actions(e).isEmpty { byLabel = e }
            if byValue == nil, value(e)?.localizedCaseInsensitiveCompare(q) == .orderedSame, !actions(e).isEmpty { byValue = e }
        }
        return wantID != nil ? byID : (byLabel ?? byValue)
    }

    private static func perform(_ e: AXUIElement) throws {
        let acts = actions(e)
        for a in [kAXPressAction, kAXConfirmAction, kAXPickAction, "AXOpen"] where acts.contains(a) {
            guard AXUIElementPerformAction(e, a as CFString) == .success else { break }
            return
        }
        // Text fields and other focusable controls: focus them.
        if AXUIElementSetAttributeValue(e, kAXFocusedAttribute as CFString, kCFBooleanTrue) == .success { return }
        throw AppError("that control can't be pressed (actions: \(acts.joined(separator: ", ")))")
    }

    private static func tap(_ p: Pane, _ w: AXUIElement, _ pt: CGPoint) throws {
        guard let wf = frame(w) else { throw AppError("no window frame") }
        let app = AXUIElementCreateApplication(p.appPID)
        var el: AXUIElement?
        guard AXUIElementCopyElementAtPosition(app, Float(wf.minX + pt.x), Float(wf.minY + pt.y), &el) == .success, var e = el else {
            throw AppError("nothing at \(Int(pt.x)),\(Int(pt.y))")
        }
        // The nearest pressable (or focusable) control at that point.
        for _ in 0..<6 {
            if !actions(e).isEmpty || (attr(e, kAXRoleAttribute) as? String).map({ [kAXTextFieldRole, kAXTextAreaRole].contains($0) }) == true { break }
            guard let parent = attr(e, kAXParentAttribute) else { break }
            e = parent as! AXUIElement
        }
        try perform(e)
    }

    private static func type(_ p: Pane, text: String) throws {
        let app = AXUIElementCreateApplication(p.appPID)
        // Inserting as the selection types at the cursor (and replaces a selection), like typing.
        if let focused = attr(app, kAXFocusedUIElementAttribute),
           AXUIElementSetAttributeValue(focused as! AXUIElement, kAXSelectedTextAttribute as CFString, text as CFString) == .success {
            return
        }
        // An editor Accessibility can't reach (Sublime Text, terminals, games): real keystrokes,
        // which need the app active.
        SkyLight.setFront(pid: p.appPID, windowID: p.windowID)
        usleep(150_000)
        for unit in text.utf16 {
            var u = unit
            let isNewline = unit == 10
            for down in [true, false] {
                let e = CGEvent(keyboardEventSource: nil, virtualKey: isNewline ? 36 : 0, keyDown: down)!
                if !isNewline { e.keyboardSetUnicodeString(stringLength: 1, unicodeString: &u) }
                e.postToPid(p.appPID)
            }
            usleep(15_000)
        }
        // The app drops keys still queued if it stops being active: let it take them first.
        usleep(useconds_t(min(2_000_000, 200_000 + text.utf16.count * 5_000)))
    }

    private static let keyCodes: [String: CGKeyCode] = [
        "return": 36, "enter": 36, "tab": 48, "space": 49, "delete": 51, "backspace": 51, "esc": 53, "escape": 53,
        "left": 123, "right": 124, "down": 125, "up": 126, "home": 115, "end": 119, "pageup": 116, "pagedown": 121,
        "forwarddelete": 117,
    ]

    private static func key(_ p: Pane, _ spec: String) throws {
        let parts = spec.lowercased().split(separator: "+").map(String.init)
        guard let k = parts.last else { throw AppError(usage) }
        let mods = Set(parts.dropLast())
        // A menu shortcut: press its menu item (no need to activate the app).
        if mods.contains("cmd") || mods.contains("command"), k.count == 1, let item = menuItem(p, key: k, mods: mods) {
            try perform(item); return
        }
        // Other keys go to the active app: activate it, as clicking into the pane does.
        guard let code = keyCodes[k] ?? letterCode(k) else { throw AppError("unknown key \"\(k)\"") }
        var flags = CGEventFlags()
        for m in mods {
            switch m { case "cmd", "command": flags.insert(.maskCommand); case "shift": flags.insert(.maskShift)
            case "ctrl", "control": flags.insert(.maskControl); case "alt", "opt", "option": flags.insert(.maskAlternate); default: break }
        }
        SkyLight.setFront(pid: p.appPID, windowID: p.windowID)
        usleep(150_000)
        for down in [true, false] {
            let e = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: down)!
            e.flags = flags
            e.postToPid(p.appPID)
            usleep(20_000)
        }
    }

    private static func letterCode(_ k: String) -> CGKeyCode? {
        let map: [Character: CGKeyCode] = ["a": 0, "s": 1, "d": 2, "f": 3, "h": 4, "g": 5, "z": 6, "x": 7, "c": 8, "v": 9, "b": 11, "q": 12,
            "w": 13, "e": 14, "r": 15, "y": 16, "t": 17, "1": 18, "2": 19, "3": 20, "4": 21, "6": 22, "5": 23, "9": 25, "7": 26,
            "8": 28, "0": 29, "o": 31, "u": 32, "i": 34, "p": 35, "l": 37, "j": 38, "k": 40, "n": 45, "m": 46]
        return k.count == 1 ? map[k.first!] : nil
    }

    /// The app's menu item with this command-key shortcut.
    private static func menuItem(_ p: Pane, key: String, mods: Set<String>) -> AXUIElement? {
        let app = AXUIElementCreateApplication(p.appPID)
        guard let bar = attr(app, kAXMenuBarAttribute) else { return nil }
        // kAXMenuItemCmdModifiers: shift 1, option 2, control 4, no-command 8.
        var want = 0
        if mods.contains("shift") { want |= 1 }
        if mods.contains("alt") || mods.contains("opt") || mods.contains("option") { want |= 2 }
        if mods.contains("ctrl") || mods.contains("control") { want |= 4 }
        var found: AXUIElement?
        func search(_ e: AXUIElement, _ depth: Int) {
            guard found == nil, depth < 6 else { return }
            if let c = attr(e, kAXMenuItemCmdCharAttribute) as? String, c.lowercased() == key,
               (attr(e, kAXMenuItemCmdModifiersAttribute) as? Int ?? 0) == want { found = e; return }
            for k in children(e) { search(k, depth + 1) }
        }
        search(bar as! AXUIElement, 0)
        return found
    }

    private static func scroll(_ w: AXUIElement, _ how: String) throws {
        var bar: AXUIElement?
        walk(w, "", 0) { e, _, _ in
            if bar == nil, (attr(e, kAXRoleAttribute) as? String) == kAXScrollBarRole,
               (attr(e, kAXOrientationAttribute) as? String) == kAXVerticalOrientationValue { bar = e }
        }
        guard let bar, let v = attr(bar, kAXValueAttribute) as? NSNumber else { throw AppError("nothing to scroll") }
        let cur = v.doubleValue
        let next: Double
        switch how {
        case "up": next = max(0, cur - 0.1)
        case "down": next = min(1, cur + 0.1)
        case "top": next = 0
        case "bottom": next = 1
        default: throw AppError("scroll up, down, top or bottom")
        }
        AXUIElementSetAttributeValue(bar, kAXValueAttribute as CFString, NSNumber(value: next))
    }

    // MARK: Screenshot

    /// Where a pane writes the PNG it was asked for (`screenshotRequest` holds the path).
    static func screenshotRequest(_ pid: pid_t) -> URL { registry.appendingPathComponent("\(pid).screenshot") }

    /// Asks the pane for its current frame: a capture of our own would interrupt the pane's
    /// stream (ScreenCaptureKit stops the other one, error -3805).
    private static func screenshot(_ p: Pane, path: String?) async throws {
        let out = URL(fileURLWithPath: path ?? (NSTemporaryDirectory() + "terminal-app-\(p.app.replacingOccurrences(of: " ", with: "-"))-\(Int(Date().timeIntervalSince1970)).png")).standardizedFileURL
        let req = screenshotRequest(p.pid)
        try out.path.write(to: req, atomically: true, encoding: .utf8)
        kill(p.pid, SIGUSR1)
        for _ in 0..<60 where FileManager.default.fileExists(atPath: req.path) { try await Task.sleep(nanoseconds: 50_000_000) }
        if FileManager.default.fileExists(atPath: req.path) {
            try? FileManager.default.removeItem(at: req)
            throw AppError("the pane didn't answer")
        }
        guard FileManager.default.fileExists(atPath: out.path) else { throw AppError("the pane has no picture yet") }
        let w = try window(p)
        let size = frame(w)?.size ?? .zero
        print("\(out.path)\t\(Int(size.width))x\(Int(size.height)) points (window coordinates for tap)")
    }
}

@_silgen_name("_AXUIElementGetWindow")
private func _AXUIElementGetWindow(_ element: AXUIElement, _ id: UnsafeMutablePointer<CGWindowID>) -> AXError
