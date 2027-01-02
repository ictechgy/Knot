# NE-MOD-01: Separate macOS Targets for the Host and Shared Apple Code

```json
{
  "id": "NE-MOD-01",
  "tier": 2,
  "owner": "mac-modules",
  "status": "active",
  "scope": [
    "native-engine/macos/Package.swift",
    "native-engine/Package.swift",
    "native-engine/macos/Sources/KnotNativeApple",
    "native-engine/macos/Sources/KnotNativeHost",
    "scripts/harness/swift_checks.py",
    "scripts/harness/checks.py",
    "scripts/render_native_visual_fixture.py",
    "scripts/check_private_storage.py",
    "scripts/private_storage_rules.py"
  ],
  "invariants": ["MAC-HOST-MEDIA-PORT", "MAC-HOST-HELLO-DEADLINE", "MAC-HOST-TRUST-PORT", "MAC-HOST-MAX-DEVICES", "MAC-HOST-NUMBER-TTL", "MAC-HOST-NUMBER-ATTEMPTS", "TRUST-PORT", "TRUST-MAX-DEVICES"],
  "negativeCases": [
    "host-using-a-viewer-type-does-not-compile",
    "appkit-or-swiftui-import-in-apple-or-host-fails-boundaries",
    "access-level-import-does-not-hide-a-forbidden-module",
    "emptied-target-folder-fails-the-typecheck"
  ],
  "requiredScenarios": ["fast", "cpp-sanitizers", "package"],
  "physicalAcceptance": [],
  "nonGoals": [
    "windows-modules",
    "behavior-wire-or-keychain-changes",
    "splitting-the-viewer-further"
  ]
}
```

## Intent
The Mac host builds without the viewer, and the compiler says so. What both sides need sits in one small target, so the iOS loopback checks no longer build the viewer app.

## Observable Acceptance
- [ ] Targets build in the order Core, Apple, Host, Preview; only Preview can use Preview code.
- [ ] `check` fails on any AppKit or SwiftUI import in Apple or Host. The compiler alone cannot refuse a system framework.
- [ ] All Mac tests, the iOS loopback tests and the offscreen UI renders pass as before, with the same invariant IDs.
