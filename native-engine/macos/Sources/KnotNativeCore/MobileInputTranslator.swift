// SPDX-License-Identifier: GPL-3.0-only
import Foundation

public enum MobilePointerMode: String, Sendable, Equatable, CaseIterable { case directTouch, trackpad }

/// Authored touch thresholds, in milliseconds and view points.
public enum MobileGesture {
    /// From a finger leaving to the next one landing: still the same tap sequence.
    public static let doubleTapMilliseconds: Int64 = 250
    public static let longPressMilliseconds: Int64 = 500
    /// A finger that stays down longer than this was not a trackpad tap.
    public static let tapMilliseconds: Int64 = 250
    public static let trackpadSlop = 4.0, touchSlop = 10.0
    /// A second direct tap this close to the first lands on the first one's spot,
    /// because hosts only count a double-click within a few pixels.
    public static let doubleTapRadius = 24.0
}

public struct MobileHostPoint: Sendable, Equatable {
    public let x: UInt16, y: UInt16
    public init(x: UInt16, y: UInt16) { self.x = x; self.y = y }
}

/// Every finger on the glass after one event: how many, and where their centre is.
/// Zero fingers means the last one just left, at the given position.
public struct MobileTouchFrame: Sendable, Equatable {
    public let fingers: Int, x: Double, y: Double, at: ContinuousClock.Instant
    public init(fingers: Int, x: Double, y: Double, at: ContinuousClock.Instant) {
        self.fingers = fingers; self.x = x; self.y = y; self.at = at
    }
    fileprivate var isValid: Bool { fingers >= 0 && x.isFinite && y.isFinite }
    fileprivate func distance(to other: MobileTouchFrame) -> Double { hypot(x - other.x, y - other.y) }
}

/// Where the aspect-fit host picture sits inside a top-left-origin view.
public struct MobileViewportRect: Sendable, Equatable {
    public let x: Double, y: Double, width: Double, height: Double
    private let viewWidth: Double, viewHeight: Double, contentWidth: Double, contentHeight: Double

    public init?(viewWidth: Double, viewHeight: Double, contentWidth: Double, contentHeight: Double) {
        guard Input.point(x: viewWidth / 2, y: viewHeight / 2, viewWidth: viewWidth, viewHeight: viewHeight,
                          imageWidth: contentWidth, imageHeight: contentHeight, clamp: true) != nil else { return nil }
        let scale = min(viewWidth / contentWidth, viewHeight / contentHeight)
        width = contentWidth * scale; height = contentHeight * scale
        x = (viewWidth - width) / 2; y = (viewHeight - height) / 2
        self.viewWidth = viewWidth; self.viewHeight = viewHeight
        self.contentWidth = contentWidth; self.contentHeight = contentHeight
    }
    private func project(_ px: Double, _ py: Double, clamp: Bool) -> MobileHostPoint? {
        Input.point(x: px, y: py, viewWidth: viewWidth, viewHeight: viewHeight, imageWidth: contentWidth,
                    imageHeight: contentHeight, clamp: clamp).map { MobileHostPoint(x: $0.0, y: $0.1) }
    }
    /// Positions in the letterbox clamp to the nearest edge of the picture.
    public func hostPoint(x: Double, y: Double) -> MobileHostPoint? { project(x, y, clamp: true) }
    public func contains(x: Double, y: Double) -> Bool { project(x, y, clamp: false) != nil }
    public func viewPoint(_ point: MobileHostPoint) -> (x: Double, y: Double) {
        (x + Double(point.x) / 65535 * width, y + Double(point.y) / 65535 * height)
    }
}

public enum MobileScroll {
    /// Content follows the fingers. Positive vertical is up on both hosts, but
    /// positive horizontal is left on macOS and right on Windows. A host that
    /// names no OS is a Windows host that predates capabilities.
    public static func packet(dx: Double, dy: Double, hostOS: HostOS?) -> Packet? {
        Input.scroll(vertical: dy, horizontal: hostOS == .macos ? dx : -dx, precise: true)
    }
}

private func pointer(_ actions: UInt8..., at point: MobileHostPoint) -> [Packet] {
    actions.compactMap { try? Input.pointer(action: $0, x: point.x, y: point.y) }
}

/// Relative pointer. A tap presses at once and releases when the double-tap window
/// closes; a finger that lands inside the window takes that same press over. So a
/// drag is one press, never the double-click that would open what it drags.
public struct MobileTrackpadTranslator: Sendable, Equatable {
    public static let maximumSensitivity: Double = 4
    public static let minimumSensitivity = 0.25
    private enum Gesture: Sendable { case idle, touching, moving, dragging, pair, scrolling, spent }

    public var hostOS: HostOS?
    public var sensitivity: Double { didSet { sensitivity = Self.bounded(sensitivity) } }
    private var cursorX = 32767.5, cursorY = 32767.5
    private var gesture = Gesture.idle
    private var origin: MobileTouchFrame?, last: MobileTouchFrame?
    private var began: ContinuousClock.Instant?
    private var holdsLeft = false
    private var releaseAt: ContinuousClock.Instant?

    public init(hostOS: HostOS? = nil, sensitivity: Double = 1) {
        self.hostOS = hostOS; self.sensitivity = Self.bounded(sensitivity)
    }
    private static func bounded(_ value: Double) -> Double {
        value.isFinite ? min(maximumSensitivity, max(minimumSensitivity, value)) : 1
    }
    public var cursor: MobileHostPoint { MobileHostPoint(x: UInt16(cursorX.rounded()), y: UInt16(cursorY.rounded())) }
    /// When `tick` has work to do even if no finger moves.
    public var nextDeadline: ContinuousClock.Instant? { releaseAt }

    /// Slow motion stays one to one for precision; a flick covers up to three times.
    public static func acceleration(pointsPerSecond speed: Double) -> Double {
        guard speed.isFinite else { return 1 }
        return 1 + 2 * min(1, max(0, (speed - 150) / 1350))
    }

    public mutating func tick(now: ContinuousClock.Instant) -> [Packet] {
        guard let releaseAt, now >= releaseAt else { return [] }
        return releaseLeft()
    }

    public mutating func touch(_ frame: MobileTouchFrame, in viewport: MobileViewportRect) -> [Packet] {
        guard frame.isValid else { return [] }
        var packets = tick(now: frame.at)
        guard frame.fingers > 0 else {
            packets += lift(at: frame.at)
            gesture = .idle; origin = nil; last = nil; began = nil
            return packets
        }
        defer { last = frame }
        guard let last, last.fingers == frame.fingers else {
            packets += fingersChanged(to: frame)
            origin = frame // The centre jumps with the count, which is not motion.
            return packets
        }
        let moved = origin.map { frame.distance(to: $0) > MobileGesture.trackpadSlop } ?? false
        switch gesture {
        case .touching where moved || !isQuick(at: frame.at):
            gesture = holdsLeft ? .dragging : .moving
            packets += move(from: last, to: frame, in: viewport)
        case .moving, .dragging:
            packets += move(from: last, to: frame, in: viewport)
        case .pair where moved && frame.fingers == 2, .scrolling where frame.fingers == 2:
            gesture = .scrolling
            if let packet = MobileScroll.packet(dx: frame.x - last.x, dy: frame.y - last.y, hostOS: hostOS) { packets.append(packet) }
        default: break
        }
        return packets
    }

    /// Releases what this translator holds and ignores fingers that are still down.
    public mutating func releaseAll() -> [Packet] {
        gesture = last == nil ? .idle : .spent
        return releaseLeft()
    }

    private func isQuick(at now: ContinuousClock.Instant) -> Bool {
        began.map { now - $0 <= .milliseconds(MobileGesture.tapMilliseconds) } ?? false
    }
    private mutating func releaseLeft() -> [Packet] {
        releaseAt = nil
        guard holdsLeft else { return [] }
        holdsLeft = false
        return pointer(2, at: cursor)
    }
    private mutating func fingersChanged(to frame: MobileTouchFrame) -> [Packet] {
        if last == nil { began = frame.at }
        switch (gesture, frame.fingers) {
        case (.idle, 1): gesture = .touching; releaseAt = nil; return []
        case (.dragging, _): return [] // The button belongs to the gesture until every finger left.
        case (.idle, 2), (.touching, 2): gesture = .pair
        case (.moving, 2): gesture = .scrolling
        case (.pair, 1), (.scrolling, 1), (.scrolling, 2): return []
        default: gesture = .spent
        }
        return releaseLeft()
    }
    private mutating func lift(at now: ContinuousClock.Instant) -> [Packet] {
        switch gesture {
        case .touching where isQuick(at: now):
            let packets = releaseLeft() + pointer(1, at: cursor)
            holdsLeft = true; releaseAt = now + .milliseconds(MobileGesture.doubleTapMilliseconds)
            return packets
        case .touching, .dragging: return releaseLeft()
        case .pair where isQuick(at: now): return pointer(3, 4, at: cursor)
        default: return []
        }
    }
    private mutating func move(from old: MobileTouchFrame, to new: MobileTouchFrame, in viewport: MobileViewportRect) -> [Packet] {
        let seconds = max(0.001, (new.at - old.at) / .seconds(1)), before = cursor
        let gain = sensitivity * Self.acceleration(pointsPerSecond: new.distance(to: old) / seconds) * 65535
        cursorX = min(65535, max(0, cursorX + (new.x - old.x) * gain / viewport.width))
        cursorY = min(65535, max(0, cursorY + (new.y - old.y) * gain / viewport.height))
        return cursor == before ? [] : pointer(0, at: cursor)
    }
}

/// Absolute pointer: a finger acts exactly where it touches the picture.
public struct MobileDirectTouchTranslator: Sendable, Equatable {
    private enum Gesture: Sendable { case idle, touching, dragging, pair, scrolling, spent }
    private struct Tap: Sendable, Equatable { let frame: MobileTouchFrame, point: MobileHostPoint }

    public var hostOS: HostOS?
    private var gesture = Gesture.idle
    private var origin: MobileTouchFrame?, last: MobileTouchFrame?
    private var target = MobileHostPoint(x: 0, y: 0)
    private var lastTap: Tap?

    public init(hostOS: HostOS? = nil) { self.hostOS = hostOS }
    public var nextDeadline: ContinuousClock.Instant? {
        gesture == .touching ? origin.map { $0.at + .milliseconds(MobileGesture.longPressMilliseconds) } : nil
    }

    /// A finger that rested long enough right-clicks without having to lift.
    public mutating func tick(now: ContinuousClock.Instant) -> [Packet] {
        guard let nextDeadline, now >= nextDeadline else { return [] }
        gesture = .spent; lastTap = nil
        return pointer(3, 4, at: target)
    }

    public mutating func touch(_ frame: MobileTouchFrame, in viewport: MobileViewportRect) -> [Packet] {
        guard frame.isValid, let point = viewport.hostPoint(x: frame.x, y: frame.y) else { return [] }
        var packets = tick(now: frame.at)
        guard frame.fingers > 0 else {
            packets += lift(at: point, now: frame.at)
            gesture = .idle; origin = nil; last = nil
            return packets
        }
        defer { last = frame }
        guard let last, last.fingers == frame.fingers else {
            packets += fingersChanged(to: frame, at: point, inside: viewport.contains(x: frame.x, y: frame.y))
            origin = frame
            return packets
        }
        let moved = origin.map { frame.distance(to: $0) > MobileGesture.touchSlop } ?? false
        switch gesture {
        case .touching where moved:
            gesture = .dragging; lastTap = nil
            packets += pointer(1, at: target) + pointer(0, at: point); target = point
        case .dragging where point != target:
            packets += pointer(0, at: point); target = point
        case .pair where moved, .scrolling:
            // Hosts scroll whatever is under the pointer, so bring it along first.
            if gesture == .pair { packets += pointer(0, at: target) }
            gesture = .scrolling
            if let packet = MobileScroll.packet(dx: frame.x - last.x, dy: frame.y - last.y, hostOS: hostOS) { packets.append(packet) }
        default: break
        }
        return packets
    }

    public mutating func releaseAll() -> [Packet] {
        let packets = gesture == .dragging ? pointer(2, at: target) : []
        gesture = last == nil ? .idle : .spent; lastTap = nil
        return packets
    }

    private mutating func fingersChanged(to frame: MobileTouchFrame, at point: MobileHostPoint, inside: Bool) -> [Packet] {
        let held = gesture == .dragging ? pointer(2, at: target) : []
        switch (gesture, frame.fingers) {
        case (.idle, 1) where inside:
            gesture = .touching; target = point
            if let lastTap, frame.at - lastTap.frame.at <= .milliseconds(MobileGesture.doubleTapMilliseconds),
               frame.distance(to: lastTap.frame) <= MobileGesture.doubleTapRadius { target = lastTap.point }
        case (.idle, 2) where inside, (.touching, 2) where inside: gesture = .pair; target = point
        default: gesture = .spent
        }
        return held
    }
    private mutating func lift(at point: MobileHostPoint, now: ContinuousClock.Instant) -> [Packet] {
        switch gesture {
        case .touching:
            lastTap = origin.map { Tap(frame: MobileTouchFrame(fingers: 0, x: $0.x, y: $0.y, at: now), point: target) }
            return pointer(1, 2, at: target)
        case .dragging: return pointer(2, at: point)
        default: return []
        }
    }
}

/// USB HID keyboard usages (`UIKey.keyCode`, `GCKeyCode`) to Windows set-1 scan
/// codes. Pause has no single-code form on this wire, so it is left out.
public enum HIDKeyboardTranslator {
    public static let modifiers: ClosedRange<UInt16> = 0xe0...0xe7
    private static let map: [UInt16: (scan: UInt16, extended: Bool)] = {
        var table: [UInt16: (scan: UInt16, extended: Bool)] = [:]
        func run(_ first: UInt16, _ scans: [UInt16], extended: Bool = false) {
            for (offset, scan) in scans.enumerated() { table[first + UInt16(offset)] = (scan, extended) }
        }
        run(0x04, [0x1e, 0x30, 0x2e, 0x20, 0x12, 0x21, 0x22, 0x23, 0x17, 0x24, 0x25, 0x26, 0x32,  // A-M
                   0x31, 0x18, 0x19, 0x10, 0x13, 0x1f, 0x14, 0x16, 0x2f, 0x11, 0x2d, 0x15, 0x2c]) // N-Z
        run(0x1e, [0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08, 0x09, 0x0a, 0x0b])                   // 1-0
        run(0x28, [0x1c, 0x01, 0x0e, 0x0f, 0x39, 0x0c, 0x0d, 0x1a, 0x1b, 0x2b, 0x2b, 0x27, 0x28, 0x29, 0x33, 0x34, 0x35, 0x3a])
        run(0x3a, [0x3b, 0x3c, 0x3d, 0x3e, 0x3f, 0x40, 0x41, 0x42, 0x43, 0x44, 0x57, 0x58])       // F1-F12
        run(0x46, [0x37], extended: true)                                                         // Print Screen
        run(0x47, [0x46])                                                                         // Scroll Lock
        run(0x49, [0x52, 0x47, 0x49, 0x53, 0x4f, 0x51, 0x4d, 0x4b, 0x50, 0x48], extended: true)   // Insert-Up
        run(0x53, [0x45])                                                                         // Num Lock
        run(0x54, [0x35], extended: true)                                                         // Keypad /
        run(0x55, [0x37, 0x4a, 0x4e])                                                             // Keypad * - +
        run(0x58, [0x1c], extended: true)                                                         // Keypad Enter
        run(0x59, [0x4f, 0x50, 0x51, 0x4b, 0x4c, 0x4d, 0x47, 0x48, 0x49, 0x52, 0x53, 0x56])       // Keypad 1-0 . and ISO \
        run(0x65, [0x5d], extended: true)                                                         // Menu
        run(0x67, [0x59, 0x64, 0x65, 0x66, 0x67, 0x68, 0x69, 0x6a, 0x6b, 0x6c, 0x6d, 0x6e, 0x76]) // Keypad =, F13-F24
        run(0xe0, [0x1d, 0x2a, 0x38])                                                             // Left Control, Shift, Alt
        run(0xe3, [0x5b, 0x1d], extended: true)                                                   // Left GUI, Right Control
        run(0xe5, [0x36])                                                                         // Right Shift
        run(0xe6, [0x38, 0x5c], extended: true)                                                   // Right Alt, Right GUI
        return table
    }()
    /// With `commandAsControl`, Command-C on an Apple keyboard is Control-C on Windows.
    public static func scanCode(usage: UInt16, commandAsControl: Bool = false) -> (scan: UInt16, extended: Bool)? {
        switch usage {
        case 0xe3 where commandAsControl: map[0xe0]
        case 0xe7 where commandAsControl: map[0xe4]
        default: map[usage]
        }
    }
}

/// Remembers the code each held key went out as, so its release always matches the
/// press even if the mapping changed while it was down.
public struct HIDKeyOwnership: Sendable, Equatable {
    private struct Held: Sendable, Equatable {
        let usage: UInt16, scan: UInt16, extended: Bool
        func packet(down: Bool) -> Packet? { try? Input.key(down: down, scan: scan, extended: extended) }
        func sharesCode(with other: Held) -> Bool { scan == other.scan && extended == other.extended }
    }
    private var held: [Held] = [] // In press order.
    public init() {}
    public var count: Int { held.count }
    public func owns(_ usage: UInt16) -> Bool { held.contains { $0.usage == usage } }

    public mutating func press(_ usage: UInt16, commandAsControl: Bool = false) -> Packet? {
        if let key = held.first(where: { $0.usage == usage }) { return key.packet(down: true) }
        guard let code = HIDKeyboardTranslator.scanCode(usage: usage, commandAsControl: commandAsControl) else { return nil }
        let key = Held(usage: usage, scan: code.scan, extended: code.extended)
        held.append(key)
        return key.packet(down: true)
    }
    /// Nothing goes out while another held key still needs the same code.
    public mutating func release(_ usage: UInt16) -> Packet? {
        guard let index = held.firstIndex(where: { $0.usage == usage }) else { return nil }
        let key = held.remove(at: index)
        return held.contains { $0.sharesCode(with: key) } ? nil : key.packet(down: false)
    }
    /// UIKit reports a held key once, so the viewer repeats the newest ordinary one.
    public func repeatPacket() -> Packet? {
        held.last { !HIDKeyboardTranslator.modifiers.contains($0.usage) && $0.usage != 0x39 }?.packet(down: true)
    }
    /// One release per held code, newest first. Calling it again returns nothing.
    public mutating func releaseAll() -> [Packet] {
        var packets: [Packet] = []
        while let usage = held.last?.usage { if let packet = release(usage) { packets.append(packet) } }
        return packets
    }
}
