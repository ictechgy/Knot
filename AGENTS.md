# Knot Repository Rules

1. **Harness first**: Read [docs/HARNESS.md](docs/HARNESS.md) and run `python3 -B -m scripts.harness doctor` before changing `native-engine/` or `scripts/`.
2. **Verify locally**: Follow [.agents/skills/verify-knot-native/SKILL.md](.agents/skills/verify-knot-native/SKILL.md) (`doctor -> check -> drive -> evidence`). Never run bare `swift test` inside `native-engine/macos/` (it recreates `.build/` and breaks `check_source_checkout.py`); always use an external `--scratch-path` and `--disable-index-store`.
3. **Truthful proof lanes**: Never promote `synthetic`, `os-boundary`, or `packaged` checks into `physical` two-device claims. Physical Windows+Mac acceptance is recorded only by a human observer.
4. **Module boundaries & ratchets**: Enforce 3-ring boundaries and grandfathered line ceilings in `scripts/harness/policy.json`. Do not grow god-files (`SessionModel.swift`, `Program.cs`, `NativeHost.cs`, `PreviewWindow.swift`, `build_native_engine.py`); extract new responsibilities into clean modules.
5. **Loop break**: Stop after 2 consecutive identical failure signatures, A/B/A oscillation in 3 attempts, >2 review rounds, or >+150 net production LOC on a single bug-fix card. Never weaken tests or policy to turn red into green.
6. **Privacy & safety**: Never inspect `/Users/coden/LocalAI/media-models` or live user Keychain/DPAPI/clipboard/screen data. Use fresh synthetic fixtures only. Never commit, push, or delete release artifacts or `.omx/artifacts/` without explicit user approval.
