import Accelerate
import CGVirtualDisplayPrivate
import CoreVideo
import Foundation

/// Draws BGRA frames into the terminal with the kitty graphics protocol.
///
/// The frame is cut into cell-aligned tiles. Each tile is its own kitty image
/// with a stable id, and only tiles whose pixels changed since the last frame
/// are re-sent, through POSIX shared memory (`t=s`): one channel swap into a shared
/// segment, no compression, no base64; the terminal maps it and unlinks it.
final class KittyRenderer {
    private let tty: TTY
    private var cellW = 1, cellH = 1
    private var tileW = 1, tileH = 1
    private var frameW = 0, frameH = 0
    private var prev: [UInt8] = []
    private var needsFull = true

    private var shmCounter = 0
    private(set) var renderTime: TimeInterval = 0
    private(set) var framesSeen = 0

    private(set) var bytesSent = 0
    private(set) var framesDrawn = 0

    init(tty: TTY) { self.tty = tty }

    /// The pane's size in pixels: nothing is drawn beyond it (a frame from before a resize
    /// can be larger than the pane).
    private var limitW = Int.max, limitH = Int.max
    private var tileCount = 0

    /// After a resize: the next frame is sent in full, in place of the old one (no clearing,
    /// so nothing flashes). Only a new cell size starts from a clean screen.
    func reset(cellWidth: Int, cellHeight: Int, paneWidth: Int, paneHeight: Int) {
        limitW = max(paneWidth, 1); limitH = max(paneHeight, 1)
        needsFull = true
        guard cellWidth != cellW || cellHeight != cellH else { return }
        cellW = max(cellWidth, 1)
        cellH = max(cellHeight, 1)
        tileW = cellW * max(1, 256 / cellW)
        tileH = cellH * max(1, 144 / cellH)
        frameW = 0; frameH = 0; tileCount = 0
        tty.write("\u{1b}_Ga=d,d=A,q=2\u{1b}\\\u{1b}[2J")
    }

    func render(_ pb: CVPixelBuffer) {
        let started = Date()
        defer { renderTime += Date().timeIntervalSince(started); framesSeen += 1 }
        CVPixelBufferLockBaseAddress(pb, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(pb) else { return }
        let w = min(CVPixelBufferGetWidth(pb), limitW), h = min(CVPixelBufferGetHeight(pb), limitH)
        let bpr = CVPixelBufferGetBytesPerRow(pb)
        let src = base.assumingMemoryBound(to: UInt8.self)

        var out: [UInt8] = []
        out.reserveCapacity(1 << 18)
        out += Array("\u{1b}[?2026h".utf8)
        let cols = (w + tileW - 1) / tileW, rows = (h + tileH - 1) / tileH
        if w != frameW || h != frameH || prev.count != w * h * 4 {
            frameW = w; frameH = h
            prev = [UInt8](repeating: 0, count: w * h * 4)
            needsFull = true
            // Same frame (synchronized update): tiles that no longer exist go, the rest are replaced.
            for id in stride(from: cols * rows + 1, through: tileCount, by: 1) {
                out += Array("\u{1b}_Ga=d,d=I,i=\(id),q=2\u{1b}\\".utf8)
            }
            tileCount = cols * rows
        }
        var changed = 0
        let full = needsFull

        prev.withUnsafeMutableBufferPointer { prevBuf in
            let prevBase = prevBuf.baseAddress!
            for ty in 0..<rows {
                for tx in 0..<cols {
                    let x0 = tx * tileW, y0 = ty * tileH
                    let tw = min(tileW, w - x0), th = min(tileH, h - y0)
                    var dirty = full
                    if !dirty {
                        for y in y0..<(y0 + th) where memcmp(src + y * bpr + x0 * 4, prevBase + (y * w + x0) * 4, tw * 4) != 0 {
                            dirty = true
                            break
                        }
                    }
                    guard dirty else { continue }
                    changed += 1

                    for y in 0..<th {
                        memcpy(prevBase + ((y0 + y) * w + x0) * 4, src + (y0 + y) * bpr + x0 * 4, tw * 4)
                    }
                    let id = UInt32(1 + ty * cols + tx)
                    let row = y0 / cellH + 1, col = x0 / cellW + 1
                    let tile = UnsafeRawPointer(src + y0 * bpr + x0 * 4)
                    appendTile(&out, id: id, tile: tile, bpr: bpr, w: tw, h: th, row: row, col: col)
                }
            }
        }
        needsFull = false
        guard changed > 0 else { return }
        out += Array("\u{1b}[?2026l".utf8)
        bytesSent += out.count
        framesDrawn += 1
        tty.write(out)
    }

    /// BGRA (with row padding) -> packed RGBA.
    static func swizzle(_ src: UnsafeRawPointer, bpr: Int, into dst: UnsafeMutableRawPointer, w: Int, h: Int) {
        var s = vImage_Buffer(data: UnsafeMutableRawPointer(mutating: src), height: vImagePixelCount(h), width: vImagePixelCount(w), rowBytes: bpr)
        var d = vImage_Buffer(data: dst, height: vImagePixelCount(h), width: vImagePixelCount(w), rowBytes: w * 4)
        let map: [UInt8] = [2, 1, 0, 3]
        vImagePermuteChannels_ARGB8888(&s, &d, map, vImage_Flags(kvImageNoFlags))
    }

    private func appendTile(_ out: inout [UInt8], id: UInt32, tile: UnsafeRawPointer, bpr: Int, w: Int, h: Int, row: Int, col: Int) {
        shmCounter += 1
        let name = "/tapp\(getpid())_\(shmCounter)"   // macOS: at most 31 characters
        let size = w * h * 4
        guard let p = tapp_shm_create(name, size) else { log("shm_open failed: \(errno)"); return }
        Self.swizzle(tile, bpr: bpr, into: p, w: w, h: h)
        tapp_shm_unmap(p, size)
        out += Array("\u{1b}[\(row);\(col)H\u{1b}_Ga=T,f=32,s=\(w),v=\(h),i=\(id),p=1,q=2,C=1,t=s,S=\(size);".utf8)
        out += Array(Data(name.utf8).base64EncodedData())
        out += [0x1b, 0x5c]
    }
}
