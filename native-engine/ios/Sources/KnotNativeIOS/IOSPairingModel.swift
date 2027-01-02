// SPDX-License-Identifier: GPL-3.0-only
import Combine
import Foundation
import KnotNativeCore

/// What the connect sheet holds before there is a connection: the nearby hosts, the
/// chosen one and the number. It searches only when asked to.
@MainActor
final class IOSPairingModel: ObservableObject {
    typealias Discover = @Sendable (_ address: String?) async throws -> [EnrollmentCandidate]

    @Published private(set) var hosts: [EnrollmentCandidate] = []
    @Published private(set) var selectedID: String?
    @Published private(set) var isSearching = false
    /// Why the list is empty. Nil before the first search.
    @Published private(set) var hint: String?
    /// Used only while no nearby host is selected.
    @Published var address = "" { didSet { if !address.isEmpty { selectedID = nil } } }
    @Published var code = ""
    @Published var remembers = true

    private let discover: Discover
    private var search: Task<Void, Never>?

    init(discover: @escaping Discover) { self.discover = discover }

    /// Nil until both a host and a whole number are there. The number may be typed in
    /// groups, the way a host shows it.
    var request: IOSPairingRequest? {
        let code = code.filter { !$0.isWhitespace && $0 != "-" }, address = address.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (try? EnrollmentWire.password(code)) != nil else { return nil }
        if let host = hosts.first(where: { $0.id == selectedID }) { return IOSPairingRequest(host: .found(host), code: code, remembers: remembers) }
        return Invitation.isPrivateIPv4(address) ? IOSPairingRequest(host: .address(address), code: code, remembers: remembers) : nil
    }

    func select(_ id: String) {
        guard hosts.contains(where: { $0.id == id }) else { return }
        address = ""; selectedID = id
    }

    @discardableResult func find() -> Task<Void, Never>? {
        guard !isSearching else { return search }
        isSearching = true
        let task = Task { [weak self, discover] in
            let result: Result<[EnrollmentCandidate], any Error>
            do { result = .success(try await discover(nil)) } catch { result = .failure(error) }
            guard let self, !Task.isCancelled else { return }
            isSearching = false; search = nil
            hosts = (try? result.get()) ?? []
            // A new number is a new entry, so an old choice may be gone.
            if !hosts.contains(where: { $0.id == selectedID }) { selectedID = nil }
            switch result {
            case .success: hint = hosts.isEmpty ? "공유 중인 컴퓨터를 찾지 못했어요. 컴퓨터의 Knot에서 8자리 번호가 보이는지 확인하거나 주소를 입력해 주세요." : nil
            case .failure: hint = "주변을 찾지 못했어요. 설정에서 로컬 네트워크 권한을 확인하거나 아래에 주소를 입력해 주세요."
            }
        }
        search = task
        return task
    }
    func stop() { search?.cancel(); search = nil; isSearching = false }

    /// Hands the number over once. It is not kept for another try.
    func take() -> IOSPairingRequest? {
        guard let request else { return nil }
        stop(); code = ""
        return request
    }
}
