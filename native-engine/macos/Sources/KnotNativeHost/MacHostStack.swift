// SPDX-License-Identifier: GPL-3.0-only
import CryptoKit
import Foundation
import KnotNativeCore
import Network
import Security
import Synchronization

/// Turns a proven viewer into one media token, and remembers just enough about
/// that token to decide who may register. Nothing calls the server while holding
/// the lock, because the server reports its events from its own queue.
final class MacHostGrants: Sendable {
    /// How long a viewer has to open the media connection.
    static let lifetimeSeconds: Int64 = 30
    /// How long a viewer may take to register, counted from its first picture.
    static let registrationSeconds: Int64 = 30

    private struct Registration {
        let tokenHash: SHA256Digest, peerAddress: String
        var deadline: ContinuousClock.Instant?
    }
    private struct State { var registration: Registration?, returningDevice: String? }
    private let state = Mutex(State())
    private let pin: String
    private let advertisedAddress: String?
    private let now: @Sendable () -> ContinuousClock.Instant

    /// `advertisedAddress` overrides the address the viewer used to reach this Mac.
    init(pin: String, advertisedAddress: String? = nil, now: @escaping @Sendable () -> ContinuousClock.Instant = { .now }) {
        self.pin = pin; self.advertisedAddress = advertisedAddress; self.now = now
    }

    /// For a viewer that knew the number. A person at this Mac still has to allow
    /// it, because someone who saw the number would otherwise get full control.
    func inviteNumbered(_ request: MacHostEnrollmentServer.Request, server: MacHostServer, port: UInt16) throws -> String {
        let (text, token) = try invitation(address: request.localAddress, port: port)
        try server.issueGrant(token: token, lifetimeSeconds: Self.lifetimeSeconds, preauthorized: false)
        state.withLock {
            $0 = State(registration: Registration(tokenHash: SHA256.hash(data: token), peerAddress: request.peerAddress))
        }
        return text
    }

    /// For a registered viewer that just proved its secret.
    func inviteReturning(_ device: MacHostTrustedDevice, localAddress: String, server: MacHostServer, port: UInt16) throws -> String {
        let (text, token) = try invitation(address: localAddress, port: port)
        try server.issueGrant(token: token, lifetimeSeconds: Self.lifetimeSeconds, preauthorized: true)
        state.withLock { $0 = State(returningDevice: device.id) }
        return text
    }

    func note(_ event: MacHostServer.Event) {
        state.withLock {
            switch event {
            case .streaming: $0.registration?.deadline = now() + .seconds(Self.registrationSeconds)
            case .viewerEnded, .listenerFailed: $0 = State()
            case .approvalRequested: break
            }
        }
    }

    /// Only the viewer on screen right now, which came in by number and was
    /// allowed, may register, and only once.
    func register(_ request: MacHostTrustedServer.Registration, in devices: MacHostTrustedDevices) throws {
        let claimed = state.withLock { state -> Registration? in
            guard let registration = state.registration, let deadline = registration.deadline, now() < deadline,
                  registration.peerAddress == request.peerAddress,
                  registration.tokenHash == SHA256.hash(data: request.token) else { return nil }
            state.registration = nil
            return registration
        }
        guard let claimed else { throw HostErrorCode.auth }
        do { try devices.add(request.device) } catch {
            // Not stored, so the same viewer may try again within its deadline.
            state.withLock { if $0.registration == nil, $0.returningDevice == nil { $0.registration = claimed } }
            throw error
        }
    }

    /// A removed device also loses an invitation it has not used yet.
    func revoke(_ id: String, in devices: MacHostTrustedDevices, server: MacHostServer) throws {
        try devices.remove(id)
        let hasInvitation = state.withLock { $0.returningDevice == id }
        if hasInvitation { server.revokeGrant() }
    }

    private func invitation(address: String, port: UInt16) throws -> (text: String, token: Data) {
        var token = Data(count: HostHello.tokenBytes)
        guard token.withUnsafeMutableBytes({ SecRandomCopyBytes(kSecRandomDefault, $0.count, $0.baseAddress!) }) == errSecSuccess else {
            throw HostErrorCode.closed
        }
        let json = try JSONSerialization.data(withJSONObject: [
            "v": 1, "address": advertisedAddress ?? address, "port": Int(port), "certificateSHA256": pin,
            "token": Invitation.encodeBase64URL(token)
        ], options: [.sortedKeys])
        let text = "knot-native:v1:" + Invitation.encodeBase64URL(json)
        // The viewer's own parser is the authority on what it will accept.
        _ = try Invitation(text)
        return (text, token)
    }
}

/// What `MacHostModel` drives. Events arrive in order, from any thread.
protocol MacHostSharing: AnyObject, Sendable {
    var certificateSHA256: String { get }
    var registeredCount: Int { get }
    func start() async throws
    /// Retires any earlier number and returns a new one.
    func startNumber() async throws -> String
    func respondToApproval(_ id: UUID, allow: Bool)
    func setScreenLocked(_ locked: Bool)
    func stop()
}
enum MacHostSharingEvent: Sendable, Equatable {
    case media(MacHostServer.Event)
    case numberEnded(MacHostEnrollmentServer.End)
    case returning(name: String)
    case registeredCountChanged(Int)
    /// The trusted port died, so registered viewers could no longer come back.
    case failed
}

/// One sharing run: media, number enrollment with discovery, and trusted
/// reconnect, all on one identity. `start` and `stop` happen once each.
final class MacHostStack: MacHostSharing {
    struct Network: Sendable {
        var bindAddress = IPv4Address.any
        var enrollmentPort = MacHostEnrollmentServer.defaultPort
        var discoveryPort = EnrollmentWire.discoveryPort
        var trustedPort = MacHostTrustedServer.defaultPort
        var allowLoopback = false
        var advertisedAddress: String?
    }
    struct Ports: Sendable, Equatable { var media: UInt16 = 0, trusted: UInt16 = 0, enrollment: UInt16 = 0, discovery: UInt16 = 0 }

    let certificateSHA256: String
    private let hostName: String
    private let network: Network
    private let devices: MacHostTrustedDevices
    private let grants: MacHostGrants
    private let server: MacHostServer
    private let trusted: MacHostTrustedServer
    private let onEvent: @Sendable (MacHostSharingEvent) -> Void
    private let mediaPort: PortBox
    private struct Number { let server: MacHostEnrollmentServer, responder: MacHostDiscoveryResponder }
    private struct State { var number: Number?, ports = Ports(), isStopped = false }
    private let state = Mutex(State())

    /// Known only once the media listener runs, which is before anyone is invited.
    private final class PortBox: Sendable { let value = Mutex<UInt16>(0) }

    /// `makeServer` is given the sink for the server's events.
    init(identity: MacHostIdentity, devices: MacHostTrustedDevices, hostName: String, network: Network = Network(),
         isLocked: @escaping @Sendable () -> Bool,
         makeServer: (@escaping @Sendable (MacHostServer.Event) -> Void) throws -> MacHostServer,
         onEvent: @escaping @Sendable (MacHostSharingEvent) -> Void) throws {
        let grants = MacHostGrants(pin: identity.certificateSHA256, advertisedAddress: network.advertisedAddress)
        let server = try makeServer { event in grants.note(event); onEvent(.media(event)) }
        let port = PortBox()
        trusted = try MacHostTrustedServer(
            identity: identity, bindAddress: network.bindAddress, port: network.trustedPort, allowLoopback: network.allowLoopback,
            device: { devices.device($0) }, isLocked: isLocked,
            actions: .init(register: { request in
                try grants.register(request, in: devices)
                onEvent(.registeredCountChanged(devices.count))
            }, invite: { [weak server] device, address in
                guard let server else { throw HostErrorCode.busy }
                let text = try grants.inviteReturning(device, localAddress: address, server: server, port: port.value.withLock { $0 })
                onEvent(.returning(name: device.name))
                return text
            }, revoke: { [weak server] id in
                guard let server else { throw HostErrorCode.busy }
                try grants.revoke(id, in: devices, server: server)
                onEvent(.registeredCountChanged(devices.count))
            }), onFailure: { onEvent(.failed) })
        certificateSHA256 = identity.certificateSHA256
        self.hostName = hostName; self.network = network; self.devices = devices; self.grants = grants
        self.server = server; self.onEvent = onEvent; mediaPort = port
    }
    deinit { stop() }

    var registeredCount: Int { devices.count }
    var ports: Ports { state.withLock { $0.ports } }

    func start() async throws {
        do {
            let media = try await server.start()
            mediaPort.value.withLock { $0 = media }
            let returning = try await trusted.start()
            let isStopped = state.withLock { $0.ports.media = media; $0.ports.trusted = returning; return $0.isStopped }
            guard !isStopped else { throw NativeFailure.state }
        } catch { stop(); throw error }
    }

    func startNumber() async throws -> String {
        retireNumber()
        let slot = try MacHostEnrollmentSlot(), grants = grants, server = server, media = ports.media
        let responder = try MacHostDiscoveryResponder(slot: slot, hostName: hostName, port: network.discoveryPort, allowLoopback: network.allowLoopback)
        let enrollment = try MacHostEnrollmentServer(
            slot: slot, bindAddress: network.bindAddress, port: network.enrollmentPort, allowLoopback: network.allowLoopback,
            issue: { [weak server] request in
                guard let server else { throw HostErrorCode.closed }
                return try grants.inviteNumbered(request, server: server, port: media)
            }, onEnd: { [onEvent] end in
                responder.stop()
                // Nobody can use it, and it would keep a next number waiting.
                if end == .undelivered { server.revokeGrant() }
                onEvent(.numberEnded(end))
            })
        let number = Number(server: enrollment, responder: responder)
        do {
            let port = try await enrollment.start(), discovery = try await responder.start()
            let isCurrent = state.withLock { state in
                guard !state.isStopped, state.number == nil else { return false }
                state.number = number; state.ports.enrollment = port; state.ports.discovery = discovery
                return true
            }
            guard isCurrent else { throw NativeFailure.state }
            return slot.code
        } catch { enrollment.stop(); responder.stop(); throw error }
    }

    func respondToApproval(_ id: UUID, allow: Bool) { server.respondToApproval(id, allow: allow) }
    func setScreenLocked(_ locked: Bool) { server.setScreenLocked(locked) }

    /// Returns once no viewer can act on this Mac any more.
    func stop() {
        state.withLock { $0.isStopped = true }
        retireNumber()
        trusted.stop()
        server.stop()
    }

    private func retireNumber() {
        let old = state.withLock { state in defer { state.number = nil }; return state.number }
        old?.responder.stop(); old?.server.stop()
    }
}
