import Darwin
import Foundation

/// Raw-mode terminal access: pixel/cell size, raw mode, and atomic writes to stdout.
final class TTY {
    struct Size: Equatable {
        var rows: Int, cols: Int, width: Int, height: Int
        var cellWidth: Int { cols > 0 ? width / cols : 0 }
        var cellHeight: Int { rows > 0 ? height / rows : 0 }
    }

    private var original = termios()
    private var raw = false
    private let lock = NSLock()

    func size() -> Size {
        var ws = winsize()
        guard ioctl(STDOUT_FILENO, TIOCGWINSZ, &ws) == 0 else {
            return Size(rows: 24, cols: 80, width: 0, height: 0)
        }
        return Size(rows: Int(ws.ws_row), cols: Int(ws.ws_col), width: Int(ws.ws_xpixel), height: Int(ws.ws_ypixel))
    }

    func enterRaw() {
        tcgetattr(STDIN_FILENO, &original)
        var t = original
        cfmakeraw(&t)
        tcsetattr(STDIN_FILENO, TCSANOW, &t)
        raw = true
    }

    func restore() {
        if raw { tcsetattr(STDIN_FILENO, TCSANOW, &original); raw = false }
    }

    func write(_ s: String) { write(Array(s.utf8)) }

    /// Writes all bytes atomically under a lock so frames and status output never interleave.
    func write(_ bytes: [UInt8]) {
        guard !bytes.isEmpty else { return }
        lock.lock(); defer { lock.unlock() }
        bytes.withUnsafeBufferPointer { buf in
            var off = 0
            while off < buf.count {
                let n = Darwin.write(STDOUT_FILENO, buf.baseAddress! + off, buf.count - off)
                if n < 0 {
                    if errno == EINTR || errno == EAGAIN { continue }
                    return
                }
                off += n
            }
        }
    }
}
