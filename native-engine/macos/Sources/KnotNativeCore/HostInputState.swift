// SPDX-License-Identifier: GPL-3.0-only
import Foundation

public extension WindowsScanCodes {
    private struct ScanKey: Hashable { let scan: UInt16, extended: Bool }
    /// Derived from `map`, so the two directions cannot drift apart. Sorting makes
    /// the lowest key code win if two Mac keys ever share one scan code.
    private static let reverse: [ScanKey: UInt16] = {
        var table: [ScanKey: UInt16] = [:]
        for (code, entry) in map.sorted(by: { $0.key < $1.key }) {
            let key = ScanKey(scan: entry.0, extended: entry.1)
            if table[key] == nil { table[key] = code }
        }
        return table
    }()
    /// The Mac virtual key for a Windows set-1 scan code, or nil if it has none.
    static func macKeyCode(scan: UInt16, extended: Bool) -> UInt16? {
        reverse[ScanKey(scan: scan, extended: extended)]
    }
}

public struct HostPoint: Sendable, Equatable {
    public let x: Double, y: Double
    public init(x: Double, y: Double) { self.x = x; self.y = y }
}

/// The captured display in global desktop coordinates (top-left origin).
public struct HostDisplayBounds: Sendable, Equatable {
    public let x: Double, y: Double, width: Double, height: Double
    public init(x: Double, y: Double, width: Double, height: Double) throws {
        guard [x, y, width, height, x + width, y + height].allSatisfy(\.isFinite), width >= 1, height >= 1 else {
            throw NativeFailure.malformed
        }
        self.x = x; self.y = y; self.width = width; self.height = height
    }
    /// 0 and 65535 are the first and last point of the display. The far edge is
    /// exclusive: x + width already belongs to a neighbouring display.
    public func point(x wireX: UInt16, y wireY: UInt16) -> HostPoint {
        func place(_ value: UInt16, _ origin: Double, _ extent: Double) -> Double {
            min(origin + extent - 1, max(origin, origin + Double(value) / 65535 * (extent - 1)))
        }
        return HostPoint(x: place(wireX, x, width), y: place(wireY, y, height))
    }
}

public struct HostModifiers: OptionSet, Sendable, Hashable {
    public let rawValue: UInt8
    public init(rawValue: UInt8) { self.rawValue = rawValue }
    public static let command = HostModifiers(rawValue: 1)
    public static let shift = HostModifiers(rawValue: 2)
    public static let option = HostModifiers(rawValue: 4)
    public static let control = HostModifiers(rawValue: 8)
    init(keyCode: UInt16) {
        switch keyCode {
        case 54, 55: self = .command
        case 56, 60: self = .shift
        case 58, 61: self = .option
        case 59, 62: self = .control
        default: self = []
        }
    }
}

/// One OS event to inject. `modifiers` are the viewer's own held modifiers after
/// the event, never the state of the host's physical keyboard.
public struct HostInputEffect: Sendable, Equatable {
    public enum Action: Sendable, Equatable {
        case key(code: UInt16, down: Bool, isRepeat: Bool)
        case text(String)
        case move(HostPoint)
        case drag(HostMouseButton, HostPoint)
        /// A release carries the count of the press it ends.
        case button(HostMouseButton, down: Bool, HostPoint, clickCount: Int = 1)
        case scroll(verticalPixels: Int32, horizontalPixels: Int32)
    }
    public let action: Action
    public let modifiers: HostModifiers
    public init(_ action: Action, modifiers: HostModifiers = []) { self.action = action; self.modifiers = modifiers }
}

/// Counts presses the way macOS does for a local mouse. The viewer sends plain
/// presses, and macOS leaves the counting of posted events to whoever posts them.
struct HostClickTracker: Sendable, Equatable {
    /// The macOS default. The user's own setting is readable only through AppKit.
    static let windowMilliseconds: Int64 = 500
    /// In points: hand tremor and coordinate rounding stay inside it.
    static let radius = 5.0

    private struct Press: Sendable, Equatable {
        let button: HostMouseButton, point: HostPoint, at: ContinuousClock.Instant, count: Int
    }
    private var last: Press?

    mutating func press(_ button: HostMouseButton, at point: HostPoint, now: ContinuousClock.Instant) -> Int {
        var count = 1
        if let last, last.button == button, now >= last.at, now - last.at <= .milliseconds(Self.windowMilliseconds),
           Self.isNear(last.point, point) { count = last.count + 1 }
        last = Press(button: button, point: point, at: now, count: count)
        return count
    }
    /// Leaving the spot ends the sequence, even if the pointer comes back in time.
    mutating func move(to point: HostPoint) { if let last, !Self.isNear(last.point, point) { self.last = nil } }
    mutating func reset() { last = nil }

    private static func isNear(_ a: HostPoint, _ b: HostPoint) -> Bool {
        let x = a.x - b.x, y = a.y - b.y
        return x * x + y * y <= radius * radius
    }
}

/// Tracks exactly what this session holds down. It is a value, so an injector can
/// commit the next state only after the OS accepted the event.
public struct HostInputState: Sendable, Equatable {
    /// Wheel units per pixel: the inverse of the precise scale in `Input.scroll`.
    public static let wheelUnitsPerPixel: Int32 = 12
    /// The wheel packet carries the viewer's AppKit deltas unchanged: positive is
    /// up, and positive horizontal is LEFT. CGEvent uses the same signs, so neither
    /// axis flips here. Win32 `WM_MOUSEHWHEEL` is the opposite (positive is right);
    /// a Windows viewer has to negate its horizontal delta for a macOS host.
    public static let horizontalWheelSign: Int32 = 1
    /// CGEvent carries only a short Unicode string per keyboard event.
    public static let textChunkUnits = 20

    public let bounds: HostDisplayBounds
    /// In press order, so a release unwinds the most recent press first.
    public private(set) var heldKeys: [UInt16] = []
    public private(set) var heldButtons: [HostMouseButton] = []
    private var pointer: HostPoint
    private var clicks = HostClickTracker()
    private var heldClickCounts: [HostMouseButton: Int] = [:]
    private var verticalRemainder: Int32 = 0, horizontalRemainder: Int32 = 0

    public init(bounds: HostDisplayBounds) {
        self.bounds = bounds
        pointer = bounds.point(x: 32768, y: 32768)
    }

    public var isIdle: Bool { heldKeys.isEmpty && heldButtons.isEmpty }
    public var modifiers: HostModifiers { heldKeys.reduce(into: []) { $0.formUnion(HostModifiers(keyCode: $1)) } }

    /// Releases for keys and buttons this session does not hold produce nothing,
    /// as do scan codes without a Mac key. `now` only decides double-clicks.
    public mutating func apply(_ packet: HostClientPacket, now: ContinuousClock.Instant = .now) -> [HostInputEffect] {
        switch packet {
        case .heartbeat: return []
        case .releaseAll: return releaseAll()
        case .text(let text):
            return Self.chunks(text).map { HostInputEffect(.text($0)) }
        case .key(let scan, let extended, let down):
            guard let code = WindowsScanCodes.macKeyCode(scan: scan, extended: extended) else { return [] }
            let held = heldKeys.contains(code)
            guard down || held else { return [] }
            if down { if !held { heldKeys.append(code) } } else { heldKeys.removeAll { $0 == code } }
            return [HostInputEffect(.key(code: code, down: down, isRepeat: down && held), modifiers: modifiers)]
        case .pointer(let action, let x, let y):
            return apply(action, at: bounds.point(x: x, y: y), now: now)
        case .wheel(let vertical, let horizontal):
            // Keep sub-pixel motion so a slow trackpad scroll is not lost.
            verticalRemainder += vertical; horizontalRemainder += horizontal * Self.horizontalWheelSign
            let rows = verticalRemainder / Self.wheelUnitsPerPixel, columns = horizontalRemainder / Self.wheelUnitsPerPixel
            verticalRemainder %= Self.wheelUnitsPerPixel; horizontalRemainder %= Self.wheelUnitsPerPixel
            guard rows != 0 || columns != 0 else { return [] }
            return [HostInputEffect(.scroll(verticalPixels: rows, horizontalPixels: columns), modifiers: modifiers)]
        }
    }

    private mutating func apply(_ action: HostPointerAction, at point: HostPoint, now: ContinuousClock.Instant) -> [HostInputEffect] {
        let motion: HostInputEffect.Action
        switch action {
        case .down(let button) where !heldButtons.contains(button):
            pointer = point; heldButtons.append(button)
            let count = clicks.press(button, at: point, now: now)
            heldClickCounts[button] = count
            return [HostInputEffect(.button(button, down: true, point, clickCount: count), modifiers: modifiers)]
        case .up(let button):
            guard heldButtons.contains(button) else { return [] }
            pointer = point; heldButtons.removeAll { $0 == button }
            clicks.move(to: point)
            return [release(button, at: point)]
        case .move, .down:
            // macOS reports motion with a held button as a drag of that button.
            pointer = point; clicks.move(to: point)
            motion = heldButtons.first.map { .drag($0, point) } ?? .move(point)
        }
        return [HostInputEffect(motion, modifiers: modifiers)]
    }

    private mutating func release(_ button: HostMouseButton, at point: HostPoint) -> HostInputEffect {
        HostInputEffect(.button(button, down: false, point, clickCount: heldClickCounts.removeValue(forKey: button) ?? 1),
                        modifiers: modifiers)
    }

    /// Exactly one key-up per held key and one button-up per held button, and
    /// nothing else. Calling it again returns an empty list.
    public mutating func releaseAll() -> [HostInputEffect] {
        var effects: [HostInputEffect] = []
        while let button = heldButtons.popLast() {
            effects.append(release(button, at: pointer))
        }
        while let code = heldKeys.popLast() {
            effects.append(HostInputEffect(.key(code: code, down: false, isRepeat: false), modifiers: modifiers))
        }
        verticalRemainder = 0; horizontalRemainder = 0; clicks.reset()
        return effects
    }

    /// Splits committed text without cutting a character, falling back to scalar
    /// boundaries only for a single character longer than one event can carry.
    static func chunks(_ text: String) -> [String] {
        var result: [String] = [], current = ""
        func add(_ piece: String) {
            if !current.isEmpty, current.utf16.count + piece.utf16.count > textChunkUnits { result.append(current); current = "" }
            current += piece
        }
        for character in text {
            if character.utf16.count <= textChunkUnits { add(String(character)) }
            else { for scalar in character.unicodeScalars { add(String(scalar)) } }
        }
        if !current.isEmpty { result.append(current) }
        return result
    }
}
