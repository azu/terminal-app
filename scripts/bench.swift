// Renderer micro-benchmark and correctness check, no WindowServer needed:
//   ./scripts/bench.sh
// Compares the per-frame CPU work of the old renderer (tile memcmp + previous-frame memcpy +
// vImage swizzle) with the current one (NEON dirty box on the retained previous frame + NEON
// swizzle), on synthetic frames: idle, a small change (typing), and full-pane scrolling.
import Accelerate
import CGVirtualDisplayPrivate
import Foundation

let W = Int(CommandLine.arguments.dropFirst().first ?? "") ?? 2560
let H = Int(CommandLine.arguments.dropFirst(2).first ?? "") ?? 1600
let bpr = W * 4

func makeFrame(seed: Int) -> [UInt8] {
    var f = [UInt8](repeating: 0, count: bpr * H)
    for y in 0..<H { for x in stride(from: 0, to: W, by: 1) {
        let i = y * bpr + x * 4
        f[i] = UInt8((x &+ seed) & 0xff); f[i+1] = UInt8((y &+ seed) & 0xff); f[i+2] = UInt8((x ^ y) & 0xff); f[i+3] = 255
    } }
    return f
}

let base = makeFrame(seed: 0)
var typing = base
for y in 600..<620 { for x in 800..<812 { typing[y * bpr + x * 4] ^= 0xff } }   // one character cell
let scrolled = makeFrame(seed: 7)                                                // every pixel changes

func time(_ n: Int, _ f: () -> Void) -> Double {
    let t = DispatchTime.now().uptimeNanoseconds
    for _ in 0..<n { f() }
    return Double(DispatchTime.now().uptimeNanoseconds - t) / 1e6 / Double(n)
}

// Old: per tile, memcmp rows; changed tiles copied into prev and swizzled with vImage.
let tileW = 256, tileH = 144
var prevCopy = [UInt8](repeating: 0, count: bpr * H)   // the old renderer's own copy (unique)
func resetPrev() { prevCopy.withUnsafeMutableBytes { p in base.withUnsafeBytes { b in _ = memcpy(p.baseAddress!, b.baseAddress!, bpr * H) } } }
resetPrev()
var out = [UInt8](repeating: 0, count: bpr * H)
func oldRender(_ src: [UInt8]) {
    src.withUnsafeBytes { s in prevCopy.withUnsafeMutableBytes { p in out.withUnsafeMutableBytes { o in
        let sp = s.baseAddress!, pp = p.baseAddress!, op = o.baseAddress!
        for ty in stride(from: 0, to: H, by: tileH) { for tx in stride(from: 0, to: W, by: tileW) {
            let tw = min(tileW, W - tx), th = min(tileH, H - ty)
            var dirty = false
            for y in ty..<(ty + th) where memcmp(sp + y * bpr + tx * 4, pp + y * bpr + tx * 4, tw * 4) != 0 { dirty = true; break }
            guard dirty else { continue }
            for y in ty..<(ty + th) { memcpy(pp + y * bpr + tx * 4, sp + y * bpr + tx * 4, tw * 4) }
            var sb = vImage_Buffer(data: UnsafeMutableRawPointer(mutating: sp + ty * bpr + tx * 4), height: vImagePixelCount(th), width: vImagePixelCount(tw), rowBytes: bpr)
            var db = vImage_Buffer(data: op, height: vImagePixelCount(th), width: vImagePixelCount(tw), rowBytes: tw * 4)
            vImagePermuteChannels_ARGB8888(&sb, &db, [2, 1, 0, 3], vImage_Flags(kvImageNoFlags))
        } }
    } } }
}

// New: NEON dirty box against the retained previous frame (no copy), NEON swizzle of the box.
func newRender(_ src: [UInt8], prev: [UInt8]) {
    src.withUnsafeBytes { s in prev.withUnsafeBytes { p in out.withUnsafeMutableBytes { o in
        let sp = s.baseAddress!.assumingMemoryBound(to: UInt8.self), pp = p.baseAddress!.assumingMemoryBound(to: UInt8.self)
        let box = tapp_find_dirty_box(sp, bpr, pp, bpr, 0, 0, Int32(W), Int32(H))
        guard box.dirty != 0 else { return }
        let bw = Int(box.x1 - box.x0), bh = Int(box.y1 - box.y0)
        tapp_swizzle_bgra_rgba(sp + Int(box.y0) * bpr + Int(box.x0) * 4, bpr, o.baseAddress!.assumingMemoryBound(to: UInt8.self), bw * 4, Int32(bw), Int32(bh), 0, 0)
    } } }
}

// Correctness: the dirty box must be exactly the changed rectangle.
var ok = true
typing.withUnsafeBytes { s in base.withUnsafeBytes { p in
    let b = tapp_find_dirty_box(s.baseAddress!.assumingMemoryBound(to: UInt8.self), bpr, p.baseAddress!.assumingMemoryBound(to: UInt8.self), bpr, 0, 0, Int32(W), Int32(H))
    if !(b.dirty == 1 && b.x0 == 800 && b.x1 == 812 && b.y0 == 600 && b.y1 == 620) { ok = false; print("dirty box wrong: \(b)") }
    let none = tapp_find_dirty_box(p.baseAddress!.assumingMemoryBound(to: UInt8.self), bpr, p.baseAddress!.assumingMemoryBound(to: UInt8.self), bpr, 0, 0, Int32(W), Int32(H))
    if none.dirty != 0 { ok = false; print("identical frames reported dirty") }
} }
// Swizzle: NEON must match the scalar definition.
var sw = [UInt8](repeating: 0, count: 64 * 4 * 3)
base.withUnsafeBytes { s in sw.withUnsafeMutableBytes { d in
    tapp_swizzle_bgra_rgba(s.baseAddress!.assumingMemoryBound(to: UInt8.self), bpr, d.baseAddress!.assumingMemoryBound(to: UInt8.self), 67 * 4, 67, 2, 0, 0)
} }
for x in 0..<67 { for c in 0..<4 {
    let want = base[x * 4 + [2, 1, 0, 3][c]]
    if sw[x * 4 + c] != want { ok = false }
} }
print(ok ? "correctness: ok" : "correctness: FAILED")

print("frame \(W)x\(H) px (\(bpr * H / 1_000_000) MB); ms per frame, old -> new:")
for (name, f) in [("idle (no change)", base), ("typing (one cell)", typing), ("scrolling (all pixels)", scrolled)] {
    let n = name.hasPrefix("scroll") ? 20 : 60
    // The old renderer updates its copy; restore it before each run and don't count the restore.
    let o = time(n) { resetPrev(); oldRender(f) }
    let c = time(n) { resetPrev() }
    let nw = time(n) { newRender(f, prev: base) }
    print(String(format: "  %-24@ %7.3f -> %7.3f  (%.1fx)", name as NSString, o - c, nw, (o - c) / max(nw, 0.0001)))
}
exit(ok ? 0 : 1)
