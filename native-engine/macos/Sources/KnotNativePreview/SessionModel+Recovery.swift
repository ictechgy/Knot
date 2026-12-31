// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import KnotNativeCore

extension SessionModel {
    var recoveryDevice: SavedNativeDevice? {
        NativeRecoveryPolicy.authorizedDevice(
            autoReconnect: autoReconnect,
            recovery: registeredRecovery,
            selected: selectedTrustedDevice,
            authenticatedEndpoint: authenticatedRecoveryEndpoint,
            savedDevices: savedDevices
        )
    }

    func scheduleReconnect(_ device: SavedNativeDevice) {
        guard !isSystemSleeping, !active, recoveryDevice == device else { return }
        let (delay, nextAttempt) = NativeRecoveryPolicy.nextBackoff(attempt: reconnectAttempt)
        reconnectAttempt = nextAttempt
        nextReconnectAt = Date().addingTimeInterval(TimeInterval(delay))
        beginConnectionActivity()
        status = NativeSessionStatusFormatter.reconnectScheduled(delaySeconds: delay)
        let run = identity
        reconnectTask = Task { [weak self] in
            guard let self else { return }
            do { try await self.waitForReconnect(.seconds(delay)) } catch { return }
            guard self.identity == run, !Task.isCancelled, !self.isSystemSleeping,
                  !self.active, self.recoveryDevice == device else { return }
            self.reconnectTask = nil; self.nextReconnectAt = nil; self.beginTrustedConnection(device)
        }
        recordRecovery(.retryScheduled)
    }

    func retryNow() {
        guard !isSystemSleeping, !active, hasPendingReconnect, let device = recoveryDevice else { return }
        reconnectTask?.cancel(); reconnectTask = nil
        wakeReconnectTask?.cancel(); wakeReconnectTask = nil
        nextReconnectAt = nil
        beginTrustedConnection(device)
    }

    func transportFailed(reason: NativeConnectionIssue = .transport) {
        diagnostics.record(reason)
        recordRecovery(.transportFailure)
        let device = recoveryDevice
        let message = NativeSessionStatusFormatter.transportFailure(
            hasRecoveryDevice: device != nil, hasSelectedTrustedDevice: selectedTrustedDevice != nil)
        close(message: message, failed: true, retainingActivity: device != nil && !isSystemSleeping)
        if let device, !isSystemSleeping, let authorization = selectedTrustedDevice,
           savedDevices.contains(authorization), device.hasSameCredential(as: authorization) {
            authenticatedRecoveryEndpoint = device
            registeredRecovery = .transient(authorization); scheduleReconnect(device)
        }
    }

    func clearAutomaticRecovery() {
        let cancelledRetry = reconnectTask != nil
        let cancelledWake: Bool
        if case .suspended = registeredRecovery { cancelledWake = true }
        else { cancelledWake = wakeReconnectTask != nil }
        registeredRecovery = nil
        nextReconnectAt = nil
        reconnectTask?.cancel(); reconnectTask = nil
        wakeReconnectTask?.cancel(); wakeReconnectTask = nil
        if cancelledRetry { recordRecovery(.retryCancelled) }
        if cancelledWake { recordRecovery(.wakeCancelled) }
    }

    func recordRecovery(_ event: NativeRecoveryEvent) {
        diagnostics.recordRecovery(event, snapshot: NativeRecoverySnapshot(autoReconnect: autoReconnect,
            credential: recoveryCredential, isSystemSleeping: isSystemSleeping,
            intent: registeredRecovery?.intent ?? .none,
            scheduled: reconnectTask != nil || wakeReconnectTask != nil, attempt: reconnectAttempt))
    }

    func beginConnectionActivity() {
        guard connectionActivity == nil, !isSystemSleeping else { return }
        connectionActivity = makeConnectionActivity?()
    }

    func endConnectionActivity() {
        connectionActivity?.stop(); connectionActivity = nil
    }

    func systemWillSleep() {
        guard !isSystemSleeping else { return }
        let candidate = NativeRecoveryPolicy.sleepCandidate(
            recovery: registeredRecovery,
            active: active,
            wakeScheduled: wakeReconnectTask != nil,
            authorizedDevice: recoveryDevice
        )
        let hadConnection = active || hasPendingReconnect || candidate != nil
        isSystemSleeping = true
        recordRecovery(.willSleep)
        if hadConnection {
            close(message: NativeSessionStatusFormatter.sleepClose(hasCandidate: candidate != nil), failed: false)
        } else { clearAutomaticRecovery() }
        if let candidate, let authorization = selectedTrustedDevice,
           savedDevices.contains(authorization), candidate.hasSameCredential(as: authorization) {
            authenticatedRecoveryEndpoint = candidate; registeredRecovery = .suspended(authorization)
            recordRecovery(.willSleep)
        }
    }

    func systemDidWake() {
        guard isSystemSleeping else { recordRecovery(.didWake); return }
        isSystemSleeping = false
        recordRecovery(.didWake)
        guard case .suspended = registeredRecovery, let device = recoveryDevice else {
            clearAutomaticRecovery(); return
        }
        let run = UUID(); identity = run
        beginConnectionActivity()
        status = "네트워크 복귀를 기다린 뒤 등록된 PC에 다시 연결해요…"
        wakeReconnectTask = Task { [weak self] in
            guard let self else { return }
            do { try await self.waitForWakeReadiness() } catch { return }
            guard self.identity == run, !Task.isCancelled, !self.isSystemSleeping,
                  !self.active, case .suspended = self.registeredRecovery,
                  self.recoveryDevice == device else { return }
            self.wakeReconnectTask = nil; self.reconnectAttempt = 0
            self.recordRecovery(.wakeStarted)
            // The trusted client issues a fresh challenge; no one-use invitation
            // or previous media/sidecar capability survives close().
            self.beginTrustedConnection(device)
        }
        recordRecovery(.wakeScheduled)
    }

    func connectionFailed(_ error: any Error) {
        guard let outcome = NativeSessionDeadlinePolicy.connectionFailureOutcome(
            for: error, hasSelectedTrustedDevice: selectedTrustedDevice != nil) else {
            transportFailed(); return
        }
        diagnostics.record(outcome.issue)
        if outcome.clearSelectedDevice { selectedTrustedDevice = nil }
        fail(outcome.message)
    }

    func handleHostError(_ code: String) {
        let issue = NativeRecoveryPolicy.issue(forHostErrorCode: code)
        if NativeRecoveryPolicy.shouldRetryHostError(phaseIsApproval: phase == .approval, hasRecoveryDevice: recoveryDevice != nil, code: code) {
            transportFailed(reason: issue)
        } else {
            diagnostics.record(issue)
            fail(code == "protocol" && phase == .approval
                ? NativeSessionStatusFormatter.protocolApprovalUpgrade
                : NativeRecoveryPolicy.hostErrorMessage(code))
        }
    }

    func startTicker(id: UUID) {
        ticker = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(100))
                guard let self, self.identity == id, !Task.isCancelled else { return }
                let now = ContinuousClock.now
                guard self.checkDeadlines(now: now) else { return }
                if now - self.lastHeartbeat >= .seconds(2) { self.reportReceiverPressure(now: now); self.pumpWriter() }
            }
        }
    }

    /// The feedback interval is separate from the UI's continuous-stall notice.
    /// Keeping the existing one-byte protocol avoids changing stream schemas.
    func reportReceiverPressure(now: ContinuousClock.Instant = .now) {
        guard phase == .streaming, videoControl?.blocksInput != true else { return }
        quality?.reportPressure(displayBehind || receiverPressure.isOverloaded(at: now), now: now)
    }

    /// Shared by the real ticker and inert lifecycle tests; host activity cannot
    /// indefinitely extend approval or the first decoded-image deadline.
    func checkDeadlines(now: ContinuousClock.Instant) -> Bool {
        guard active else { return false }
        let input = NativeSessionDeadlineInput(
            phaseIsApproval: phase == .approval, phaseIsDecoding: phase == .decoding,
            connectedAt: connectedAt, readyAt: readyAt, lastIncoming: lastIncoming,
            videoControlPending: videoControl?.pending != nil,
            videoControlPendingBegan: videoControl?.pendingBegan,
            videoControlResetBegan: videoControl?.resetBegan, now: now
        )
        let verdict = NativeSessionDeadlinePolicy.evaluate(input)
        if let terminal = NativeSessionDeadlinePolicy.terminalFailure(for: verdict) {
            diagnostics.record(terminal.issue); fail(terminal.message); return false
        }
        videoControl?.tick()
        if phase == .streaming, let control = videoControl, !control.isApplying, !control.isPaused,
           videoIdle.shouldPause(minutes: idleVideoMinutes, backgroundOnly: idleVideoBackgroundOnly, now: now) {
            control.pause(manual: false)
        }
        if verdict == .silenceTimeout { transportFailed(reason: .silenceDeadline); return false }
        return true
    }

    func presentationFailed() {
        guard [.decoding, .streaming].contains(phase) else { return }
        diagnostics.record(.presentation)
        fail("The native display stopped. Create a new invitation to reconnect.")
    }

    func armPresentationFailure() {
        let id = identity
        surface?.onFailure = { [weak self] in
            guard let self, self.identity == id else { return }
            self.presentationFailed()
        }
    }

    func fail(_ message: String) { close(message: message, failed: true) }
}
