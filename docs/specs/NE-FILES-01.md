# NE-FILES-01: File Retry Safety, Explorer Expiry & Handle/Lock Isolation

```json
{
  "id": "NE-FILES-01",
  "tier": 2,
  "owner": "files",
  "status": "active",
  "scope": [
    "native-engine/macos/Sources/KnotNativePreview/FileTransferModel.swift",
    "native-engine/macos/Sources/KnotNativePreview/FileClient.swift",
    "native-engine/macos/Sources/KnotNativePreview/NativeFilePanel.swift",
    "native-engine/windows/FileServer.cs",
    "native-engine/windows/FileExportStorage.cs",
    "native-engine/windows/WindowsDragBridge.cs"
  ],
  "invariants": [
    "FILE-PORT",
    "FILE-CHUNK-BYTES",
    "FILE-MAX-SIZE",
    "FILE-MAX-ENTRIES",
    "TREE-MAX-NODES",
    "TREE-MAX-DEPTH",
    "TREE-MAX-META",
    "TREE-MAX-RUN-NODES",
    "FILE-RATE-BPS",
    "EXPORT-TTL-SECONDS",
    "EXPORT-MAX-ITEMS"
  ],
  "negativeCases": [
    "manual-retry-must-not-resend-unconfirmed-upload",
    "multi-item-explorer-queue-expiry-after-60s",
    "aborted-finder-promise-must-not-leak-32-slot-owner",
    "slow-file-io-must-not-block-host-heartbeat-lock"
  ],
  "requiredScenarios": ["fast", "cpp-sanitizers"],
  "physicalAcceptance": [
    "explorer-to-finder-direct-drag-single-and-multi-folder",
    "finder-to-windows-shared-folder-drop-unicode-and-empty-dirs"
  ],
  "nonGoals": [
    "byte-offset-partial-resume",
    "overwriting-existing-destinations",
    "auto-opening-received-files"
  ]
}
```

## Intent
Guarantee bounded, collision-safe file/folder copies and Explorer drag handoffs where unconfirmed uploads are never silently duplicated, Finder promise slots cannot permanently leak, and Windows file I/O cannot stall media heartbeats.

## Observable Acceptance
- [ ] Batch manual retry skips `unconfirmed` uploads unless explicitly confirmed by the user.
- [ ] `NativeFilePromiseOwner` reclaims unfulfilled promise slots on disconnect/expiry without exhausting the 32-item cap.
- [ ] `FileServer` does not hold `NativeHost` media lock across blocking filesystem operations.
