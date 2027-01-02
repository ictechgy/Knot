import AppKit
import Combine
import KnotNativeHost

/// Keep the originating center with its tokens: workspace notifications do not
/// use NotificationCenter.default. Removal is safe from deinit's thread.
private final class NativePowerNotifications: @unchecked Sendable {
    let center: NotificationCenter
    let tokens: [NSObjectProtocol]
    init(center: NotificationCenter, tokens: [NSObjectProtocol]) {
        self.center = center; self.tokens = tokens
    }
    deinit { for token in tokens { center.removeObserver(token) } }
}

@MainActor
final class NativePowerMonitor: ObservableObject {
    private var notifications: NativePowerNotifications?
    private weak var model: SessionModel?
    private var lockNotifications: NativePowerNotifications?
    private weak var host: MacHostModel?

    // No default workspace access here: production binds at actual app startup,
    // and tests inject a fresh, isolated center without live power events.
    func bind(_ model: SessionModel, notificationCenter: NotificationCenter) {
        guard self.model !== model || notifications?.center !== notificationCenter else { return }
        notifications = nil; self.model = model
        notifications = NativePowerNotifications(center: notificationCenter, tokens: [
            notificationCenter.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak model] _ in
                MainActor.assumeIsolated { model?.systemWillSleep() }
            },
            notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak model] _ in
                MainActor.assumeIsolated { model?.systemDidWake() }
            }
        ])
    }

    /// Same rule for the lock screen: production passes the distributed center
    /// once the sharing window exists, and tests pass an isolated one.
    func bind(host: MacHostModel, lockCenter: NotificationCenter) {
        guard self.host !== host || lockNotifications?.center !== lockCenter else { return }
        lockNotifications = nil; self.host = host
        lockNotifications = NativePowerNotifications(center: lockCenter, tokens: [("com.apple.screenIsLocked", true), ("com.apple.screenIsUnlocked", false)].map { name, locked in
            lockCenter.addObserver(forName: Notification.Name(name), object: nil, queue: .main) { [weak host] _ in
                MainActor.assumeIsolated { host?.setScreenLocked(locked) }
            }
        })
    }
}
