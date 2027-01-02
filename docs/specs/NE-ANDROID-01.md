# NE-ANDROID-01: Android Viewer, Pure Kotlin Core and Permanent Android Checks

```json
{
  "id": "NE-ANDROID-01",
  "tier": 2,
  "owner": "android-viewer",
  "status": "active",
  "scope": [
    "native-engine/android/core",
    "native-engine/android/pairing-jni",
    "native-engine/android/media",
    "native-engine/android/app",
    "native-engine/contracts/invariants.json",
    "scripts/harness/checks.py",
    ".github/workflows/native-harness.yml"
  ],
  "invariants": ["ANDROID-MAX-ADDRESSES", "ANDROID-SILENCE-BUDGET", "ANDROID-HOST-CAPS-VERSION", "ENROLL-PORT", "DISCOVERY-PORT", "TRUST-PORT", "TRUST-MAX-DEVICES", "MOBILE-DOUBLE-TAP-MS", "MOBILE-LONG-PRESS-MS", "MOBILE-TRACKPAD-MAX-SENSITIVITY"],
  "negativeCases": [
    "pin-mismatch-sends-no-hello-and-never-probes-another-address",
    "wrong-number-gets-no-invitation-and-wipes-the-keys",
    "unreadable-host-store-is-never-overwritten",
    "revoked-device-stays-out-and-locked-host-says-busy",
    "android-type-in-core-fails-the-boundary-check"
  ],
  "requiredScenarios": ["fast", "cpp-sanitizers"],
  "physicalAcceptance": [
    "eight-digit-pairing-from-a-real-android-phone-and-tablet-to-mac-and-windows",
    "hardware-decoding-latency-rotation-and-background-return-on-a-real-device",
    "registration-with-the-real-android-keystore"
  ],
  "nonGoals": [
    "play-store-packaging-and-signing",
    "pinch-zoom-audio-files-and-clipboard",
    "wire-protocol-changes"
  ]
}
```

## Intent
An Android phone or tablet pairs with a Mac or Windows host by its 8-digit number and returns later without one. Protocol, policy and session live in a module without Android types, so a plain JVM proves them on every CI run.

## Observable Acceptance
- [ ] `:core:test` runs the whole session against an in-process TLS host: picture, input, background release, trusted return, address fallback, pin mismatch, busy and revoked.
- [ ] `:pairing-jni:test` completes SPAKE2 through JNI with the pinned BoringSSL and refuses another number.
- [ ] `android-build-and-test` fails if any module, the NDK library or the debug APK stops building.
