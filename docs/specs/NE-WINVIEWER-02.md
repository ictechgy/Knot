# NE-WINVIEWER-02: Windows Viewer Session and Window

```json
{
  "id": "NE-WINVIEWER-02",
  "tier": 2,
  "owner": "windows-viewer",
  "status": "active",
  "scope": [
    "native-engine/windows/ViewerSessionController.cs",
    "native-engine/windows/ViewerInputPump.cs",
    "native-engine/windows/ViewerPictures.cs",
    "native-engine/windows/ViewerSavedHosts.cs",
    "native-engine/windows/ViewerNativeDecoder.cs",
    "native-engine/windows/PreviewStyle.cs",
    "native-engine/windows/MonitorGeometry.cs",
    "native-engine/windows/Program.cs",
    "native-engine/windows/media/synthetic_codec_test.cpp",
    "native-engine/windows/tests/ViewerSessionChecks.cs",
    "scripts/build_native_engine.py",
    "scripts/native_build/artifact_validators.py"
  ],
  "invariants": ["WIN-VIEWER-SILENCE-BUDGET", "WIN-VIEWER-APPROVAL-TIMEOUT", "WIN-VIEWER-MAX-ADDRESSES", "WIN-DECODER-MAX-FRAME-BYTES", "WIN-VIEWER-MAX-QUEUED-INPUT"],
  "negativeCases": [
    "malformed-oversized-or-keyframeless-input-never-crashes-the-decoder",
    "invalid-number-invitation-or-address-starts-no-connection",
    "slow-window-drops-stale-pictures-and-queues-none",
    "input-overflow-focus-loss-and-disconnect-release-all-held-input",
    "changed-certificate-keeps-and-host-rejection-forgets-a-saved-host"
  ],
  "requiredScenarios": ["fast", "cpp-sanitizers"],
  "physicalAcceptance": ["windows-viewer-window-controls-a-real-mac-and-windows-host"],
  "nonGoals": [
    "gpu-decoding-or-gpu-presentation",
    "viewer-audio-files-clipboard-or-video-control",
    "editing-the-saved-host-list-in-the-window"
  ]
}
```

## Intent
Let a person open "원격 연결…" on Windows, enter an 8-digit number, an invitation or a saved PC, and see and control that PC. All session logic stays outside the window so it can be checked without one.

## Observable Acceptance
- [ ] On `windows-latest`, `KnotNativeMediaSynthetic.exe` decodes every freshly encoded frame back to the matching BGRA picture, and `NativeChecks.exe` completes the invitation, number and saved-host sessions.
- [ ] Every existing `NativeVisualFixtures.exe` picture is unchanged; constructing the controller opens no socket, library or store.
