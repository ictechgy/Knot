# NE-WINVIEWER-01: Windows Viewer Engine Core

```json
{
  "id": "NE-WINVIEWER-01",
  "tier": 2,
  "owner": "windows-viewer",
  "status": "active",
  "scope": [
    "native-engine/windows/ViewerTransport.cs",
    "native-engine/windows/ViewerProtocol.cs",
    "native-engine/windows/ViewerVideoControl.cs",
    "native-engine/windows/ViewerInputEncoder.cs",
    "native-engine/windows/ViewerClient.cs",
    "native-engine/windows/ViewerTrustClient.cs",
    "native-engine/windows/ViewerNativeDecoder.cs",
    "native-engine/windows/media/kn_decoder.h",
    "native-engine/windows/media/decoder.cpp",
    "native-engine/windows/tests/ViewerClientChecks.cs"
  ],
  "invariants": ["WIN-VIEWER-SILENCE-BUDGET", "WIN-VIEWER-APPROVAL-TIMEOUT", "WIN-VIEWER-MAX-ADDRESSES"],
  "negativeCases": [
    "certificate-pin-mismatch-aborts-before-hello",
    "unsolicited-capabilities-or-video-control-rejected",
    "non-monotonic-sequence-or-invalid-annexb-fails-closed",
    "public-or-overflow-addresses-rejected",
    "fallback-stops-immediately-on-pin-mismatch-or-trust-rejection"
  ],
  "requiredScenarios": ["fast", "cpp-sanitizers"],
  "physicalAcceptance": [
    "windows-viewer-decodes-real-mac-and-windows-host-video"
  ],
  "nonGoals": [
    "viewer-window-rendering-audio-files-or-clipboard-ui",
    "persisting-viewer-trusted-devices",
    "sending-video-control-requests-or-gpu-decoding"
  ]
}
```

## Intent
Give Windows a UI-free viewer engine that speaks the same pinned wire protocol as the macOS viewer: connect, wait for approval, receive validated H.264 access units, send input, enroll with an 8-digit number, and reconnect over up to four private addresses.

## Observable Acceptance
- [ ] `NativeChecks.exe` completes the live `ViewerClient` to `HostServer` session, the pin-mismatch abort, and number enrollment, registration, fallback reconnect and revocation on `windows-latest`.
- [ ] `KnotNativeMedia.dll` builds with the `kn_decoder_*` exports, and no check or host path loads it for viewing until `ViewerNativeDecoder.Open`.
