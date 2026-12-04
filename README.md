# terminal-app

Run a native macOS app inside a terminal pane, as if the pane were its own little
machine. Swift, no Electron.

```sh
swift build -c release
.build/release/terminal-app open Calculator               # in a Rex pane
.build/release/terminal-app open --window notes.txt TextEdit
rex split --split=right -- "$PWD/.build/release/terminal-app" open "Sublime Text"
```

In the pane: the window's **red button** or **ctrl+q** closes it (see Closing below),
**ctrl+esc** gives the keyboard back to Rex. cmd+W and cmd+Q work as usual.

## How it works

1. **A private display per pane.** `CGVirtualDisplay` (private CoreGraphics API,
   `VirtualDisplay.swift`) makes an invisible display the size of the pane, at the
   scale of the screen Rex is on (Retina or not), at the far corner of the display
   arrangement. It exists only while the pane runs. Small is fast: a display wider than
   about 1280 pt makes moving the window onto it and starting capture 5–10× slower.
   - Its mode is set once, by a fresh process of ours (`--configure-display`): once a
     process has read display modes, it never sees the modes of displays added later.
   - A pane that grows past the display (zoom, a bigger split), or Rex moving to a screen
     of another scale, gets a new display: capture stops (the pane keeps the last
     frame), the window moves over, the old display goes, capture restarts. A pane that
     shrinks is a crop.
2. **The pane is the window.** The window fills the pane (fixed-size windows like
   Calculator keep their size, centred). A watchdog (4 Hz) keeps it that way: a window
   moved, resized, minimized, hidden, put in full screen or in Stage Manager's strip
   (by a menu or the app itself) is put back. Frames are only acted on once they hold
   still, so animations aren't mistaken for moves.
3. **Pixels.** ScreenCaptureKit captures the pane's area of that display, without what
   other apps have there (its wallpaper, desktop, menu bar): only the app shows, with its
   sheets, menus and popovers, on the terminal's own background. In sRGB, scaled on the
   GPU to the pane's pixel size. (Capturing "only the app's windows" would make macOS mark
   them as shared and show a sharing badge in place of their traffic lights.)
4. **Drawing.** kitty graphics, cell-aligned tiles, only changed tiles re-sent, through
   POSIX shared memory (`t=s`, which Rex/libghostty and kitty support): one vImage channel
   swap into a shared segment per tile, no compression, no base64; the terminal maps
   and unlinks it. Frames are wrapped in synchronized output (`?2026`).
5. **Mouse.** A session event tap rewrites a press over the pane (where Rex's window is on
   top) to the matching point on the private display, before routing: the app gets the
   real event (first click counts; the app is brought forward in the same callback),
   Rex never sees it, and the cursor doesn't move. Drags are rewritten after routing
   (annotated session tap), so they're live and the cursor stays under your hand.
   Scroll over the pane goes to the app too.
   - Presses on the title bar, the window edges, the minimize/zoom buttons, the empty
     pane around a small window, or the wallpaper only focus the app.
   - The pane's place on screen is learnt from Rex's mouse reports (SGR pixel mode,
     `?1003`/`?1016`) paired with the cursor position, relative to Rex's window, so
     moving the Rex window doesn't break it. It's re-learnt when the pane changes size.
6. **Keyboard.** When the pane gets focus (click, or Rex's focus report `?1004`), the app
   becomes the active app, so the real keyboard goes straight to it: shortcuts, input
   methods, dead keys. While it's active the tap takes
   **ctrl+q**, **ctrl+esc**, and drops cmd+M, cmd+H and ctrl+cmd+F (the pane is the window).
7. **Launching.** An app the pane launches starts hidden; its window is moved to the
   pane's display before it's shown, so it never appears on the desktop. The display is
   made in parallel with the launch: first frame ~0.3 s after the window exists. Only the
   requested window is ever touched (matched by window id through Accessibility).
8. **No window yet.** If the app is running with no window open, the pane asks it for one:
   first the way clicking its Dock icon does (TextEdit shows its Open panel), then with
   File > New (cmd+N), both without activating it. If the pane's window closes and the app
   has opened another since the pane started (a document picked in that Open panel), the
   pane shows that one.
9. **Closing.** The window's red button closes it and ends the pane; so does ctrl+q.
   - An app the pane launched is quit (`--keep-running` keeps it).
   - A window the pane asked the app for (or that it opened while the pane ran) is closed,
     as with its red button: unsaved documents still ask to save.
   - A window that already existed goes back where it was, at its real size.
   Rex gets the keyboard back and stays on stage.

## Permissions

Programs in Rex panes use **Rex Server**'s permissions: Screen Recording and
Accessibility (System Settings > Privacy & Security).

## Limits

- One window per pane: a second window the app opens (cmd+N) shows up on the pane's
  display, over the first, but the pane keeps managing the first.
- Untested: Rex on a Retina screen end to end, and Rex moving between screens of different
  scales (the display swap path is tested for growing panes). The scale is taken from
  Rex's largest window.
- While the app is active, Rex's own shortcuts don't reach Rex (ctrl+esc first).
- No hover (tooltips, hover highlights) and no cursor shapes: the cursor stays over Rex.
- Growing the pane takes ~1.5 s (a new display), with the last frame shown meanwhile.
- The private display shows in System Settings > Displays while a pane is open.
- Another ScreenCaptureKit client in the same login session can interrupt the stream.

## Testing

```sh
./scripts/test.sh            # in a Rex pane; VERBOSE=1 for geometry
```

Opens a pane next to yours and drives it with real mouse input: Calculator (7 + 2 = 9,
click latency), zooming the pane (new display) and unzooming, then TextEdit (drag-select,
title bar stays put, scrolling). Don't touch the mouse while it runs (about a minute).

## Debugging

```sh
TERMINAL_APP_DEBUG=1 terminal-app open Calculator   # logs presses, latency, layout
tail -f ~/Library/Logs/terminal-app.log
```
