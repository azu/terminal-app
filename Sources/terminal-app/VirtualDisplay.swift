import AppKit
import CGVirtualDisplayPrivate
import ScreenCaptureKit

/// An invisible display owned by this process: the pane's private screen. It disappears
/// when the object is released or the process exits.
///
/// Its mode is set once: macOS often refuses a second mode on a virtual display. A pane
/// that outgrows it gets a new one (see `Session.swapDisplay`); a smaller pane is a crop.
/// It is only as large as needed: a large display makes moving the window onto it and
/// starting capture several times slower.
final class VirtualDisplay {
    private let display: CGVirtualDisplay
    let scale: Int
    var id: CGDirectDisplayID { display.displayID }
    var bounds: CGRect { CGDisplayBounds(id) }

    /// `size` in points; `scale` 2 for a HiDPI (Retina) display, which macOS only offers from 800×600 up.
    private init?(name: String, size: CGSize, scale: Int) {
        let mw = Int(min(max(size.width.rounded(.up), scale == 2 ? 800 : 320), 3840))
        let mh = Int(min(max(size.height.rounded(.up), scale == 2 ? 600 : 240), 2160))
        self.scale = scale
        let desc = CGVirtualDisplayDescriptor()
        desc.queue = DispatchQueue(label: "terminal-app.virtual-display")
        desc.name = name
        desc.maxPixelsWide = 7680
        desc.maxPixelsHigh = 4320
        desc.sizeInMillimeters = CGSize(width: 600, height: 340)
        desc.productID = 0x7465
        desc.vendorID = 0x3758
        desc.serialNum = UInt32(truncatingIfNeeded: Int(getpid()) << 8 | Int(Self.serial.next()))
        desc.terminationHandler = { _, _ in log("virtual display terminated") }
        guard let d = CGVirtualDisplay(descriptor: desc) else { return nil }
        display = d

        let settings = CGVirtualDisplaySettings()
        settings.hiDPI = scale == 2 ? 1 : 0
        settings.modes = [CGVirtualDisplayMode(width: UInt32(mw), height: UInt32(mh), refreshRate: 60)]
        guard d.apply(settings) else { log("applySettings failed \(mw)x\(mh)"); return nil }
        // The display comes up after a moment; then switch it to the mode's HiDPI variant and
        // put it out of the way, in one configuration change. This is done by a fresh process
        // of ours (`--configure-display`): once a process has read display modes, it never
        // sees the modes of displays added later (a stale cache), and the pane may need a new
        // display later.
        let deadline = Date().addingTimeInterval(4)
        while CGDisplayBounds(id).width == 0, Date() < deadline { usleep(10_000) }
        let p = Process()
        p.executableURL = Bundle.main.executableURL
        p.arguments = ["--configure-display", "\(id)", "\(mw)", "\(mh)", "\(scale)"]
        do { try p.run() } catch { log("can't run \(p.executableURL?.path ?? "-"): \(error)"); return nil }
        // It never takes this long; a display configuration that hangs mustn't hang us.
        let done = DispatchSemaphore(value: 0)
        p.terminationHandler = { _ in done.signal() }
        if done.wait(timeout: .now() + 5) == .timedOut {
            kill(p.processIdentifier, SIGKILL)
            log("display \(id): configuring timed out")
            return nil
        }
        guard p.terminationStatus == 0 else {
            log("display \(id): no \(mw)x\(mh)@\(scale)x mode; bounds \(CGDisplayBounds(id))")
            return nil
        }
        log("display \(id) \(mw)x\(mh)@\(scale)x")
    }

    private static let serial = Serial()
    private final class Serial: @unchecked Sendable {
        private var n: UInt8 = 0
        private let lock = NSLock()
        func next() -> UInt8 { lock.withLock { n &+= 1; return n } }
    }

    /// A display of at least `size` points, once ScreenCaptureKit can see it.
    /// Switches display `id` to its `width`×`height` mode at `scale` and moves it to the far
    /// corner of the arrangement, in one configuration change; retries until the mode is
    /// in effect (the HiDPI variant shows up after a moment, and early switches can be lost).
    static func configure(_ id: CGDirectDisplayID, width w: Int, height h: Int, scale: Int) -> Bool {
        let opts = [kCGDisplayShowDuplicateLowResolutionModes: kCFBooleanTrue] as CFDictionary
        let deadline = Date().addingTimeInterval(3)
        repeat {
            if let cur = CGDisplayCopyDisplayMode(id), cur.width == w, cur.pixelWidth == w * scale {
                // In effect (a 1x display starts in it): make sure it's in the corner too.
                var config: CGDisplayConfigRef?
                guard CGBeginDisplayConfiguration(&config) == .success else { return true }
                let o = corner(excluding: id)
                CGConfigureDisplayOrigin(config, id, Int32(o.x), Int32(o.y))
                CGCompleteDisplayConfiguration(config, .forSession)
                return true
            }
            let modes = (CGDisplayCopyAllDisplayModes(id, opts) as? [CGDisplayMode]) ?? []
            if let m = modes.first(where: { $0.width == w && $0.height == h && $0.pixelWidth == w * scale && $0.isUsableForDesktopGUI() }) {
                var config: CGDisplayConfigRef?
                if CGBeginDisplayConfiguration(&config) == .success {
                    CGConfigureDisplayWithDisplayMode(config, id, m, nil)
                    let o = corner(excluding: id)
                    CGConfigureDisplayOrigin(config, id, Int32(o.x), Int32(o.y))
                    CGCompleteDisplayConfiguration(config, .forSession)
                }
            }
            usleep(30_000)
        } while Date() < deadline
        return false
    }

    static func make(name: String, size: CGSize, scale: Int) async -> (VirtualDisplay, SCDisplay, SCShareableContent)? {
        // macOS now and then refuses a new display's mode: one more try with a fresh display.
        guard let vd = VirtualDisplay(name: name, size: size, scale: scale) ?? VirtualDisplay(name: name, size: size, scale: scale) else { return nil }
        for _ in 0..<60 {
            if let content = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false),
               let d = content.displays.first(where: { $0.displayID == vd.id }) { return (vd, d, content) }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        return nil
    }

    /// Height of the menu bar on this display (0 when displays don't have separate Spaces).
    var menuBarHeight: CGFloat {
        let b = bounds
        let infos = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] ?? []
        for info in infos where (info[kCGWindowName as String] as? String) == "Menubar" {
            if let d = info[kCGWindowBounds as String], let r = CGRect(dictionaryRepresentation: d as! CFDictionary),
               abs(r.minX - b.minX) < 1, abs(r.minY - b.minY) < 1 {
                return r.height
            }
        }
        return 0
    }

    /// Puts the display at the far bottom-right of the arrangement, touching the others only
    /// at a corner, so the cursor rarely wanders onto it. (Displays can be added or moved.)
    func moveOutOfTheWay() {
        let o = cornerOrigin()
        let b = bounds
        if abs(b.minX - o.x) < 1, abs(b.minY - o.y) < 1 { return }
        var config: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&config) == .success else { return }
        CGConfigureDisplayOrigin(config, id, Int32(o.x), Int32(o.y))
        CGCompleteDisplayConfiguration(config, .forSession)
    }

    private func cornerOrigin() -> CGPoint { Self.corner(excluding: id) }

    /// Bottom-right corner of all the other displays (other private displays included).
    private static func corner(excluding id: CGDirectDisplayID) -> CGPoint {
        var ids = [CGDirectDisplayID](repeating: 0, count: 16)
        var count: UInt32 = 0
        CGGetActiveDisplayList(16, &ids, &count)
        var maxX: CGFloat = 0, maxY: CGFloat = 0
        for d in ids.prefix(Int(count)) where d != id {
            let b = CGDisplayBounds(d)
            maxX = max(maxX, b.maxX); maxY = max(maxY, b.maxY)
        }
        return CGPoint(x: maxX, y: maxY)
    }
}
