// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import KnotNativeCore

/// Pure admission checks for remote input, control packets, Explorer drag, and
/// clipboard gestures so SessionModel delegates policy without repeating guards.
struct NativeSessionInputGate: Equatable, Sendable {
    let isStreaming: Bool
    let inputRecovery: Bool
    let fileUIInputSuspended: Bool
    let videoBlocksInput: Bool

    var canResumeVideo: Bool { isStreaming && !fileUIInputSuspended && videoBlocksInput }
    var canPrepareClipboard: Bool { isStreaming && !fileUIInputSuspended && !videoBlocksInput }
    var canSendInput: Bool { isStreaming && !inputRecovery && !fileUIInputSuspended && !videoBlocksInput }

    func canSendControl(kind: Kind) -> Bool {
        guard [.clipboardRequest, .qualityPreference, .qualityFeedback].contains(kind),
              isStreaming, !fileUIInputSuspended else { return false }
        return kind == .qualityFeedback || !videoBlocksInput
    }

    func canCaptureExplorerDrag(nonceCount: Int, hasFiles: Bool, filesBusy: Bool) -> Bool {
        nonceCount == 16 && hasFiles && !filesBusy && canSendInput
    }

    static let queueSaturatedStatus = "Input paused after queue saturation. Click the desktop to resume."
    static let invalidTextStatus = "Text was too long or contained unsupported characters. Click the desktop and enter smaller parts."
}
