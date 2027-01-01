# NE-MULTI-01: Multi-Endpoint Capability Negotiation & Multi-Address Routes

```json
{
  "id": "NE-MULTI-01",
  "tier": 2,
  "owner": "multi-endpoint",
  "status": "active",
  "scope": [
    "native-engine/macos/Sources/KnotNativeCore/EndpointCapabilities.swift",
    "native-engine/macos/Sources/KnotNativeCore/Invitation.swift",
    "native-engine/macos/Sources/KnotNativeCore/StrictJSON.swift",
    "native-engine/macos/Sources/KnotNativeCore/Wire.swift",
    "native-engine/macos/Sources/KnotNativePreview/NativePacketReader.swift",
    "native-engine/macos/Sources/KnotNativePreview/TrustedDevices.swift",
    "native-engine/macos/Sources/KnotNativePreview/SessionModel.swift",
    "native-engine/macos/Sources/KnotNativePreview/SessionModel+Devices.swift",
    "native-engine/windows/HostCapabilities.cs",
    "native-engine/windows/NativeProtocol.cs",
    "native-engine/windows/HostServer.Handshake.cs",
    "native-engine/windows/NativeHost.cs"
  ],
  "invariants": [
    "HOST-CAPS-VERSION",
    "MULTI-MAX-ADDRESSES"
  ],
  "negativeCases": [
    "unsolicited-host-capabilities-rejected-by-receive-state",
    "partial-or-unknown-host-capability-keys-fail-closed",
    "multi-address-probe-stops-immediately-on-pin-mismatch-or-trust-failure",
    "non-private-or-overflow-recent-addresses-rejected-or-bounded"
  ],
  "requiredScenarios": ["fast", "cpp-sanitizers"],
  "physicalAcceptance": [
    "lan-to-tailscale-ip-roaming-reconnect-on-real-devices"
  ],
  "nonGoals": [
    "breaking-legacy-v1-ready-or-keychain-v2-schema",
    "public-internet-or-unpinned-address-probing"
  ]
}
```

## Intent
Introduce opt-in, scalar-JSON host capability negotiation (`capabilitiesVersion: 1`, `hostOS`, `hostCodecs`, `pointerModes`) and bounded multi-address endpoint fallback probing (up to 4 private/Tailscale IPv4s per pinned host) as the backward-compatible foundation for reverse-direction and mobile endpoints.

## Observable Acceptance
- [ ] Viewers opt into `capabilitiesVersion: 1` via `Hello`; hosts emit capability fields only when requested, and `ReceiveState` fails closed on unsolicited or malformed capability fields.
- [ ] `SavedNativeDevice` decodes legacy single-address records cleanly, preserves up to 4 recent private IPv4 routes, and falls back on transport failures without bypassing pin/trust errors.
