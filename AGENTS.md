# terminal-app: notes for agents

Runs a native macOS app inside a terminal pane (built for Rex, which is built on
libghostty; kitty and Ghostty work too). Swift only, no Electron. See README.md for what it
does and how; this file is about working on it.

## Build, run, test

```sh
swift build -c release                                   # binary: .build/release/terminal-app
.build/release/terminal-app open Calculator              # run it in a Rex pane
.build/release/terminal-app open TextEdit notes.txt      # a document, in the pane
TERMINAL_APP_DEBUG=1 .build/release/terminal-app open Calculator   # verbose log
tail -f ~/Library/Logs/terminal-app.log                  # all logging goes here (stdout is the picture)
./scripts/test.sh                                        # end-to-end test, from a Rex pane
./scripts/install.sh                                     # build (or download a release), install to ~/.local/bin, agent skill
terminal-app rex install / rex uninstall                 # the Rex command-palette commands (RexPlugin.swift)
```

`scripts/test.sh` splits a pane next to yours and drives it with the real mouse
(`scripts/testkit.swift`): Calculator clicks, zoom/unzoom (display swap), TextEdit select,
title bar lock, scroll. It takes the mouse for about a minute. Run it after any change to
input, layout, capture or the display. It needs Rex to be the active app while it calibrates
(it activates Rex itself).

Permissions: Screen Recording and Accessibility for **Rex Server** (programs in Rex panes
run as it).

## Layout

- `main.swift`: options, `Session` (start, layout, display swap, watchdog, shutdown), main.
- `VirtualDisplay.swift`: the pane's private display (`CGVirtualDisplay`, private API).
- `WindowTarget.swift`: one app window through Accessibility; finding/launching the app.
- `Capture.swift`: ScreenCaptureKit stream; `FramePump` keeps only the newest frame.
- `KittyRenderer.swift`: kitty graphics, tile diff, shared memory transport.
- `InputTap.swift`: event taps (clicks, drags, scroll, keys), pane calibration, `Focus`.
- `SkyLight.swift`: private SkyLight calls (activate an app with a window, event window location).
- `RexPlugin.swift`: `terminal-app rex install`: writes ~/.config/rex/terminal-app.lua (palette
  actions using `session.new_split`) and one `dofile` line in init.lua; `--list-apps` for its picker.
- `Agent.swift`: agent commands (ls, screenshot, ui, press, tap, type, key, scroll) on a running
  pane's app; panes register in ~/Library/Caches/terminal-app/panes/<pid>.json.
- `Skill.swift`: `terminal-app skill setup|remove|status|show`: a stub SKILL.md in ~/.agents/skills
  and Claude Code's skills dir that defers to `skill show` (the guide lives in the binary).
- `InputParser.swift`, `TTY.swift`: terminal input (mouse/focus reports), raw mode, sizes.
- `Sources/CGVirtualDisplayPrivate`: ObjC declarations of the private display API, shm helpers.

## Things that were learnt the hard way

- **Display modes:** once a process has read display modes (`CGDisplayCopyDisplayMode`,
  `NSScreen`), it never sees the modes of displays added later. So the display's mode is
  set by a fresh process of ours (`terminal-app --configure-display`), with a timeout.
  `CGDisplayPixelsWide` reports points for HiDPI modes: don't use it to tell 1x from 2x.
- **Display size:** a display wider than about 1280 pt makes moving the window onto it and
  starting capture 5–10x slower. The display is the pane's size; a pane that outgrows it
  gets a new display (`swapDisplay`). A second mode on the same display is often refused.
- **Capture filter:** capture the display *excluding* other apps' windows on it. Including
  "the app's windows" makes macOS mark them shared and draw a sharing badge over the
  traffic lights. Never update the stream's filter (TCC error -3801): restart the stream.
- **ScreenCaptureKit's window list can lag** for windows opened after the process asked
  once; use the window server's list (`CGWindowListCopyWindowInfo`) for new windows, but
  only trust windows Accessibility can reach (closed windows linger in both lists).
- **Stage Manager** lists a window in its strip at thumbnail size; use Accessibility's
  frame for real sizes. Its overlay windows (owner `WindowManager`) sit over windows.
- **Traffic lights** live in a separate small window; the close button ignores clicks
  without hover, so it's pressed through Accessibility.
- **Rex reports the mouse only while it's the active app**, and only over the pane; that's
  how the pane learns its place on screen (`InputTap.calibrate`). Hover samples count only
  when two in a row agree.
- **Main run loop:** `CFRunLoopRun()`, not `dispatchMain()`, so CoreGraphics display
  callbacks arrive.
- Only ever act on the exact window (by window id); never "the main window".
- **Rex's shortcuts while the app has the keyboard** go to the app unless passed on: the first
  chord of each `rex keymap --json` binding (and cmd+shift+p) hands the keyboard to Rex and is
  replayed (marked with `eventSourceUserData` so the tap lets it through).
- **Rex sends no focus events while it isn't the active app** (`rex focus` to another pane
  then goes unnoticed). A focus-out right after we activated the app is Rex's window losing
  focus, not a pane change: ignoring it avoids a focus ping-pong.
- **Driving an app without stealing focus**: events posted to a pid (`CGEvent.postToPid`) are
  ignored for clicks, and for keys unless the app is active. Accessibility works while the app
  is in the background: AXPress, AXFocused, kAXSelectedTextAttribute (typing at the cursor),
  menu items found by kAXMenuItemCmdChar, scroll bar AXValue. `ui` ids carry a `#` so they
  can't collide with labels (`press 2` once pressed child #2: the close button).
- **cmd+tab** is a system hot key, handled before any event tap: swallowing it in the tap
  does nothing. It's turned off with `SLSSetSymbolicHotKeyEnabled` (keys 1, 2) while the app
  has the keyboard, and must always be turned back on (exit, signals, `atexit`, startup).

## Rules when testing on a real Mac

- Never close, quit or rearrange the user's own windows or documents. Use scratch files
  (`.build/test-doc.txt`), close only those by name, and check the user isn't using the
  app under test (two panes on one app interfere).
- Never capture the full screen; capture the Rex window (`screencapture -l <id>`) cropped to
  the pane.
- Keep README.md in step with behaviour. Don't commit planning or research notes.
