// SPDX-License-Identifier: GPL-3.0-only
import Combine
import Foundation
import KnotNativeApple
import KnotNativeCore

/// What the "이 Mac 공유" window shows and does. It owns no socket or Keychain
/// item itself, and constructing it does nothing at all: every OS call waits for
/// `startSharing`.
@MainActor
public final class MacHostModel: ObservableObject {
    public enum Phase: Equatable {
        case idle, starting
        /// Sharing, with nobody connected.
        case waiting
        /// Someone who knew the number is asking; see `approvalRequest`.
        case approval
        case preparing, streaming
        case failed(Failure)
    }
    public enum Failure: Equatable { case permissions(MacHostPermissions), network, keychain, certificate, start, stopped }

    @Published public private(set) var phase = Phase.idle
    /// Eight digits while a new viewer can enroll.
    @Published public private(set) var pairingCode: String?
    @Published public private(set) var approvalRequest: MacHostServer.ApprovalRequest?
    /// The viewer on screen, under the name it gave itself.
    @Published public private(set) var viewerName: String?
    @Published public private(set) var registeredCount = 0
    @Published public private(set) var addresses: [String] = []
    @Published public private(set) var fingerprint: String?
    @Published public private(set) var isScreenLocked = false
    /// One sentence about the last thing that went wrong, if sharing goes on.
    @Published public private(set) var notice: String?

    private let environment: MacHostEnvironment
    private var sharing: (any MacHostSharing)?
    private var events: Task<Void, Never>?
    private var numberTask: Task<Void, Never>?
    /// Changes whenever a run begins or ends, so late results find no target.
    private var run = UUID()
    /// A registered viewer that was let in but may never turn up.
    private var expectedName: String?

    public convenience init() { self.init(environment: .live) }
    init(environment: MacHostEnvironment) { self.environment = environment }
    deinit { events?.cancel(); numberTask?.cancel(); sharing?.stop() }

    public var isSharing: Bool {
        switch phase {
        case .idle, .failed: false
        case .starting, .waiting, .approval, .preparing, .streaming: true
        }
    }
    public var canMakeNumber: Bool { phase == .waiting && pairingCode == nil && numberTask == nil }

    /// Returns the work, so a caller can wait for it.
    @discardableResult
    public func startSharing() -> Task<Void, Never>? {
        guard !isSharing else { return nil }
        reset(to: .starting)
        let permissions = environment.permissions()
        guard permissions.isComplete else {
            // macOS applies a new Screen Recording permission after a restart, so
            // the user has to come back here anyway.
            phase = .failed(.permissions(permissions))
            environment.requestPermissions(permissions)
            return nil
        }
        addresses = environment.addresses()
        guard !addresses.isEmpty else { phase = .failed(.network); return nil }
        let current = run, prepare = environment.prepare
        let (stream, sink) = AsyncStream.makeStream(of: MacHostSharingEvent.self)
        return Task { [weak self] in
            var started: (any MacHostSharing)?
            do {
                let prepared = try await prepare { sink.yield($0) }
                started = prepared.sharing
                guard self?.run == current else { prepared.sharing.stop(); return }
                try await prepared.sharing.start()
                guard let self, run == current else { prepared.sharing.stop(); return }
                adopt(prepared, stream)
                await makeNumber()?.value
            } catch {
                started?.stop()
                guard let self, run == current else { return }
                reset(to: .failed(Self.failure(error)))
            }
        }
    }

    /// No viewer can see or touch this Mac once this returns.
    public func stopSharing() { reset(to: .idle) }

    /// Shows a fresh number for one more viewer.
    @discardableResult
    public func makeNumber() -> Task<Void, Never>? {
        guard canMakeNumber, let sharing else { return nil }
        let current = run
        let task = Task { [weak self] in
            let code = try? await sharing.startNumber()
            guard let self, run == current else { return }
            numberTask = nil
            pairingCode = code
            notice = code == nil ? "새 연결 번호를 만들지 못했어요. 잠시 뒤 다시 시도해 주세요." : notice
        }
        numberTask = task
        return task
    }

    public func approve() { respond(allow: true) }
    public func decline() { respond(allow: false) }

    public func setScreenLocked(_ locked: Bool) {
        isScreenLocked = locked
        sharing?.setScreenLocked(locked)
    }

    private func respond(allow: Bool) {
        guard let request = approvalRequest, let sharing else { return }
        approvalRequest = nil
        phase = allow ? .preparing : .waiting
        sharing.respondToApproval(request.id, allow: allow)
    }

    private func reset(to next: Phase) {
        run = UUID()
        events?.cancel(); events = nil
        numberTask?.cancel(); numberTask = nil
        let ended = sharing
        sharing = nil
        pairingCode = nil; approvalRequest = nil; viewerName = nil; expectedName = nil; notice = nil
        addresses = []; fingerprint = nil; registeredCount = 0
        phase = next
        ended?.stop()
    }

    private func adopt(_ prepared: MacHostEnvironment.Prepared, _ stream: AsyncStream<MacHostSharingEvent>) {
        let pin = prepared.sharing.certificateSHA256
        sharing = prepared.sharing
        fingerprint = stride(from: 0, to: 16, by: 4).map { String(pin.dropFirst($0).prefix(4)).uppercased() }.joined(separator: " ")
        registeredCount = prepared.sharing.registeredCount
        if prepared.hasNewIdentity { notice = "보안 인증서가 만료돼 새로 만들었어요. 등록했던 기기는 새 번호로 다시 연결해 주세요." }
        phase = .waiting
        if isScreenLocked { prepared.sharing.setScreenLocked(true) }
        let current = run
        events = Task { [weak self] in
            for await event in stream {
                guard let self, run == current else { return }
                handle(event)
            }
        }
    }

    private func handle(_ event: MacHostSharingEvent) {
        switch event {
        case .media(.approvalRequested(let request)):
            approvalRequest = request; viewerName = request.viewerName; notice = nil; phase = .approval
        case .media(.streaming):
            viewerName = viewerName ?? expectedName
            approvalRequest = nil; notice = nil; phase = .streaming
        case .media(.viewerEnded(let code)):
            approvalRequest = nil; viewerName = nil; phase = .waiting
            notice = code.flatMap(Self.notice)
        case .media(.listenerFailed), .failed: reset(to: .failed(.stopped))
        case .returning(let name): expectedName = name
        case .registeredCountChanged(let count): registeredCount = count
        case .numberEnded(let end):
            pairingCode = nil
            switch end {
            case .delivered: break
            case .expired: notice = "연결 번호가 만료됐어요."
            case .attemptsExhausted: notice = "번호가 여러 번 맞지 않아 이 번호를 닫았어요."
            case .undelivered, .failed: notice = "번호 연결을 마치지 못했어요. 새 번호로 다시 시도해 주세요."
            }
        }
    }

    private static func notice(_ code: HostErrorCode) -> String? {
        switch code {
        case .capture: "화면을 더 가져올 수 없어 연결을 끝냈어요."
        case .encoder: "영상을 처리하지 못해 연결을 끝냈어요."
        case .input: "입력을 안전하게 처리할 수 없어 연결을 끝냈어요. 손쉬운 사용 권한을 확인해 주세요."
        case .timeout: "응답이 없어 연결을 끝냈어요."
        case .auth, .expired, .declined, .busy, .protocol, .closed: nil
        }
    }

    private static func failure(_ error: any Error) -> Failure {
        switch error {
        case is NativeDeviceKeychainFailure, is DecodingError: .keychain
        case NativeFailure.certificatePolicy, NativeFailure.trust: .certificate
        default: .start
        }
    }
}
