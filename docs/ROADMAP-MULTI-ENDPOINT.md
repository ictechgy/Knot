# Knot Multi-Endpoint Expansion Roadmap (Future Architecture)

> Status: Proposed Architectural Blueprint (post-`native.20` Mac↔Windows baseline)
> Scope: Extending Knot's zero-account, direct-encrypted, pinned-TLS native engine beyond `macOS Viewer -> Windows Host`.

## 1. Core Architectural Principle: Symmetric Role Split

Knot's existing wire protocols (`Media v1` TCP 48631, `Enrollment PAKE` TCP 48632, `LAN Discovery` UDP 48633, `Files` TCP 48634, `Trusted Reconnect` TCP 48635, `Audio` TCP 48636) are **platform-agnostic**. Nothing in the cryptography (TLS 1.2+ pinned SHA-256 leaf + SPAKE2 enrollment + HMAC-SHA256 trusted challenge) assumes the host is Windows or the viewer is macOS.

To expand cleanly without multiplying N×M bespoke apps, split Knot into two symmetric capabilities per platform:

| Layer | Responsibility | Shared Contract (`invariants.json`) |
|---|---|---|
| **Protocol Core** | Pinned TLS, PAKE 8-digit enrollment, HMAC trusted reconnect, Media/Audio/File/Input framing | Identical across Swift, C#, Rust/C++ |
| **Host Engine** | Display capture -> H.264/HEVC HW encode, OS audio loopback, input injection, file root server | Exposes unified `IHostMedia` + `IHostInput` |
| **Viewer Engine** | HW decode + low-latency presentation, keyboard/pointer/touch translation, file panel, menu/tray hub | Exposes unified `IViewerRenderer` + `IViewerInput` |

## 2. Target Expansion Matrix & Phased Rollout

### Phase M1 — Reverse Direction: `Windows Viewer -> macOS Host` & `macOS Viewer -> macOS Host`
Adding a **macOS Host Engine** immediately unlocks BOTH `Windows -> Mac` AND `Mac -> Mac`!
- **macOS Host Capture & Encode**: `ScreenCaptureKit` (`SCStream`, SDR/HDR-aware pixel buffer) -> `VideoToolbox` (`VTCompressionSession` hardware H.264/HEVC low-latency Annex-B) + `ScreenCaptureKit` system audio capture (48 kHz stereo PCM16, mic excluded).
- **macOS Host Input Injection**: Accessibility-gated `CGEvent` keyboard/mouse/scroll injection with explicit permission preflight and key-up release watchdog on disconnect.
- **macOS Host Power/Lock Resilience**: Reuse our `native.20` invariant — when macOS is at the LoginWindow / screen-locked (`CGSessionCopyCurrentDictionary` `CGSSessionScreenIsLocked`), port 48635 stays alive and replies transient `"busy"` instead of tearing down registered waiting; `IOPMAssertionCreateWithName` (`kIOPMAssertionTypePreventUserIdleSystemSleep`) keeps system reachable while sharing.
- **Windows Viewer Engine**: Reuse `Media v1` client + Media Foundation / D3D11 hardware H.264 decoder (`IMFTransform` / DXVA2) + WinForms/D3D swap-chain surface + Windows `WM_INPUT` / `TextInput` bridge.
- **Instant Bonus**: Once Windows has a Viewer AND already has a Host, **`Windows -> Windows`** works out of the box using the exact same Windows Viewer + existing Windows Host!

### Phase M2 — `Windows Viewer -> Windows Host` Polish
- Multi-DPI scaling negotiation (already supported via `MediaInfo` + `VideoControl` `native.18`), Windows-to-Windows `Alt+Tab` / `Win` key passthrough toggle (matching Mac's `macShortcuts`), and loopback/same-LAN self-connection guard.

### Phase M3 — Mobile & Tablet Viewers: `iPad / iPhone (iOS/iPadOS) -> Mac / Windows` (and optional Android)
- **Swift Code Reuse (85%+)**: `KnotNativeCore` is already pure Swift 6 with zero `AppKit`/`SwiftUI`/`Security`/`Network` imports! `iOS`/`iPadOS` can directly import `KnotNativeCore` + `CKnotPairing` (`OpenSSL`/SPAKE2) + `VideoToolbox` (`VTDecompressionSession`) + `AVSampleBufferDisplayLayer` + `Network.framework` (`NWConnection`)!
- **Touch & External Keyboard/Trackpad UX**:
  - **Direct Touch & Trackpad Mode**: Toggle between relative trackpad gestures (1-finger move, tap=click, 2-finger scroll/right-click, pinch=zoom) and direct touch cursor.
  - **iPad Magic Keyboard / External Mouse**: Full `UIKeyCommand` / `GCKeyboard` + `UIPointerInteraction` forwarding (`Media v1` physical + text commit packets).
  - **Adaptive Mobile Bandwidth**: Leverage `native.18` `VideoControl` to negotiate crisp 1080p/1440p 60fps or cellular/Tailscale low-bitrate profiles dynamically when switching Wi-Fi <-> Tailscale 5G.
  - **iOS Background Lifecycle**: Cleanly suspend media decode on `scenePhase == .background` (mirroring Mac sleep) and auto-reconnect immediately via port 48635 on foreground return.
- **Android Tablet / Phone (Phase M3b)**: Kotlin + NDK (`MediaCodec` HW H.264/HEVC surface decode, `CKnotPairing` C library via JNI, Jetpack Compose Calm Studio + Device Canvas UI).

## 3. Protocol Evolution Needed (Backward-Compatible)

| Extension | Wire Surface | Compatibility |
|---|---|---|
| **Host OS & Capability Negotiation** | Add optional `"hostOS": "windows"|"macos"`, `"codecs": ["h264","hevc"]`, `"pointerModes": ["absolute","relative","touch"]` to `Ready` JSON (`v: 1`) | Older viewers ignore unknown optional keys cleanly (strict schema version bump `v: 2` only when negotiated) |
| **Multi-Address Endpoint List** | Extend `SavedNativeDevice` to store up to 4 recent private/Tailscale IPv4s (LAN + Tailscale) and probe in parallel/priority order on wake | Eliminates stale-IP failures when roaming between home Wi-Fi and Tailscale |
| **HEVC (H.265) 10-bit / HDR Optional Profile** | Negotiated via `VideoControl` when both ends advertise HW HEVC | Doubles sharpness-per-Mbps on 4K/Retina & mobile links |
| **Peer-to-Peer LAN mDNS + UDP Discovery** | Keep UDP 48633 + optional Bonjour `_knot._tcp` hint for iOS Local Network discovery | Explicit user selection remains mandatory; discovery never authenticates |

## 4. Verification & Lean Harness Strategy for Multi-Endpoint

- Add `host-contract` cross-language vector tests (`invariants.json` + golden PAKE/HMAC/Ready/VideoControl JSON fixtures) run across Swift (macOS + iOS simulator) and C# (Windows).
- Maintain strict separation of proof lanes: `synthetic` (CI fast gate + chaos tests) vs `packaged` (OS binaries) vs `physical` (real two-device matrix: Mac↔Win, Mac↔Mac, Win↔Win, iPad↔Mac/Win).
