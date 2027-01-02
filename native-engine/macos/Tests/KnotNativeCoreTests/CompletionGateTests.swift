// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import KnotNativeApple
import KnotNativeCore
import Testing

@Test func completedOperationReleasesOwnedDeadlineImmediately() async throws {
    weak var retired: CompletionGate<Int>?
    let value: Int = try await withCheckedThrowingContinuation { continuation in
        let gate = CompletionGate<Int>(continuation); retired = gate
        gate.armDeadline(after: 60, on: DispatchQueue(label: "knot-native.deadline-test")) {}
        #expect(gate.finish(.success(7)))
        #expect(!gate.finish(.failure(NativeFailure.transport)))
    }
    #expect(value == 7)
    // A completed receive must not survive for its former 60-second deadline.
    #expect(retired == nil)
}
