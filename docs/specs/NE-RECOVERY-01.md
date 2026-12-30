# NE-RECOVERY-01: Trusted Registration, Diagnostics & Sleep/Wake Recovery

```json
{
  "id": "NE-RECOVERY-01",
  "tier": 2,
  "owner": "reconnect",
  "status": "active",
  "scope": [
    "native-engine/macos/Sources/KnotNativePreview/SessionModel.swift",
    "native-engine/macos/Sources/KnotNativePreview/TrustedDevices.swift",
    "native-engine/macos/Sources/KnotNativePreview/NativeConnectionDiagnostics.swift",
    "native-engine/windows/NativeHost.cs",
    "native-engine/windows/Program.cs",
    "native-engine/windows/RegisteredConnectionResume.cs"
  ],
  "invariants": [
    "TRUST-PORT",
    "TRUST-MAX-DEVICES",
    "RECONNECT-BACKOFF",
    "MEDIA-SILENCE-BUDGET",
    "VIDEO-CONTROL-TIMEOUT"
  ],
  "negativeCases": [
    "mac-local-keychain-persist-fails-after-remote-register",
    "sleep-wake-without-saved-credential-surfaces-diagnostic",
    "windows-resume-bind-failure-and-transient-store-read-error",
    "host-error-code-preserved-in-diagnostics"
  ],
  "requiredScenarios": ["fast", "cpp-sanitizers"],
  "physicalAcceptance": [
    "windows-awake-mac-1h-sleep-auto-reconnect",
    "windows-idle-sleep-behavior-observation",
    "adhoc-foreground-keychain-approval-dialog"
  ],
  "nonGoals": [
    "unattended-windows-login-or-uac-control",
    "cross-device-distributed-2pc-transaction",
    "silent-certificate-replacement"
  ]
}
```

## Intent
Separate pure recovery/registration state transitions from UI/transport side effects, preserve exact failure stages in diagnostics, and keep Windows registered-waiting resilient across transient reconnect events without claiming physical two-device proof from synthetic tests.

## Observable Acceptance
- [ ] Pure `RecoveryStateMachine` handles sleep/wake/backoff/cancel/terminal classification without UI or real timers.
- [ ] Registration failures distinguish remote vs local-write vs readback stages and attempt bounded compensation revoke on local commit failure.
- [ ] Diagnostics remain visible when sleep/wake recovery ends without saved credentials and preserve fixed host error codes.
