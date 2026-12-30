# Feature Map: Reconnect & Trust (`NE-RECOVERY-01`)

- **Spec**: `docs/specs/NE-RECOVERY-01.md`
- **User flow**: Nearby PC select -> 8-digit code + **내 PC로 등록** -> Mac Keychain commit -> sleep/wake -> automatic pinned TLS reconnect.
- **Synthetic CLI**:
  - `python3 -B -m scripts.harness check --only contracts,boundaries`
  - `python3 -B -m scripts.harness drive --suite swift-focus --filter 'SystemSleepReconnectTests|SessionRegistrationTests|NativeDeviceKeychainTests|TrustedReconnectTests'`
- **Known traps**:
  - Never inspect real user Keychain items; use fresh temporary probes only.
  - Synthetic sleep tests call `systemWillSleep()` directly and cannot prove real OS sleep notifications, Windows idle sleep behavior, or ad-hoc Keychain ACL dialogs.
- **Physical-only (always `NOT_RUN` in automation)**:
  - Experiment A: Windows sleep disabled, Mac 1h sleep auto-reconnect.
  - Experiment B: Mac awake, Windows idle sleep / lock-screen recovery.
  - Foreground **키체인 접근 허용** dialog after ad-hoc binary rebuild.
