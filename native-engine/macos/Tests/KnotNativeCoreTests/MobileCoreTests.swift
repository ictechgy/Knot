// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import Testing
@testable import KnotNativeCore
@testable import KnotNativePreview

// Authored gestures on a hand-moved clock. No touch screen, keyboard or network.
private let start = ContinuousClock.now
private func at(_ milliseconds: Int64) -> ContinuousClock.Instant { start + .milliseconds(milliseconds) }
private func frame(_ fingers: Int, _ x: Double, _ y: Double, _ milliseconds: Int64) -> MobileTouchFrame {
    MobileTouchFrame(fingers: fingers, x: x, y: y, at: at(milliseconds))
}
private func screen(_ width: Double = 1000, _ height: Double = 500) throws -> MobileViewportRect {
    try #require(MobileViewportRect(viewWidth: width, viewHeight: height, contentWidth: 1920, contentHeight: 960))
}

/// The host's own parser reads every packet back, so a test cannot pass on bytes a
/// host would refuse.
private func decoded(_ packets: [Packet]) throws -> [HostClientPacket] { try packets.map { try HostClientPacket($0) } }
private func actions(_ packets: [Packet]) throws -> [HostPointerAction] {
    try decoded(packets).map {
        guard case .pointer(let action, _, _) = $0 else { throw NativeFailure.malformed }
        return action
    }
}
private func position(_ packet: Packet?) throws -> MobileHostPoint {
    guard case .pointer(_, let x, let y) = try HostClientPacket(#require(packet)) else { throw NativeFailure.malformed }
    return MobileHostPoint(x: x, y: y)
}
private func wheel(_ packet: Packet?) throws -> [Int32] {
    guard case .wheel(let vertical, let horizontal) = try HostClientPacket(#require(packet)) else { throw NativeFailure.malformed }
    return [vertical, horizontal]
}

/// `#require` cannot take a mutating call directly.
private func found<T>(_ value: T?) throws -> T { try #require(value) }

// MARK: Viewport

@Test func mobileViewportMapsTheLetterboxedPictureToTheWholeHostScreen() throws {
    let bars = try #require(MobileViewportRect(viewWidth: 1000, viewHeight: 1000, contentWidth: 1920, contentHeight: 1080))
    for (value, expected) in [(bars.x, 0), (bars.y, 218.75), (bars.width, 1000), (bars.height, 562.5)] { #expect(abs(value - expected) < 1e-9) }
    #expect(bars.hostPoint(x: 0, y: 218.75) == MobileHostPoint(x: 0, y: 0))
    #expect(bars.hostPoint(x: 1000, y: 781.25) == MobileHostPoint(x: 65535, y: 65535))
    #expect(bars.hostPoint(x: 500, y: 500) == MobileHostPoint(x: 32768, y: 32768))
    // Anything in the black bars, or off the view, lands on the nearest edge.
    #expect(bars.hostPoint(x: 500, y: 0) == MobileHostPoint(x: 32768, y: 0))
    #expect(bars.hostPoint(x: -1e9, y: 1e9) == MobileHostPoint(x: 0, y: 65535))
    #expect(bars.contains(x: 500, y: 219) && !bars.contains(x: 500, y: 218) && !bars.contains(x: 1001, y: 500))
    let back = bars.viewPoint(MobileHostPoint(x: 65535, y: 0))
    #expect(abs(back.x - 1000) < 1e-9 && abs(back.y - 218.75) < 1e-9)
}

@Test func mobileViewportRejectsDegenerateDimensionsAndPositions() throws {
    let bad: [Double] = [0, -1, .nan, .infinity]
    for value in bad {
        #expect(MobileViewportRect(viewWidth: value, viewHeight: 10, contentWidth: 10, contentHeight: 10) == nil)
        #expect(MobileViewportRect(viewWidth: 10, viewHeight: value, contentWidth: 10, contentHeight: 10) == nil)
        #expect(MobileViewportRect(viewWidth: 10, viewHeight: 10, contentWidth: value, contentHeight: 10) == nil)
        #expect(MobileViewportRect(viewWidth: 10, viewHeight: 10, contentWidth: 10, contentHeight: value) == nil)
    }
    let view = try screen()
    #expect(view.hostPoint(x: .nan, y: 0) == nil && view.hostPoint(x: 0, y: .infinity) == nil)
}

// MARK: Trackpad mode

@Test func mobileGestureConstantsMatchTheContract() {
    #expect(MobileGesture.doubleTapMilliseconds == 250)
    #expect(MobileGesture.longPressMilliseconds == 500)
    #expect(MobileTrackpadTranslator.maximumSensitivity == 4)
    #expect(MobileTrackpadTranslator(sensitivity: 99).sensitivity == 4)
    #expect(MobileTrackpadTranslator(sensitivity: 0).sensitivity == MobileTrackpadTranslator.minimumSensitivity)
    #expect(MobileTrackpadTranslator(sensitivity: .nan).sensitivity == 1)
    // A host counts a double-click within 500 ms from press to press.
    #expect(MobileGesture.doubleTapMilliseconds + MobileGesture.tapMilliseconds <= HostClickTracker.windowMilliseconds)
}

@Test func trackpadMovesTheCursorRelativelyAndStopsAtTheEdges() throws {
    let view = try screen()
    var pad = MobileTrackpadTranslator()
    #expect(pad.cursor == MobileHostPoint(x: 32768, y: 32768))
    #expect(pad.touch(frame(1, 900, 20, 0), in: view).isEmpty) // Where the finger lands does not matter.
    #expect(pad.touch(frame(1, 902, 20, 50), in: view).isEmpty) // Still a possible tap.
    let moved = pad.touch(frame(1, 912, 20, 150), in: view) // 100 points per second: one to one.
    #expect(try actions(moved) == [.move])
    #expect(pad.cursor == MobileHostPoint(x: 33423, y: 32768)) // 10 of 1000 points is 655 of 65535.
    #expect(try position(moved.first) == pad.cursor)
    #expect(pad.touch(frame(1, 912, 20, 200), in: view).isEmpty) // No motion, no packet.
    for step in 1...40 { _ = pad.touch(frame(1, 912 - Double(step) * 100, 20 - Double(step) * 100, 200 + Int64(step)), in: view) }
    #expect(pad.cursor == MobileHostPoint(x: 0, y: 0))
    #expect(pad.touch(frame(0, 0, 0, 900), in: view).isEmpty && pad.nextDeadline == nil)
}

@Test func trackpadSpeedsUpFlicksAndNudgesAfterAFingerRests() throws {
    #expect(MobileTrackpadTranslator.acceleration(pointsPerSecond: 0) == 1)
    #expect(MobileTrackpadTranslator.acceleration(pointsPerSecond: 825) == 2)
    #expect(MobileTrackpadTranslator.acceleration(pointsPerSecond: 1e9) == 3)
    #expect(MobileTrackpadTranslator.acceleration(pointsPerSecond: .nan) == 1)
    let view = try screen()
    var slow = MobileTrackpadTranslator(), fast = MobileTrackpadTranslator(), eager = MobileTrackpadTranslator(sensitivity: 2)
    _ = slow.touch(frame(1, 0, 0, 0), in: view); _ = fast.touch(frame(1, 0, 0, 0), in: view); _ = eager.touch(frame(1, 0, 0, 0), in: view)
    _ = slow.touch(frame(1, 50, 0, 1000), in: view); _ = fast.touch(frame(1, 50, 0, 10), in: view); _ = eager.touch(frame(1, 50, 0, 1000), in: view)
    let base = Int(slow.cursor.x) - 32768
    #expect(abs(Int(fast.cursor.x) - 32768 - base * 3) <= 2 && abs(Int(eager.cursor.x) - 32768 - base * 2) <= 2)
    // One point is below the tap threshold, but a rested finger can no longer tap.
    var nudge = MobileTrackpadTranslator()
    _ = nudge.touch(frame(1, 0, 0, 0), in: view)
    #expect(try actions(nudge.touch(frame(1, 1, 0, 300), in: view)) == [.move])
}

@Test func trackpadTapPressesAtOnceAndReleasesWhenTheWindowCloses() throws {
    let view = try screen()
    var pad = MobileTrackpadTranslator()
    _ = pad.touch(frame(1, 10, 10, 0), in: view)
    let press = pad.touch(frame(0, 11, 10, 100), in: view)
    #expect(try actions(press) == [.down(.left)] && position(press.first) == pad.cursor)
    #expect(pad.nextDeadline == at(350))
    #expect(pad.tick(now: at(349)).isEmpty)
    #expect(try actions(pad.tick(now: at(350))) == [.up(.left)])
    #expect(pad.nextDeadline == nil && pad.tick(now: at(999)).isEmpty)
    // A late timer cannot keep the button down into the next touch.
    _ = pad.touch(frame(1, 0, 0, 2000), in: view); _ = pad.touch(frame(0, 0, 0, 2100), in: view)
    #expect(try actions(pad.touch(frame(1, 0, 0, 2400), in: view)) == [.up(.left)])
    // Held too long, or moved, is not a tap.
    #expect(pad.touch(frame(0, 0, 0, 2700), in: view).isEmpty)
}

@Test func trackpadDoubleTapIsADoubleClickOnTheHost() throws {
    let view = try screen()
    var pad = MobileTrackpadTranslator(), host = HostInputState(bounds: try HostDisplayBounds(x: 0, y: 0, width: 1920, height: 960))
    var counts: [Int] = []
    func deliver(_ packets: [Packet], _ milliseconds: Int64) throws {
        for effect in try decoded(packets).flatMap({ host.apply($0, now: at(milliseconds)) }) {
            if case .button(.left, true, _, let count) = effect.action { counts.append(count) }
        }
    }
    try deliver(pad.touch(frame(1, 0, 0, 0), in: view), 0)
    try deliver(pad.touch(frame(0, 0, 0, 80), in: view), 80)
    try deliver(pad.touch(frame(1, 3, 0, 200), in: view), 200)
    let second = pad.touch(frame(0, 3, 0, 280), in: view)
    #expect(try actions(second) == [.up(.left), .down(.left)])
    try deliver(second, 280); try deliver(pad.tick(now: at(530)), 530)
    #expect(counts == [1, 2] && host.isIdle)
}

@Test func trackpadTapAndDragIsOnePressThatFollowsTheFinger() throws {
    let view = try screen()
    var pad = MobileTrackpadTranslator()
    _ = pad.touch(frame(1, 0, 0, 0), in: view)
    var sent = pad.touch(frame(0, 0, 0, 80), in: view)
    sent += pad.touch(frame(1, 0, 0, 200), in: view)
    #expect(pad.nextDeadline == nil) // The landed finger owns the press now.
    sent += pad.touch(frame(1, 20, 0, 300), in: view)
    sent += pad.touch(frame(2, 30, 0, 400), in: view) // A second finger neither drops it nor jumps.
    sent += pad.touch(frame(2, 40, 0, 500), in: view)
    sent += pad.touch(frame(1, 90, 0, 600), in: view)
    sent += pad.touch(frame(0, 90, 0, 5000), in: view)
    #expect(try actions(sent) == [.down(.left), .move, .move, .up(.left)])
    #expect(try position(sent.last) == pad.cursor)
}

@Test func trackpadTwoFingersRightClickOrScroll() throws {
    let view = try screen()
    var pad = MobileTrackpadTranslator(hostOS: .windows)
    _ = pad.touch(frame(1, 0, 0, 0), in: view); _ = pad.touch(frame(2, 20, 0, 20), in: view) // Fingers never land together.
    _ = pad.touch(frame(1, 0, 0, 100), in: view)
    #expect(try actions(pad.touch(frame(0, 0, 0, 110), in: view)) == [.down(.right), .up(.right)])

    _ = pad.touch(frame(2, 0, 0, 1000), in: view)
    #expect(pad.touch(frame(2, 2, 2, 1010), in: view).isEmpty)
    // Fingers move down and right: the page follows, so up, and left.
    #expect(try wheel(pad.touch(frame(2, 6, 12, 1020), in: view).first) == [120, -48])
    pad.hostOS = .macos
    #expect(try wheel(pad.touch(frame(2, 10, 12, 1030), in: view).first) == [0, 48])
    pad.hostOS = nil // A host without capabilities is an older Windows host.
    #expect(try wheel(pad.touch(frame(2, 14, 12, 1040), in: view).first) == [0, -48])
    #expect(try wheel(pad.touch(frame(2, 14, 9999, 1050), in: view).first) == [1200, 0])
    #expect(pad.touch(frame(1, 500, 0, 1060), in: view).isEmpty)
    #expect(pad.touch(frame(1, 900, 0, 1070), in: view).isEmpty) // The last finger does not drag the cursor away.
    #expect(pad.touch(frame(0, 900, 0, 1080), in: view).isEmpty)
    // Three fingers belong to iPadOS.
    _ = pad.touch(frame(3, 0, 0, 2000), in: view); _ = pad.touch(frame(3, 50, 0, 2010), in: view)
    #expect(pad.touch(frame(0, 50, 0, 2020), in: view).isEmpty)
    #expect(pad.cursor == MobileHostPoint(x: 32768, y: 32768))
}

@Test func trackpadReleaseAllLetsGoOnceAndIgnoresFingersStillDown() throws {
    let view = try screen()
    var pad = MobileTrackpadTranslator()
    #expect(pad.releaseAll().isEmpty)
    _ = pad.touch(frame(1, 0, 0, 0), in: view); _ = pad.touch(frame(0, 0, 0, 50), in: view)
    _ = pad.touch(frame(1, 0, 0, 100), in: view); _ = pad.touch(frame(1, 50, 0, 150), in: view)
    #expect(try actions(pad.releaseAll()) == [.up(.left)])
    #expect(pad.releaseAll().isEmpty && pad.nextDeadline == nil)
    let parked = pad.cursor
    #expect(pad.touch(frame(1, 90, 0, 160), in: view).isEmpty && pad.touch(frame(0, 90, 0, 170), in: view).isEmpty)
    #expect(pad.cursor == parked)
    _ = pad.touch(frame(1, 0, 0, 1000), in: view) // The next touch starts clean.
    #expect(try actions(pad.touch(frame(0, 0, 0, 1050), in: view)) == [.down(.left)])
    #expect(pad.touch(frame(1, .nan, 0, 1060), in: view).isEmpty && pad.touch(frame(-1, 0, 0, 1060), in: view).isEmpty)
}

// MARK: Direct touch

@Test func directTapClicksExactlyWhereItTouched() throws {
    let view = try screen()
    var touch = MobileDirectTouchTranslator()
    #expect(touch.touch(frame(1, 250, 125, 0), in: view).isEmpty)
    let click = touch.touch(frame(0, 255, 125, 90), in: view) // Small roll of the finger.
    #expect(try actions(click) == [.down(.left), .up(.left)])
    #expect(try position(click.first) == MobileHostPoint(x: 16384, y: 16384))
    // A near second tap lands on the same pixel, a far or late one on its own.
    _ = touch.touch(frame(1, 262, 130, 200), in: view)
    #expect(try position(touch.touch(frame(0, 262, 130, 260), in: view).first) == MobileHostPoint(x: 16384, y: 16384))
    _ = touch.touch(frame(1, 400, 125, 400), in: view)
    #expect(try position(touch.touch(frame(0, 400, 125, 450), in: view).first).x == 26214)
    _ = touch.touch(frame(1, 405, 125, 2000), in: view)
    #expect(try position(touch.touch(frame(0, 405, 125, 2050), in: view).first).x == 26542)
}

@Test func directTouchInTheBlackBarsDoesNothing() throws {
    let view = try #require(MobileViewportRect(viewWidth: 1000, viewHeight: 1000, contentWidth: 1920, contentHeight: 1080))
    var touch = MobileDirectTouchTranslator()
    _ = touch.touch(frame(1, 500, 100, 0), in: view)
    #expect(touch.nextDeadline == nil && touch.touch(frame(1, 500, 500, 50), in: view).isEmpty)
    #expect(touch.touch(frame(0, 500, 500, 60), in: view).isEmpty)
}

@Test func directLongPressRightClicksWithoutLifting() throws {
    let view = try screen()
    var touch = MobileDirectTouchTranslator()
    _ = touch.touch(frame(1, 500, 250, 0), in: view)
    #expect(touch.nextDeadline == at(500) && touch.tick(now: at(499)).isEmpty)
    let click = touch.tick(now: at(500))
    #expect(try actions(click) == [.down(.right), .up(.right)] && position(click.first) == MobileHostPoint(x: 32768, y: 32768))
    #expect(touch.tick(now: at(900)).isEmpty && touch.touch(frame(1, 700, 250, 950), in: view).isEmpty)
    #expect(touch.touch(frame(0, 700, 250, 960), in: view).isEmpty)
    // A missed timer still gives the same click when the finger lifts.
    _ = touch.touch(frame(1, 500, 250, 2000), in: view)
    #expect(try actions(touch.touch(frame(0, 500, 250, 2600), in: view)) == [.down(.right), .up(.right)])
}

@Test func directDragStartsWhereTheFingerLandedAndMayLeaveThePicture() throws {
    let view = try screen()
    var touch = MobileDirectTouchTranslator()
    _ = touch.touch(frame(1, 250, 250, 0), in: view)
    #expect(touch.touch(frame(1, 258, 250, 20), in: view).isEmpty)
    let begin = touch.touch(frame(1, 500, 250, 40), in: view)
    #expect(try actions(begin) == [.down(.left), .move])
    #expect(try position(begin.first).x == 16384 && position(begin.last).x == 32768)
    #expect(touch.nextDeadline == nil && touch.touch(frame(1, 500, 250, 600), in: view).isEmpty)
    let end = touch.touch(frame(0, 2000, 250, 700), in: view)
    #expect(try actions(end) == [.up(.left)] && position(end.first).x == 65535)
}

@Test func directSecondFingerEndsADragAndTwoFingersScroll() throws {
    let view = try screen()
    var touch = MobileDirectTouchTranslator(hostOS: .macos)
    _ = touch.touch(frame(1, 250, 250, 0), in: view); _ = touch.touch(frame(1, 500, 250, 20), in: view)
    #expect(try actions(touch.touch(frame(2, 600, 250, 30), in: view)) == [.up(.left)])
    #expect(touch.touch(frame(2, 600, 400, 40), in: view).isEmpty && touch.touch(frame(0, 600, 400, 50), in: view).isEmpty)

    _ = touch.touch(frame(1, 400, 250, 1000), in: view); _ = touch.touch(frame(2, 500, 250, 1010), in: view)
    let first = touch.touch(frame(2, 520, 250, 1020), in: view)
    #expect(try first.count == 2 && position(first.first) == MobileHostPoint(x: 32768, y: 32768))
    #expect(try wheel(first.last) == [0, 240])
    #expect(try wheel(touch.touch(frame(2, 520, 240, 1030), in: view).first) == [-120, 0])
    #expect(touch.touch(frame(1, 400, 250, 1040), in: view).isEmpty && touch.touch(frame(0, 400, 250, 1050), in: view).isEmpty)
}

@Test func directReleaseAllDropsTheDragOnce() throws {
    let view = try screen()
    var touch = MobileDirectTouchTranslator()
    #expect(touch.releaseAll().isEmpty)
    _ = touch.touch(frame(1, 250, 250, 0), in: view); _ = touch.touch(frame(1, 500, 250, 20), in: view)
    let released = touch.releaseAll()
    #expect(try actions(released) == [.up(.left)] && position(released.first).x == 32768)
    #expect(touch.releaseAll().isEmpty && touch.touch(frame(1, 700, 250, 30), in: view).isEmpty)
    #expect(touch.touch(frame(0, 700, 250, 40), in: view).isEmpty)
    _ = touch.touch(frame(1, 250, 250, 1000), in: view) // A pending long press is forgotten too.
    #expect(touch.releaseAll().isEmpty && touch.nextDeadline == nil && touch.tick(now: at(9000)).isEmpty)
}

// MARK: Hardware keyboard

/// USB HID usages next to the Mac virtual key of the same physical key.
private let sameKeys: [(hid: UInt16, mac: UInt16)] = [
    (0x04, 0), (0x05, 11), (0x06, 8), (0x07, 2), (0x08, 14), (0x09, 3), (0x0a, 5), (0x0b, 4), (0x0c, 34), (0x0d, 38), (0x0e, 40),
    (0x0f, 37), (0x10, 46), (0x11, 45), (0x12, 31), (0x13, 35), (0x14, 12), (0x15, 15), (0x16, 1), (0x17, 17), (0x18, 32), (0x19, 9),
    (0x1a, 13), (0x1b, 7), (0x1c, 16), (0x1d, 6), (0x1e, 18), (0x1f, 19), (0x20, 20), (0x21, 21), (0x22, 23), (0x23, 22), (0x24, 26),
    (0x25, 28), (0x26, 25), (0x27, 29), (0x28, 36), (0x29, 53), (0x2a, 51), (0x2b, 48), (0x2c, 49), (0x2d, 27), (0x2e, 24), (0x2f, 33),
    (0x30, 30), (0x31, 42), (0x33, 41), (0x34, 39), (0x35, 50), (0x36, 43), (0x37, 47), (0x38, 44), (0x39, 57), (0x3a, 122), (0x3b, 120),
    (0x3c, 99), (0x3d, 118), (0x3e, 96), (0x3f, 97), (0x40, 98), (0x41, 100), (0x42, 101), (0x43, 109), (0x44, 103), (0x45, 111),
    (0x49, 114), (0x4a, 115), (0x4b, 116), (0x4c, 117), (0x4d, 119), (0x4e, 121), (0x4f, 124), (0x50, 123), (0x51, 125), (0x52, 126),
    (0x53, 71), (0x54, 75), (0x55, 67), (0x56, 78), (0x57, 69), (0x58, 76), (0x59, 83), (0x5a, 84), (0x5b, 85), (0x5c, 86), (0x5d, 87),
    (0x5e, 88), (0x5f, 89), (0x60, 91), (0x61, 92), (0x62, 82), (0x63, 65), (0xe0, 59), (0xe1, 56), (0xe2, 58), (0xe3, 55), (0xe4, 62),
    (0xe5, 60), (0xe6, 61), (0xe7, 54)
]

@Test func hidKeysSendTheSameCodesAsTheMacViewer() throws {
    for key in sameKeys {
        let hid = try #require(HIDKeyboardTranslator.scanCode(usage: key.hid), "\(key.hid)")
        let mac = try #require(WindowsScanCodes.map[key.mac], "\(key.mac)")
        #expect(hid.scan == mac.0 && hid.extended == mac.1, "HID \(key.hid)")
    }
    // Keys a Mac keyboard does not have.
    let extra: [UInt16: (UInt16, Bool)] = [0x32: (0x2b, false), 0x46: (0x37, true), 0x47: (0x46, false), 0x64: (0x56, false),
                                           0x65: (0x5d, true), 0x67: (0x59, false), 0x68: (0x64, false), 0x73: (0x76, false)]
    for (usage, code) in extra { #expect(try #require(HIDKeyboardTranslator.scanCode(usage: usage)) == code, "HID \(usage)") }
    for usage: UInt16 in [0, 1, 3, 0x48, 0x66, 0x74, 0xa5, 0xdf, 0xe8, 0xffff] {
        #expect(HIDKeyboardTranslator.scanCode(usage: usage) == nil, "HID \(usage)")
    }
}

@Test func hidOwnershipReleasesExactlyWhatItPressed() throws {
    var keys = HIDKeyOwnership()
    #expect(keys.press(0x48) == nil && keys.release(0x04) == nil && keys.count == 0)
    #expect(try decoded([found(keys.press(0xe3, commandAsControl: true))]) == [.key(scan: 0x1d, extended: false, down: true)])
    #expect(try decoded([found(keys.press(0x06))]) == [.key(scan: 0x2e, extended: false, down: true)])
    #expect(try keys.press(0x06) == Input.key(down: true, scan: 0x2e, extended: false) && keys.count == 2) // A repeat.
    // Command left as Control, so that is what comes back up, whatever the setting says now.
    #expect(try decoded([found(keys.release(0xe3))]) == [.key(scan: 0x1d, extended: false, down: false)])
    #expect(keys.owns(0x06) && !keys.owns(0xe3))
    #expect(try decoded([found(keys.release(0x06))]) == [.key(scan: 0x2e, extended: false, down: false)])
    #expect(keys.release(0x06) == nil && keys.count == 0)
}

@Test func hidKeysSharingACodeReleaseItOnlyOnce() throws {
    var keys = HIDKeyOwnership()
    _ = keys.press(0xe0); _ = keys.press(0xe3, commandAsControl: true)
    #expect(keys.release(0xe0) == nil)
    #expect(try keys.release(0xe3) == Input.key(down: false, scan: 0x1d, extended: false))
}

@Test func hidReleaseAllIsDeterministicAndRepeatsSkipModifiers() throws {
    var keys = HIDKeyOwnership()
    #expect(keys.repeatPacket() == nil && keys.releaseAll().isEmpty)
    for usage: UInt16 in [0xe1, 0x04, 0x50, 0xe6, 0x39] { _ = keys.press(usage) }
    #expect(try keys.repeatPacket() == Input.key(down: true, scan: 0x4b, extended: true))
    var host = HostInputState(bounds: try HostDisplayBounds(x: 0, y: 0, width: 100, height: 100))
    for usage: UInt16 in [0xe1, 0x04, 0x50, 0xe6, 0x39] {
        let code = try #require(HIDKeyboardTranslator.scanCode(usage: usage))
        _ = host.apply(.key(scan: code.scan, extended: code.extended, down: true))
    }
    let released = try decoded(keys.releaseAll())
    #expect(released == [.key(scan: 0x3a, extended: false, down: false), .key(scan: 0x38, extended: true, down: false),
                         .key(scan: 0x4b, extended: true, down: false), .key(scan: 0x1e, extended: false, down: false),
                         .key(scan: 0x2a, extended: false, down: false)])
    for packet in released { _ = host.apply(packet) }
    #expect(host.isIdle && keys.count == 0 && keys.releaseAll().isEmpty && keys.repeatPacket() == nil)
}

// MARK: Lifecycle

@Test func backgroundSuspendsAndOnlyASavedHostComesBack() {
    var life = MobileLifecycleStateMachine()
    life.sessionStarted(savedHostID: "a")
    #expect(life.enter(.active).isEmpty)
    #expect(life.enter(.inactive) == [.releaseInput])
    #expect(life.enter(.background) == [.suspendAndReleaseInput] && life.recovery == .suspended(hostID: "a"))
    #expect(life.enter(.background).isEmpty)
    #expect(life.enter(.inactive).isEmpty) // iOS passes through inactive on the way back.
    #expect(life.enter(.active) == [.reconnectNow] && life.recovery == .current(hostID: "a"))
    // Looking at Control Centre never ends the session.
    #expect(life.enter(.inactive) == [.releaseInput] && life.enter(.active) == [.resumeInput])
    // A one-time invitation has nothing to come back with.
    life.sessionStarted(savedHostID: nil)
    #expect(life.enter(.background) == [.suspendAndReleaseInput] && life.enter(.active) == [.resumeInput])
}

@Test func disconnectingOrTurningRecoveryOffNeverReconnects() {
    var life = MobileLifecycleStateMachine()
    life.sessionStarted(savedHostID: "a"); life.clearRecovery()
    #expect(life.recoveryHostID == nil && life.enter(.background) == [.suspendAndReleaseInput] && life.enter(.active) == [.resumeInput])
    life.sessionStarted(savedHostID: "a"); _ = life.enter(.background)
    #expect(life.recoveryHostID == "a")
    life.clearRecovery() // Removed while away.
    #expect(life.enter(.active) == [.resumeInput])
    life.sessionStarted(savedHostID: "a"); _ = life.enter(.background); life.autoReconnect = false
    #expect(life.recovery == .none && life.enter(.active) == [.resumeInput])
    life.sessionStarted(savedHostID: "a")
    #expect(life.recovery == .none)
    life.autoReconnect = true // Turning it back on does not revive an old intent.
    #expect(life.enter(.background) == [.suspendAndReleaseInput] && life.enter(.active) == [.resumeInput])
}

@Test func mobileWaitsExactlyAsLongAsTheMacViewer() {
    #expect(MobileSessionDeadlines.approvalSeconds == NativeSessionDeadlinePolicy.approvalTimeoutSeconds)
    #expect(MobileSessionDeadlines.firstImageSeconds == NativeSessionDeadlinePolicy.firstImageTimeoutSeconds)
    #expect(MobileSessionDeadlines.videoControlSeconds == NativeSessionDeadlinePolicy.videoControlTimeoutSeconds)
    for approval in [true, false] { for pending in [true, false] {
        #expect(MobileSessionDeadlines.silence(awaitingApproval: approval, videoControlPending: pending)
            == NativeSessionDeadlinePolicy.silenceBudget(phaseIsApproval: approval, videoControlPending: pending))
    } }
    #expect(MobileSessionDeadlines.reconnectDelays == NativeRecoveryPolicy.delays)
    #expect(MobileSessionDeadlines.reconnectDelay(attempt: -1) == .seconds(1) && MobileSessionDeadlines.reconnectDelay(attempt: 99) == .seconds(30))
}

// MARK: Bandwidth

@Test func networkClassComesFromThePathAndTheHostAddress() {
    func classify(_ address: String = "192.168.0.2", cellular: Bool = false, expensive: Bool = false, constrained: Bool = false) -> MobileNetworkClass {
        .classify(hostAddress: address, usesCellular: cellular, isExpensive: expensive, isConstrained: constrained)
    }
    #expect(classify() == .lanWifi && classify("10.0.0.4") == .lanWifi && classify("100.100.1.2") == .tailscaleWifi)
    #expect(classify("100.100.1.2", cellular: true) == .cellular5G && classify(expensive: true) == .cellular5G)
    #expect(classify("100.100.1.2", cellular: true, expensive: true, constrained: true) == .constrained)
}

@Test func everyNetworkClassAsksForSomethingAHostAccepts() throws {
    #expect(MobileNetworkClass.lanWifi.recommended == VideoConfiguration(width: 1920, height: 1080, fps: 60, bitrate: 18_000_000))
    #expect(MobileNetworkClass.tailscaleWifi.recommended == VideoConfiguration(width: 1920, height: 1080, fps: 30, bitrate: 10_000_000))
    #expect(MobileNetworkClass.cellular5G.recommended == VideoConfiguration(width: 1280, height: 720, fps: 30, bitrate: 4_000_000))
    #expect(MobileNetworkClass.constrained.recommended == MobileNetworkClass.cellular5G.recommended)
    for network in MobileNetworkClass.allCases {
        #expect(network.recommended.isValid && network.requestedProfile.isRequestedProfile, "\(network)")
        let request = try VideoControlRequest(operation: .profile, requestID: 1, profile: network.requestedProfile)
        #expect(try VideoControlRequest(request.packet.payload) == request)
    }
    // 720p itself is not a bound any host accepts, which is why the two differ.
    #expect(throws: NativeFailure.malformed) {
        try VideoControlRequest(operation: .profile, requestID: 1, profile: MobileNetworkClass.cellular5G.recommended)
    }
    #expect(MobileNetworkClass.cellular5G.requestedProfile == VideoConfiguration(width: 1920, height: 1080, fps: 30, bitrate: 4_000_000))
}

private func status(_ request: VideoControlRequest, _ outcome: VideoControlOutcome, _ reason: VideoControlReason = .none,
                    _ actual: VideoConfiguration) throws -> VideoControlStatus {
    var bytes = Data([1, request.operation.rawValue]); bytes.appendBE(request.requestID); bytes.appendBE(UInt64(1))
    bytes.append(contentsOf: [outcome.rawValue, reason.rawValue, 0])
    for value in [actual.width, actual.height, actual.fps, actual.bitrate] { bytes.appendBE(UInt32(value)) }
    bytes.appendBE(UInt64(0))
    return try VideoControlStatus(bytes)
}

@Test func bandwidthAdapterSendsOneRequestAtATimeAndSettles() throws {
    let heavy = VideoConfiguration(width: 2560, height: 1440, fps: 60, bitrate: 25_000_000)
    var adapter = MobileBandwidthAdapter()
    let first = try found(adapter.request(for: .lanWifi, actual: heavy, now: at(0)))
    #expect(first.requestID == 1 && first.profile == MobileNetworkClass.lanWifi.requestedProfile)
    #expect(adapter.request(for: .cellular5G, actual: heavy, now: at(9000)) == nil) // Still waiting for an answer.
    adapter.accept(try status(first, .preparing, .none, heavy), now: at(10))
    #expect(adapter.pending == first)
    let applied = MobileNetworkClass.lanWifi.recommended
    adapter.accept(try status(first, .applied, .none, applied), now: at(1000))
    #expect(adapter.pending == nil && adapter.request(for: .lanWifi, actual: applied, now: at(9000)) == nil)
    // Leaving Wi-Fi: after the host's cooldown, once.
    #expect(adapter.request(for: .cellular5G, actual: applied, now: at(2999)) == nil)
    let second = try found(adapter.request(for: .cellular5G, actual: applied, now: at(3000)))
    #expect(second.requestID == 2)
    adapter.accept(try status(first, .applied, .none, applied), now: at(3100)) // An answer to something else.
    #expect(adapter.pending == second)
    adapter.accept(try status(second, .rejected, .busy, applied), now: at(3100)) // Busy is worth another try.
    let third = try found(adapter.request(for: .cellular5G, actual: applied, now: at(5100)))
    adapter.accept(try status(third, .rejected, .unsupported, applied), now: at(5200)) // A refusal is not.
    #expect(third.requestID == 3 && adapter.request(for: .constrained, actual: applied, now: at(60_000)) == nil)
    #expect(adapter.request(for: .tailscaleWifi, actual: applied, now: at(60_000))?.requestID == 4)
}

@Test func bandwidthAdapterNeverAsksForMoreThanTheHostStartedWith() throws {
    let modest = VideoConfiguration(width: 1280, height: 720, fps: 30, bitrate: 4_000_000)
    var adapter = MobileBandwidthAdapter()
    for network in MobileNetworkClass.allCases { #expect(adapter.request(for: network, actual: modest, now: at(0)) == nil) }

    let chosen = VideoConfiguration(width: 1920, height: 1080, fps: 30, bitrate: 8_000_000)
    var roaming = MobileBandwidthAdapter()
    #expect(roaming.request(for: .lanWifi, actual: chosen, now: at(0)) == nil)
    let lower = try found(roaming.request(for: .cellular5G, actual: chosen, now: at(1)))
    let reduced = try #require(lower.profile)
    roaming.accept(try status(lower, .applied, .none, reduced), now: at(2))
    #expect(roaming.request(for: .lanWifi, actual: reduced, now: at(5000))?.profile == chosen) // Back up, no further.
}
