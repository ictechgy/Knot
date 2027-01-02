// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import KnotNativeCore

/// Resumes one continuation exactly once, whichever of completion, cancellation or
/// its deadline comes first.
public final class CompletionGate<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Value, any Error>?
    private var timer: DispatchSourceTimer?
    private let onFinish: @Sendable () -> Void
    public init(_ continuation: CheckedContinuation<Value, any Error>, onFinish: @escaping @Sendable () -> Void = {}) { self.continuation = continuation; self.onFinish = onFinish }
    /// Only the pending operation owns a timer. Completion clears and cancels it,
    /// so fragmented reads cannot retain ten seconds of obsolete deadline work.
    public func armDeadline(after seconds: Double, on queue: DispatchQueue, timeout: @escaping @Sendable () -> Void) {
        lock.lock()
        guard continuation != nil, timer == nil else { lock.unlock(); return }
        let deadline = DispatchSource.makeTimerSource(queue: queue)
        deadline.schedule(deadline: .now() + seconds)
        deadline.setEventHandler { [weak self] in
            if self?.finish(.failure(NativeFailure.transport)) == true { timeout() }
        }
        timer = deadline; deadline.resume(); lock.unlock()
    }
    @discardableResult public func finish(_ result: Result<Value, any Error>) -> Bool {
        lock.lock(); let pending = continuation; continuation = nil; let deadline = timer; timer = nil; lock.unlock()
        deadline?.cancel()
        guard let pending else { return false }; onFinish(); pending.resume(with: result); return true
    }
}
