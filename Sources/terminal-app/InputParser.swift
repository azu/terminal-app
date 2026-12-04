import Foundation

/// Events parsed from the pane's terminal stdin (ctrl+q, focus ?1004, SGR pixel mouse ?1003/?1016).
enum InputEvent {
    case quit
    case focus(Bool)
    case mouse(cb: Int, x: Int, y: Int, pressed: Bool)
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
            case 0x49 where params.isEmpty: out.append(.focus(true))
            case 0x4f where params.isEmpty: out.append(.focus(false))
            case 0x4d, 0x6d:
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
