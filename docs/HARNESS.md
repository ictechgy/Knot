# Knot Native Engine Lean Harness

Built on the **Inverse Trust Pyramid** (Architecture/Types/Module Boundaries > Deterministic Checks/CI/E2E > Thin Specs & Skills > Human Review) and `pstack` verification principles: *all code is slop except what you can prove*.

## 1. Change Tiers

| Tier | Trigger | Required Before Code | Required Gates |
| :--- | :--- | :--- | :--- |
| **T0** | Docs/comments only | None | `check --only encoding,diff,spec` |
| **T1** | Pure single-module logic/fix | Failing test proving invariant | `doctor`, `check`, module unit tests |
| **T2** | Wire, trust/keychain, reconnect, files/drag, media, harness/CI, or file with >=3 `fix` commits in 30d | Spec card (`docs/specs/<ID>.md`, <=50 lines) + failing test | Full `native-harness` + cross-OS `native-engine` CI |
| **T3** | Physical-device or release claim (GPU 4K60, long sleep, Explorer->Finder drag, signing) | T2 clean PASS | Human-observed physical checklist (never automated to PASS) |

## 2. Four Proof Lanes (Non-Substitutable)

1. `synthetic` — Deterministic unit/protocol/loopback/codec/sanitizer checks on fake clocks/channels/fixtures.
2. `os-boundary` — Isolated real OS API probes (temp Keychain, DPAPI, pinned TLS, OLE target) without user data.
3. `packaged` — Clean-checkout installers, `SHA256SUMS`, corresponding-source archive, UI fixture parity.
4. `physical` — Two physical devices (Windows 11 Home + Apple Silicon Mac). Always `NOT_RUN` until recorded by a human.

## 3. Hard Gates vs Soft Gates

- **Hard Gates (blocking in local pre-flight & `.github/workflows/native-harness.yml`)**:
  - `doctor`: clean toolchain & output path safety; `.build/` symlink blocks `package`/`check_source_checkout`.
  - `encoding` & `diff`: UTF-8, no BOM/CR/NUL, final LF, `git diff --check`.
  - `syntax`: Python `ast.parse`/`compile`, Swift `swiftc -frontend -parse` (macOS), C++ `-Wall -Wextra -Werror` + ASan/UBSan.
  - `boundaries`: 3-ring import isolation (`KnotNativeCore` no AppKit/SwiftUI/Security; `KnotNativeApple`, `KnotNativeHost` and non-UI `KnotNativePreview` no AppKit/SwiftUI; Windows `core_host` no `System.Windows.Forms`/`System.Drawing`; frozen `os_shell_adapters` allowlist; Android `:core` no `android.*`/`androidx.*`).
  - `ratchet`: New-file caps (450 prod / 650 test / 350 harness-py), grandfathered ceiling non-increase on HEAD files, and `synthetic`/`fixtureMode` prod hook ratchet.
  - `contracts`: `native-engine/contracts/invariants.json` platform-bound constants + `docs/specs/*.md` card schema & invariant ID coverage.
  - `anti-weakening`: Semantic comparison against base `scripts/harness/policy.json` (bootstrap-safe on initial introduction) blocking loosened ceilings, expanded allowlists, or weakened loop limits.
  - `source-integrity`: Before/after tree fingerprint check ensuring read-only runs do not mutate tracked files.
- **Soft Gates (advisory / human-gated, never auto-loop)**:
  - Visual PNG review (changed-hash delta only), microbenchmark latency trends, bounded LLM review (max 2 rounds), documented platform WATCHes, and `physical` two-device acceptance.

## 4. Loop Break & Anti-Overfitting Circuit Breakers

Tracked in `build/native-harness/ledger.jsonl` via normalized failure signatures (`SHA256(stage|scenario|invariant|errorCode|firstSymbol)` with temp paths/timestamps/PIDs stripped):

- **Identical failure breaker**: 2 consecutive identical normalized failure signatures -> **HALT (exit 3)**, write competing hypotheses before any further edit.
- **Oscillation breaker**: A/B/A failure signature within 3 attempts -> **HALT (exit 3)**.
- **Round cap**: Max **2 patch rounds** per invariant/scenario and max **2 review rounds** (R1 full diff, R2 fix-only). No R3/pass3 loops.
- **Complexity valve**: Tier 1 bug-fix exceeding **+150 net production LOC** -> stop and escalate to Tier 2 modular extraction.
- **Anti-overfitting**: Never weaken assertions, raise timeouts, or edit `policy.json` to silence a failing check in the same change.
- **Evidence validity**: `dirty=true` produces `PROVISIONAL` (never `PASS`). Required skips, timeouts, or spawn errors fail closed while preserving partial stdout/stderr.

## 5. Modularization Roadmap (Base of the Trust Pyramid)

Execute one small, behavior-preserving PR per slice after baseline harness PASS:
1. **Mac `RecoveryStateMachine` + `RegistrationCoordinator`**: Extract pure value-type transitions and staged registration (`prepare -> remote -> persist -> readback / compensate`) out of `SessionModel.swift` (1,084 lines).
2. **Windows `ShareLifecycle` + decoupled `FileServer` lock**: Extract UI-less resume/retry policy out of `Program.cs` (1,072 lines) and remove shared `NativeHost` lock from `FileServer.cs`.
3. **SwiftPM & C# multi-target boundaries**: Split `KnotNativeCore`/`KnotNativePairing`/`KnotNativeTransport`/`KnotNativeTrust`/`KnotNativeFiles`/`KnotNativeSession`/`KnotNativeUI` and Windows `Contracts`/`Host`/`Platform`/`App` assemblies.
4. **Python builder split**: Extract `scripts/native_build/` modules from `build_native_engine.py` (1,064 lines).
