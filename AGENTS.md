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

## Rules when testing on a real Mac

- Never close, quit or rearrange the user's own windows or documents. Use scratch files
  (`.build/test-doc.txt`), close only those by name, and check the user isn't using the
  app under test (two panes on one app interfere).
- Never capture the full screen; capture the Rex window (`screencapture -l <id>`) cropped to
  the pane.
- Keep README.md in step with behaviour. Don't commit planning or research notes.
