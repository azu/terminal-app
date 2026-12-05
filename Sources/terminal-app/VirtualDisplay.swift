import AppKit
import CGVirtualDisplayPrivate
import ScreenCaptureKit

/// An invisible virtual display owned by this process, supporting 60Hz or 120Hz (ProMotion) modes.
final class VirtualDisplay {
    private let display: CGVirtualDisplay
    let scale: Int
    let refreshRate: Int
    var id: CGDirectDisplayID { display.displayID }
    var bounds: CGRect { SkyLight.displayBounds(id) }

    /// A display identity held for as long as this lives (a retry keeps its slot).
    final class Slot {
        let number: UInt32
        private let lock: Int32
        init() { (number, lock) = VirtualDisplay.allocateSlot() }
        deinit { if lock >= 0 { close(lock) } }
    }
    private let slot: Slot

    private init?(name: String, size: CGSize, scale: Int, refreshRate: Int, slot: Slot) {
        let mw = Int(min(max(size.width.rounded(.up), scale == 2 ? 800 : 320), 3840))
        let mh = Int(min(max(size.height.rounded(.up), scale == 2 ? 600 : 240), 2160))
        self.scale = scale
        self.refreshRate = refreshRate

        self.slot = slot
        let desc = CGVirtualDisplayDescriptor()
        desc.queue = DispatchQueue(label: "terminal-app.virtual-display", qos: .userInteractive)
        // Reuse a small fixed pool of (vendorID, productID, serialNum) slots so macOS ColorSync
        // doesn't accumulate hundreds of permanent phantom display profiles and stall WindowServer!
        desc.name = "Terminal Pane \(slot.number)"
        desc.maxPixelsWide = 7680
        desc.maxPixelsHigh = 4320
        desc.sizeInMillimeters = CGSize(width: 600, height: 340)
        desc.productID = 0x7466
        desc.vendorID = 0x3758
        desc.serialNum = slot.number
        desc.terminationHandler = { _, _ in log("virtual display terminated") }
        guard let d = CGVirtualDisplay(descriptor: desc) else { return nil }
        display = d

        let settings = CGVirtualDisplaySettings()
        settings.hiDPI = scale == 2 ? 1 : 0
        // Offer preferred refresh rate (e.g. 120Hz on ProMotion) + 60Hz fallback
        var modes = [CGVirtualDisplayMode(width: UInt32(mw), height: UInt32(mh), refreshRate: Double(refreshRate))]
        if refreshRate != 60 {
            modes.append(CGVirtualDisplayMode(width: UInt32(mw), height: UInt32(mh), refreshRate: 60))
        }
        settings.modes = modes
        guard d.apply(settings) else { log("applySettings failed \(mw)x\(mh)@\(refreshRate)Hz"); return nil }

        let deadline = Date().addingTimeInterval(4)
        while CGDisplayBounds(id).width == 0, Date() < deadline { usleep(10_000) }

        let p = Process()
        p.executableURL = Bundle.main.executableURL
        p.arguments = ["--configure-display", "\(id)", "\(mw)", "\(mh)", "\(scale)", "\(refreshRate)"]
        do { try p.run() } catch { log("can't run \(p.executableURL?.path ?? "-"): \(error)"); return nil }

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
        log("display \(id) \(mw)x\(mh)@\(scale)x (\(refreshRate)Hz)")
    }

    /// Display identities: every one macOS has seen keeps a permanent ColorSync profile, and new
    /// ones make ColorSync (and with it the WindowServer) busy, sometimes for good. So there are
    /// few, and a new one is only taken when every lower one belongs to a live pane.
    static let poolSize: UInt32 = 8

    /// The lowest slot no other live pane holds (a lock file per slot, held for the display's
    /// life; the kernel lets go of it when the process ends, even if it crashes). A display of
    /// that slot still going away is waited for rather than skipped. The lock's descriptor is
    /// returned too: closing it frees the slot.
    fileprivate static func allocateSlot() -> (slot: UInt32, lock: Int32) {
        let dir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Caches/terminal-app")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        for slot: UInt32 in 1...poolSize {
            let fd = open(dir.appendingPathComponent("display-\(slot).lock").path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
            if fd < 0 { continue }
            guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { close(fd); continue }
            let deadline = Date().addingTimeInterval(1.5)
            while onlineSerials().contains(slot), Date() < deadline { usleep(50_000) }
            return (slot, fd)
        }
        return (1, -1)   // every slot in use: share the first identity rather than make a new one
    }

    private static func onlineSerials() -> Set<UInt32> {
        var ids = [CGDirectDisplayID](repeating: 0, count: 32)
        var count: UInt32 = 0
        CGGetOnlineDisplayList(32, &ids, &count)
        return Set(ids.prefix(Int(count)).filter { CGDisplayVendorNumber($0) == 0x3758 && CGDisplayModelNumber($0) == 0x7466 }.map { CGDisplaySerialNumber($0) })
    }

    /// Configures display mode (preferring target refresh rate, falling back to 60Hz) and places it at the far corner.
    static func configure(_ id: CGDirectDisplayID, width w: Int, height h: Int, scale: Int, refreshRate hz: Int) -> Bool {
        let opts = [kCGDisplayShowDuplicateLowResolutionModes: kCFBooleanTrue] as CFDictionary
        let deadline = Date().addingTimeInterval(3)
        repeat {
            if let cur = CGDisplayCopyDisplayMode(id),
               cur.width == w,
               cur.pixelWidth == w * scale,
               (hz <= 60 || Int(cur.refreshRate.rounded()) >= hz) {
                var config: CGDisplayConfigRef?
                guard CGBeginDisplayConfiguration(&config) == .success else { return true }
                let o = corner(excluding: id)
                CGConfigureDisplayOrigin(config, id, Int32(o.x), Int32(o.y))
                CGCompleteDisplayConfiguration(config, .forSession)
                return true
            }
            let modes = (CGDisplayCopyAllDisplayModes(id, opts) as? [CGDisplayMode]) ?? []
            let matching = modes.filter { $0.width == w && $0.height == h && $0.pixelWidth == w * scale && $0.isUsableForDesktopGUI() }
            let preferred = matching.first(where: { Int($0.refreshRate.rounded()) >= hz }) ?? matching.first
            if let m = preferred {
                var config: CGDisplayConfigRef?
                if CGBeginDisplayConfiguration(&config) == .success {
                    CGConfigureDisplayWithDisplayMode(config, id, m, nil)
                    let o = corner(excluding: id)
                    CGConfigureDisplayOrigin(config, id, Int32(o.x), Int32(o.y))
                    CGCompleteDisplayConfiguration(config, .forSession)
                }
            }
            usleep(25_000)
        } while Date() < deadline
        let cur = CGDisplayCopyDisplayMode(id)
        let modes = (CGDisplayCopyAllDisplayModes(id, opts) as? [CGDisplayMode]) ?? []
        log("display \(id): wanted \(w)x\(h)@\(scale)x \(hz)Hz; current \(cur.map { "\($0.width)x\($0.height) px \($0.pixelWidth)x\($0.pixelHeight) \($0.refreshRate)Hz" } ?? "none"); " +
            "modes: " + modes.prefix(8).map { "\($0.width)x\($0.height)/\($0.pixelWidth)x\($0.pixelHeight)@\(Int($0.refreshRate))\($0.isUsableForDesktopGUI() ? "" : " (not usable)")" }.joined(separator: ", "))
        return false
    }

    static func make(name: String, size: CGSize, scale: Int, refreshRate: Int) async -> (VirtualDisplay, SCDisplay, SCShareableContent)? {
        let slot = Slot()   // the retry uses the same identity: a new one costs a ColorSync profile
        guard let vd = VirtualDisplay(name: name, size: size, scale: scale, refreshRate: refreshRate, slot: slot)
            ?? VirtualDisplay(name: name, size: size, scale: scale, refreshRate: 60, slot: slot) else { return nil }
        for _ in 0..<60 {
            if let content = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false),
               let d = content.displays.first(where: { $0.displayID == vd.id }) {
                return (vd, d, content)
            }
            try? await Task.sleep(nanoseconds: 40_000_000)
        }
        return nil
    }

    var menuBarHeight: CGFloat {
        let b = bounds
        let infos = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] ?? []
        for info in infos where (info[kCGWindowName as String] as? String) == "Menubar" {
            if let d = info[kCGWindowBounds as String],
               let r = CGRect(dictionaryRepresentation: d as! CFDictionary),
               abs(r.minX - b.minX) < 1, abs(r.minY - b.minY) < 1 {
                return r.height
            }
        }
        return 0
    }

    func moveOutOfTheWay() {
        let o = Self.corner(excluding: id)
        let b = bounds
        if abs(b.minX - o.x) < 1, abs(b.minY - o.y) < 1 { return }
        var config: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&config) == .success else { return }
        CGConfigureDisplayOrigin(config, id, Int32(o.x), Int32(o.y))
        CGCompleteDisplayConfiguration(config, .forSession)
    }

    private static func corner(excluding id: CGDirectDisplayID) -> CGPoint {
        var ids = [CGDirectDisplayID](repeating: 0, count: 16)
        var count: UInt32 = 0
        CGGetActiveDisplayList(16, &ids, &count)
        var maxX: CGFloat = 0, maxY: CGFloat = 0
        for d in ids.prefix(Int(count)) where d != id {
            let b = CGDisplayBounds(d)
            maxX = max(maxX, b.maxX)
            maxY = max(maxY, b.maxY)
        }
        return CGPoint(x: maxX, y: maxY)
    }
}
