# NE-MACHOST-02: macOS Host Server and Live Loopback

```json
{
  "id": "NE-MACHOST-02",
  "tier": 2,
  "owner": "mac-host",
  "status": "active",
  "scope": [
    "native-engine/macos/Sources/KnotNativePreview/MacHostServer.swift",
    "native-engine/macos/Sources/KnotNativePreview/MacHostConnection.swift",
    "native-engine/macos/Sources/KnotNativePreview/MacHostScreenCapture.swift",
    "native-engine/macos/Sources/KnotNativePreview/MacHostInputSink.swift",
    "native-engine/macos/Sources/KnotNativeCore/HostInputState.swift",
    "native-engine/macos/Sources/KnotNativeCore/HostProtocol.swift"
  ],
  "invariants": [
    "MAC-HOST-MEDIA-PORT",
    "MAC-HOST-HELLO-DEADLINE"
  ],
  "negativeCases": [
    "wrong-expired-or-replayed-token-never-reaches-approval-capture-or-input",
    "public-or-unpermitted-loopback-peer-gets-no-tls",
    "declined-silent-or-stalled-viewer-ends-within-its-budget",
    "screen-lock-ends-the-viewer-but-not-the-listener",
    "disconnect-lock-stop-or-revoked-accessibility-leaves-nothing-held",
    "constructing-server-or-capture-prompts-for-nothing"
  ],
  "requiredScenarios": ["fast", "cpp-sanitizers"],
  "physicalAcceptance": [
    "screen-recording-and-accessibility-prompts-on-a-real-mac-host",
    "second-device-4k-stream-input-double-click-caps-lock-and-wheel-direction"
  ],
  "nonGoals": [
    "host-ui-certificate-creation-enrollment-or-trusted-reconnect",
    "audio-files-clipboard-video-control-or-windows-viewer"
  ]
}
```

## Intent
Turn the M1a host types into a working macOS host: one TLS listener, one viewer at a time, ScreenCaptureKit video and injected input, without changing the v1 wire contract.

## Observable Acceptance
- [ ] The shipping Mac viewer (`TLSChannel`, `NativePacketReader`, `SessionModel`) connects over pinned loopback TLS, sees `hostOS == macos`, decodes IDR then P-frames and drives input.
- [ ] Every way a viewer can end releases its input first and reports one authored code; after an unlock the same listener accepts a fresh token.
