// SPDX-License-Identifier: GPL-3.0-only
import ApplicationServices
import Foundation
import KnotNativeCore
import Synchronization

/// The OS side of injection, so tests never post to a live desktop.
protocol MacHostInputPosting: Sendable {
    func isTrusted() -> Bool
    /// Returns false when the event could not be built. macOS does not report
    /// whether a posted event was delivered.
    func post(_ effect: HostInputEffect) -> Bool
}

struct LiveMacHostInputPoster: MacHostInputPosting {
    /// Reads the permission without showing the system prompt.
    func isTrusted() -> Bool { AXIsProcessTrusted() }

    func post(_ effect: HostInputEffect) -> Bool {
        guard let events = Self.events(for: effect) else { return false }
        for event in events { event.post(tap: .cghidEventTap) }
        return true
    }

    /// Builds the events without posting them, or nil if macOS refused any.
    static func events(for effect: HostInputEffect) -> [CGEvent]? {
        var events: [CGEvent] = []
        func add(_ event: CGEvent?) -> Bool {
            guard let event else { return false }
            // Someone holding Shift on the host must not change the viewer's input.
            event.flags = event.flags.subtracting(Self.allModifiers).union(Self.flags(effect.modifiers))
            events.append(event)
            return true
        }
        func mouse(_ type: CGEventType, _ point: HostPoint, _ button: HostMouseButton) -> CGEvent? {
            CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: CGPoint(x: point.x, y: point.y),
                    mouseButton: Self.button(button))
        }
        let built: Bool
        switch effect.action {
        case .key(let code, let down, let isRepeat):
            let event = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: down)
            if isRepeat { event?.setIntegerValueField(.keyboardEventAutorepeat, value: 1) }
            built = add(event)
        case .text(let text):
            let units = Array(text.utf16)
            built = [true, false].allSatisfy { down in
                let event = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: down)
                event?.keyboardSetUnicodeString(stringLength: units.count, unicodeString: units)
                return add(event)
            }
        case .move(let point): built = add(mouse(.mouseMoved, point, .left))
        case .drag(let button, let point): built = add(mouse(Self.types(button).drag, point, button))
        case .button(let button, let down, let point, let clickCount):
            let event = mouse(down ? Self.types(button).down : Self.types(button).up, point, button)
            event?.setIntegerValueField(.mouseEventClickState, value: Int64(clickCount))
            built = add(event)
        case .scroll(let vertical, let horizontal):
            built = add(CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2,
                                wheel1: vertical, wheel2: horizontal, wheel3: 0))
        }
        return built ? events : nil
    }

    private static let allModifiers: CGEventFlags = [.maskCommand, .maskShift, .maskAlternate, .maskControl]
    private static func flags(_ modifiers: HostModifiers) -> CGEventFlags {
        var flags: CGEventFlags = []
        if modifiers.contains(.command) { flags.insert(.maskCommand) }
        if modifiers.contains(.shift) { flags.insert(.maskShift) }
        if modifiers.contains(.option) { flags.insert(.maskAlternate) }
        if modifiers.contains(.control) { flags.insert(.maskControl) }
        return flags
    }
    private static func button(_ button: HostMouseButton) -> CGMouseButton {
        switch button { case .left: .left; case .right: .right; case .middle: .center }
    }
    private static func types(_ button: HostMouseButton) -> (down: CGEventType, up: CGEventType, drag: CGEventType) {
        switch button {
        case .left: (.leftMouseDown, .leftMouseUp, .leftMouseDragged)
        case .right: (.rightMouseDown, .rightMouseUp, .rightMouseDragged)
        case .middle: (.otherMouseDown, .otherMouseUp, .otherMouseDragged)
        }
    }
}

/// What the host server needs from an injector.
protocol MacHostInputInjecting: AnyObject, Sendable {
    func start(bounds: HostDisplayBounds) throws(HostErrorCode)
    func accept(_ packet: HostClientPacket) throws(HostErrorCode)
    /// Releases everything the session still holds. Safe to call at any time.
    @discardableResult func stop() -> Bool
}

/// Injects one viewer session's input. Construction checks and posts nothing.
/// Every way out (stop, failure or deinit) releases what the session still holds.
final class MacHostInputSink: MacHostInputInjecting {
    private static let releaseAttempts = 3

    private let poster: any MacHostInputPosting
    private let accessibilityCheck: @Sendable () -> Bool
    private let now: @Sendable () -> ContinuousClock.Instant
    private let session = Mutex<HostInputState?>(nil)

    /// `accessibilityCheck` defaults to the poster's own permission.
    init(poster: any MacHostInputPosting = LiveMacHostInputPoster(), accessibilityCheck: (@Sendable () -> Bool)? = nil,
         now: @escaping @Sendable () -> ContinuousClock.Instant = { .now }) {
        self.poster = poster
        self.accessibilityCheck = accessibilityCheck ?? { poster.isTrusted() }
        self.now = now
    }
    deinit { stop() }

    /// Throws `.input` when Accessibility permission is missing.
    func start(bounds: HostDisplayBounds) throws(HostErrorCode) {
        guard accessibilityCheck() else { throw .input }
        let started = session.withLock { current in
            guard current == nil else { return false }
            current = HostInputState(bounds: bounds)
            return true
        }
        guard started else { throw .busy }
    }

    /// A failed injection ends input delivery, so later events cannot act on a
    /// desktop that missed an earlier one. macOS drops events silently once the
    /// permission is gone, so it is read again for every packet (about 10 µs);
    /// the viewer's heartbeat makes an idle session notice too.
    func accept(_ packet: HostClientPacket) throws(HostErrorCode) {
        let failure: HostErrorCode? = session.withLock { current in
            guard let held = current else { return .closed }
            // Commit only after posting: a refused key-down was never held, and a
            // refused key-up still is.
            var next = held
            let permitted = accessibilityCheck()
            let posted = permitted && (packet == .releaseAll
                ? release(&next) : next.apply(packet, now: now()).allSatisfy(poster.post))
            if posted { current = next; return nil }
            if !permitted || packet != .releaseAll { next = held; _ = release(&next) }
            current = nil
            return .input
        }
        if let failure { throw failure }
    }

    /// Returns false if macOS refused a release on every attempt.
    @discardableResult
    func stop() -> Bool {
        session.withLock { current in
            guard var held = current else { return true }
            current = nil
            return release(&held)
        }
    }

    private func release(_ held: inout HostInputState) -> Bool {
        var pending = held.releaseAll()
        for _ in 0..<Self.releaseAttempts where !pending.isEmpty { pending = pending.filter { !poster.post($0) } }
        return pending.isEmpty
    }
}
