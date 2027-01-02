// SPDX-License-Identifier: GPL-3.0-only
import CoreGraphics
import Foundation
import IOKit.pwr_mgt
import Synchronization

/// The three OS calls the monitor makes, so tests never touch live power or
/// login-session state.
protocol MacHostPowerSystem: Sendable {
    func createSleepAssertion(reason: String) -> IOPMAssertionID?
    func releaseSleepAssertion(_ id: IOPMAssertionID)
    func sessionDictionary() -> [String: Any]?
}

struct LiveMacHostPowerSystem: MacHostPowerSystem {
    func createSleepAssertion(reason: String) -> IOPMAssertionID? {
        var id = IOPMAssertionID(kIOPMNullAssertionID)
        let status = IOPMAssertionCreateWithName(
            kIOPMAssertionTypePreventUserIdleSystemSleep as CFString,
            IOPMAssertionLevel(kIOPMAssertionLevelOn), reason as CFString, &id
        )
        return status == kIOReturnSuccess ? id : nil
    }
    func releaseSleepAssertion(_ id: IOPMAssertionID) { IOPMAssertionRelease(id) }
    func sessionDictionary() -> [String: Any]? { CGSessionCopyCurrentDictionary() as? [String: Any] }
}

/// What the host server needs from the power and login session.
protocol MacHostPowerObserving: Sendable {
    @discardableResult func setKeepAwake(_ active: Bool) -> Bool
    func isScreenLocked() -> Bool
}

/// Keeps the Mac reachable while sharing (the display may still sleep) and
/// answers whether its desktop can be captured. Construction makes no OS call.
final class MacHostPowerMonitor: MacHostPowerObserving {
    private let system: any MacHostPowerSystem
    private let assertion = Mutex<IOPMAssertionID?>(nil)

    init(system: any MacHostPowerSystem = LiveMacHostPowerSystem()) { self.system = system }
    deinit { setKeepAwake(false) }

    /// Returns whether the requested state now holds. Repeated calls keep one assertion.
    @discardableResult
    func setKeepAwake(_ active: Bool) -> Bool {
        assertion.withLock { held in
            if active {
                if held == nil { held = system.createSleepAssertion(reason: "Knot is sharing this Mac") }
                return held != nil
            }
            if let id = held { system.releaseSleepAssertion(id); held = nil }
            return true
        }
    }

    func isScreenLocked() -> Bool { Self.isLocked(system.sessionDictionary()) }

    /// Fails closed: no login session, another user on the console or an unreadable
    /// value all count as locked. An unlocked session simply omits the lock key.
    static func isLocked(_ session: [String: Any]?) -> Bool {
        guard let session else { return true }
        func flag(_ key: String, absent: Bool, unreadable: Bool) -> Bool {
            guard let value = session[key] else { return absent }
            return value as? Bool ?? unreadable
        }
        return flag("CGSSessionScreenIsLocked", absent: false, unreadable: true)
            || !flag("kCGSSessionOnConsoleKey", absent: true, unreadable: false)
    }
}
