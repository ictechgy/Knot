// SPDX-License-Identifier: GPL-3.0-only
import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
import KnotNativeCore
import ScreenCaptureKit

/// One captured image. ScreenCaptureKit hands over an immutable, retained buffer.
struct MacHostCapturedFrame: @unchecked Sendable {
    let pixels: CVPixelBuffer
    /// Host monotonic clock. Not comparable with the viewer's clock.
    let captureMicroseconds: UInt64
}

/// What is really being captured: the size after fitting the display into the
/// requested bounds, and where that display sits for pointer mapping.
struct MacHostCaptureSource: Sendable, Equatable {
    let video: VideoConfiguration
    let bounds: HostDisplayBounds
}

/// One capture run: `start` once, then `stop`. Construction must stay inert.
protocol MacHostFrameCapturing: AnyObject, Sendable {
    /// Frames may arrive before this returns. An unchanged screen produces none,
    /// so the receiver has to keep the newest one until it is used. `onEnd` runs
    /// at most once, and only if the OS ends the capture by itself.
    func start(_ video: VideoConfiguration,
               onFrame: @escaping @Sendable (MacHostCapturedFrame) -> Void,
               onEnd: @escaping @Sendable () -> Void) async throws(HostErrorCode) -> MacHostCaptureSource
    /// Safe from any thread and during `start`, which then fails.
    func stop()
}

/// Captures the primary display as SDR BGRA. Nothing here touches ScreenCaptureKit,
/// and macOS cannot ask for Screen Recording permission, until `start` is called.
final class MacHostScreenCapture: MacHostFrameCapturing, @unchecked Sendable {
    /// Surfaces ScreenCaptureKit may have outstanding. It also bounds how many
    /// frames a slow receiver can hold: the stream pauses when all are in use.
    static let surfaceCount = 4

    private enum State { case ready, starting, running(SCStream, StreamOutput), stopped }
    private let lock = NSLock()
    private var state = State.ready

    init() {}
    deinit { stop() }

    /// True until the first `start`.
    var isInert: Bool { lock.withLock { if case .ready = state { true } else { false } } }

    func start(_ video: VideoConfiguration,
               onFrame: @escaping @Sendable (MacHostCapturedFrame) -> Void,
               onEnd: @escaping @Sendable () -> Void) async throws(HostErrorCode) -> MacHostCaptureSource {
        guard video.isValid else { throw .capture }
        let claimed = lock.withLock {
            guard case .ready = state else { return false }
            state = .starting
            return true
        }
        guard claimed else { throw .capture }
        do {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            let primary = CGMainDisplayID()
            guard let display = content.displays.first(where: { $0.displayID == primary }) else { throw HostErrorCode.capture }
            let filter = SCContentFilter(display: display, excludingWindows: [])
            let source = try Self.source(frame: display.frame, pixelsPerPoint: Double(filter.pointPixelScale), within: video)
            let output = StreamOutput(onFrame: onFrame) { [weak self] in if self?.endedByOS() == true { onEnd() } }
            let stream = SCStream(filter: filter, configuration: Self.configuration(source.video), delegate: output)
            try stream.addStreamOutput(output, type: .screen, sampleHandlerQueue: output.queue)
            try await stream.startCapture()
            let kept = lock.withLock {
                guard case .starting = state else { return false }
                state = .running(stream, output)
                return true
            }
            // Stopped while starting: this call still owns the stream.
            guard kept else { output.close(); try? await stream.stopCapture(); throw HostErrorCode.capture }
            return source
        } catch {
            // Denied permission, no usable display and a failed stream look the same
            // to a viewer. OS error text never leaves this function.
            lock.withLock { state = .stopped }
            throw .capture
        }
    }

    func stop() {
        let running = lock.withLock { () -> (SCStream, StreamOutput)? in
            defer { state = .stopped }
            if case .running(let stream, let output) = state { return (stream, output) }
            return nil
        }
        guard let (stream, output) = running else { return }
        output.close()
        stream.stopCapture { _ in }
    }

    private func endedByOS() -> Bool {
        lock.withLock {
            if case .stopped = state { return false }
            state = .stopped
            return true
        }
    }

    /// Fits the display into the requested bounds: same aspect ratio, even sizes and
    /// never larger than the display itself.
    static func source(frame: CGRect, pixelsPerPoint: Double, within limit: VideoConfiguration) throws -> MacHostCaptureSource {
        let bounds = try HostDisplayBounds(x: frame.origin.x, y: frame.origin.y, width: frame.width, height: frame.height)
        guard pixelsPerPoint.isFinite, pixelsPerPoint > 0 else { throw NativeFailure.malformed }
        let width = bounds.width * pixelsPerPoint, height = bounds.height * pixelsPerPoint
        let scale = min(1, Double(limit.width) / width, Double(limit.height) / height)
        func even(_ value: Double) -> Int { Int((value * scale / 2).rounded(.down)) * 2 }
        let video = VideoConfiguration(width: even(width), height: even(height), fps: limit.fps, bitrate: limit.bitrate)
        guard video.isValid else { throw NativeFailure.unsupported }
        return MacHostCaptureSource(video: video, bounds: bounds)
    }

    static func configuration(_ video: VideoConfiguration) -> SCStreamConfiguration {
        let configuration = SCStreamConfiguration()
        configuration.width = video.width
        configuration.height = video.height
        configuration.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(video.fps))
        configuration.pixelFormat = kCVPixelFormatType_32BGRA
        configuration.colorSpaceName = CGColorSpace.sRGB
        configuration.captureDynamicRange = .SDR
        configuration.showsCursor = true
        configuration.scalesToFit = true
        configuration.capturesAudio = false
        configuration.queueDepth = surfaceCount
        return configuration
    }

    /// Nil for anything but a complete new image with a usable timestamp.
    static func frame(from sample: CMSampleBuffer) -> MacHostCapturedFrame? {
        guard sample.isValid, let pixels = sample.imageBuffer,
              let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let status = attachments.first?[.status] as? Int, SCFrameStatus(rawValue: status) == .complete else { return nil }
        let time = CMTimeConvertScale(sample.presentationTimeStamp, timescale: 1_000_000, method: .roundTowardZero)
        guard time.isNumeric, time.value > 0 else { return nil }
        return MacHostCapturedFrame(pixels: pixels, captureMicroseconds: UInt64(time.value))
    }
}

/// Receives one stream's callbacks. `close` silences it immediately, because
/// ScreenCaptureKit stops asynchronously.
private final class StreamOutput: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    let queue = DispatchQueue(label: "KnotNativePreview.capture", qos: .userInteractive)
    private let lock = NSLock()
    private var onFrame: (@Sendable (MacHostCapturedFrame) -> Void)?
    private var onEnd: (@Sendable () -> Void)?

    init(onFrame: @escaping @Sendable (MacHostCapturedFrame) -> Void, onEnd: @escaping @Sendable () -> Void) {
        self.onFrame = onFrame; self.onEnd = onEnd
    }
    func close() { lock.withLock { onFrame = nil; onEnd = nil } }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, let frame = MacHostScreenCapture.frame(from: sampleBuffer) else { return }
        lock.withLock { onFrame }?(frame)
    }
    func stream(_ stream: SCStream, didStopWithError error: any Error) {
        let ended = lock.withLock { () -> (@Sendable () -> Void)? in
            defer { onFrame = nil; onEnd = nil }
            return onEnd
        }
        ended?()
    }
}
