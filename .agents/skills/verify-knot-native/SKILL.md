---
name: verify-knot-native
description: >-
  Project-local pstack-style verification skill for Knot Native Engine.
  Run doctor, deterministic Hard Gates, synthetic E2E/sanitizer suites, and
  HEAD-bound evidence verification with strict loop-break circuit breakers.
---

# verify-knot-native

Single source of truth for policy and checks: `docs/HARNESS.md` and `scripts/harness/policy.json`.
Never duplicate verdict logic in prose. Always run commands from the Knot repository root with `python3 -B`.

## 1. Doctor (run first, after every session start, and after any unexpected failure)

```sh
python3 -B -m scripts.harness doctor
```

- Verifies HEAD/tree/dirty state, toolchain readiness, output-path symlink safety, Local Media privacy isolation, and `native-engine/macos/.build` hazard.
- If `native-engine/macos/.build` exists, `check_source_checkout.py` and `package` are **BLOCKED**; do not delete user files silently—report the exact blocker or verify in a clean clone.

## 2. Check (fast deterministic Hard Gates)

```sh
python3 -B -m scripts.harness check --base origin/main
```

Runs encoding/UTF-8/LF, `git diff --check`, Python/Swift syntax parse, 3-ring module boundaries, grandfathered line-count & synthetic-hook ratchets, executable contract parity (`native-engine/contracts/invariants.json` + `docs/specs/*.md`), and semantic anti-weakening guard.

## 3. Drive (synthetic E2E, sanitizers, and test suites)

```sh
python3 -B -m scripts.harness drive --suite fast
python3 -B -m scripts.harness drive --suite cpp-sanitizers
python3 -B -m scripts.harness drive --suite swift-focus --filter SystemSleepReconnectTests
```

- `swift-focus` always uses an external `--scratch-path` and `--disable-index-store` so `native-engine/macos/.build` is never created.
- See `features/README.md` for feature-specific scenarios and physical-device boundaries.

## 4. Evidence & Loop Break

```sh
python3 -B -m scripts.harness evidence verify --run-dir build/native-harness/<run-id>
python3 -B -m scripts.harness loop-check --stage <stage> --scenario <scenario> --error-code <code> --symbol <symbol> --review-round <n>
```

- Evidence is written atomically to `build/native-harness/<run-id>/evidence.json` with before/after tree fingerprints.
- `dirty=true` is always `PROVISIONAL` (never `PASS`). `physical` lane is always `NOT_RUN` unless human-recorded.
- **Loop Break (exit 3)**: Halt immediately on 2 consecutive identical normalized failure signatures, A/B/A in 3 attempts, >2 review rounds, or >+150 net prod LOC on a Tier 1 bug-fix.

## 5. Cleanup

Delete only temporary scratch directories created by the current run inside `build/native-harness/<run-id>/tmp/`. Never delete `evidence.json`, `ledger.jsonl`, `.omx/artifacts/`, or release deliverables without explicit user approval.
