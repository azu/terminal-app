import AppKit

/// `terminal-app rex install`: commands in Rex's command palette, the way other Rex tools
/// add theirs: a Lua file next to init.lua, loaded by one line in it.
enum RexPlugin {
    static let configDir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".config/rex")
    static let pluginFile = configDir.appendingPathComponent("terminal-app.lua")
    static let initFile = configDir.appendingPathComponent("init.lua")
    static var loadLine: String { "dofile(\"\(pluginFile.path)\") -- terminal-app: Rex actions (terminal-app rex uninstall removes this line)" }

    static func install() throws {
        let bin = (Bundle.main.executableURL ?? URL(fileURLWithPath: CommandLine.arguments[0])).resolvingSymlinksInPath().path
        try FileManager.default.createDirectory(at: configDir, withIntermediateDirectories: true)
        try lua(binary: bin).write(to: pluginFile, atomically: true, encoding: .utf8)
        var initLua = (try? String(contentsOf: initFile, encoding: .utf8)) ?? ""
        if !initLua.contains(loadLine) {
            if !initLua.isEmpty && !initLua.hasSuffix("\n") { initLua += "\n" }
            initLua += loadLine + "\n"
            try initLua.write(to: initFile, atomically: true, encoding: .utf8)
        }
        reloadRex()
        print("""
        Added to Rex's command palette (cmd+shift+p):
          Terminal App: Open App in a Pane…
        Remove with: terminal-app rex uninstall
        """)
    }

    static func uninstall() throws {
        if var initLua = try? String(contentsOf: initFile, encoding: .utf8), initLua.contains(loadLine) {
            initLua = initLua.replacingOccurrences(of: loadLine + "\n", with: "").replacingOccurrences(of: loadLine, with: "")
            try initLua.write(to: initFile, atomically: true, encoding: .utf8)
        }
        try? FileManager.default.removeItem(at: pluginFile)
        reloadRex()
        print("Removed terminal-app from Rex.")
    }

    private static func reloadRex() {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        p.arguments = ["rex", "config", "reload"]
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        try? p.run()
        p.waitUntilExit()
    }

    /// App names for the picker: running apps first, then installed ones.
    static func listApps() {
        var seen = Set<String>()
        var names: [String] = []
        for app in NSWorkspace.shared.runningApplications where app.activationPolicy == .regular {
            if let n = app.localizedName, seen.insert(n).inserted { names.append(n) }
        }
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        var installed: [String] = []
        for dir in ["/Applications", "/Applications/Utilities", "/System/Applications", "/System/Applications/Utilities", "\(home)/Applications"] {
            for f in (try? FileManager.default.contentsOfDirectory(atPath: dir)) ?? [] where f.hasSuffix(".app") {
                let n = String(f.dropLast(4))
                if seen.insert(n).inserted { installed.append(n) }
            }
        }
        names += installed.sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
        print(names.joined(separator: "\n"))
    }

    private static func lua(binary: String) -> String {
        """
        -- terminal-app for Rex: run macOS apps in a pane, from the command palette.
        -- Written by `terminal-app rex install`, which rewrites it: put your own changes in init.lua.
        -- Remove with `terminal-app rex uninstall`.

        local TA = "\(binary)"
        local SHELL = "com.superlogical.terminal.shell"

        -- What rex.ui.pick or rex.ui.input returned, as a string; nil when cancelled.
        local function answer(r)
          if type(r) == "string" then return r end
          if type(r) ~= "table" or r.cancelled then return nil end
          if r.ids then return r.ids[1] end
          if r.text then return r.text end
          if r.id then return r.id end
          return r[1]
        end

        -- A new pane to the right of the focused one, running terminal-app; it closes when the app's pane ends.
        local function open_in_pane(ctx, args, label)
          local argv = { TA, "open" }
          for _, a in ipairs(args) do argv[#argv + 1] = a end
          return rex.call("session.new_split", {
            session_id = ctx.session_id, anchor_id = ctx.block_id,
            direction = "horizontal", side = "after", focus = true,
            layout = { block = { flavor = SHELL, label = label, options = {
              command = argv, exit = { on_completion = true },
            } } },
          })
        end

        local function apps()
          local r = rex.exec{ TA, "--list-apps" }
          local items = {}
          for name in (r.stdout or ""):gmatch("[^\\n]+") do items[#items + 1] = { id = name, title = name } end
          return items
        end

        rex.action{ name = "terminal_app_open", title = "Terminal App: Open App in a Pane…", run = function(ctx)
          local app = answer(rex.ui.pick{ title = "Open which app in a pane?", confirm = "Open", items = apps() })
          if app then open_in_pane(ctx, { app }, app) end
        end }


        """
    }
}
