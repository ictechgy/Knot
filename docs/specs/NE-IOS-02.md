# NE-IOS-02: iOS 8-Digit Enrollment, Discovery and Permanent iOS Checks

```json
{
  "id": "NE-IOS-02",
  "tier": 2,
  "owner": "ios-viewer",
  "status": "active",
  "scope": [
    "native-engine/ios/Sources/KnotNativeIOS",
    "native-engine/ios/Tests/KnotNativeIOSTests",
    "native-engine/Package.swift",
    "scripts/native_build/ios_pairing.py",
    "scripts/native_build/ios_loopback.py",
    "scripts/harness/ios_checks.py",
    "scripts/tests/test_ios_pairing.py"
  ],
  "invariants": ["ENROLL-PORT", "DISCOVERY-PORT", "TRUST-PORT", "TRUST-MAX-DEVICES", "MULTI-MAX-ADDRESSES", "HOST-CAPS-VERSION", "MOBILE-DOUBLE-TAP-MS", "MOBILE-LONG-PRESS-MS", "MOBILE-TRACKPAD-MAX-SENSITIVITY"],
  "negativeCases": [
    "wrong-number-gets-no-invitation-and-no-media",
    "pin-mismatch-never-probes-another-address",
    "unreadable-keychain-item-is-never-overwritten",
    "failed-local-save-revokes-the-new-device-once",
    "revoked-device-stays-out-and-locked-host-says-busy"
  ],
  "requiredScenarios": ["fast", "cpp-sanitizers", "package"],
  "physicalAcceptance": [
    "eight-digit-pairing-from-a-real-iphone-and-ipad-to-mac-and-windows",
    "nearby-list-with-the-multicast-entitlement-and-address-entry-without-it",
    "registration-and-background-return-with-the-real-keychain"
  ],
  "nonGoals": [
    "app-store-or-testflight-packaging",
    "pinch-zoom-audio-files-and-clipboard",
    "wire-protocol-changes"
  ]
}
```

## Intent
An iPhone or iPad pairs with a Mac or Windows host by its 8-digit number and returns later without one. iOS sources compile, and the viewer meets the real Mac host code, on every CI run.

## Observable Acceptance
- [ ] A nearby host or a typed private address plus the number leads to approval, picture, input and, if asked, a saved host.
- [ ] Returning from the background reconnects over port 48635 without a number; the host lets go of held input.
- [ ] `drive --suite fast` fails if any iOS source stops compiling; the macOS package build fails if any loopback test does not pass.
