import Foundation

/// Events parsed from the pane's terminal stdin (ctrl+q, focus ?1004, SGR pixel mouse ?1003/?1016).
enum InputEvent: Equatable {
    case text(String)
    case key(UInt16, shift: Bool)
    case quit
    case focus(Bool)
    case mouse(cb: Int, x: Int, y: Int, pressed: Bool)
}

final class InputParser {
    private var buf: [UInt8] = []

    private static let editingKeys: [UInt8: UInt16] = [8: 51, 9: 48, 13: 36, 127: 51]
    private static let functionKeys: [String: UInt16] = ["17": 97, "18": 98, "19": 100, "20": 101, "21": 109]

    private func scalarWidth(_ byte: UInt8) -> Int {
        switch byte {
        case 0xc2...0xdf: return 2
        case 0xe0...0xef: return 3
        case 0xf0...0xf4: return 4
        default: return 1
        }
    }

    var pendingEscape: Bool { buf == [0x1b] }

    func finishEscape() -> [InputEvent] {
        guard pendingEscape else { return [] }
        buf.removeAll()
        return [.key(53, shift: false)]
    }

    func feed(_ data: ArraySlice<UInt8>) -> [InputEvent] {
        buf.append(contentsOf: data)
        var out: [InputEvent] = []
        var i = 0
        scan: while i < buf.count {
            if buf[i] == 0x11 { out.append(.quit); i += 1; continue }
            if buf[i] != 0x1b {
                let b = buf[i]
                if b < 32 || b == 127 {
                    if let code = Self.editingKeys[b] {
                        out.append(.key(code, shift: false))
                    }
                    i += 1
                    continue
                }
                let start = i
                while i < buf.count, buf[i] >= 32, buf[i] != 127 {
                    let width = scalarWidth(buf[i])
                    guard i + width <= buf.count else { break }
                    if width > 1 && !buf[(i+1)..<(i+width)].allSatisfy({ (0x80...0xbf).contains($0) }) { i += 1 }
                    else { i += width }
                }
                if i > start { out.append(.text(String(decoding: buf[start..<i], as: UTF8.self))) }
                if i < buf.count && buf[i] >= 0xc2 { break }
                continue
            }
            guard i + 1 < buf.count else { break }
            // APC (kitty graphics), OSC and DCS replies are terminal metadata.
            if [0x5f, 0x5d, 0x50, 0x5e].contains(buf[i+1]) {
                var end = i + 2
                while end < buf.count {
                    if buf[end] == 7 { i = end + 1; continue scan }
                    if buf[end] == 27, end + 1 < buf.count, buf[end+1] == 92 { i = end + 2; continue scan }
                    end += 1
                }
                break
            }
            guard buf[i + 1] == 0x5b || buf[i + 1] == 0x4f else { i += 2; continue }
            var j = i + 2
            while j < buf.count, (0x20...0x3f).contains(buf[j]) { j += 1 }
            guard j < buf.count else { break }
            let params = String(decoding: buf[(i + 2)..<j], as: UTF8.self)
            switch buf[j] {
            case 0x41...0x44 where params.isEmpty || params == "1;2":
                out.append(.key([126, 125, 124, 123][Int(buf[j] - 0x41)], shift: params == "1;2"))
            case 0x7e:
                if let code = Self.functionKeys[params] { out.append(.key(code, shift: false)) }
            case 0x5a where params.isEmpty: out.append(.key(48, shift: true))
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
