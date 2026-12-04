import CoreMedia
import Foundation
import ScreenCaptureKit

/// A ScreenCaptureKit stream that hands complete frames to a callback.
final class Capture: NSObject, SCStreamOutput, SCStreamDelegate {
    private var stream: SCStream?
    private let queue = DispatchQueue(label: "terminal-app.capture")
    var onFrame: ((CVPixelBuffer) -> Void)?
    var onStop: ((Error) -> Void)?

    func start(filter: SCContentFilter, config: SCStreamConfiguration) async throws {
        let s = SCStream(filter: filter, configuration: config, delegate: self)
        try s.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
        try await s.startCapture()
        stream = s
    }

    func update(filter: SCContentFilter?, config: SCStreamConfiguration) async {
        do {
            if let filter { try await stream?.updateContentFilter(filter) }
            try await stream?.updateConfiguration(config)
        } catch {
            log("capture update failed: \(error)")
        }
    }

    func stop() async { try? await stream?.stopCapture() }

    func stream(_ stream: SCStream, didOutputSampleBuffer sb: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, sb.isValid,
              let attachments = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let raw = attachments.first?[.status] as? Int,
              SCFrameStatus(rawValue: raw) == .complete,
              let pb = sb.imageBuffer else { return }
        onFrame?(pb)
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        onStop?(error)
    }

    static func config(width: Int, height: Int, fps: Int, sourceRect: CGRect?) -> SCStreamConfiguration {
        let c = SCStreamConfiguration()
        c.width = width
        c.height = height
        c.pixelFormat = kCVPixelFormatType_32BGRA
        c.colorSpaceName = CGColorSpace.sRGB    // what the terminal shows images in
        c.showsCursor = false
        c.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(max(1, fps)))
        c.queueDepth = 4
        c.capturesAudio = false
        c.ignoreShadowsSingleWindow = true
        c.includeChildWindows = true
        c.backgroundColor = .clear
        if let sourceRect { c.sourceRect = sourceRect }
        return c
    }
}

/// Keeps only the newest frame while the renderer is busy.
final class FramePump {
    let queue = DispatchQueue(label: "terminal-app.render")
    private let lock = NSLock()
    private var pending: CVPixelBuffer?
    private var busy = false
    private(set) var last: CVPixelBuffer?
    private let render: (CVPixelBuffer) -> Void

    init(render: @escaping (CVPixelBuffer) -> Void) { self.render = render }

    func submit(_ pb: CVPixelBuffer) {
        lock.lock()
        pending = pb
        if busy { lock.unlock(); return }
        busy = true
        lock.unlock()
        queue.async { self.drain() }
    }

    private func drain() {
        while true {
            lock.lock()
            guard let pb = pending else { busy = false; lock.unlock(); return }
            pending = nil
            lock.unlock()
            last = pb
            render(pb)
        }
    }
}
