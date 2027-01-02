// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import KnotNativeCore

/// Registers this device with the host on screen and saves it, as one step: a host
/// never keeps a device that could not store its own half.
struct IOSHostRegistrar: Sendable {
    enum Failure: Error, Equatable { case unreadable, full, refused, notSaved }

    let store: IOSTrustedStore
    let register: @Sendable (_ host: IOSSavedHost, _ viewerName: String, _ token: String) async throws -> Void
    let revoke: @Sendable (_ host: IOSSavedHost, _ viewerName: String) async throws -> Void

    /// Returns the saved host and the whole new list. A host that is already saved
    /// keeps its credential and is registered again, in case it had removed it.
    func save(_ enrolled: IOSEnrolledHost, viewerName: String) async throws -> (host: IOSSavedHost, all: [IOSSavedHost]) {
        // Read before the host hears anything. An unreadable list is left alone.
        let saved: [IOSSavedHost]
        do { saved = try store.load() } catch { throw Failure.unreadable }
        let invitation = enrolled.invitation, known = saved.first { $0.certificateSHA256 == invitation.certificateSHA256 }
        guard known != nil || saved.count < IOSTrustedStore.maximumHosts else { throw Failure.full }
        let host = try known?.reached(at: invitation.address) ?? IOSSavedHost(invitation: invitation, name: enrolled.name)

        do { try await register(host, viewerName, invitation.token) } catch {
            // A lost answer leaves open whether the host stored it. A refusal does not.
            if known == nil, error as? NativeFailure != .trust { undo(host, viewerName) }
            throw Failure.refused
        }
        do { return (host, try store.upsert(host)) } catch {
            if known == nil { undo(host, viewerName) }
            throw Failure.notSaved
        }
    }

    /// One attempt, bounded by the channel's own deadlines. Detached, because the
    /// session may be ending and must not take this along.
    private func undo(_ host: IOSSavedHost, _ viewerName: String) {
        let revoke = revoke
        Task.detached { try? await revoke(host, viewerName) }
    }
}
