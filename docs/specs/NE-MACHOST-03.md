# NE-MACHOST-03: Mac-to-Mac Host Stack and Sharing Window

```json
{
  "id": "NE-MACHOST-03",
  "tier": 2,
  "owner": "mac-host",
  "status": "active",
  "scope": [
    "native-engine/macos/Sources/KnotNativePreview/MacHostIdentity.swift",
    "native-engine/macos/Sources/KnotNativePreview/MacHostExchange.swift",
    "native-engine/macos/Sources/KnotNativePreview/MacHostEnrollmentServer.swift",
    "native-engine/macos/Sources/KnotNativePreview/MacHostDiscoveryResponder.swift",
    "native-engine/macos/Sources/KnotNativePreview/MacHostTrustedServer.swift",
    "native-engine/macos/Sources/KnotNativePreview/MacHostTrustedDevices.swift",
    "native-engine/macos/Sources/KnotNativePreview/MacHostStack.swift",
    "native-engine/macos/Sources/KnotNativePreview/MacHostModel.swift",
    "native-engine/macos/Sources/KnotNativePreview/App.swift"
  ],
  "invariants": [
    "ENROLL-PORT", "DISCOVERY-PORT", "TRUST-PORT", "TRUST-MAX-DEVICES", "MAC-HOST-MEDIA-PORT",
    "MAC-HOST-TRUST-PORT", "MAC-HOST-MAX-DEVICES", "MAC-HOST-NUMBER-TTL", "MAC-HOST-NUMBER-ATTEMPTS"
  ],
  "negativeCases": [
    "wrong-pin-name-or-expired-certificate-fails-the-viewer-policy",
    "wrong-expired-reused-or-fifth-failed-number-never-yields-an-invitation",
    "registration-needs-the-approved-viewer-on-screen-and-works-once",
    "screen-lock-answers-busy-and-never-closes-the-trusted-port",
    "unknown-forged-or-revoked-device-gets-one-flat-rejection",
    "constructing-the-model-opens-reads-and-prompts-for-nothing"
  ],
  "requiredScenarios": ["fast", "cpp-sanitizers"],
  "physicalAcceptance": [
    "two-macs-number-approval-4k-stream-lock-unlock-and-reconnect",
    "first-share-keychain-firewall-screen-recording-and-accessibility-prompts"
  ],
  "nonGoals": ["files-clipboard-audio-or-video-control-from-a-mac-host", "windows-viewer"]
}
```

## Intent
Let one Mac share its screen with another end to end, using the existing v1/v2 wire contracts unchanged.

## Observable Acceptance
- [ ] The shipping viewer clients enroll by number, register, reconnect and revoke against the real loopback stack.
- [ ] A number only asks: a person at the host allows it. A registered device returns without asking.
