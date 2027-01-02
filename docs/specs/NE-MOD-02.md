# NE-MOD-02: UI-Free Windows Core Assembly and a Smaller Program.cs

```json
{
  "id": "NE-MOD-02",
  "tier": 2,
  "owner": "windows-modules",
  "status": "active",
  "scope": [
    "native-engine/windows",
    "native-engine/windows/HostShellContracts.cs",
    "native-engine/windows/Program.cs",
    "native-engine/windows/tests/HostWindowStateChecks.cs",
    "native-engine/windows/tests/PreviewFormFixture.cs",
    "scripts/native_build/windows_toolchains.py",
    "scripts/build_native_engine.py",
    "scripts/tests/test_native_harness.py",
    ".github/workflows/native-harness.yml"
  ],
  "invariants": ["TRUST-PORT", "TRUST-MAX-DEVICES", "FILE-PORT", "EXPORT-TTL-SECONDS", "EXPORT-MAX-ITEMS", "WIN-VIEWER-MAX-QUEUED-INPUT"],
  "negativeCases": [
    "winforms-or-drawing-use-in-a-core-file-does-not-compile",
    "core-use-of-a-ui-or-shell-adapter-type-does-not-compile",
    "host-offering-clipboard-without-shell-adapters-is-rejected",
    "core-source-list-differing-from-policy-fails-the-harness-tests"
  ],
  "requiredScenarios": ["fast", "cpp-sanitizers", "package"],
  "physicalAcceptance": [],
  "nonGoals": [
    "shipping-a-second-managed-assembly",
    "behavior-wire-or-stored-data-changes",
    "macos-or-ios-modules"
  ]
}
```

## Intent
The C# compiler, not only a text search, proves that the Windows host core needs no WinForms or Drawing. The app still ships as one exe, because its updater copies and runs only that file.

## Observable Acceptance
- [ ] `KnotNativeCore.dll` compiles from every file outside the UI and shell adapter rings with four non-UI references, in both the harness workflow and the package build.
- [ ] The core reaches the clipboard, the Explorer drag and the invitation copy only through `IHostShellAdapters`.
- [ ] Every `NativeVisualFixtures.exe` picture is unchanged, and the shipped exe no longer contains the fixture accessors.
