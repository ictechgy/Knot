// SPDX-License-Identifier: GPL-3.0-only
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
    var discover: IOSPairingModel.Discover = { try await IOSEnrollmentClient().discover(address: $0) }
    var enroll: @Sendable (IOSPairingRequest, String) async throws -> IOSEnrolledHost = { try await IOSEnrollmentClient().enroll($0, viewerName: $1) }
    var makeChannel: @Sendable (Invitation) throws -> any IOSNativeChannel = { try IOSPinnedTLSChannel(invitation: $0) }
    var connectTrusted: @Sendable (IOSSavedHost, String) async throws -> (host: IOSSavedHost, invitation: Invitation) = {
        try await IOSTrustedClient(host: $0, viewerName: $1).connect()
    }
    var registerTrusted: @Sendable (IOSSavedHost, String, String) async throws -> Void = {
        try await IOSTrustedClient(host: $0, viewerName: $1).register(token: $2)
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

    var registrar: IOSHostRegistrar { IOSHostRegistrar(store: store, register: registerTrusted, revoke: revokeTrusted) }
}
