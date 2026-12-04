import CGVirtualDisplayPrivate
import AppKit
import CoreImage
import ApplicationServices
import Foundation
import ScreenCaptureKit

// MARK: - Support

struct AppError: Error, CustomStringConvertible {
    let description: String
    init(_ d: String) { description = d }
}

private let logHandle: FileHandle? = {
    let url = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/terminal-app.log")
    if !FileManager.default.fileExists(atPath: url.path) { FileManager.default.createFile(atPath: url.path, contents: nil) }
    let h = try? FileHandle(forWritingTo: url)
    _ = try? h?.seekToEnd()
    return h
}()

let debugInput = ProcessInfo.processInfo.environment["TERMINAL_APP_DEBUG"] != nil

func log(_ message: String) {
    let line = "\(ISO8601DateFormatter().string(from: Date())) [\(getpid())] \(message)\n"
    logHandle?.write(Data(line.utf8))
}

struct Options {
    var app: String?
    var fps = 60
    var list = false
    var keepRunning = false   // don't quit an app this pane launched
    var window: String?       // pick the window whose title contains this
}

func parseOptions() -> Options {
    var o = Options()
    var args = Array(CommandLine.arguments.dropFirst())
    var rest: [String] = []
    while !args.isEmpty {
        let a = args.removeFirst()
        switch a {
        case "-h", "--help": usage(0)
        case "--list", "-l": o.list = true
        case "--keep-running": o.keepRunning = true
        case "--window":
            guard let v = args.first else { usage(2) }
            o.window = v; args.removeFirst()
        case "--fps":
            guard let v = args.first.flatMap(Int.init) else { usage(2) }
            o.fps = v; args.removeFirst()
        case "open" where rest.isEmpty: continue
        default: rest.append(a)
        }
    }
    if !rest.isEmpty { o.app = rest.joined(separator: " ") }
    return o
}

func usage(_ code: Int32) -> Never {
    let text = """
    usage: terminal-app [open] [options] <app name | bundle id | path.app>

    Runs a macOS app inside this terminal pane. The pane gets its own private
    (virtual) display sized to the pane; the app's window moves there, is drawn
    in the pane with kitty graphics, and gets the pane's mouse and keyboard.

      --list, -l       list apps with windows
      --window TITLE   show the app's window whose title contains TITLE
    terminal-app rex install     add "Open App in a Pane" to Rex's command palette
    terminal-app skill setup     teach agents (Claude Code, Codex…) to use terminal-app
    terminal-app update          install the latest release
    terminal-app --version

    For agents and scripts, on the app in a running pane:
    \(Agent.usage)
    terminal-app rex uninstall   remove them
      --fps N          frame rate cap (default 60)
      --keep-running   don't quit an app this pane launched when the pane closes

    In the pane: ctrl+q closes it, ctrl+esc gives the keyboard back to Rex. An app the
    pane launched is quit; an app that was already running goes back to the desktop.

    """
    FileHandle.standardError.write(Data(text.utf8))
    exit(code)
}

// MARK: - Session

final class Session {
    private let tty = TTY()
    private var target: WindowTarget
    private let opts: Options
    private let appName: String
    private let launchedByUs: Bool
    private var vd: VirtualDisplay
    private let capture = Capture()
    private let parser = InputParser()
    private let renderer: KittyRenderer
    private var pump: FramePump!
    private let inputQueue = DispatchQueue(label: "terminal-app.input")
    private var inputTap: InputTap?

    private var scDisplay: SCDisplay
    /// What ScreenCaptureKit listed when the display appeared (for the apps to leave out).
    private var shareable: SCShareableContent
    /// Rex's backing scale where the pane is: pane pixels per point.
    private var scale: CGFloat
    /// A new display is being made (the pane outgrew this one, or Rex moved to another scale).
    private var swapping = false
    /// A frame the window had at the last watchdog tick that isn't where it belongs.
    private var lastOddFrame: CGRect?
    private var goneTicks = 0
    private var lastRelayout = Date.distantPast
    /// When the pane last gave the app the keyboard.
    private var activatedAt = Date.distantPast
    /// Capture configuration waiting to be applied (only the newest one matters).
    private var pendingConfig: SCStreamConfiguration?
    private var configInFlight = false
    /// The window's close button in the pane was clicked.
    private var closedFromPane = false
    /// The app's windows when the pane started: the pane never takes one of those over.
    private lazy var windowsBefore = Set(WindowTarget.windowIDs(pid: target.pid)).subtracting([target.windowID])
    /// The pane's area on the private display, in global points. The picture is exactly this.
    private var contentRect = CGRect.zero
    /// Where the app's window belongs (inside contentRect).
    private var expectedFrame = CGRect.zero

    private var sources: [DispatchSourceProtocol] = []
    private var shuttingDown = false
    private var relayoutPending = false
    private var captureReady = false
    private var relayoutDeferred = false
    private var framesIn = 0
    private var lastStats = Date()
    /// Set by ctrl+esc: Rex has the keyboard, so its focus-in for this pane must not hand it back.
    private var released = false
    private var pendingFocus: DispatchWorkItem?
    /// When the tap last sent a press to the app (for click-to-pixels latency).
    private var pressAt: Date?

    init(target: WindowTarget, opts: Options, appName: String, launchedByUs: Bool, display: VirtualDisplay, scDisplay: SCDisplay,
         shareable: SCShareableContent) {
        self.shareable = shareable
        self.scDisplay = scDisplay
        self.target = target
        self.opts = opts
        self.appName = appName
        self.launchedByUs = launchedByUs
        vd = display
        scale = CGFloat(display.scale)
        renderer = KittyRenderer(tty: tty)
        pump = FramePump { [unowned self] pb in self.renderer.render(pb) }
    }

    private let t0 = Date()
    private func mark(_ s: String) { log(String(format: "t+%.0fms %@", Date().timeIntervalSince(t0) * 1000, s)) }

    func start() async throws {
        mark("start")
        guard tty.size().width > 0 else { throw AppError("the terminal doesn't report its size in pixels") }
        log("start app=\(appName) pid=\(target.pid) window=\(target.windowID) launched=\(launchedByUs)")

        tty.enterRaw()
        // Alternate screen, no cursor, mouse reports with pixel positions (any motion), focus reports.
        tty.write("\u{1b}[?1049h\u{1b}[?25l\u{1b}[2J\u{1b}[?1003h\u{1b}[?1006h\u{1b}[?1016h\u{1b}[?1004h")
        installSignals()
        SkyLight.setAppSwitcher(enabled: true)   // in case a pane that crashed left it off
        atexit { SkyLight.setAppSwitcher(enabled: true) }
        guard probeSharedMemory() else {
            throw AppError("this terminal doesn't take kitty graphics through shared memory (t=s); run it in Rex, Ghostty or kitty")
        }
        tty.write("\u{1b}[H \(appName)  ·  ctrl+esc: keyboard back to Rex  ·  ctrl+q: close")

        // Get the window off the desktop while the app is still hidden (if it is), then show
        // it there. If its window can't be reached while hidden, it's shown first.
        let offDesktop = CGPoint(x: vd.bounds.minX, y: vd.bounds.minY + 40)
        if target.ax != nil { target.setPosition(offDesktop) }
        NSRunningApplication(processIdentifier: target.pid)?.unhide()
        for _ in 0..<25 where target.ax == nil {
            usleep(20_000)
            target.refreshAX()
        }
        guard target.ax != nil else { throw AppError("\(appName)'s window can't be controlled through Accessibility") }
        mark("window moved to display")
        let size = tty.size()
        placeWindow()
        mark("window placed")


        capture.onFrame = { [weak self] pb in
            guard let self else { return }
            if framesIn == 0 { mark("first frame") }
            framesIn += 1
            if let t = pressAt {
                pressAt = nil
                if debugInput { log(String(format: "press -> next frame %.0fms", Date().timeIntervalSince(t) * 1000)) }
            }
            pump.submit(pb)
        }
        capture.onStop = { [weak self] err in
            log("capture stopped: \(err)")
            DispatchQueue.main.async { self?.shutdown(message: "capture stopped: \(err.localizedDescription)") }
        }
        pump.queue.sync { renderer.reset(cellWidth: size.cellWidth, cellHeight: size.cellHeight, paneWidth: size.width, paneHeight: size.height) }
        // Only the app's windows on the pane's display.
        let filter = captureFilter(scDisplay)
        try await capture.start(filter: filter, config: captureConfig())
        mark("capture started")
        await MainActor.run {
            captureReady = true
            if relayoutDeferred || tty.size() != size { relayout() }
        }
        _ = windowsBefore
        Agent.register(.init(pid: getpid(), appPID: target.pid, app: appName, windowID: target.windowID,
                             block: ProcessInfo.processInfo.environment["REX_BLOCK"]))
        startInput()
        startWatchdog()

        let tap = InputTap(targetPID: target.pid, targetWindow: target.windowID,
                           onClose: { [weak self] in self?.shutdown(message: nil) },
                           onRelease: { [weak self] in
                               self?.released = true
                               self?.updateAppSwitcher(force: true)
                               Focus.activateRex()
                           },
                           onPress: { [weak self] in
                               self?.pressAt = Date()
                               self?.released = false
                               self?.updateAppSwitcher(force: false)   // the app has the keyboard now
                               self?.activatedAt = Date()
                           })
        tap.setLayout(layoutForTap())
        // Rex's own shortcuts (its leader key, the command palette) keep working while the app
        // has the keyboard.
        DispatchQueue.global().async { [weak tap] in
            let chords = Self.rexShortcutChords()
            DispatchQueue.main.async { tap?.rexChords = chords }
            if debugInput { log("Rex shortcuts that go to Rex: \(chords.map { "\($0.flags):\($0.key)" })") }
        }
        tap.onCloseButton = { [weak self] in
            self?.closedFromPane = true
            self?.target.close()
        }
        inputTap = tap
        tap.start()
        // If this pane has focus (it just started us), hand the keyboard to the app, but only
        // once the pane's position is known: Rex stops reporting the mouse while inactive,
        // and the first click would otherwise go to Rex.
        tap.onCalibrated = { [weak self] in DispatchQueue.global().async { self?.activateIfPaneFocused() } }
    }

    // MARK: Focus

    /// The first chord of each of Rex's key bindings (`rex keymap`), plus the command palette.
    private static func rexShortcutChords() -> Set<InputTap.Chord> {
        var chords: Set<InputTap.Chord> = InputTap.chord("cmd+shift+p").map { [$0] } ?? []
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        p.arguments = ["rex", "keymap", "--json"]
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return chords }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        let bindings = ((try? JSONSerialization.jsonObject(with: data)) as? [String: Any])?["bindings"] as? [[String: Any]] ?? []
        for b in bindings where b["mode"] == nil {
            if let first = (b["keys"] as? [String])?.first, let c = InputTap.chord(first) { chords.insert(c) }
        }
        return chords
    }

    /// Called on focus-in. Rex can send a focus-in right before a focus-out when the user
    /// clicks another pane, so wait a moment before taking focus.
    private func scheduleActivation() {
        pendingFocus?.cancel()
        let item = DispatchWorkItem { [weak self] in
            DispatchQueue.global().async { self?.activateIfPaneFocused() }
        }
        pendingFocus = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15, execute: item)
    }

    private func activateIfPaneFocused() {
        guard let rex = RexLocator.rexWindow(), Focus.focusedPID() == rex.pid else {
            if debugInput { log("focus-in ignored: Rex isn't the active app") }
            return
        }
        DispatchQueue.main.async {
            guard !self.shuttingDown else { return }
            self.activatedAt = Date()
            SkyLight.setFront(pid: self.target.pid, windowID: self.target.windowID)
            self.updateAppSwitcher(force: false)
        }
    }

    /// Asks the terminal whether it takes kitty images through shared memory (t=s).
    /// Runs before the input thread starts, so the reply is read here.
    private func probeSharedMemory() -> Bool {
        let name = "/tapp\(getpid())_probe"
        guard let p = tapp_shm_create(name, 4) else { return false }
        memset(p, 0xff, 4)
        tapp_shm_unmap(p, 4)
        defer { shm_unlink(name) } // in case the terminal didn't take it
        tty.write("\u{1b}_Gi=31337,s=1,v=1,a=q,t=s,f=32;\(Data(name.utf8).base64EncodedString())\u{1b}\\")
        var reply = [UInt8]()
        let deadline = Date().addingTimeInterval(0.4)
        var buf = [UInt8](repeating: 0, count: 512)
        while Date() < deadline {
            var pfd = pollfd(fd: STDIN_FILENO, events: Int16(POLLIN), revents: 0)
            guard poll(&pfd, 1, 50) > 0 else { continue }
            let n = read(STDIN_FILENO, &buf, buf.count)
            guard n > 0 else { break }
            reply += buf[0..<n]
            let s = String(decoding: reply, as: UTF8.self)
            if s.contains("i=31337") && s.contains("\u{1b}\\") { return s.contains("i=31337;OK") }
        }
        return false
    }

    // MARK: Layout

    /// The pane's size in points, at Rex's scale.
    private func paneSize() -> CGSize {
        let size = tty.size()
        return CGSize(width: (CGFloat(size.width) / scale).rounded(.down), height: (CGFloat(size.height) / scale).rounded(.down))
    }

    /// The pane is the window: the window fills the pane's area at the top-left of the
    /// private display (fixed-size windows are centred in it) and that area is the picture.
    private func placeWindow() {
        var pane = paneSize()
        let b = vd.bounds, mb = vd.menuBarHeight
        contentRect = CGRect(x: b.minX, y: b.minY + mb, width: min(pane.width, b.width), height: min(pane.height, b.height - mb))
        pane = contentRect.size
        var f = target.frame(fresh: true)
        if abs(f.width - pane.width) > 1 || abs(f.height - pane.height) > 1 {
            target.setSize(pane)
            // Most apps resize while the call is answered; one that doesn't is fixed-size (or
            // slow: the watchdog catches up).
            f = target.waitForFrame(timeout: 0.04) { abs($0.width - pane.width) < 2 && abs($0.height - pane.height) < 2 }
        }
        let origin = origin(for: f.size)
        if abs(f.minX - origin.x) > 1 || abs(f.minY - origin.y) > 1 {
            target.setPosition(origin)
            f = target.waitForFrame(timeout: 0.04) { abs($0.minX - origin.x) < 2 && abs($0.minY - origin.y) < 2 }
        }
        // Where it belongs, for the size it ended up with (a window still animating in can
        // grow after this); the watchdog puts it there.
        expectedFrame = CGRect(origin: self.origin(for: f.size), size: f.size)
        log("layout scale=\(scale) pane=\(pane) content=\(contentRect) window=\(f)")
        log("geometry window=\(Int(expectedFrame.minX)),\(Int(expectedFrame.minY)) content=\(Int(contentRect.minX)),\(Int(contentRect.minY)) picture=0,0")
    }

    /// Top-left of the pane, or centred in it for a window that's smaller.
    private func origin(for size: CGSize) -> CGPoint {
        CGPoint(x: contentRect.minX + max(0, (contentRect.width - size.width) / 2).rounded(.down),
                y: contentRect.minY + max(0, (contentRect.height - size.height) / 2).rounded(.down))
    }

    private func layoutForTap() -> InputTap.Layout {
        // The close button where the window will be (it may still be on its way there).
        let f = target.frame(fresh: true), close = target.closeButtonFrame()
        return InputTap.Layout(content: contentRect, window: expectedFrame, titleBand: target.titleBandHeight(),
                               closeButton: close.isNull ? close : close.offsetBy(dx: expectedFrame.minX - f.minX, dy: expectedFrame.minY - f.minY))
    }

    /// The private display without other apps' windows (wallpaper, desktop, Stage Manager
    /// overlays): only the app shows, on the terminal's background. (Not
    /// "only the app's windows": macOS then marks them as shared and shows a sharing badge in
    /// place of their traffic lights.)
    private func captureFilter(_ display: SCDisplay) -> SCContentFilter {
        // Only what other apps have on this display: its wallpaper, desktop and overlays.
        let others = shareable.windows.filter {
            $0.isOnScreen && $0.owningApplication?.processID != target.pid && display.frame.contains(CGPoint(x: $0.frame.midX, y: $0.frame.midY))
        }
        if debugInput { log("leaving out \(others.map { "\($0.owningApplication?.applicationName ?? "-"):\($0.title ?? "")" })") }
        return SCContentFilter(display: display, excludingWindows: others)
    }

    private func captureConfig() -> SCStreamConfiguration {
        Capture.config(width: Int(contentRect.width * scale), height: Int(contentRect.height * scale), fps: opts.fps,
                       sourceRect: contentRect.offsetBy(dx: -vd.bounds.minX, dy: -vd.bounds.minY))
    }

    private func relayout() {
        guard !shuttingDown else { return }
        guard captureReady, !swapping else { relayoutDeferred = true; return }
        // Rex on a display of another scale, or a pane larger than the display: a new display.
        let newScale = RexLocator.scale().map { CGFloat($0) } ?? scale
        if newScale != scale { scale = newScale; inputTap?.invalidate() }
        let pane = paneSize(), b = vd.bounds
        if Int(scale) != vd.scale || pane.width > b.width || pane.height + vd.menuBarHeight > b.height {
            swapDisplay(); return
        }
        let oldSize = contentRect.size
        let t = Date()
        placeWindow()
        if debugInput { log(String(format: "relayout %.0fms", Date().timeIntervalSince(t) * 1000)) }
        let size = tty.size()
        pump.queue.async {
            self.renderer.reset(cellWidth: size.cellWidth, cellHeight: size.cellHeight, paneWidth: size.width, paneHeight: size.height)
            if let last = self.pump.last { self.renderer.render(last) }
        }
        inputTap?.setLayout(layoutForTap())
        // A different pane size means the pane may have moved inside Rex: learn it again.
        if oldSize != contentRect.size { inputTap?.invalidate() }
        // Only the configuration changes; updating the filter can be refused by TCC.
        updateCapture(captureConfig())
    }

    /// Applies capture configurations one at a time, skipping any that a newer one replaced.
    private func updateCapture(_ config: SCStreamConfiguration) {
        pendingConfig = config
        guard !configInFlight else { return }
        configInFlight = true
        Task {
            while let next = await MainActor.run(body: { () -> SCStreamConfiguration? in
                let c = pendingConfig; pendingConfig = nil
                if c == nil { configInFlight = false }
                return c
            }) {
                await capture.update(filter: nil, config: next)
            }
        }
    }

    /// Moves the app to a new display that fits the pane. The pane keeps showing the last
    /// frame meanwhile; the window is never on a real display.
    private func swapDisplay() {
        swapping = true
        let t = Date()
        // As large as Rex's window: the pane can't outgrow it, so this is the last swap.
        let rex = RexLocator.rexWindow()?.frame.size ?? .zero
        let size = CGSize(width: max(paneSize().width, rex.width), height: max(paneSize().height, rex.height) + 40), scale = Int(scale)
        Task {
            guard let (nvd, nsc, content) = await VirtualDisplay.make(name: "Rex pane · \(appName)", size: size, scale: scale) else {
                log("couldn't make a larger display; the pane shows a crop")
                await MainActor.run { swapping = false; relayoutDeferred = false; placeAndUpdate() }
                return
            }
            await capture.stop()
            await MainActor.run {
                // Onto the new display, then let the old one go: the arrangement shifts, so
                // the new display is put back in the corner before the window is placed.
                target.setPosition(CGPoint(x: nvd.bounds.minX, y: nvd.bounds.minY + 40))
                let oldID = vd.id
                vd = nvd; scDisplay = nsc
                for _ in 0..<50 where CGDisplayBounds(oldID).width > 0 { usleep(10_000) }
                vd.moveOutOfTheWay()
                placeWindow()
                inputTap?.setLayout(layoutForTap())
            }
            do {
                shareable = content
                try await capture.start(filter: captureFilter(nsc), config: captureConfig())
            } catch {
                await MainActor.run { shutdown(message: "capture failed on the new display: \(error.localizedDescription)") }
                return
            }
            log(String(format: "display swapped in %.0fms", Date().timeIntervalSince(t) * 1000))
            await MainActor.run {
                swapping = false
                let size = tty.size()
                pump.queue.async { self.renderer.reset(cellWidth: size.cellWidth, cellHeight: size.cellHeight, paneWidth: size.width, paneHeight: size.height) }
                if relayoutDeferred { relayoutDeferred = false; relayout() }
            }
        }
    }

    /// Crop-only relayout (when no new display can be had).
    private func placeAndUpdate() {
        placeWindow()
        inputTap?.setLayout(layoutForTap())
        updateCapture(captureConfig())
    }

    // MARK: Input

    private func startInput() {
        let t = Thread { [unowned self] in
            var buf = [UInt8](repeating: 0, count: 8192)
            while true {
                let n = read(STDIN_FILENO, &buf, buf.count)
                if n < 0, errno == EINTR { continue }
                if n <= 0 { DispatchQueue.main.async { self.shutdown(message: nil) }; return }
                let events = self.parser.feed(buf[0..<n])
                self.inputQueue.async { self.handle(events) }
            }
        }
        t.start()
    }

    private func handle(_ events: [InputEvent]) {
        for ev in events {
            switch ev {
            case .quit:
                DispatchQueue.main.async { self.shutdown(message: nil) }
                return
            case let .focus(on):
                if debugInput { log("pane focus \(on)") }
                guard on else {
                    released = false
                    DispatchQueue.main.async {
                        self.pendingFocus?.cancel(); self.pendingFocus = nil
                        // Rex moved to another pane (`rex focus`, the command center): the keyboard
                        // goes with it, not to the app in this one. But activating the app makes
                        // Rex's window lose focus, and Rex reports that as focus-out too: those
                        // (right after we activated the app) are ours, not a move.
                        if Focus.focusedPID() == self.target.pid, Date().timeIntervalSince(self.activatedAt) > 0.5 {
                            self.updateAppSwitcher(force: true)
                            Focus.activateRex()
                        }
                    }
                    continue
                }
                if !released { DispatchQueue.main.async { self.scheduleActivation() } }
            case let .mouse(cb, x, y, pressed):
                // Rex reports the mouse over the pane only while it's active (hover, and presses
                // that reached it because the pane's position wasn't known yet): learn where the pane is.
                guard let tap = inputTap, x >= 0, y >= 0, cb & 64 == 0,
                      let cursor = CGEvent(source: nil)?.location else { continue }
                let isPress = cb & 32 == 0 && pressed
                if isPress || !tap.isCalibrated || cb & 3 == 3 {
                    tap.calibrate(panePoint: CGPoint(x: CGFloat(x) / scale, y: CGFloat(y) / scale), cursor: cursor, exact: isPress)
                }
            }
        }
    }

    // MARK: Lifecycle

    private func installSignals() {
        for sig in [SIGINT, SIGTERM, SIGHUP] {
            signal(sig, SIG_IGN)
            let s = DispatchSource.makeSignalSource(signal: sig, queue: .main)
            s.setEventHandler { [unowned self] in self.shutdown(message: nil) }
            s.resume()
            sources.append(s)
        }
        // `terminal-app screenshot`: the current frame, cropped to the window, as a PNG.
        signal(SIGUSR1, SIG_IGN)
        let shot = DispatchSource.makeSignalSource(signal: SIGUSR1, queue: .main)
        shot.setEventHandler { [unowned self] in self.writeScreenshot() }
        shot.resume()
        sources.append(shot)
        signal(SIGWINCH, SIG_IGN)
        let w = DispatchSource.makeSignalSource(signal: SIGWINCH, queue: .main)
        w.setEventHandler { [unowned self] in
            if debugInput { log("SIGWINCH \(self.tty.size().width)x\(self.tty.size().height)") }
            self.scheduleRelayout()
        }
        w.resume()
        sources.append(w)
        // Displays added, removed or moved (ours included): the private display may have moved.
        CGDisplayRegisterReconfigurationCallback({ _, flags, ctx in
            guard !flags.contains(.beginConfigurationFlag), let ctx else { return }
            let s = Unmanaged<Session>.fromOpaque(ctx).takeUnretainedValue()
            DispatchQueue.main.async { s.scheduleRelayout() }
        }, Unmanaged.passUnretained(self).toOpaque())
    }

    /// Follows a pane being resized at the display's frame rate: right away, then at most
    /// once per frame, always ending on the latest size.
    private func writeScreenshot() {
        let req = Agent.screenshotRequest(getpid())
        guard let path = try? String(contentsOf: req, encoding: .utf8) else { return }
        // The window's part of the picture, in the frame's pixels.
        let content = contentRect, win = expectedFrame
        pump.queue.async {
            defer { try? FileManager.default.removeItem(at: req) }
            guard let pb = self.pump.last else { return }
            let image = CIImage(cvPixelBuffer: pb)
            let k = image.extent.width / max(content.width, 1)
            var r = CGRect(x: (win.minX - content.minX) * k, y: 0, width: win.width * k, height: win.height * k)
            r.origin.y = image.extent.height - (win.minY - content.minY) * k - r.height   // Core Image's y is up
            r = r.intersection(image.extent)
            guard !r.isEmpty, let cg = CIContext().createCGImage(image, from: r),
                  let dest = CGImageDestinationCreateWithURL(URL(fileURLWithPath: path) as CFURL, "public.png" as CFString, 1, nil) else { return }
            CGImageDestinationAddImage(dest, cg, nil)
            CGImageDestinationFinalize(dest)
        }
    }

    private func scheduleRelayout() {
        guard !relayoutPending else { return }
        let wait = max(0, lastRelayout.addingTimeInterval(1.0 / 60).timeIntervalSinceNow)
        relayoutPending = true
        DispatchQueue.main.asyncAfter(deadline: .now() + wait) {
            self.relayoutPending = false
            self.lastRelayout = Date()
            self.relayout()
        }
    }

    /// No app switcher (cmd+tab) while the pane's app has the keyboard: only that app runs
    /// in the pane. The switcher is a system hot key, handled before any event tap, so it's
    /// turned off and back on as the keyboard comes and goes.
    private var switcherOff = false
    /// `force`: the switcher's state to set now (else: off while the app has the keyboard).
    private func updateAppSwitcher(force enabled: Bool? = nil) {
        let off = enabled.map { !$0 } ?? (Focus.focusedPID() == target.pid)
        guard off != switcherOff else { return }
        switcherOff = off
        if ProcessInfo.processInfo.environment["TA_NO_SWITCHER"] != nil { return }
        SkyLight.setAppSwitcher(enabled: !off)
    }

    private func startWatchdog() {
        let t = DispatchSource.makeTimerSource(queue: .main)
        t.schedule(deadline: .now() + 0.25, repeating: 0.25)
        t.setEventHandler { [unowned self] in
            let state = target.state()
            // Its window closed but it has another (a document chosen in its Open panel, say):
            // the pane shows that one.
            if state == .gone, let next = WindowTarget.frontWindow(pid: target.pid, excluding: windowsBefore.union([target.windowID]), on: vd.bounds) {
                log("window \(target.windowID) closed: showing window \(next.windowID)")
                next.openedForPane = true
                target = next
                Agent.register(.init(pid: getpid(), appPID: next.pid, app: appName, windowID: next.windowID,
                                     block: ProcessInfo.processInfo.environment["REX_BLOCK"]))
                goneTicks = 0
                inputTap?.setTargetWindow(next.windowID)
                relayout()
                return
            }
            // Gone for a second (a window briefly leaves the list going in and out of full screen).
            goneTicks = state == .gone ? goneTicks + 1 : 0
            if goneTicks >= 4 || NSRunningApplication(processIdentifier: target.pid)?.isTerminated != false {
                shutdown(message: "\(appName) closed its window"); return
            }
            if state == .gone { return }
            if Date().timeIntervalSince(lastStats) > 5 {
                lastStats = Date()
                log(String(format: "stats in=%d drawn=%d bytes=%d render=%.2fms/frame", framesIn, renderer.framesDrawn, renderer.bytesSent,
                           renderer.renderTime * 1000 / Double(max(renderer.framesSeen, 1))))
            }
            updateAppSwitcher()
            guard captureReady, !swapping else { return }
            // The pane is the window: it isn't hidden, minimized, full screen, moved or resized.
            switch state {
            case .minimized: target.unminimize(); log("window minimized: restoring it"); return
            case .hidden: NSRunningApplication(processIdentifier: target.pid)?.unhide(); log("app hidden: showing it"); return
            case .fullScreen: target.leaveFullScreen(); log("window went full screen: leaving"); return
            case .shelved:
                // Bringing the app forward puts the window back on stage; then the keyboard goes
                // back where it was.
                log("window shelved by Stage Manager: bringing it back")
                let rexHadFocus = RexLocator.rexWindow().map { Focus.focusedPID() == $0.pid } ?? false
                SkyLight.setFront(pid: target.pid, windowID: target.windowID)
                if rexHadFocus { DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { Focus.activateRex() } }
                return
            case .gone, .normal: break
            }
            let f = target.frame(fresh: true)
            guard f.width > 0, f != expectedFrame else { lastOddFrame = nil; return }
            // Only once it holds still: animations (minimizing, full screen) aren't moves.
            guard f == lastOddFrame else { lastOddFrame = f; return }
            lastOddFrame = nil
            if debugInput { log("window frame \(expectedFrame) -> \(f), putting it back") }
            if abs(f.width - expectedFrame.width) > 1 || abs(f.height - expectedFrame.height) > 1 {
                relayout()
            } else {
                target.setPosition(expectedFrame.origin)
            }
        }
        t.resume()
        sources.append(t)
    }

    func shutdown(message: String?) {
        guard !shuttingDown else { return }
        shuttingDown = true
        updateAppSwitcher(force: true)
        Agent.unregister()
        let focused = Focus.focusedPID()
        // The user was in the pane (or Rex): the keyboard goes back to Rex. (An app whose last
        // window just closed can report no focused app at all.)
        let rexOrApp = closedFromPane || focused == nil || focused == target.pid || focused == RexLocator.rexWindow()?.pid
        if launchedByUs && !opts.keepRunning {
            NSRunningApplication(processIdentifier: target.pid)?.terminate()
        } else if target.openedForPane {
            target.close()
        } else {
            target.restoreFrame(avoiding: vd.bounds)
        }
        // Keyboard back to Rex once the window is out of the way, so Stage Manager keeps Rex on stage.
        if rexOrApp { Focus.activateRex() }
        tty.write("\u{1b}[?1004l\u{1b}[?1016l\u{1b}[?1006l\u{1b}[?1003l\u{1b}_Ga=d,d=A,q=2\u{1b}\\\u{1b}[?25h\u{1b}[?1049l")
        tty.restore()
        log("exit frames=\(renderer.framesDrawn) bytes=\(renderer.bytesSent) \(message ?? "")")
        if let message { FileHandle.standardError.write(Data("terminal-app: \(message)\n".utf8)) }
        let rexPID = RexLocator.rexWindow()?.pid
        Task {
            await capture.stop()
            // A closing window can make its app active again right after we gave Rex the keyboard.
            if rexOrApp {
                try? await Task.sleep(nanoseconds: 250_000_000)
                if Focus.focusedPID() != rexPID { Focus.activateRex() }
            }
            exit(0)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { exit(0) }
    }
}

// MARK: - Main

func listWindows() async throws {
    let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: false)
    var seen = Set<pid_t>()
    for w in content.windows where w.windowLayer == 0 && w.frame.width >= 120 && w.frame.height >= 80 {
        guard let app = w.owningApplication, !app.applicationName.isEmpty, seen.insert(app.processID).inserted else { continue }
        print("\(app.applicationName.padding(toLength: 28, withPad: " ", startingAt: 0)) \(app.bundleIdentifier)")
    }
}

// Internal: configure a private display from a fresh process (see VirtualDisplay).
if CommandLine.arguments.count == 6, CommandLine.arguments[1] == "--configure-display" {
    alarm(4) // never outlive a stuck configuration call
    let a = CommandLine.arguments.dropFirst(2).compactMap { Int($0) }
    exit(a.count == 4 && VirtualDisplay.configure(CGDirectDisplayID(a[0]), width: a[1], height: a[2], scale: a[3]) ? 0 : 1)
}

// `terminal-app rex install|uninstall`, `terminal-app --list-apps` (for the Rex plugin's picker).
if CommandLine.arguments.count >= 2 {
    let a = Array(CommandLine.arguments.dropFirst())
    do {
        switch a {
        case ["rex", "install"]: try RexPlugin.install(); exit(0)
        case ["rex", "uninstall"]: try RexPlugin.uninstall(); exit(0)
        case ["--list-apps"]: RexPlugin.listApps(); exit(0)
        case ["--version"], ["version"]: print("terminal-app \(terminalAppVersion)"); exit(0)
        case ["update"]:
            // Installed with Homebrew (bin/terminal-app links into its Cellar): brew upgrades it.
            if let me = Bundle.main.executableURL?.resolvingSymlinksInPath().path, me.contains("/Cellar/") {
                let brew = me.components(separatedBy: "/Cellar/")[0] + "/bin/brew"
                let p = Process()
                p.executableURL = URL(fileURLWithPath: brew)
                p.arguments = ["upgrade", "terminal-app"]
                try p.run(); p.waitUntilExit(); exit(p.terminationStatus)
            }
            // Replace this copy, wherever it was installed.
            let installer = ProcessInfo.processInfo.environment["TERMINAL_APP_INSTALLER_URL"]
                ?? "https://raw.githubusercontent.com/frkcn/terminal-app/main/scripts/install.sh"
            var env = ProcessInfo.processInfo.environment
            if env["TERMINAL_APP_INSTALL_DIR"] == nil, let me = Bundle.main.executableURL?.resolvingSymlinksInPath() {
                env["TERMINAL_APP_INSTALL_DIR"] = me.deletingLastPathComponent().path
            }
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/bin/sh")
            p.arguments = ["-c", "curl -fsSL \"$0\" | sh", installer]
            p.environment = env
            try p.run(); p.waitUntilExit(); exit(p.terminationStatus)
        case ["skill", "setup"]: try Skill.setup(); exit(0)
        case ["skill", "remove"]: Skill.remove(); exit(0)
        case ["skill", "status"]: Skill.status(); exit(0)
        case ["skill", "show"]: print(Skill.guide); exit(0)
        default: break
        }
    } catch {
        FileHandle.standardError.write(Data("terminal-app: \(error.localizedDescription)\n".utf8)); exit(1)
    }
}

// Agent commands (ls, screenshot, ui, press, tap, type, key, scroll): see Agent.swift.
if CommandLine.arguments.count >= 2 {
    let args = Array(CommandLine.arguments.dropFirst())
    let done = DispatchSemaphore(value: 0)
    var code: Int32? = nil
    Task.detached { code = await Agent.run(args); done.signal() }
    done.wait()
    if let code { exit(code) }
}

let options = parseOptions()
var session: Session?

Task {
    do {
        if options.list { try await listWindows(); exit(0) }
        guard let name = options.app else { usage(2) }
        guard isatty(STDOUT_FILENO) == 1, isatty(STDIN_FILENO) == 1 else { throw AppError("run this in a terminal pane") }
        guard AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary) else {
            throw AppError("allow Rex Server in System Settings > Privacy & Security > Accessibility, then run this again")
        }
        // Make the pane's display right away: it and its first appearance in ScreenCaptureKit
        // (0.5-2.5 s together) overlap the app launch and the window lookup.
        // Sized to the pane (plus a menu bar), at the scale of the screen Rex is on.
        let scale = RexLocator.scale() ?? 2, tsize = TTY().size()
        // Room to grow: as large as Rex's window (no pane is larger), but at most 1280 pt wide,
        // where a display starts to make startup slow. Resizing the pane within that is smooth.
        let rex = RexLocator.rexWindow()?.frame.size ?? .zero
        let paneSize = CGSize(width: max(CGFloat(tsize.width / scale), min(rex.width, 1280)),
                              height: max(CGFloat(tsize.height / scale), rex.height) + 40)
        let displayTask = Task.detached { await VirtualDisplay.make(name: "Rex pane · \(name)", size: paneSize, scale: scale) }
        let (app, launched) = try await resolveApp(name, launchHidden: true)
        let target: WindowTarget, display: (VirtualDisplay, SCDisplay, SCShareableContent)
        do {
            target = try await WindowTarget.find(pid: app.processIdentifier, title: options.window)
            guard let d = await displayTask.value else { throw AppError("couldn't create the pane's display") }
            display = d
        } catch {
            if launched && !options.keepRunning { app.terminate() }
            throw error
        }
        let s = Session(target: target, opts: options, appName: app.localizedName ?? name, launchedByUs: launched, display: display.0, scDisplay: display.1, shareable: display.2)
        session = s
        do { try await s.start() } catch {
            if launched && !options.keepRunning { app.terminate() }
            throw error
        }
    } catch {
        log("fatal: \(error)")
        FileHandle.standardError.write(Data("terminal-app: \(error)\n".utf8))
        exit(1)
    }
}
// The main run loop, not just the main queue: CoreGraphics delivers display changes
// (the private display's new mode) through it once this process talks to the WindowServer.
CFRunLoopRun()
