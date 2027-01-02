// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import KnotNativeApple
import KnotNativeCore

extension SessionModel {
    func prepareForUpdate() {
        // UI selection may outlive a terminal failure. It does not authorize
        // reconnecting after the updater restarts the app.
        let candidate = NativeUpdateResumeStore.candidate(
            recovery: registeredRecovery, active: active,
            hasPendingReconnect: hasPendingReconnect, authorizedDevice: recoveryDevice)
        let expiry = candidate == nil ? 0 : Date().addingTimeInterval(NativeUpdateResumeStore.windowSeconds).timeIntervalSince1970
        writeUpdateResume(candidate?.id, expiry)
        disconnect()
    }

    func resumeAfterUpdateIfRequested() {
        guard let (id, expiry) = takeUpdateResume(), autoReconnect,
              NativeUpdateResumeStore.isValidWindow(expiry: expiry, now: Date().timeIntervalSince1970) else { return }
        connectSaved(id)
    }

    /// Only an explicit foreground button calls the interactive adapter. Startup,
    /// number adoption, retry and wake use the noninteractive adapter exclusively.
    func authorizeSavedDeviceStorage() {
        guard !isAuthorizingSavedDeviceStorage, registrationTask == nil,
              let authorizeDeviceStorage else { return }
        isAuthorizingSavedDeviceStorage = true
        let run = identity
        storageAuthorizationTask = Task { [weak self] in
            let result: Result<[SavedNativeDevice], Error>
            do { result = .success(try await authorizeDeviceStorage()) }
            catch { result = .failure(error) }
            guard let self else { return }
            self.storageAuthorizationTask = nil; self.isAuthorizingSavedDeviceStorage = false
            // A completed OS dialog cannot reselect a PC after a disconnect,
            // sleep, or another connection changed the session identity.
            guard self.identity == run, !Task.isCancelled else { return }
            self.refreshSavedDevices(using: { try result.get() })
        }
    }

    func refreshSavedDevices() {
        guard !isAuthorizingSavedDeviceStorage else { return }
        refreshSavedDevices(using: loadSavedDevices)
    }

    func refreshSavedDevices(using loader: @escaping @MainActor @Sendable () throws -> [SavedNativeDevice]) {
        do {
            savedDevices = try readDeviceStore(using: loader)
            lastAuthenticatedEndpoints = lastAuthenticatedEndpoints.filter { id, cached in
                savedDevices.contains { $0.id == id && $0.hasSameCredential(as: cached) }
            }
            if registrationNeedsRetry { savedDeviceStorageMessage = NativeSessionStatusFormatter.storageRetryHint }
            // A successful refresh can observe a removal or replacement made
            // by another app instance. Retire the old target immediately so a
            // completed retry task cannot keep its UI/activity ownership alive.
            if let selectedTrustedDevice, !savedDevices.contains(selectedTrustedDevice) {
                diagnostics.record(.trust)
                close(message: NativeSessionStatusFormatter.storageChanged, failed: true)
                self.selectedTrustedDevice = nil
            }
        }
        catch { status = NativeSessionStatusFormatter.storageLoadFailed }
    }

    func connectSaved(_ id: String) {
        guard !active, !isSystemSleeping, !isAuthorizingSavedDeviceStorage, let device = savedDevices.first(where: { $0.id == id }) else { return }
        clearAutomaticRecovery(); endConnectionActivity(); reconnectAttempt = 0
        guard Invitation.validViewerLabel(viewerLabel) else {
            phase = .failed; status = NativeSessionStatusFormatter.invalidViewerLabel; return
        }
        reconnectMethod = .registered
        registrationNeedsRetry = false; savedDeviceStorageMessage = nil
        let route = lastAuthenticatedEndpoints[id].flatMap { $0.hasSameCredential(as: device) ? $0 : nil }
        selectedTrustedDevice = device
        authenticatedRecoveryEndpoint = route
        recoveryCredential = route != nil && route?.address != device.address ? .authenticatedEndpoint : .saved
        pendingRegistration = nil
        beginTrustedConnection(route ?? device)
    }

    func rememberAuthenticatedEndpointIfChanged() {
        guard let existing = selectedTrustedDevice,
              let updated = authenticatedRecoveryEndpoint,
              updated.hasSameCredential(as: existing),
              updated.address != existing.address else { return }
        // Keep the persisted Keychain record unchanged; remember the verified
        // route in memory so manual "My PC -> Connect" reaches the new IP.
        lastAuthenticatedEndpoints[existing.id] = updated
    }

    func prepareForNewTarget() {
        guard !active, !isSystemSleeping else { return }
        // Discovery/selection is an explicit departure from the old target,
        // including its continuing transport recovery.
        disconnect(); invitation = nil; numberAuthorized = false
    }

    func beginTrustedConnection(_ device: SavedNativeDevice) {
        guard !active, !isSystemSleeping,
              let authorization = selectedTrustedDevice, savedDevices.contains(authorization),
              device.hasSameCredential(as: authorization) else { return }
        nextReconnectAt = nil
        beginConnectionActivity()
        registeredRecovery = autoReconnect ? .current(authorization) : nil
        let id = UUID(); identity = id; phase = .connecting
        status = "등록된 PC와 보안 연결을 확인하고 있어요…"
        recordRecovery(.retryStarted)
        let probeAddresses = EndpointRoutePlanner.probeCandidates(
            primary: device.address,
            recent: device.recentAddresses + authorization.recentAddresses
        )
        let ordered = probeAddresses.isEmpty ? [device.address] : probeAddresses
        do {
            let firstTarget = ordered[0] == device.address ? device : try device.withRouteAddress(ordered[0])
            let firstClient = try makeTrustedClient(firstTarget, viewerLabel); trustedClient = firstClient
            trustedTask = Task { [weak self] in
                guard let self else { return }
                var activeTarget = firstTarget
                var activeClient: any NativeTrustedConnecting = firstClient
                for index in ordered.indices {
                    guard self.identity == id, !Task.isCancelled else { return }
                    do {
                        if index > 0 {
                            activeTarget = ordered[index] == device.address ? device : try device.withRouteAddress(ordered[index])
                            activeClient = try self.makeTrustedClient(activeTarget, self.viewerLabel)
                            self.trustedClient = activeClient
                        }
                        guard let invitation = try await activeClient.connect() else { throw NativeFailure.trust }
                        guard self.identity == id, !Task.isCancelled else { return }
                        self.trustedClient = nil; self.trustedTask = nil
                        if activeTarget.address != authorization.address {
                            self.authenticatedRecoveryEndpoint = activeTarget
                            self.lastAuthenticatedEndpoints[authorization.id] = activeTarget
                        }
                        self.invitation = invitation; self.numberAuthorized = true; self.phase = .idle
                        self.startConnection()
                        return
                    } catch {
                        guard self.identity == id, !Task.isCancelled else { return }
                        self.trustedClient = nil
                        let hasFallback = index + 1 < ordered.count
                        // Only transport/reachability failures fall through to another route;
                        // pin mismatch, policy, trust, and protocol errors fail closed immediately.
                        if hasFallback && (error as? NativeFailure) == .transport { continue }
                        self.trustedTask = nil
                        self.connectionFailed(error)
                        return
                    }
                }
            }
        } catch { connectionFailed(error) }
    }

    func forgetSaved(_ id: String) {
        guard !isAuthorizingSavedDeviceStorage else { return }
        guard let device = savedDevices.first(where: { $0.id == id }) else { return }
        let wasSelected = selectedTrustedDevice?.id == id
        // Revoke this connection/recovery immediately on the owner's request,
        // even if removing the persistent local credential subsequently fails.
        if wasSelected { disconnect() }
        // The local credential is removed even when the host is offline. The
        // Windows device list offers independent, immediate server revocation.
        do { try removeSavedDevice(id); savedDevices.removeAll { $0.id == id }; lastAuthenticatedEndpoints.removeValue(forKey: id) }
        catch {
            noteDeviceStorageFailure(error)
            savedDeviceStorageMessage = NativeRecoveryPolicy.storageFailureMessage(error, prefix: "키체인에서 PC 등록을 해제하지 못했어요.")
            if wasSelected {
                phase = .failed
                status = "연결은 종료했지만 키체인에서 PC 등록을 해제하지 못했어요. 다시 시도하세요."
            } else { status = "키체인에서 PC 등록을 해제하지 못했어요." }
            return
        }
        Task { [weak self, viewerLabel, makeTrustedClient] in
            if let client = try? makeTrustedClient(device, viewerLabel) {
                _ = try? await client.connect(revoke: true)
            }
            if self?.selectedTrustedDevice?.id == id { self?.disconnect() }
        }
    }

    func registerConnectedDevice(_ invitation: Invitation) {
        guard rememberThisPC, numberAuthorized, selectedTrustedDevice == nil else { return }
        guard !isAuthorizingSavedDeviceStorage else { return }
        pendingRegistration = nil
        do {
            let stored = try readDeviceStore()
            let adoption = NativeEnrollmentAdoption.resolve(
                invitation: invitation, savedDevices: stored, storeUnavailable: false, rememberThisPC: true)
            if adoption.adoptedExisting, let existing = adoption.selectedDevice {
                savedDevices = stored; selectedTrustedDevice = existing; authenticatedRecoveryEndpoint = adoption.authenticatedEndpoint
                registrationNeedsRetry = false; savedDeviceStorageMessage = nil
                recoveryCredential = adoption.credential
                registeredRecovery = autoReconnect ? .current(existing) : nil
                recordRecovery(adoption.event)
                updateStreamingStatus(); return
            }
            if adoption.credential == .ambiguous {
                recoveryCredential = .ambiguous; recordRecovery(.numberAmbiguous)
                status = NativeSessionStatusFormatter.ambiguousRegistration; return
            }
            guard stored.count < 16 else { status = NativeSessionStatusFormatter.registrationLimitReached; return }
            // Production verifies readable storage, creating an empty item only
            // if absent. Never rewrite this earlier snapshot as a write probe:
            // another app copy may have edited it. Final write+readback below
            // remains the authority gate; preparation is not a transaction.
            try prepareDeviceStorage?()
            let device = try NativeTrustedClient.newDevice(invitation: invitation, name: savedDeviceLabel)
            let run = identity
            recordRecovery(.registrationStarted)
            registrationTask = Task { [weak self, registerDevice, makeTrustedClient, viewerLabel] in
                var remoteRegistered = false
                var stage: NativeRegistrationFailureStage = .remoteRegister
                do {
                    try await registerDevice(device, viewerLabel, invitation)
                    remoteRegistered = true
                    guard let self, self.identity == run, !Task.isCancelled else {
                        // Run compensation detached so cancellation of registrationTask does not abort the revoke network call.
                        Task.detached { [makeTrustedClient, viewerLabel] in
                            if let client = try? makeTrustedClient(device, viewerLabel) {
                                _ = try? await client.connect(revoke: true)
                            }
                        }
                        return
                    }
                    stage = .localWrite
                    var devices = try self.readDeviceStore()
                    devices.removeAll { $0.id == device.id }
                    guard devices.count < 16 else { throw NativeFailure.state }
                    devices.append(device)
                    try self.persistDeviceStore(devices, stage: &stage)
                    self.savedDevices = devices; self.selectedTrustedDevice = device; self.registrationTask = nil
                    self.authenticatedRecoveryEndpoint = nil; self.recoveryCredential = .saved
                    self.registeredRecovery = self.autoReconnect ? .current(device) : nil
                    self.registrationNeedsRetry = false; self.savedDeviceStorageMessage = nil
                    self.recordRecovery(.registrationSaved)
                    self.updateStreamingStatus()
                } catch {
                    let isRestorePolicyOnly = (error as? NativeDeviceKeychainFailure)?.operation == .restoreInteractionPolicy
                    if let self, self.identity == run, !Task.isCancelled {
                        self.registrationNeedsRetry = true
                        if stage != .remoteRegister { self.noteDeviceStorageFailure(error) }
                        let message = NativeRecoveryPolicy.registrationFailureMessage(stage: stage, error: error)
                        self.savedDeviceStorageMessage = message; self.status = message
                        self.registrationTask = nil; self.recordRecovery(.registrationFailed)
                    }
                    // Only compensate when local persistence itself failed (never on readback
                    // or post-write policy restore where the credential was already saved).
                    if remoteRegistered && stage == .localWrite && !isRestorePolicyOnly {
                        Task.detached { [weak self, makeTrustedClient, viewerLabel] in
                            guard let client = try? makeTrustedClient(device, viewerLabel) else { return }
                            do {
                                _ = try await client.connect(revoke: true)
                                await MainActor.run {
                                    guard let self, self.identity == run, self.registrationNeedsRetry else { return }
                                    let updated = NativeRecoveryPolicy.registrationFailureMessage(
                                        stage: .localWrite, error: error, compensationRevoked: true)
                                    self.savedDeviceStorageMessage = updated; self.status = updated
                                }
                            } catch {}
                        }
                    }
                }
            }
        } catch {
            registrationNeedsRetry = true
            noteDeviceStorageFailure(error)
            let message = NativeRecoveryPolicy.registrationFailureMessage(stage: .prepareLocal, error: error)
            savedDeviceStorageMessage = message; status = message
            recordRecovery(.registrationFailed)
        }
    }

    func persistDeviceStore(_ devices: [SavedNativeDevice], stage: inout NativeRegistrationFailureStage) throws {
        guard !isAuthorizingSavedDeviceStorage else { throw NativeFailure.state }
        stage = .localWrite
        try saveSavedDevices(devices)
        // Do not advertise recovery until a fresh read returns the exact bytes'
        // decoded credentials, including id, pin and secret.
        stage = .localReadback
        guard try readDeviceStore() == devices else { throw NativeFailure.trust }
    }

    func readDeviceStore(using loader: (@MainActor @Sendable () throws -> [SavedNativeDevice])? = nil) throws -> [SavedNativeDevice] {
        guard !isAuthorizingSavedDeviceStorage else { throw NativeFailure.state }
        do {
            let devices = try (loader ?? loadSavedDevices)()
            savedDeviceLoadUnavailable = false
            if !registrationNeedsRetry { savedDeviceStorageMessage = nil }
            recordRecovery(.savedDevicesLoaded)
            return devices
        } catch {
            savedDeviceLoadUnavailable = true
            if selectedTrustedDevice == nil { recoveryCredential = .storeUnavailable }
            noteDeviceStorageFailure(error)
            savedDeviceStorageMessage = NativeRecoveryPolicy.storageFailureMessage(error,
                prefix: "등록된 PC를 읽지 못했어요. 새 번호로 연결해도 자동 재연결은 준비되지 않아요.")
            recordRecovery(.savedDevicesLoadFailed); throw error
        }
    }

    func noteDeviceStorageFailure(_ error: Error) {
        if let failure = error as? NativeDeviceKeychainFailure { diagnostics.recordKeychainFailure(failure) }
    }
}
