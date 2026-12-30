# Feature Map: Video Control, Media & Audio

- **Contracts**: `native-engine/VIDEO-CONTROL.md`, `native-engine/AUDIO.md`, `native-engine/contracts/invariants.json` (`AUDIO-PORT`, `AUDIO-SAMPLE-RATE`, `MEDIA-SILENCE-BUDGET`, `VIDEO-CONTROL-TIMEOUT`).
- **User flow**: Connected **화질** (1080p/1440p/4K, 30/60fps, 1–40 Mbps), **유휴 영상 절전**, and explicit Windows playback sound opt-in.
- **Synthetic CLI**:
  - `python3 -B -m scripts.harness drive --suite cpp-sanitizers` (runs ASan/UBSan on `h264_parser_test`, `media_pacing_test`, `media_activation_test`, `audio_convert_test`).
  - `python3 -B -m scripts.harness drive --suite swift-focus --filter 'SessionVideoControlTests|SessionAudioIntegrationTests'`
- **Known traps**:
  - `media_only` Windows runs are diagnostic only and never count as full package/interop acceptance.
- **Physical-only (always `NOT_RUN` in automation)**:
  - Hardware GPU 4K60 throughput/latency, real DXGI Desktop Duplication under display sleep/UAC, and physical AV sync.
