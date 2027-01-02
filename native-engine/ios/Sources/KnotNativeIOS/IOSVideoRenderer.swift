// SPDX-License-Identifier: GPL-3.0-only
import AVFoundation
import CoreMedia
import Foundation
import KnotNativeCore
import VideoToolbox

/// Hands compressed H.264 straight to the display layer, which decodes it in
/// hardware and shows it. No pixel buffer and no access unit is copied here.
@MainActor
final class IOSVideoRenderer {
    enum Outcome: Equatable { case shown, waitingForKeyframe }

    /// How long a full layer may hold up the reader before the picture restarts at
    /// the next keyframe. Holding the reader slows the host down through TCP.
    static let readinessBudget = Duration.milliseconds(500)

    let layer = AVSampleBufferDisplayLayer()
    /// Called once when the layer can no longer decode.
    var onFailure: (() -> Void)?
    private var size: (width: Int, height: Int)?
    private var sps: [Data] = [], pps: [Data] = []
    private var format: CMVideoFormatDescription?
    private var waitingForKeyframe = true
    private var generation: UInt64 = 0
    private var observer: (any NSObjectProtocol)?

    init() {
        layer.videoGravity = .resizeAspect
        layer.backgroundColor = CGColor(gray: 0, alpha: 1)
    }

    private var renderer: AVSampleBufferVideoRenderer { layer.sampleBufferRenderer }

    /// Starts a stream, or a new encoder within one. The last picture stays up until
    /// the first keyframe of the new one replaces it.
    func prepare(width: Int, height: Int) throws {
        guard VideoLimits.accepts(width: width, height: height) else { throw NativeFailure.decoder }
        size = (width, height)
        restart()
        guard observer == nil else { return }
        observer = NotificationCenter.default.addObserver(
            forName: AVSampleBufferVideoRenderer.didFailToDecodeNotification, object: renderer, queue: .main
        ) { [weak self] _ in MainActor.assumeIsolated { self?.fail() } }
    }

    func show(_ unit: AccessUnit) async throws -> Outcome {
        guard let size else { throw NativeFailure.state }
        if renderer.requiresFlushToResumeDecoding { restart() }
        guard renderer.status != .failed else { throw NativeFailure.decoder }
        if (!unit.sps.isEmpty && unit.sps != sps) || (!unit.pps.isEmpty && unit.pps != pps) {
            if !unit.sps.isEmpty { sps = unit.sps }
            if !unit.pps.isEmpty { pps = unit.pps }
            format = nil; waitingForKeyframe = true
        }
        if waitingForKeyframe {
            guard unit.isIDR, !sps.isEmpty, !pps.isEmpty else { return .waitingForKeyframe }
            format = try Self.formatDescription(sps: sps, pps: pps, width: size.width, height: size.height)
        }
        guard let format else { throw NativeFailure.decoder }
        let sample = try Self.sample(unit.avcc, format: format, isKeyframe: unit.isIDR)
        let expected = generation
        let deadline = ContinuousClock.now + Self.readinessBudget
        while !renderer.isReadyForMoreMediaData {
            // Later frames build on this one, so it cannot simply be skipped.
            guard ContinuousClock.now < deadline else { restart(); return .waitingForKeyframe }
            try await Task.sleep(for: .milliseconds(4))
            guard generation == expected else { throw CancellationError() }
        }
        waitingForKeyframe = false
        renderer.enqueue(sample)
        guard renderer.status != .failed else { throw NativeFailure.decoder }
        return .shown
    }

    /// The app is leaving the screen: stop decoding, forget the stream and show nothing.
    func suspend() { stop(removingImage: true) }

    /// Drops queued frames. Decoding resumes at the next keyframe.
    func flush() { restart() }

    private func restart() {
        generation &+= 1
        waitingForKeyframe = true; format = nil
        renderer.flush()
    }
    private func stop(removingImage: Bool) {
        generation &+= 1
        observer.map(NotificationCenter.default.removeObserver); observer = nil
        size = nil; sps = []; pps = []; format = nil; waitingForKeyframe = true
        renderer.flush(removingDisplayedImage: removingImage, completionHandler: nil)
    }
    private func fail() {
        guard size != nil else { return }
        onFailure?()
    }

    nonisolated static func formatDescription(sps: [Data], pps: [Data], width: Int, height: Int) throws -> CMVideoFormatDescription {
        // NSData keeps every parameter-set pointer stable for this call.
        let sets = (sps + pps).map { $0 as NSData }
        let pointers = sets.map { $0.bytes.assumingMemoryBound(to: UInt8.self) }, lengths = sets.map(\.length)
        var description: CMFormatDescription?
        let status = CMVideoFormatDescriptionCreateFromH264ParameterSets(
            allocator: kCFAllocatorDefault, parameterSetCount: sets.count, parameterSetPointers: pointers,
            parameterSetSizes: lengths, nalUnitHeaderLength: 4, formatDescriptionOut: &description)
        withExtendedLifetime(sets) {}
        guard status == noErr, let description else { throw NativeFailure.decoder }
        let actual = CMVideoFormatDescriptionGetDimensions(description)
        // The host announced this size over the authenticated connection.
        guard Int(actual.width) == width, Int(actual.height) == height else { throw NativeFailure.decoder }
        return description
    }

    /// Wraps the length-prefixed bytes the reader already built. The block buffer
    /// keeps them alive and releases them when the decoder is done, on the decoder's
    /// own thread, so nothing here may belong to the main actor.
    nonisolated static func sample(_ avcc: Data, format: CMVideoFormatDescription, isKeyframe: Bool) throws -> CMSampleBuffer {
        let bytes = avcc as NSData
        let owner = Unmanaged.passRetained(bytes)
        var source = CMBlockBufferCustomBlockSource(
            version: kCMBlockBufferCustomBlockSourceVersion, AllocateBlock: nil,
            FreeBlock: { owner, _, _ in owner.map { Unmanaged<NSData>.fromOpaque($0).release() } },
            refCon: owner.toOpaque())
        var block: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault, memoryBlock: UnsafeMutableRawPointer(mutating: bytes.bytes), blockLength: bytes.length,
            blockAllocator: nil, customBlockSource: &source, offsetToData: 0, dataLength: bytes.length,
            flags: 0, blockBufferOut: &block) == noErr, let block else { owner.release(); throw NativeFailure.decoder }
        var sample: CMSampleBuffer?, size = bytes.length
        var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: .zero, decodeTimeStamp: .invalid)
        guard CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault, dataBuffer: block, formatDescription: format, sampleCount: 1,
            sampleTimingEntryCount: 1, sampleTimingArray: &timing, sampleSizeEntryCount: 1, sampleSizeArray: &size,
            sampleBufferOut: &sample) == noErr, let sample else { throw NativeFailure.decoder }
        if let all = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true) as? [NSMutableDictionary], let first = all.first {
            first[kCMSampleAttachmentKey_DisplayImmediately] = true
            first[kCMSampleAttachmentKey_NotSync] = !isKeyframe
        }
        return sample
    }
}
