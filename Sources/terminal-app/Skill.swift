import Foundation

/// `terminal-app skill setup|remove|status|show`: teaches agents to use terminal-app.
enum Skill {
    static var dirs: [URL] {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let env = ProcessInfo.processInfo.environment
        let claude = env["CLAUDE_CONFIG_DIR"].map { URL(fileURLWithPath: $0) } ?? home.appendingPathComponent(".claude")
        return [
            home.appendingPathComponent(".agents/skills/terminal-app"),
            claude.appendingPathComponent("skills/terminal-app"),
        ]
    }

    /// Where terminal-app-next (now part of terminal-app) installed its skill.
    static var legacyDirs: [URL] {
        dirs.map { $0.deletingLastPathComponent().appendingPathComponent("terminal-app-next") }
    }

    static let stub = """
    ---
    name: terminal-app
    description: Run a native macOS app inside a terminal pane (Rex, Ghostty, kitty) and use it like a simulator - list panes, screenshot the app, read its UI (accessibility tree), press buttons, tap, type, send keys, scroll. Use to open, test, inspect or drive a Mac app in a terminal pane.
    ---
    <!-- Installed by "terminal-app skill setup". Remove it with "terminal-app skill remove". -->

    Run `terminal-app skill show` and follow the guide it prints. It comes from the installed
    terminal-app, so it describes the commands that version has.
    """

    static let guide = """
    # terminal-app: macOS apps in a terminal pane

    terminal-app runs a native macOS app inside a terminal pane (Rex, Ghostty, kitty): the app
    gets a private display, its window fills the pane, and it gets the pane's mouse and
    keyboard without ever becoming the active app. You can drive it from the command line,
    the way simulator tools drive a simulator, without touching the user's mouse or keyboard.

    ## Open an app in a pane

    Opening needs a terminal pane for the picture. In Rex, put it in a new pane next to yours:

        rex split --split=right -- terminal-app open Calculator
        rex split --split=right -- terminal-app open "Visual Studio Code" -- /path/to/folder
        rex split --split=right -- terminal-app open --window "notes" TextEdit   # one window of a running app

    In Ghostty or kitty, run `terminal-app open APP` in a split. The pane closes when the app
    does (ctrl+q in the pane, the window's close button, or quitting the app). An app the pane
    launched is quit then; an app that was already running keeps running and its window goes
    back where it was.

    ## Use it

    Commands act on the newest pane; add `--pane NAME|BLOCK|PID` to pick one (`terminal-app ls`).

        terminal-app ls                        panes and their apps
        terminal-app screenshot [out.png]      the app's window; prints the path and its size in points
        terminal-app ui [--json]               the window's controls: #id, role, "label", = value, (x,y wxh), actions
        terminal-app press "Save"              press a control by label (or by #id from ui)
        terminal-app tap 120 340               press the control at a window point (text fields get focus)
        terminal-app type "hello"              type at the cursor
        terminal-app key cmd+s                 a menu shortcut (presses that menu item); return, esc, tab, arrows…
        terminal-app scroll down|up|top|bottom

    A good loop: `ui` to see what's there, `press`/`tap`/`type` to act, then `ui` or `screenshot`
    (read the PNG) to check the result. Coordinates are window points: the window's top-left is
    0,0, the same as the frames `ui` prints.

    Notes:
    - Labels can change with state (Calculator's "All Clear" becomes "Clear"): read `ui` first.
    - Prefer labels or #ids to coordinates. #ids are positions in the tree and change with the UI.
    - Nothing here moves the user's mouse, takes their keyboard or changes the active app.
    - Pixel-precise clicks on things that aren't controls (canvases, games) aren't supported.
    - Don't close or quit apps or windows the user is working in; start your own pane.
    - Something odd (no picture, lost input, a slow Mac)? `terminal-app doctor`.

    ## Setup

        terminal-app rex install       "Terminal App: Open App in a Pane…" in Rex's command palette
        terminal-app skill setup       this skill, for agents
    The terminal needs Screen Recording and Accessibility (for Rex: Rex Server).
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
