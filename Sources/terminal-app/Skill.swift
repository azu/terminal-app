import Foundation

/// `terminal-app skill setup|remove|status|show`: teaches agents (Claude Code, Codex and others
/// that read ~/.agents/skills) to use terminal-app. The installed skill is a stub that asks
/// for `terminal-app skill show`, so upgrading terminal-app updates what agents are told.
enum Skill {
    static var dirs: [URL] {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let env = ProcessInfo.processInfo.environment
        let claude = env["CLAUDE_CONFIG_DIR"].map { URL(fileURLWithPath: $0) } ?? home.appendingPathComponent(".claude")
        return [home.appendingPathComponent(".agents/skills/terminal-app"), claude.appendingPathComponent("skills/terminal-app")]
    }

    static let stub = """
    ---
    name: terminal-app
    description: Run a native macOS app inside a Rex terminal pane and use it like a simulator - list panes, screenshot the app, read its UI (accessibility tree), press buttons, tap, type, send keys, scroll. Use to open, test, inspect or drive a Mac app in a terminal pane.
    ---
    <!-- Installed by "terminal-app skill setup". Remove it with "terminal-app skill remove". -->

    Run `terminal-app skill show` and follow the guide it prints. It comes from the installed
    terminal-app, so it describes the commands that version has.
    """

    static let guide = """
    # terminal-app: macOS apps in a terminal pane

    terminal-app runs a native macOS app inside a terminal pane (Rex, Ghostty, kitty): the app
    gets a private display, its window fills the pane, and it gets the pane's mouse and
    keyboard. You can drive it from the command line, the way simulator tools drive a
    simulator, without touching the user's mouse or keyboard.

    ## Open an app in a pane

    Opening needs a terminal pane for the picture. In Rex, put it in a new pane next to yours:

        rex split --split=right -- terminal-app open Calculator
        rex split --split=right -- terminal-app open --window "notes" TextEdit   # one window of a running app

    The pane closes when the app does (ctrl+q in the pane, the window's close button, or the
    app quitting). An app the pane launched is quit then; an app that was already running
    keeps running and its window goes back to the desktop.

    ## Use it

    Commands act on the newest pane; add `--pane NAME|BLOCK|PID` to pick one (`terminal-app ls`).

        terminal-app ls                        panes and their apps
        terminal-app screenshot [out.png]      the app's window; prints the path and its size in points
        terminal-app ui                        the window's controls: #id, role, "label", = value, (x,y wxh), actions
        terminal-app press "Save"              press a control by label (or by #id from ui)
        terminal-app tap 120 340               press the control at a window point (text fields get focus)
        terminal-app type "hello"              type at the cursor (editors Accessibility can't reach, like
                                               Sublime Text, get keystrokes: that activates the app)
        terminal-app key cmd+s                 a menu shortcut: presses that menu item
        terminal-app key return                other keys (return, esc, tab, arrows…): activates the app first
        terminal-app scroll down|up|top|bottom

    A good loop: `ui` to see what's there, `press`/`tap`/`type` to act, then `ui` or
    `screenshot` (read the PNG) to check the result. Coordinates are window points: the
    window's top-left is 0,0, the same as the frames `ui` prints.

    Notes:
    - Labels can change with state (Calculator's "All Clear" becomes "Clear"): read `ui` first.
    - Prefer labels or #ids to coordinates. #ids are positions in the tree and change when the UI does.
    - `press`, `tap`, `type`, menu `key`s and `scroll` work through Accessibility and don't
      move the user's mouse or take their keyboard. Other keys activate the app.
    - Pixel-precise clicks on things that aren't controls (canvases, games) aren't supported.
    - Don't close or quit apps or windows the user is working in; start your own pane.

    ## Setup

        terminal-app rex install       "Terminal App: Open App in a Pane…" in Rex's command palette
        terminal-app skill setup       this skill, for agents
    Programs in Rex panes run as Rex Server: it needs Screen Recording and Accessibility.
    Log: ~/Library/Logs/terminal-app.log (TERMINAL_APP_DEBUG=1 for more).
    """

    static func setup() throws {
        for d in dirs {
            try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
            try stub.write(to: d.appendingPathComponent("SKILL.md"), atomically: true, encoding: .utf8)
            print("Installed \(d.path)/SKILL.md")
        }
    }

    static func remove() {
        for d in dirs where FileManager.default.fileExists(atPath: d.appendingPathComponent("SKILL.md").path) {
            try? FileManager.default.removeItem(at: d)
            print("Removed \(d.path)")
        }
    }

    static func status() {
        for d in dirs {
            let ok = FileManager.default.fileExists(atPath: d.appendingPathComponent("SKILL.md").path)
            print("\(ok ? "installed" : "missing  ")  \(d.path)")
        }
    }
}
