# Feature Map: Files & Explorer Drag (`NE-FILES-01`)

- **Spec**: `docs/specs/NE-FILES-01.md`
- **User flow**: Connected **파일** panel send/receive, Finder drop -> Windows shared root, and window-mode Explorer selection drag out -> Mac Finder promise.
- **Synthetic CLI**:
  - `python3 -B -m scripts.harness check --only contracts,boundaries`
  - `python3 -B -m scripts.harness drive --suite swift-focus --filter 'FileProtocolTests|FileClientTests'`
- **Known traps**:
  - Multi-item Explorer exports share a 60s TTL; queued items behind >128 MiB at 2 MiB/s can expire before GET.
  - Windows `DragBridgeChecks` uses a hidden off-screen window and does not execute a real Explorer `DoDragDrop` loop.
- **Physical-only (always `NOT_RUN` in automation)**:
  - Physical Windows Explorer -> Mac Finder single/multi-folder drag at 100%/150%/200% DPI.
  - Finder drop cancellation mid-promise and Unicode NFD/NFC folder roundtrip across live OS filesystems.
