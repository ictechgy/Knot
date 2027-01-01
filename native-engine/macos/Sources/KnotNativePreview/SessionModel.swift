// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import Combine
import CoreVideo
import KnotNativeCore

@MainActor
final class SessionModel: ObservableObject {
    typealias ClipboardFactory = @MainActor (@escaping (Packet) -> Bool) -> ClipboardModel
    typealias VideoControlExpectation = @Sendable (NativePacketReader, VideoControlRequest) async throws -> Void
    enum Phase: Equatable { case idle, connecting, approval, decoding, streaming, failed }
    enum ReconnectMethod: Equatable { case registered, number, invitation }
    @Published var phase: Phase = .idle
    @Published var status = "Paste a fresh invitation, review its target and certificate, then connect."
    @Published var invitation: Invitation?
    @Published var videoSize = CGSize(width: 1920, height: 1080)
    @Published var inputRecovery = false
    @Published var textMode = true
    @Published var macShortcuts = true
    @Published var rememberThisPC = false
    @Published var savedDeviceLabel = "Windows PC"
    @Published var autoReconnect = true {
        didSet {
            if !autoReconnect {
                let wasRecovering = registeredRecovery?.isRecovering == true
                clearAutomaticRecovery()
                recordRecovery(.recoveryDisabled)
                if !active {
                    endConnectionActivity()
                    if wasRecovering { status = "자동 재연결을 껐어요. ‘내 PC’에서 직접 다시 연결할 수 있어요." }
                }
            }
            else if active, let device = selectedTrustedDevice, savedDevices.contains(device) {
                registeredRecovery = .current(device)
                recordRecovery(.recoveryEnabled)
            }
        }
    }
    @Published var savedDevices: [SavedNativeDevice] = []
    // A persistent warning must survive streaming/status refreshes. A connected
    // desktop alone is not evidence that its recovery credential was saved.
    @Published var savedDeviceStorageMessage: String?
    var registrationNeedsRetry = false
    @Published var isAuthorizingSavedDeviceStorage = false
    var storageAuthorizationTask: Task<Void, Never>?
    @Published private(set) var clipboard: ClipboardModel?
    @Published private(set) var quality: QualityModel?
    @Published private(set) var videoControl: VideoControlModel?
    @Published private(set) var hostCapabilities: HostCapabilities?
    @Published var idleVideoMinutes = 10 {
        didSet { if !NativeVideoIdlePolicy.allowedMinutes.contains(idleVideoMinutes) { idleVideoMinutes = 10 } }
    }
    @Published var idleVideoBackgroundOnly = true
    var videoIdle = NativeVideoIdlePolicy()
    var videoEpoch: UInt64 = 0
    var packetReader: NativePacketReader?
    var videoControlObservation: AnyCancellable?
    @Published private(set) var audio: NativeAudioSession?
    let makeClipboard: ClipboardFactory
    let makeAudioSession: (@MainActor @Sendable (Invitation) throws -> NativeAudioSession)?
    let makeConnectionActivity: (@MainActor () -> any NativeConnectionActivityHolding)?
    var connectionActivity: (any NativeConnectionActivityHolding)?
    let diagnostics = NativeConnectionDiagnostics()
    let writeUpdateResume: @MainActor @Sendable (String?, TimeInterval) -> Void
    let takeUpdateResume: @MainActor @Sendable () -> (String, TimeInterval)?
    var selectedTrustedDevice: SavedNativeDevice?
    // Selection is the exact persisted authorization record. A fresh number
    // can authorize another endpoint for this session without editing it.
    var authenticatedRecoveryEndpoint: SavedNativeDevice?
    var lastAuthenticatedEndpoints: [String: SavedNativeDevice] = [:]
    var savedDeviceLoadUnavailable = false
    var recoveryCredential: NativeRecoveryCredential = .none
    var pendingRegistration: Invitation?
    var trustedClient: (any NativeTrustedConnecting)?
    var trustedTask: Task<Void, Never>?
    var registrationTask: Task<Void, Never>?
    var reconnectTask: Task<Void, Never>?
    var wakeReconnectTask: Task<Void, Never>?
    // Selection is presentation state and can survive a terminal failure. Only
    // this explicit intent authorizes automatic recovery of the current PC.
    var registeredRecovery: NativeRegisteredRecovery?
    @Published var isSystemSleeping = false
    @Published var nextReconnectAt: Date?
    var reconnectAttempt = 0
    var reconnectAttemptCount: Int { reconnectAttempt }
    var hasPendingReconnect: Bool {
        if reconnectTask != nil || wakeReconnectTask != nil { return true }
        // No task runs while asleep, but the suspended intent still owns the
        // connection UI until wake or an explicit cancellation.
        guard isSystemSleeping, case .suspended = registeredRecovery else { return false }
        return recoveryDevice != nil
    }
    let makeTrustedClient: @Sendable (SavedNativeDevice, String) throws -> any NativeTrustedConnecting
    let waitForReconnect: @MainActor @Sendable (Duration) async throws -> Void
    let waitForWakeReadiness: @MainActor @Sendable () async throws -> Void
    let removeSavedDevice: @MainActor @Sendable (String) throws -> Void
    let loadSavedDevices: @MainActor @Sendable () throws -> [SavedNativeDevice]
    let reloadSavedDevicesForNumber: (@MainActor @Sendable () throws -> [SavedNativeDevice])?
    let saveSavedDevices: @MainActor @Sendable ([SavedNativeDevice]) throws -> Void
    let authorizeDeviceStorage: (@MainActor @Sendable () async throws -> [SavedNativeDevice])?
    let prepareDeviceStorage: (@MainActor @Sendable () throws -> Void)?
    let registerDevice: @MainActor @Sendable (SavedNativeDevice, String, Invitation) async throws -> Void
    @Published var showFullscreenControls = false
    @Published var numberAuthorized = false
    @Published private(set) var files: FileTransferModel?
    var fileUIInputSuspended = false
    // Presentation guidance survives revocation; it is never authorization.
    var reconnectMethod: ReconnectMethod = .number
    @Published var viewerLabel = "My Mac"
    weak var surface: (any NativePresenter)? {
        didSet {
            oldValue?.onFailure = nil
            if [.decoding, .streaming].contains(phase) { armPresentationFailure() }
        }
    }
    var channel: (any NativeChannel)?
    let makeChannel: @Sendable (Invitation) throws -> any NativeChannel
    let waitForInputDeadline: @MainActor @Sendable (ContinuousClock.Instant) async throws -> Void
    var reader: Task<Void, Never>?
    var writer: Task<Void, Never>?
    var ticker: Task<Void, Never>?
    var decoder: (any NativeVideoDecoding)?
    let makeDecoder: @MainActor (VideoProfile) -> any NativeVideoDecoding
    let expectVideoControl: VideoControlExpectation
    var input = InputBuffer()
    var identity = UUID()
    var connectedAt = ContinuousClock.now
    var lastIncoming = ContinuousClock.now
    var lastHeartbeat = ContinuousClock.now
    var readyAt = ContinuousClock.now
    var nextInput = ContinuousClock.now
    var writerBusy = false
    var inputEpoch: UInt64 = 0
    var inputRevision: UInt64 { inputEpoch }
    var presentationBackpressureSince: ContinuousClock.Instant?
    var displayBehind = false
    var receiverPressure = ReceiverPressureWindow()
    var active: Bool { [.connecting, .approval, .decoding, .streaming].contains(phase) }

    init(makeDecoder: @escaping @MainActor (VideoProfile) -> any NativeVideoDecoding = { NativeDecoder(width: $0.width, height: $0.height) },
         makeChannel: @escaping @Sendable (Invitation) throws -> any NativeChannel = { try TLSChannel(invitation: $0) },
         expectVideoControl: @escaping VideoControlExpectation = { try await $0.expectVideoControl($1) },
         waitForInputDeadline: @escaping @MainActor @Sendable (ContinuousClock.Instant) async throws -> Void = { deadline in
             if ContinuousClock.now < deadline { try await Task.sleep(until: deadline) }
         },
         makeTrustedClient: @escaping @Sendable (SavedNativeDevice, String) throws -> any NativeTrustedConnecting = { try NativeTrustedClient(device: $0, viewerName: $1) },
         waitForReconnect: @escaping @MainActor @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
         waitForWakeReadiness: @escaping @MainActor @Sendable () async throws -> Void = { try await Task.sleep(for: .seconds(2)) },
         initialSavedDevices: [SavedNativeDevice] = [], initialRegisteredDevice: SavedNativeDevice? = nil,
         removeSavedDevice: @escaping @MainActor @Sendable (String) throws -> Void = { try NativeDeviceKeychain.remove($0) },
         loadSavedDevices: @escaping @MainActor @Sendable () throws -> [SavedNativeDevice] = { try NativeDeviceKeychain.load() },
         saveSavedDevices: @escaping @MainActor @Sendable ([SavedNativeDevice]) throws -> Void = { try NativeDeviceKeychain.save($0) },
         registerDevice: @escaping @MainActor @Sendable (SavedNativeDevice, String, Invitation) async throws -> Void = { device, name, invitation in
             try await NativeTrustedClient(device: device, viewerName: name).register(invitation: invitation)
         },
         makeAudioSession: (@MainActor @Sendable (Invitation) throws -> NativeAudioSession)? = nil,
         makeConnectionActivity: (@MainActor () -> any NativeConnectionActivityHolding)? = nil,
         reloadSavedDevicesForNumber: (@MainActor @Sendable () throws -> [SavedNativeDevice])? = nil,
         authorizeDeviceStorage: (@MainActor @Sendable () async throws -> [SavedNativeDevice])? = nil,
         prepareDeviceStorage: (@MainActor @Sendable () throws -> Void)? = nil,
         writeUpdateResume: @escaping @MainActor @Sendable (String?, TimeInterval) -> Void = NativeUpdateResumeStore.defaultWrite,
         takeUpdateResume: @escaping @MainActor @Sendable () -> (String, TimeInterval)? = NativeUpdateResumeStore.defaultTake,
         makeClipboard: @escaping ClipboardFactory = { ClipboardModel(send: $0) }) {
        self.makeDecoder = makeDecoder; self.expectVideoControl = expectVideoControl
        self.makeClipboard = makeClipboard
        self.writeUpdateResume = writeUpdateResume; self.takeUpdateResume = takeUpdateResume
        self.makeChannel = makeChannel
        self.makeAudioSession = makeAudioSession
        self.makeConnectionActivity = makeConnectionActivity
        self.reloadSavedDevicesForNumber = reloadSavedDevicesForNumber
        self.authorizeDeviceStorage = authorizeDeviceStorage
        self.prepareDeviceStorage = prepareDeviceStorage
        self.waitForInputDeadline = waitForInputDeadline
        self.makeTrustedClient = makeTrustedClient; self.waitForReconnect = waitForReconnect
        self.waitForWakeReadiness = waitForWakeReadiness; self.removeSavedDevice = removeSavedDevice
        self.loadSavedDevices = loadSavedDevices; self.saveSavedDevices = saveSavedDevices; self.registerDevice = registerDevice
        // Explicit fixture inputs; initialization never opens Keychain/network.
        savedDevices = Array(initialSavedDevices.prefix(16))
        selectedTrustedDevice = initialRegisteredDevice
        if initialRegisteredDevice != nil { reconnectMethod = .registered }
        registeredRecovery = initialRegisteredDevice.map(NativeRegisteredRecovery.current)
        recoveryCredential = initialRegisteredDevice == nil ? .none : .saved
    }

    private func resetForManualInvitation() {
        clearAutomaticRecovery(); endConnectionActivity(); identity = UUID(); reconnectAttempt = 0
        selectedTrustedDevice = nil; pendingRegistration = nil
        authenticatedRecoveryEndpoint = nil; recoveryCredential = .none
        recordRecovery(.invitationTemporary)
        reconnectMethod = .invitation; numberAuthorized = false
    }

    func review(_ secret: String) {
        guard !active, !isSystemSleeping else { return }
        resetForManualInvitation()
        do { invitation = try Invitation(secret); phase = .idle; status = "Review the private address and exact certificate pin below. Trust lasts for this connection only." }
        catch { invitation = nil; phase = .failed; status = "Invalid invitation. Ask the host to create a fresh native invitation." }
    }

    func connect() {
        guard !active, !isSystemSleeping else { return }
        resetForManualInvitation()
        startConnection()
    }

    func connectAuthenticated(_ enrollment: AuthenticatedEnrollment) {
        guard !active, !isSystemSleeping, !isAuthorizingSavedDeviceStorage else { return }
        clearAutomaticRecovery(); endConnectionActivity(); identity = UUID()
        guard ContinuousClock.now < enrollment.expiresAt, Invitation.validViewerLabel(enrollment.viewerName) else {
            close(message: "Invitation was rejected or expired. Create a new invitation.", failed: true, numberConnection: true); return
        }
        let authenticatedInvitation = enrollment.offer.invitation
        if savedDeviceLoadUnavailable, let reloadSavedDevicesForNumber {
            // Only production opts into this store adapter. Default models and
            // fixtures cannot acquire Keychain effects through fresh enrollment.
            do {
                savedDevices = try readDeviceStore(using: reloadSavedDevicesForNumber)
            } catch { /* readDeviceStore retains the actionable storage failure. */ }
        }
        let adoption = NativeEnrollmentAdoption.resolve(
            invitation: authenticatedInvitation, savedDevices: savedDevices,
            storeUnavailable: savedDeviceLoadUnavailable, rememberThisPC: rememberThisPC)
        selectedTrustedDevice = adoption.selectedDevice
        authenticatedRecoveryEndpoint = adoption.authenticatedEndpoint
        if adoption.adoptedExisting { registrationNeedsRetry = false; savedDeviceStorageMessage = nil }
        recoveryCredential = adoption.credential
        registeredRecovery = autoReconnect ? selectedTrustedDevice.map(NativeRegisteredRecovery.current) : nil
        reconnectAttempt = 0
        // An already saved identity needs a fresh proof on recovery, never an
        // implicit re-registration or key rotation, even when Remember is on.
        pendingRegistration = adoption.shouldPendingRegister ? authenticatedInvitation : nil
        recordRecovery(adoption.event)
        if !autoReconnect { recordRecovery(.recoveryDisabled) }
        invitation = authenticatedInvitation
        viewerLabel = enrollment.viewerName
        numberAuthorized = true
        startConnection()
    }

    func startConnection() {
        guard !isSystemSleeping else { return }
        reconnectTask?.cancel(); reconnectTask = nil
        guard !active, let invitation else { return }
        let label = viewerLabel
        guard Invitation.validViewerLabel(label) else { fail(NativeSessionStatusFormatter.invalidViewerLabel); return }
        beginConnectionActivity()
        let id = UUID(); identity = id; phase = .connecting; status = "Checking the secure connection…"
        input = InputBuffer(); inputRecovery = false
        videoEpoch = 0; videoIdle.reset(now: .now)
        presentationBackpressureSince = nil; displayBehind = false; receiverPressure.reset()
        connectedAt = .now; lastIncoming = .now; lastHeartbeat = .now
        reader = Task { [weak self] in
            guard let self, !Task.isCancelled, self.identity == id else { return }
            do {
                let transport = try self.makeChannel(invitation); self.channel = transport
                try await transport.start()
                guard self.identity == id, !Task.isCancelled else { transport.close(); return }
                self.status = "Sending the connection request…"
                // This write completes before the sole post-Hello writer starts.
                try await transport.send(invitation.hello(name: label, videoControlVersion: 1, capabilitiesVersion: 1))
                guard self.identity == id, !Task.isCancelled else { transport.close(); return }
                self.invitation = nil // one-use token must not become reusable trust
                self.connectedAt = .now
                self.lastIncoming = .now
                self.phase = .approval
                self.status = NativeSessionStatusFormatter.approvalWait(numberAuthorized: self.numberAuthorized)
                self.startTicker(id: id)
                let packets = NativePacketReader(channel: transport, videoControlVersion: 1, capabilitiesVersion: 1)
                self.packetReader = packets
                while !Task.isCancelled, self.identity == id {
                    let budget = NativeSessionDeadlinePolicy.silenceBudget(
                        phaseIsApproval: self.phase == .approval,
                        videoControlPending: self.videoControl?.pending != nil
                    )
                    let incoming = try await packets.next(timeout: budget)
                    guard self.identity == id, !Task.isCancelled else { return }
                    self.lastIncoming = .now
                    switch incoming {
                    case .ready(let ready):
                        self.hostCapabilities = ready.hostCapabilities
                        if ready.clipboardVersion == 1 {
                            self.clipboard = self.makeClipboard({ [weak self] packet in self?.sendControl(packet) ?? false })
                        }
                        if ready.qualityVersion == 1 {
                            self.quality = QualityModel(send: { [weak self] packet in self?.sendControl(packet) ?? false })
                        }
                        if let offer = ready.files {
                            self.files = try FileTransferModel(invitation: invitation, offer: offer)
                        }
                        let profile = VideoProfile(width: ready.width, height: ready.height, fps: ready.fps, bitrate: ready.bitrate)
                        if ready.videoControlVersion == 1 {
                            let control = VideoControlModel(actual: profile, onInteraction: { [weak self] in self?.acceptedLocalInteraction(resumeAutomatically: false) }, send: { [weak self] request in self?.sendVideoControl(request) ?? false })
                            self.videoControl = control
                            self.videoControlObservation = control.objectWillChange.sink { [weak self] in self?.objectWillChange.send() }
                        }
                        self.installDecoder(profile: profile, sessionID: id, epoch: 0)
                        self.phase = .decoding
                        self.armPresentationFailure()
                        self.readyAt = .now
                        self.status = "Host approved and encoder ready. Waiting for the first decoded image…"
                        // Optional child service: audio failure never tears down video.
                        // Tests have no default audio factory and cannot open audio IO.
                        if let makeAudioSession = self.makeAudioSession {
                            self.audio = try? makeAudioSession(invitation)
                            self.audio?.start()
                        }
                    case .video(let video): try await self.decoder?.decode(video.accessUnit)
                    case .error(let code):
                        self.handleHostError(code); return
                    case .clipboard(let response): self.clipboard?.accept(response)
                    case .quality(let response): self.quality?.accept(response); self.videoControl?.acceptQuality(response)
                    case .videoControl(let response): try await self.acceptVideoControl(response, sessionID: id)
                    case .heartbeat: break
                    }
                }
            } catch {
                if self.identity == id {
                    self.connectionFailed(error)
                }
            }
        }
    }

    func installDecoder(profile: VideoProfile, sessionID: UUID, epoch: UInt64) {
        videoSize = CGSize(width: profile.width, height: profile.height)
        let next = makeDecoder(profile)
        next.onPerformanceEvent = { [weak self] event in
            guard let self, self.identity == sessionID, self.videoEpoch == epoch, [.decoding, .streaming].contains(self.phase) else { return }
            self.receiverPressure.decode(event, at: .now)
        }
        next.onImage = { [weak self] image in
            guard let self, self.identity == sessionID, self.videoEpoch == epoch else { return }
            self.presentDecodedImage(image)
        }
        next.onFailure = { [weak self] in
            guard let self, self.identity == sessionID, self.videoEpoch == epoch else { return }
            self.diagnostics.record(.decoder)
            self.fail("The native decoder stopped. Create a new invitation to reconnect.")
        }
        decoder = next
    }

    func presentDecodedImage(_ image: CVPixelBuffer, now: ContinuousClock.Instant = .now) {
        guard [.decoding, .streaming].contains(phase) else { return }
        switch surface?.display(image) ?? .backpressure {
        case .presented:
            receiverPressure.presentation(accepted: true, at: now)
            videoControl?.firstImageArrived()
            let beganStreaming = phase != .streaming
            let statusChanged = beganStreaming || displayBehind
            presentationBackpressureSince = nil; displayBehind = false
            if beganStreaming {
                phase = .streaming
                if selectedTrustedDevice != nil {
                    reconnectAttempt = 0
                    rememberAuthenticatedEndpointIfChanged()
                }
            }
            if statusChanged { updateStreamingStatus() }
            if beganStreaming, let pending = pendingRegistration { registerConnectedDevice(pending) }
        case .backpressure:
            receiverPressure.presentation(accepted: false, at: now)
            let began = presentationBackpressureSince ?? now
            presentationBackpressureSince = began
            if phase == .streaming, !displayBehind, now - began >= .seconds(2) {
                displayBehind = true; updateStreamingStatus()
            }
        case .failed: presentationFailed()
        }
    }

    func updateStreamingStatus() {
        let value = NativeSessionStatusFormatter.streaming(
            displayBehind: displayBehind, inputRecovery: inputRecovery,
            hasSelectedTrustedDevice: selectedTrustedDevice != nil)
        if status != value { status = value }
    }

    func disconnect() {
        let registered = selectedTrustedDevice != nil
        reconnectTask?.cancel(); reconnectTask = nil; reconnectAttempt = 0
        close(message: NativeSessionStatusFormatter.disconnect(hasSelectedTrustedDevice: registered), failed: false)
        selectedTrustedDevice = nil
        recoveryCredential = .none; recordRecovery(.manualDisconnect)
    }

    func close(message: String, failed: Bool, numberConnection: Bool? = nil, retainingActivity: Bool = false) {
        if let numberConnection { reconnectMethod = numberConnection ? .number : .invitation }
        else if active { reconnectMethod = selectedTrustedDevice != nil ? .registered : numberAuthorized ? .number : .invitation }
        identity = UUID(); inputEpoch &+= 1
        clearAutomaticRecovery()
        authenticatedRecoveryEndpoint = nil
        trustedTask?.cancel(); trustedTask = nil; trustedClient?.close(); trustedClient = nil
        registrationTask?.cancel(); registrationTask = nil; pendingRegistration = nil
        clipboard?.cancel(); clipboard = nil; quality = nil
        videoControl?.cancel(); videoControl = nil; videoControlObservation = nil
        hostCapabilities = nil
        packetReader = nil; videoEpoch = 0; videoIdle.reset(now: .now)
        audio?.onChange = nil; audio?.stop(); audio = nil
        files?.close(); files = nil
        fileUIInputSuspended = false
        input = InputBuffer()
        ticker?.cancel(); reader?.cancel(); writer?.cancel()
        ticker = nil; reader = nil; writer = nil; writerBusy = false
        // Revocation closes TLS synchronously, including an in-flight Hello or
        // blocked input write. Host EOF cleanup releases accepted input. Waiting
        // to send a final packet could otherwise keep a revoked session alive.
        channel?.close(); channel = nil
        decoder?.stop(); decoder = nil; surface?.onFailure = nil; surface?.clear(); surface?.forgetHeldKeys()
        invitation = nil; input = InputBuffer(); inputRecovery = false
        showFullscreenControls = false
        numberAuthorized = false
        presentationBackpressureSince = nil; displayBehind = false; receiverPressure.reset()
        phase = failed ? .failed : .idle; status = message
        recordRecovery(.connectionClosed)
        if !retainingActivity { endConnectionActivity() }
    }
}
