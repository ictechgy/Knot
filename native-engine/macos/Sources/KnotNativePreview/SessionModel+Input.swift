// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import KnotNativeCore

extension SessionModel {
    func acceptVideoControl(_ response: VideoControlStatus, sessionID: UUID) async throws {
        let receivedAt = ContinuousClock.now
        guard identity == sessionID, let control = videoControl else { throw NativeFailure.state }
        if response.requiresReset || response.state == .paused {
            if let old = decoder {
                // Admission covers queued pixel delivery as well as VideoToolbox.
                // A cancelled or overdue drain cannot retain a second decoder.
                try await NativeVideoDecoderDrain.wait(old)
                guard identity == sessionID, !Task.isCancelled else { throw CancellationError() }
                old.stop(); decoder = nil
            }
            guard identity == sessionID, !Task.isCancelled else { throw CancellationError() }
            receiverPressure.reset(); presentationBackpressureSince = nil; displayBehind = false
            videoEpoch = response.videoEpoch
            if response.state == .running { installDecoder(profile: response.actual, sessionID: sessionID, epoch: videoEpoch) }
        }
        control.accept(response, receivedAt: receivedAt)
        if !control.blocksInput, !inputRecovery { input.recover() }
    }

    func sendVideoControl(_ request: VideoControlRequest) -> Bool {
        guard phase == .streaming, packetReader != nil else { return false }
        clipboard?.cancel(); inputEpoch &+= 1
        input.revoke(); if !inputRecovery { input.recover() }
        surface?.forgetHeldKeys()
        do { try input.append(request.packet); pumpWriter(); return true }
        catch { return false }
    }

    func acceptedLocalInteraction(now: ContinuousClock.Instant = .now, resumeAutomatically: Bool = true) {
        videoIdle.interaction(now: now)
        if resumeAutomatically { videoControl?.resumeAfterLocalUse() }
    }

    func setApplicationActive(_ active: Bool, now: ContinuousClock.Instant = .now) {
        videoIdle.focus(active, now: now)
        if active { videoControl?.resumeAfterLocalUse() }
    }

    private var inputGate: NativeSessionInputGate {
        NativeSessionInputGate(
            isStreaming: phase == .streaming, inputRecovery: inputRecovery,
            fileUIInputSuspended: fileUIInputSuspended, videoBlocksInput: videoControl?.blocksInput == true)
    }

    @discardableResult func sendControl(_ packet: Packet) -> Bool {
        guard inputGate.canSendControl(kind: packet.kind) else { return false }
        do {
            try input.append(packet)
            if packet.kind != .qualityFeedback { acceptedLocalInteraction() }
            pumpWriter(); return true
        }
        catch { if input.needsRecovery { inputQueueSaturated() }; return false }
    }

    @discardableResult func send(_ packet: Packet) -> Bool {
        if consumeVideoResumeGesture() { return false }
        guard packet.kind != .videoControl, inputGate.canSendInput else { return false }
        do { try input.append(packet); acceptedLocalInteraction(); pumpWriter(); return true }
        catch { inputQueueSaturated(); return false }
    }

    private func inputQueueSaturated() {
        inputEpoch &+= 1; surface?.forgetHeldKeys()
        inputRecovery = true; status = NativeSessionInputGate.queueSaturatedStatus; pumpWriter()
    }

    func captureExplorerDrag(nonce: Data) async throws -> [NativeFileEntry] {
        guard let files, inputGate.canCaptureExplorerDrag(nonceCount: nonce.count, hasFiles: true, filesBusy: files.isBusy) else { throw NativeFileError.busy }
        let run = identity
        // This barrier shares the bounded ordered input queue with the accepted
        // left-down and moves. The file socket alone cannot authorize a drag.
        let hex = NativeFileClient.hex(nonce)
        let result = try await files.captureExplorer(nonce: hex) {
            guard run == identity, phase == .streaming, self.files === files,
                  send(Packet(kind: .explorerDrag, payload: nonce)) else { throw NativeFileError.cancelled }
        }
        guard run == identity, phase == .streaming, self.files === files, !Task.isCancelled else {
            files.cancelExplorer(nonce: hex); throw NativeFileError.closed
        }
        return result
    }

    @discardableResult func sendCommittedText(_ text: String) -> Bool {
        // Empty AppKit commits are a no-op, including while input is paused.
        guard !text.isEmpty else { return true }
        if consumeVideoResumeGesture() { return false }
        guard inputGate.canSendInput else { return false }
        let packet: Packet
        do { packet = try Input.text(text) }
        catch {
            // Reject the whole commit rather than silently dropping or splitting
            // it. Revoke queued/held input until an explicit desktop click.
            releaseInput(); status = NativeSessionInputGate.invalidTextStatus; return false
        }
        return send(packet)
    }

    /// Menus and presenter keyboard routing share this session-owned boundary.
    /// Preparation occurs even if local clipboard validation rejects the action.
    func performClipboardGesture(paste: Bool, clipboard override: ClipboardModel? = nil) {
        guard let clipboard = override ?? self.clipboard, prepareClipboardGesture() else { return }
        if paste { clipboard.pasteToRemote() } else { clipboard.copyFromRemote() }
    }

    /// A clipboard gesture may fail before any request reaches the host. Queue
    /// an ordered owned-input release before forgetting local modifier state,
    /// independently of validation, empty clipboards or send admission failure.
    /// Preserve an existing focus/recovery pause without pausing normal typing.
    @discardableResult func prepareClipboardGesture() -> Bool {
        if consumeVideoResumeGesture() { return false }
        guard inputGate.canPrepareClipboard else { return false }
        acceptedLocalInteraction(); clipboard?.cancel()
        let wasPaused = inputRecovery; inputEpoch &+= 1
        do { try input.appendReleaseBarrier() }
        catch {
            inputRecovery = true; surface?.forgetHeldKeys(); pumpWriter()
            status = NativeSessionInputGate.queueSaturatedStatus; return false
        }
        if !wasPaused { input.recover() }
        surface?.forgetHeldKeys(); pumpWriter(); return true
    }

    func releaseInput() {
        clipboard?.cancel()
        guard active else { return }
        inputEpoch &+= 1; input.revoke(); inputRecovery = true; surface?.forgetHeldKeys(); pumpWriter()
        if phase == .streaming {
            if displayBehind { updateStreamingStatus() }
            else { status = "Input paused. Click the desktop to resume." }
        }
    }

    func recoverInput() {
        guard !fileUIInputSuspended, phase == .streaming else { return }
        acceptedLocalInteraction()
        // The gesture that resumes video is consumed locally, never replayed.
        guard videoControl?.blocksInput != true else { return }
        input.recover(); inputRecovery = false; updateStreamingStatus()
    }

    /// Returning input wakes automatically paused video but is never replayed.
    /// Manual pause still requires the explicit Resume action.
    @discardableResult func consumeVideoResumeGesture(route: MacKeyboardRouting.Route) -> Bool {
        guard route == .interpretText || route == .physical else { return false }
        return consumeVideoResumeGesture()
    }

    @discardableResult func consumeVideoResumeGesture() -> Bool {
        guard inputGate.canResumeVideo else { return false }
        acceptedLocalInteraction(); return true
    }

    func setFileUIInputSuspended(_ suspended: Bool) {
        fileUIInputSuspended = suspended
        if suspended { acceptedLocalInteraction(); releaseInput() }
    }

    func pumpWriter() {
        guard !writerBusy, let channel, [.approval, .decoding, .streaming].contains(phase) else { return }
        writerBusy = true
        let id = identity
        writer = Task { [weak self] in
            guard let self else { return }
            do {
                while !Task.isCancelled, self.identity == id {
                    guard self.input.count > 0 || ContinuousClock.now - self.lastHeartbeat >= .seconds(2) else { break }
                    let epoch = self.inputEpoch
                    // The default scheduler returns immediately for an elapsed
                    // deadline. Always cross this seam so an injected barrier
                    // cannot disappear when a busy executor misses that window.
                    try await self.waitForInputDeadline(self.nextInput)
                    try Task.checkCancellation()
                    guard self.identity == id else { return }
                    guard self.inputEpoch == epoch else { continue }
                    // Select after pacing so moves received during the wait can
                    // coalesce to the newest position without crossing barriers.
                    let packet: Packet
                    if ContinuousClock.now - self.lastHeartbeat >= .seconds(2) { packet = Packet(kind: .heartbeat) }
                    else if let pending = self.input.pop() { packet = pending }
                    else { break }
                    if packet.kind == .videoControl {
                        do {
                            guard let packetReader = self.packetReader else { throw NativeFailure.state }
                            try await self.expectVideoControl(packetReader, VideoControlRequest(packet.payload))
                        } catch {
                            guard self.identity == id, !Task.isCancelled else { return }
                            self.connectionFailed(error); return
                        }
                        guard self.identity == id, !Task.isCancelled else { return }
                    }
                    try await channel.send(packet)
                    guard self.identity == id, !Task.isCancelled else { return }
                    if packet.kind == .heartbeat { self.lastHeartbeat = .now }
                    self.nextInput = .now + .milliseconds(2) // <=500 input envelopes/second
                }
                if self.identity == id { self.writerBusy = false }
            } catch { if self.identity == id { self.transportFailed(reason: .writeTransport) } }
        }
    }
}
