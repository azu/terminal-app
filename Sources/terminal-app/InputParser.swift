import Foundation

/// What the pane's terminal tells us. Everything else typed into the pane is ignored:
/// while the pane has focus, the app is the active app and gets the real keyboard.
enum InputEvent {
    case quit                                         // ctrl+q
    case focus(Bool)                                  // CSI I / CSI O (?1004)
    case mouse(cb: Int, x: Int, y: Int, pressed: Bool) // SGR, pixel coordinates (?1016)
}

final class InputParser {
    private var buf: [UInt8] = []

    func feed(_ data: ArraySlice<UInt8>) -> [InputEvent] {
        buf.append(contentsOf: data)
        var out: [InputEvent] = []
        var i = 0
        while i < buf.count {
            if buf[i] == 0x11 { out.append(.quit); i += 1; continue }
            guard buf[i] == 0x1b else { i += 1; continue }
            guard i + 1 < buf.count else { break }
            guard buf[i + 1] == 0x5b else { i += 1; continue }
            var j = i + 2
            while j < buf.count, (0x20...0x3f).contains(buf[j]) { j += 1 }
            guard j < buf.count else { break }
            let params = String(decoding: buf[(i + 2)..<j], as: UTF8.self)
            switch buf[j] {
            case 0x49 where params.isEmpty: out.append(.focus(true))   // I
            case 0x4f where params.isEmpty: out.append(.focus(false))  // O
            case 0x4d, 0x6d:                                           // M, m
                let n = params.dropFirst().split(separator: ";").compactMap { Int($0) }
                if params.hasPrefix("<"), n.count == 3 {
                    out.append(.mouse(cb: n[0], x: n[1] - 1, y: n[2] - 1, pressed: buf[j] == 0x4d))
                }
            default: break
            }
            i = j + 1
        }
        buf.removeFirst(i)
        return out
    }
}
