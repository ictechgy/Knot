// SPDX-License-Identifier: GPL-3.0-only
import CoreMedia
import Foundation
import KnotNativeCore
import VideoToolbox

struct MacHostEncodedSample: Sendable {
    let frame: HostEncodedFrame
    let captureMicroseconds: UInt64
}

protocol MacHostVideoEncoding: AnyObject, Sendable {
    /// `onSample` runs on a VideoToolbox thread, in encode order.
    func start(_ video: VideoConfiguration,
               onSample: @escaping @Sendable (Result<MacHostEncodedSample, NativeFailure>) -> Void) throws
    func encode(_ pixels: CVPixelBuffer, captureMicroseconds: UInt64, forceIDR: Bool) throws
    func drain() throws
    func stop()
}

/// Real-time H.264 through VideoToolbox. Construction creates no session. Calls to
/// `encode` must come from one capture queue; `stop` is safe from any thread.
final class MacHostMediaEncoder: MacHostVideoEncoding, @unchecked Sendable {
    typealias SampleHandler = @Sendable (Result<MacHostEncodedSample, NativeFailure>) -> Void

    /// Requiring hardware makes session creation fail instead of falling back.
    static var hardwareSpecification: [CFString: Any] {
        [kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder: true,
         kVTVideoEncoderSpecification_EnableLowLatencyRateControl: true]
    }
    static let maximumInFlight = 2
    static let keyframeIntervalSeconds = 2

    private struct Running {
        let session: VTCompressionSession
        let video: VideoConfiguration
        let onSample: SampleHandler
        let generation: UInt64
        var inFlight = 0
        var needsIDR = true
        var lastCapture: UInt64?
    }

    private let lock = NSLock()
    private let specification: [CFString: Any]
    private var running: Running?
    private var generation: UInt64 = 0

    /// CI machines have no hardware encoder, so codec tests pass their own
    /// specification. The product always uses the default.
    init(specification: [CFString: Any] = MacHostMediaEncoder.hardwareSpecification) {
        self.specification = specification
    }
    deinit { stop() }

    var isRunning: Bool { lock.withLock { running != nil } }

    func start(_ video: VideoConfiguration, onSample: @escaping SampleHandler) throws {
        guard video.isValid else { throw NativeFailure.malformed }
        try lock.withLock {
            guard running == nil else { throw NativeFailure.state }
            let session = try Self.makeSession(video, specification: specification)
            generation += 1
            running = Running(session: session, video: video, onSample: onSample, generation: generation)
        }
    }

    private static func makeSession(_ video: VideoConfiguration, specification: [CFString: Any]) throws -> VTCompressionSession {
        var created: VTCompressionSession?
        guard VTCompressionSessionCreate(
            allocator: kCFAllocatorDefault, width: Int32(video.width), height: Int32(video.height),
            codecType: kCMVideoCodecType_H264, encoderSpecification: specification as CFDictionary,
            imageBufferAttributes: nil, compressedDataAllocator: nil, outputCallback: nil, refcon: nil,
            compressionSessionOut: &created
        ) == noErr, let session = created else { throw NativeFailure.unsupported }
        let properties: [(CFString, CFTypeRef)] = [
            (kVTCompressionPropertyKey_RealTime, kCFBooleanTrue),
            (kVTCompressionPropertyKey_AllowFrameReordering, kCFBooleanFalse),
            (kVTCompressionPropertyKey_ProfileLevel, kVTProfileLevel_H264_High_AutoLevel),
            (kVTCompressionPropertyKey_ExpectedFrameRate, video.fps as CFNumber),
            (kVTCompressionPropertyKey_AverageBitRate, video.bitrate as CFNumber),
            (kVTCompressionPropertyKey_MaxKeyFrameInterval, video.fps * keyframeIntervalSeconds as CFNumber)
        ]
        for (key, value) in properties where VTSessionSetProperty(session, key: key, value: value) != noErr {
            VTCompressionSessionInvalidate(session)
            throw NativeFailure.unsupported
        }
        return session
    }

    /// Throws `.saturated` when two frames are already in the encoder. The caller
    /// skips that capture, which is safe because nothing references it yet.
    func encode(_ pixels: CVPixelBuffer, captureMicroseconds: UInt64, forceIDR: Bool = false) throws {
        let (current, wantsIDR) = try lock.withLock {
            guard var next = running else { throw NativeFailure.state }
            guard CVPixelBufferGetWidth(pixels) == next.video.width, CVPixelBufferGetHeight(pixels) == next.video.height,
                  captureMicroseconds <= UInt64(Int64.max), next.lastCapture.map({ captureMicroseconds > $0 }) ?? true else {
                throw NativeFailure.malformed
            }
            guard next.inFlight < Self.maximumInFlight else {
                if forceIDR { running?.needsIDR = true }
                throw NativeFailure.saturated
            }
            let idr = forceIDR || next.needsIDR
            next.inFlight += 1; next.needsIDR = false; next.lastCapture = captureMicroseconds
            running = next
            return (next, idr)
        }
        // Outside the lock: VideoToolbox may call the handler before returning.
        let status = VTCompressionSessionEncodeFrame(
            current.session, imageBuffer: pixels,
            presentationTimeStamp: CMTime(value: Int64(captureMicroseconds), timescale: 1_000_000),
            duration: CMTime(value: 1, timescale: Int32(current.video.fps)),
            frameProperties: wantsIDR ? [kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary : nil,
            infoFlagsOut: nil
        ) { @Sendable [weak self, generation = current.generation] status, flags, sample in
            self?.finish(generation: generation, status: status, dropped: flags.contains(.frameDropped),
                         sample: sample, captureMicroseconds: captureMicroseconds)
        }
        guard status == noErr else {
            lock.withLock {
                guard running?.generation == current.generation else { return }
                running?.inFlight -= 1; running?.needsIDR = true
            }
            throw NativeFailure.unsupported
        }
    }

    /// Waits until every accepted frame has been delivered.
    func drain() throws {
        guard let session = lock.withLock({ running?.session }) else { throw NativeFailure.state }
        guard VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: .invalid) == noErr else {
            throw NativeFailure.unsupported
        }
    }

    /// Nothing is delivered for this run once `stop` has returned to its caller,
    /// apart from a handler that was already executing.
    func stop() {
        let session = lock.withLock { () -> VTCompressionSession? in
            defer { running = nil }
            return running?.session
        }
        if let session { VTCompressionSessionInvalidate(session) }
    }

    private func finish(generation: UInt64, status: OSStatus, dropped: Bool, sample: CMSampleBuffer?, captureMicroseconds: UInt64) {
        let result: Result<MacHostEncodedSample, NativeFailure>?
        if status != noErr { result = .failure(.unsupported) }
        else if dropped { result = nil }
        else if let sample, let frame = try? Self.frame(from: sample) {
            result = .success(MacHostEncodedSample(frame: frame, captureMicroseconds: captureMicroseconds))
        } else { result = .failure(.malformed) }
        let handler = lock.withLock { () -> SampleHandler? in
            guard running?.generation == generation else { return nil }
            running?.inFlight -= 1
            // Anything lost may have been the requested IDR, so ask again.
            if case .success = result {} else { running?.needsIDR = true }
            return running?.onSample
        }
        if let result { handler?(result) }
    }

    static func frame(from sample: CMSampleBuffer) throws -> HostEncodedFrame {
        guard let format = CMSampleBufferGetFormatDescription(sample), let block = CMSampleBufferGetDataBuffer(sample) else {
            throw NativeFailure.malformed
        }
        let length = CMBlockBufferGetDataLength(block)
        guard (1...HostVideoFrameBuilder.maximumFrameBytes).contains(length) else { throw NativeFailure.oversized }
        var avcc = Data(count: length)
        guard avcc.withUnsafeMutableBytes({
            CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: length, destination: $0.baseAddress!)
        }) == noErr else { throw NativeFailure.malformed }
        var sps: [Data] = [], pps: [Data] = [], index = 0, count = 0, lengthBytes: Int32 = 0
        repeat {
            var bytes: UnsafePointer<UInt8>?, size = 0
            guard CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
                format, parameterSetIndex: index, parameterSetPointerOut: &bytes, parameterSetSizeOut: &size,
                parameterSetCountOut: &count, nalUnitHeaderLengthOut: &lengthBytes
            ) == noErr, let bytes, size > 0 else { throw NativeFailure.malformed }
            if bytes[0] & 31 == 7 { sps.append(Data(bytes: bytes, count: size)) }
            else if bytes[0] & 31 == 8 { pps.append(Data(bytes: bytes, count: size)) }
            index += 1
        } while index < count
        return try HostVideoFrameBuilder.frame(avcc: avcc, lengthBytes: Int(lengthBytes), sps: sps, pps: pps)
    }
}
