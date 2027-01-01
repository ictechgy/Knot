# NE-MACHOST-01: macOS Host Engine Core

```json
{
  "id": "NE-MACHOST-01",
  "tier": 2,
  "owner": "mac-host",
  "status": "active",
  "scope": [
    "native-engine/macos/Sources/KnotNativeCore/HostProtocol.swift",
    "native-engine/macos/Sources/KnotNativeCore/HostInputState.swift",
    "native-engine/macos/Sources/KnotNativeCore/HostSessionStateMachine.swift",
    "native-engine/macos/Sources/KnotNativePreview/MacHostPowerMonitor.swift",
    "native-engine/macos/Sources/KnotNativePreview/MacHostMediaEncoder.swift",
    "native-engine/macos/Sources/KnotNativePreview/MacHostInputSink.swift"
  ],
  "invariants": [
    "MAC-HOST-APPROVAL-TIMEOUT",
    "MAC-HOST-CLIENT-SILENCE"
  ],
  "negativeCases": [
    "malformed-hello-or-token-fails-closed-with-authored-code",
    "ready-never-carries-an-extension-the-viewer-did-not-request",
    "embedded-start-code-or-idr-without-parameter-sets-rejected",
    "wrong-replayed-or-expired-token-never-claims",
    "screen-lock-replies-busy-without-ending-registered-waiting",
    "stop-or-injection-failure-leaves-no-held-key-or-button"
  ],
  "requiredScenarios": ["fast", "cpp-sanitizers"],
  "physicalAcceptance": [
    "accessibility-gated-input-and-hardware-encode-on-a-real-mac-host",
    "lock-and-unlock-reconnect-from-a-second-device"
  ],
  "nonGoals": [
    "screen-capture-audio-listener-or-host-ui",
    "windows-viewer-hevc-or-relative-pointer"
  ]
}
```

## Intent
Give macOS the host half of the existing v1 protocol as pure, testable Core types plus three inert OS adapters, so a later phase can add capture, listeners and UI without changing the wire contract.

## Observable Acceptance
- [ ] Every packet the host builds parses through the shipping viewer types (`Ready`, `VideoPacket`, `ReceiveState`), and every viewer packet decodes to the same bounds as the Windows host.
- [ ] Locking the screen ends only the connected viewer; registered waiting survives and accepts a fresh token after unlock.
