// SPDX-License-Identifier: GPL-3.0-only
import Combine
import CoreGraphics
import Foundation
import KnotNativeCore
import Network

struct IOSNetworkPath: Equatable, Sendable {
    var isUsable = true, usesCellular = false, isExpensive = false, isConstrained = false
}

/// Everything the model reaches outside itself. Building one opens nothing.
struct IOSViewerEnvironment: Sendable {
    typealias PathReport = @Sendable (IOSNetworkPath) -> Void
    var store = IOSTrustedStore()
    var makeChannel: @Sendable (Invitation) throws -> any IOSNativeChannel = { try IOSPinnedTLSChannel(invitation: $0) }
    var connectTrusted: @Sendable (IOSSavedHost, String) async throws -> (host: IOSSavedHost, invitation: Invitation) = {
        try await IOSTrustedClient(host: $0, viewerName: $1).connect()
    }
    var revokeTrusted: @Sendable (IOSSavedHost, String) async throws -> Void = { try await IOSTrustedClient(host: $0, viewerName: $1).revoke() }
    /// Starts watching the network and returns how to stop.
    var observePath: @Sendable (@escaping PathReport) -> (@Sendable () -> Void) = { report in
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = {
            report(IOSNetworkPath(isUsable: $0.status == .satisfied, usesCellular: $0.usesInterfaceType(.cellular),
                                  isExpensive: $0.isExpensive, isConstrained: $0.isConstrained))
        }
        monitor.start(queue: DispatchQueue(label: "KnotNativeIOS.path"))
        return { monitor.cancel() }
    }
    var sleep: @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
}

/// One session at a time. Constructing the model reads, opens and draws nothing.
@MainActor
final class IOSViewerModel: ObservableObject {
    enum Phase: Equatable { case idle, connecting, approval, preparing, streaming, reconnecting, failed }
    struct Target: Equatable { let address: String, pin: String }
    private struct HostRefusal: Error { let code: String }

    @Published private(set) var phase = Phase.idle
    @Published private(set) var status = ""
    @Published private(set) var savedHosts: [IOSSavedHost] = []
    @Published private(set) var target: Target?
    @Published private(set) var videoSize = CGSize(width: 1920, height: 1080)
    @Published private(set) var hostOS: HostOS?
    @Published private(set) var inputPaused = false
    @Published var pointerMode = MobilePointerMode.trackpad
    @Published var showsSoftKeyboard = false
    @Published var autoReconnect = true { didSet { lifecycle.autoReconnect = autoReconnect } }

    private(set) lazy var renderer = IOSVideoRenderer()
    /// The canvas forgets held buttons and keys here. The host is told separately.
    var onInputReset: (() -> Void)?
    private let viewerName: String
    private let environment: IOSViewerEnvironment
    private var lifecycle = MobileLifecycleStateMachine()
    private var reviewed: Invitation?
    private var session = UUID()
    private var channel: (any IOSNativeChannel)?
    private var packets: IOSPacketReader?
    private var reader: Task<Void, Never>?, writer: Task<Void, Never>?, ticker: Task<Void, Never>?, retry: Task<Void, Never>?
    private var stopObservingPath: (@Sendable () -> Void)?
    private var path: IOSNetworkPath?
    private var hostAddress = ""
    private var attempt = 0
    private var input = InputBuffer()
    private var adapter = MobileBandwidthAdapter()
    private var actual: VideoConfiguration?
    private var controlsVideo = false
    private var phaseBegan = ContinuousClock.now, lastHeartbeat = ContinuousClock.now
    private var controlBegan: ContinuousClock.Instant?, resetBegan: ContinuousClock.Instant?

    init(viewerName: String, environment: IOSViewerEnvironment = IOSViewerEnvironment()) {
        self.viewerName = Invitation.validViewerLabel(viewerName) ? viewerName : "iPad · iPhone"
        self.environment = environment
    }

    var isConnected: Bool { [.approval, .preparing, .streaming].contains(phase) }
    var isBusy: Bool { isConnected || phase == .connecting || phase == .reconnecting }
    var acceptsInput: Bool { phase == .streaming && !inputPaused && adapter.pending == nil && resetBegan == nil }

    // MARK: What the person asks for

    func loadSavedHosts() {
        do { savedHosts = try environment.store.load() }
        catch { status = "저장된 컴퓨터 목록을 읽지 못했어요. 기기 잠금을 푼 뒤 다시 열어 주세요." }
    }
    /// Only parses. Nothing connects until the person has seen the address and pin.
    func review(_ text: String) {
        guard !isBusy else { return }
        reviewed = try? Invitation(text.trimmingCharacters(in: .whitespacesAndNewlines))
        target = reviewed.map { Target(address: $0.address, pin: $0.certificateSHA256) }
    }
    func clearReview() { reviewed = nil; target = nil }
    func connectReviewed() {
        guard !isBusy, let invitation = reviewed else { return }
        clearReview() // One use, whatever happens next.
        lifecycle.sessionStarted(savedHostID: nil); attempt = 0
        open(host: nil, invitation: invitation)
    }
    func connectSaved(_ id: String) {
        guard !isBusy, let host = savedHosts.first(where: { $0.id == id }) else { return }
        lifecycle.sessionStarted(savedHostID: id); attempt = 0
        open(host: host, invitation: nil)
    }
    func disconnect() {
        lifecycle.clearRecovery()
        end(.idle, "")
    }
    func forget(_ id: String) {
        guard let host = savedHosts.first(where: { $0.id == id }) else { return }
        if lifecycle.recoveryHostID == id { disconnect() }
        do { savedHosts = try environment.store.remove(id) }
        catch { status = "등록을 지우지 못했어요. 다시 시도해 주세요."; return }
        // The host may be offline. Its own device list can revoke this device too.
        let name = viewerName, revoke = environment.revokeTrusted
        Task.detached { try? await revoke(host, name) }
    }

    func handleScenePhase(_ next: MobileScenePhase) {
        for effect in lifecycle.enter(next) {
            switch effect {
            case .releaseInput: releaseInput()
            case .resumeInput: recoverInput()
            case .suspendAndReleaseInput:
                guard isBusy else { continue }
                // Closing the connection is what makes the host let go of everything.
                let returns = lifecycle.recoveryHostID != nil
                end(returns ? .reconnecting : .failed, returns ? "돌아오면 바로 다시 연결해요."
                    : "앱을 벗어나 연결을 종료했어요. 다시 연결하려면 새 연결 코드가 필요해요.")
            case .reconnectNow: attempt = 0; reopenSavedHost()
            }
        }
    }

    // MARK: Input

    @discardableResult func send(_ packet: Packet) -> Bool {
        guard acceptsInput else { return false }
        do { try input.append(packet); pump(); return true }
        catch NativeFailure.saturated {
            inputPaused = true; onInputReset?(); pump()
            return false
        } catch { return false }
    }
    /// Unsent input is dropped and the host releases what it holds.
    func releaseInput() {
        guard isConnected else { return }
        input.revoke(); inputPaused = true; onInputReset?(); pump()
    }
    func recoverInput() {
        guard isConnected else { return }
        input.recover(); inputPaused = false
    }

    // MARK: Session

    private func open(host: IOSSavedHost?, invitation: Invitation?) {
        teardown()
        let id = UUID()
        session = id; phase = .connecting; status = "보안 연결을 확인하고 있어요…"
        observePath()
        reader = Task { [weak self] in
            guard let self else { return }
            do {
                var ticket = invitation
                if let host {
                    let proven = try await environment.connectTrusted(host, viewerName)
                    try check(id)
                    ticket = proven.invitation
                    // Losing this only costs a slower probe next time.
                    if proven.host != host, let hosts = try? environment.store.upsert(proven.host) { savedHosts = hosts }
                }
                guard let ticket else { throw NativeFailure.state }
                try await run(ticket, id: id)
            } catch { failed(error, id: id) }
        }
    }

    private func check(_ id: UUID) throws { if session != id || Task.isCancelled { throw CancellationError() } }

    private func run(_ invitation: Invitation, id: UUID) async throws {
        let channel = try environment.makeChannel(invitation)
        self.channel = channel; hostAddress = invitation.address
        try await channel.start()
        try check(id)
        try await channel.send(invitation.hello(name: viewerName, videoControlVersion: 1, capabilitiesVersion: 1))
        try check(id)
        let packets = IOSPacketReader(channel: channel)
        self.packets = packets
        enter(.approval, "호스트의 허용을 기다리고 있어요…")
        lastHeartbeat = .now
        startTicker(id)
        while true {
            let incoming = try await packets.next(timeout: MobileSessionDeadlines.silence(
                awaitingApproval: phase == .approval, videoControlPending: adapter.pending != nil))
            try check(id)
            switch incoming {
            case .ready(let ready):
                hostOS = ready.hostCapabilities?.hostOS
                controlsVideo = ready.videoControlVersion == 1
                try startPicture(VideoConfiguration(width: ready.width, height: ready.height, fps: ready.fps, bitrate: ready.bitrate))
                renderer.onFailure = { [weak self] in self?.failed(NativeFailure.decoder, id: id) }
                enter(.preparing, "첫 화면을 준비하고 있어요…")
            case .video(let video):
                let outcome = try await renderer.show(video.accessUnit)
                try check(id)
                guard outcome == .shown else { continue }
                resetBegan = nil
                if phase == .preparing { attempt = 0; enter(.streaming, ""); adapt() }
            case .videoControl(let answer):
                adapter.accept(answer, now: .now)
                if answer.outcome != .preparing { controlBegan = nil }
                if answer.requiresReset { try startPicture(answer.actual); resetBegan = .now }
            case .quality(let fps, let bitrate):
                actual = actual.map { VideoConfiguration(width: $0.width, height: $0.height, fps: fps, bitrate: bitrate) }
            case .hostError(let code): throw HostRefusal(code: code)
            case .other: break
            }
        }
    }

    private func startPicture(_ video: VideoConfiguration) throws {
        try renderer.prepare(width: video.width, height: video.height)
        actual = video; videoSize = CGSize(width: video.width, height: video.height)
    }
    private func enter(_ next: Phase, _ text: String) { phase = next; status = text; phaseBegan = .now }

    /// The sole writer: one packet at a time and at most 500 a second. Motion that
    /// arrives while it waits collapses into the newest position.
    private func pump() {
        guard writer == nil, isConnected, let channel, let packets else { return }
        let id = session
        writer = Task { [weak self] in
            guard let self else { return }
            do {
                while let packet = nextPacket() {
                    if packet.kind == .videoControl { try await packets.expect(VideoControlRequest(packet.payload)); try check(id) }
                    try await channel.send(packet)
                    try check(id)
                    if packet.kind == .heartbeat { lastHeartbeat = .now }
                    try await Task.sleep(for: .milliseconds(2))
                    try check(id)
                }
                writer = nil
            } catch { failed(error, id: id) }
        }
    }
    private func nextPacket() -> Packet? {
        ContinuousClock.now - lastHeartbeat >= .seconds(2) ? Packet(kind: .heartbeat) : input.pop()
    }

    private func startTicker(_ id: UUID) {
        ticker = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(250))
                guard let self, session == id, !Task.isCancelled else { return }
                let now = ContinuousClock.now
                func expired(_ began: ContinuousClock.Instant?, _ seconds: Int64) -> Bool { began.map { now - $0 >= .seconds(seconds) } ?? false }
                if phase == .approval, expired(phaseBegan, MobileSessionDeadlines.approvalSeconds) {
                    return refuse("호스트의 응답을 기다리는 시간이 지났어요.")
                }
                if expired(phase == .preparing ? phaseBegan : resetBegan, MobileSessionDeadlines.firstImageSeconds) {
                    return refuse("화면이 도착하지 않았어요. 호스트의 공유 상태를 확인해 주세요.")
                }
                if expired(controlBegan, MobileSessionDeadlines.videoControlSeconds) { return refuse("호스트가 화질 변경에 응답하지 않았어요.") }
                if now - lastHeartbeat >= .seconds(2) { pump() }
                adapt()
            }
        }
    }

    // MARK: Network changes

    private func observePath() {
        guard stopObservingPath == nil else { return }
        stopObservingPath = environment.observePath { [weak self] path in Task { @MainActor in self?.pathChanged(path) } }
    }
    private func pathChanged(_ next: IOSNetworkPath) {
        guard stopObservingPath != nil else { return } // Reported after watching stopped.
        let wasUsable = path?.isUsable ?? true
        path = next
        if !wasUsable, next.isUsable, retry != nil { reopenSavedHost() } else { adapt() }
    }
    /// Fits the host's encoder to the current network over the live connection.
    private func adapt() {
        guard acceptsInput, controlsVideo, let path, path.isUsable, let actual else { return }
        let network = MobileNetworkClass.classify(hostAddress: hostAddress, usesCellular: path.usesCellular,
                                                  isExpensive: path.isExpensive, isConstrained: path.isConstrained)
        guard let request = adapter.request(for: network, actual: actual, now: .now) else { return }
        controlBegan = .now
        // The host lets go of all input while it changes encoders, so do the same.
        input.revoke(); input.recover(); onInputReset?()
        do { try input.append(request.packet); pump() } catch { failed(error, id: session) }
    }

    // MARK: Endings

    private func failed(_ error: any Error, id: UUID) {
        guard session == id, !(error is CancellationError) else { return }
        let refusal = (error as? HostRefusal)?.code
        let mayReturn = error as? NativeFailure == .transport || refusal == "capture" ||
            phase == .approval && (refusal == "busy" || refusal == "timeout")
        guard mayReturn, let host = lifecycle.recoveryHostID, savedHosts.contains(where: { $0.id == host }) else {
            return refuse(refusal.map(Self.message(refusal:)) ?? Self.message(failure: error as? NativeFailure))
        }
        guard lifecycle.phase != .background else { return end(.reconnecting, "돌아오면 바로 다시 연결해요.") }
        let delay = MobileSessionDeadlines.reconnectDelay(attempt: attempt)
        attempt += 1
        teardown()
        phase = .reconnecting; status = "연결이 끊겼어요. \(delay.components.seconds)초 뒤 다시 연결해요."
        let waiting = session, sleep = environment.sleep
        retry = Task { [weak self] in
            guard (try? await sleep(delay)) != nil, let self, session == waiting, !Task.isCancelled else { return }
            reopenSavedHost()
        }
    }
    private func reopenSavedHost() {
        guard let id = lifecycle.recoveryHostID, let host = savedHosts.first(where: { $0.id == id }) else {
            return refuse("저장된 컴퓨터를 찾지 못했어요.")
        }
        open(host: host, invitation: nil)
    }
    /// Retrying would only repeat this, so it waits for the person.
    private func refuse(_ message: String) { lifecycle.clearRecovery(); end(.failed, message) }

    private func end(_ next: Phase, _ message: String) {
        teardown()
        stopObservingPath?(); stopObservingPath = nil; path = nil
        enter(next, message)
    }
    /// Closing the channel first makes a blocked read or write return at once.
    private func teardown() {
        session = UUID()
        channel?.close(); channel = nil; packets = nil
        for task in [reader, writer, ticker, retry] { task?.cancel() }
        reader = nil; writer = nil; ticker = nil; retry = nil
        if actual != nil { renderer.onFailure = nil; renderer.suspend() }
        input = InputBuffer(); adapter = MobileBandwidthAdapter()
        actual = nil; controlsVideo = false; controlBegan = nil; resetBegan = nil; hostOS = nil
        inputPaused = false; showsSoftKeyboard = false
        onInputReset?()
    }

    private static func message(refusal code: String) -> String {
        switch code {
        case "auth", "expired": "연결 코드가 만료됐거나 이미 사용됐어요. 호스트에서 새 코드를 만들어 주세요."
        case "declined": "호스트에서 연결을 거절했어요."
        case "busy": "호스트가 다른 연결을 처리하고 있어요."
        case "capture": "호스트 화면을 가져올 수 없어요. 로그인과 화면 공유 상태를 확인해 주세요."
        case "encoder": "호스트의 영상 인코더를 시작하지 못했어요."
        case "input": "호스트가 입력을 처리하지 못해 연결을 종료했어요."
        case "timeout": "연결 대기 시간이 지났어요."
        case "protocol": "호스트와 앱 버전이 맞지 않아요. 두 기기의 Knot을 업데이트해 주세요."
        default: "호스트가 연결을 종료했어요."
        }
    }
    private static func message(failure: NativeFailure?) -> String {
        switch failure {
        case .transport: "호스트에 연결할 수 없어요. 같은 네트워크인지, 설정의 로컬 네트워크 권한이 켜져 있는지 확인해 주세요."
        case .certificatePinMismatch: "호스트의 인증서가 연결 정보와 달라 중단했어요. 호스트를 직접 확인하고 다시 등록해 주세요."
        case .certificatePolicy: "iOS가 호스트의 인증서를 허용하지 않았어요. 호스트의 Knot을 업데이트한 뒤 다시 공유해 주세요."
        case .trust: "호스트가 이 기기의 등록을 확인하지 못했어요. 호스트에서 다시 등록해 주세요."
        case .decoder: "화면을 해석하지 못해 연결을 종료했어요."
        default: "연결 정보를 처리하지 못했어요. 두 기기의 Knot 버전을 확인해 주세요."
        }
    }
}
