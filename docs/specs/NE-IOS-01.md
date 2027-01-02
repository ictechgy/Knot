# NE-IOS-01: iPhone & iPad Viewer Engine and App Foundation

```json
{
  "id": "NE-IOS-01",
  "tier": 2,
  "owner": "ios-viewer",
  "status": "active",
  "scope": [
    "native-engine/macos/Sources/KnotNativeCore/MobileInputTranslator.swift",
    "native-engine/macos/Sources/KnotNativeCore/MobileSessionPolicy.swift",
    "native-engine/macos/Tests/KnotNativeCoreTests/MobileCoreTests.swift",
    "native-engine/ios/Sources/KnotNativeIOS",
    "native-engine/ios/README.md"
  ],
  "invariants": ["MOBILE-DOUBLE-TAP-MS", "MOBILE-LONG-PRESS-MS", "MOBILE-TRACKPAD-MAX-SENSITIVITY"],
  "negativeCases": [
    "release-all-lets-go-once-and-ignores-fingers-still-down",
    "touches-in-the-black-bars-press-nothing",
    "pin-mismatch-or-refused-proof-never-retries",
    "unreadable-trusted-host-item-is-never-overwritten",
    "background-closes-the-session-before-suspension"
  ],
  "requiredScenarios": ["fast", "cpp-sanitizers"],
  "physicalAcceptance": [
    "touch-trackpad-and-hardware-keyboard-on-a-real-iphone-and-ipad",
    "lock-and-foreground-return-reconnects-on-a-real-device",
    "wifi-to-cellular-profile-change-against-a-real-windows-host"
  ],
  "nonGoals": [
    "eight-digit-enrollment-until-libKnotNativePairing-is-built-for-ios",
    "app-store-or-testflight-packaging",
    "pinch-zoom-audio-files-and-clipboard",
    "wire-protocol-changes"
  ]
}
```

## Intent
Let an iPhone or iPad view and control a Mac or Windows host with the same pinned TLS, one-use invitation and trusted-reconnect rules as the Mac viewer. Gesture, key and lifecycle policy stays in the pure core; the iOS target only adapts UIKit, AVFoundation, Security and Network to it.

## Observable Acceptance
- [ ] Trackpad and direct-touch gestures, hardware keys and wheel input become valid v1 input packets, and every interruption releases what was held exactly once.
- [ ] Leaving the foreground closes the connection; a saved host reconnects on return without a new number, and a wrong pin or refused proof never retries.
- [ ] Every iOS source type-checks in Swift 6 mode against the iOS 18 simulator SDK with the shared core compiled from its only copy.
