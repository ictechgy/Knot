# SPDX-License-Identifier: GPL-3.0-only
"""Positive and negative self-tests for the Knot Native Engine lean harness."""
import json
import os
import subprocess
import sys
import tempfile
import types
import unittest
from pathlib import Path
from unittest import mock

sys.dont_write_bytecode = True

REPO_ROOT = Path(__file__).resolve().parent.parent.parent
if str(REPO_ROOT) not in sys.path:
    sys.path.insert(0, str(REPO_ROOT))
if str(REPO_ROOT / "scripts") not in sys.path:
    sys.path.insert(0, str(REPO_ROOT / "scripts"))

from native_build import windows_toolchains
from scripts.harness import EXIT_LOOP_BREAK, ensure_no_symlinks_under, load_policy, swift_checks
from scripts.harness.__main__ import main as harness_main
from scripts.harness.checks import (
    check_anti_weakening,
    check_boundaries,
    check_contracts,
    check_encoding,
    check_ratchets,
    check_syntax,
    run_checks,
)
from scripts.harness.static_rules import check_csharp5_syntax, check_wire_error_parity
from scripts.harness.doctor import run_doctor
from scripts.harness.drive import run_step
from scripts.harness.evidence import (
    build_evidence_record,
    failure_signature,
    record_and_check_loop,
    verify_evidence_dir,
    write_evidence,
)


def _git(cwd, args):
    env = os.environ.copy()
    env["GIT_CONFIG_GLOBAL"] = "/dev/null"
    env["GIT_CONFIG_NOSYSTEM"] = "1"
    env["GIT_AUTHOR_NAME"] = "Harness Test"
    env["GIT_AUTHOR_EMAIL"] = "harness@example.invalid"
    env["GIT_COMMITTER_NAME"] = "Harness Test"
    env["GIT_COMMITTER_EMAIL"] = "harness@example.invalid"
    return subprocess.run(
        ["git", "--no-optional-locks", *args],
        cwd=cwd,
        env=env,
        capture_output=True,
        text=True,
        check=True,
    )


def _make_fixture_repo(tmp_dir):
    root = Path(tmp_dir) / "repo"
    root.mkdir()
    _git(root, ["init", "-q"])
    # Minimal structure mirroring Knot's 3-ring layout
    (root / "docs/specs").mkdir(parents=True)
    (root / "docs/HARNESS.md").write_text("# Harness\n", encoding="utf-8")
    (root / "native-engine/contracts").mkdir(parents=True)
    (root / "native-engine/macos/Sources/KnotNativeCore").mkdir(parents=True)
    (root / "native-engine/macos/Sources/KnotNativePreview").mkdir(parents=True)
    (root / "native-engine/macos/Tests/KnotNativeCoreTests").mkdir(parents=True)
    (root / "native-engine/windows/tests").mkdir(parents=True)
    (root / "scripts/harness").mkdir(parents=True)

    (root / "native-engine/macos/Sources/KnotNativeCore/FileProtocol.swift").write_text(
        "import Foundation\npublic enum FileWire { public static let maximumTreeNodes = 4096 }\n",
        encoding="utf-8",
    )
    (root / "native-engine/macos/Sources/KnotNativePreview/Transport.swift").write_text(
        "import Foundation\nstruct Transport {}\n",
        encoding="utf-8",
    )
    (root / "native-engine/macos/Sources/KnotNativePreview/PreviewWindow.swift").write_text(
        "import SwiftUI\nstruct PreviewWindow {}\n",
        encoding="utf-8",
    )
    (root / "native-engine/macos/Tests/KnotNativeCoreTests/FileProtocolTests.swift").write_text(
        "import Foundation\n",
        encoding="utf-8",
    )
    (root / "native-engine/windows/FileProtocol.cs").write_text(
        "namespace Knot { internal static class FileProtocol { internal const int TreeNodeLimit = 4096; } }\n",
        encoding="utf-8",
    )
    (root / "native-engine/windows/WindowsDragBridge.cs").write_text(
        "using System.Windows.Forms;\nnamespace Knot { class WindowsDragBridge {} }\n",
        encoding="utf-8",
    )
    (root / "native-engine/windows/NativeHost.cs").write_text(
        "namespace Knot { class NativeHost {} }\n",
        encoding="utf-8",
    )
    (root / "native-engine/windows/tests/TreeChecks.cs").write_text(
        "namespace Knot { class TreeChecks {} }\n",
        encoding="utf-8",
    )
    (root / "native-engine/contracts/invariants.json").write_text(
        json.dumps(
            {
                "schema": 1,
                "invariants": [
                    {
                        "id": "TREE-MAX-NODES",
                        "value": 4096,
                        "kind": "int",
                        "platforms": ["macos", "windows"],
                        "bindings": {
                            "macos": {
                                "file": "native-engine/macos/Sources/KnotNativeCore/FileProtocol.swift",
                                "pattern": "maximumTreeNodes\\s*=\\s*([0-9_]+)",
                            },
                            "windows": {
                                "file": "native-engine/windows/FileProtocol.cs",
                                "pattern": "TreeNodeLimit\\s*=\\s*([0-9_]+)",
                            },
                        },
                        "testRefs": [
                            "native-engine/macos/Tests/KnotNativeCoreTests/FileProtocolTests.swift",
                            "native-engine/windows/tests/TreeChecks.cs",
                        ],
                    }
                ],
            },
            indent=2,
        )
        + "\n",
        encoding="utf-8",
    )
    (root / "docs/specs/NE-TEST-01.md").write_text(
        "# NE-TEST-01\n\n```json\n"
        + json.dumps(
            {
                "id": "NE-TEST-01",
                "tier": 2,
                "owner": "files",
                "scope": ["native-engine/macos/Sources/KnotNativeCore/FileProtocol.swift"],
                "invariants": ["TREE-MAX-NODES"],
                "negativeCases": ["exceed-node-limit"],
                "requiredScenarios": ["fast"],
                "physicalAcceptance": [],
                "nonGoals": [],
            }
        )
        + "\n```\n",
        encoding="utf-8",
    )
    policy = {
        "schema": 1,
        "baselineHead": "0" * 40,
        "lineCaps": {"production": 20, "test": 30, "harnessPython": 25},
        "excludedPrefixes": ["native-engine/pairing/vendor/", "native-engine/macos/.build/", "build/"],
        "boundaries": {
            "macosCoreRoot": "native-engine/macos/Sources/KnotNativeCore",
            "macosCoreForbiddenImports": ["AppKit", "SwiftUI", "Security", "Network"],
            "macosPreviewRoot": "native-engine/macos/Sources/KnotNativePreview",
            "macosPreviewUiAllowlist": ["PreviewWindow.swift"],
            "macosNonUiForbiddenImports": ["AppKit", "SwiftUI"],
            "windowsRoot": "native-engine/windows",
            "windowsUiAllowlist": [],
            "windowsOsShellAdapterAllowlist": ["WindowsDragBridge.cs"],
            "windowsCoreForbiddenRefs": ["System.Windows.Forms", "System.Drawing"],
        },
        "grandfatheredLineCeilings": {"native-engine/windows/NativeHost.cs": 1},
        "syntheticHookCeilings": {},
        "loopBreak": {
            "maxConsecutiveIdenticalSignatures": 2,
            "oscillationWindow": 3,
            "maxPatchRoundsPerTarget": 2,
            "maxReviewRounds": 2,
            "maxTier1NetProdLoc": 150,
        },
        "requiredSpecsDir": "docs/specs",
        "contractsFile": "native-engine/contracts/invariants.json",
        "allowedSuites": ["fast"],
    }
    (root / "scripts/harness/policy.json").write_text(json.dumps(policy, indent=2) + "\n", encoding="utf-8")
    _git(root, ["add", "."])
    _git(root, ["commit", "-q", "-m", "initial fixture"])
    return root, policy


class KnotNativeHarnessTests(unittest.TestCase):
    def test_real_repo_baseline_checks_pass(self):
        res = run_checks(
            REPO_ROOT,
            only=["encoding", "syntax", "boundaries", "ratchet", "contracts"],
        )
        self.assertEqual(res["status"], "PASS", json.dumps(res, indent=2))

    def test_encoding_rejects_bom_crlf_and_nul(self):
        with tempfile.TemporaryDirectory() as tmp:
            root, policy = _make_fixture_repo(tmp)
            p = root / "native-engine/windows/Bad.cs"
            p.write_bytes(b"\xef\xbb\xbfclass Bad {}\r\n\x00")
            errs = check_encoding(root, policy)
            joined = "\n".join(errs)
            self.assertIn("BOM", joined)
            self.assertIn("CR/CRLF", joined)
            self.assertIn("NUL", joined)

    def test_boundaries_reject_forbidden_imports_and_allow_os_adapter(self):
        with tempfile.TemporaryDirectory() as tmp:
            root, policy = _make_fixture_repo(tmp)
            self.assertEqual(check_boundaries(root, policy), [])
            # Violate Core ring
            (root / "native-engine/macos/Sources/KnotNativeCore/FileProtocol.swift").write_text(
                "import Security\nimport AppKit\n", encoding="utf-8"
            )
            # Violate Preview non-UI ring
            (root / "native-engine/macos/Sources/KnotNativePreview/Transport.swift").write_text(
                "import SwiftUI\n", encoding="utf-8"
            )
            # Violate Windows core ring
            (root / "native-engine/windows/NativeHost.cs").write_text(
                "using System.Windows.Forms;\nclass NativeHost {}\n", encoding="utf-8"
            )
            errs = check_boundaries(root, policy)
            self.assertEqual(len(errs), 4, errs)

    def test_boundaries_keep_apple_and_host_targets_free_of_ui(self):
        with tempfile.TemporaryDirectory() as tmp:
            root, policy = _make_fixture_repo(tmp)
            sources = root / "native-engine/macos/Sources"
            for target in ("KnotNativeApple", "KnotNativeHost"):
                (sources / target).mkdir()
                # These system frameworks are allowed here, unlike in Core.
                (sources / target / "Good.swift").write_text("import Network\nimport Security\n", encoding="utf-8")
            self.assertEqual(check_boundaries(root, policy), [])
            # An allowlisted Preview file name is no excuse in another target.
            (sources / "KnotNativeHost/PreviewWindow.swift").write_text("import SwiftUI\n", encoding="utf-8")
            forms = ["import AppKit", "public import AppKit", "@preconcurrency import AppKit",
                     "@_spi(Private) internal import AppKit", "import class AppKit.NSView"]
            for form in forms:
                (sources / "KnotNativeApple/Bad.swift").write_text(form + "\n", encoding="utf-8")
                errs = check_boundaries(root, policy)
                self.assertEqual(len(errs), 2, (form, errs))
                self.assertIn("'AppKit' in KnotNativeApple", errs[0])
                self.assertIn("'SwiftUI' in KnotNativeHost", errs[1])

    def test_kotlin_is_checked_like_other_code_and_android_core_stays_pure(self):
        with tempfile.TemporaryDirectory() as tmp:
            root, policy = _make_fixture_repo(tmp)
            android, caps = root / "native-engine/android", policy["lineCaps"]
            core, tests, app = (android / d for d in ("core/src/main/kotlin", "core/src/test/kotlin", "app/src/main/kotlin"))
            for folder in (core, tests, app):
                folder.mkdir(parents=True)
            good = "package io.knot.viewer.core\nimport javax.net.ssl.SSLSocket\nval android = io.android.name\n"
            (core / "Good.kt").write_text(good, encoding="utf-8")
            (app / "Main.kt").write_text("import android.os.Bundle\nimport androidx.activity.ComponentActivity\n", encoding="utf-8")
            (tests / "LongTests.kt").write_text("// line\n" * caps["test"], encoding="utf-8")
            self.assertEqual(check_boundaries(root, policy), [])
            self.assertEqual(check_ratchets(root, policy)[0], [])
            for form in ("import android.util.Log", "  import androidx.core.view.ViewCompat as V", "val x = android.os.Build.MODEL"):
                for folder in (core, tests):
                    (folder / "Bad.kt").write_text(form + "\n", encoding="utf-8")
                    errs = check_boundaries(root, policy)
                    self.assertEqual(len(errs), 1, (form, errs))
                    self.assertIn("in pure Kotlin :core", errs[0])
                    (folder / "Bad.kt").unlink()
            (core / "Long.kt").write_text("// line\n" * (caps["production"] + 1), encoding="utf-8")
            (tests / "LongTests.kt").write_text("// line\n" * (caps["test"] + 1), encoding="utf-8")
            self.assertEqual(len(check_ratchets(root, policy)[0]), 2)
            for name in ("core/Bad.kt", "build.gradle.kts", "app/AndroidManifest.xml"):
                (android / name).write_bytes(b"\xef\xbb\xbf// bad\r\n")
                errs = check_encoding(root, policy)
                self.assertTrue(errs and all(name in e for e in errs), (name, errs))
                (android / name).unlink()

    def test_swift_typecheck_builds_targets_in_dependency_order_and_stops_on_failure(self):
        order = ["swift-typecheck-core", "swift-typecheck-apple", "swift-typecheck-host",
                 "swift-typecheck-preview", "swift-typecheck-tests"]
        for failing, count in [(None, 5), *((step, index + 1) for index, step in enumerate(order))]:
            steps = []

            def record(root, run_dir, step_id, argv, **_):
                steps.append((step_id, argv))
                return {"id": step_id, "status": "FAIL" if step_id == failing else "PASS"}

            with mock.patch.object(swift_checks.platform, "system", return_value="Darwin"), \
                    mock.patch.object(swift_checks.shutil, "which", return_value="/usr/bin/swiftc"), \
                    mock.patch.object(swift_checks.subprocess, "check_output", return_value="/fixture\n"):
                result = swift_checks.run_swift_typecheck(REPO_ROOT, Path("unused"), record)
            self.assertEqual([step["id"] for step in result], order[:count])
            for (_, argv), (_, module) in zip(steps, swift_checks.MODULES):
                self.assertEqual(argv[argv.index("-module-name") + 1], module)
                inputs = [Path(arg) for arg in argv if arg.endswith(".swift")]
                self.assertTrue(inputs and all(path.parent.name == module for path in inputs), module)

    def test_ratchets_reject_god_file_growth_new_oversized_and_synthetic_hooks(self):
        with tempfile.TemporaryDirectory() as tmp:
            root, policy = _make_fixture_repo(tmp)
            # Grow grandfathered file by +1 line
            (root / "native-engine/windows/NativeHost.cs").write_text(
                "namespace Knot {\nclass NativeHost { bool syntheticHack; }\n}\n", encoding="utf-8"
            )
            # New prod file > cap(20)
            (root / "native-engine/windows/TooBig.cs").write_text("class A {}\n" * 21, encoding="utf-8")
            # New harness py > cap(25)
            (root / "scripts/harness/too_big.py").write_text("x = 1\n" * 26, encoding="utf-8")
            errs, _ = check_ratchets(root, policy)
            joined = "\n".join(errs)
            self.assertIn("grandfathered ceiling", joined)
            self.assertIn("synthetic/fixture hooks", joined)
            self.assertIn("TooBig.cs", joined)
            self.assertIn("too_big.py", joined)

    def test_contracts_reject_constant_drift_and_unknown_spec_invariant(self):
        with tempfile.TemporaryDirectory() as tmp:
            root, policy = _make_fixture_repo(tmp)
            self.assertEqual(check_contracts(root, policy), [])
            (root / "native-engine/windows/FileProtocol.cs").write_text(
                "namespace Knot { internal static class FileProtocol { internal const int TreeNodeLimit = 2048; } }\n",
                encoding="utf-8",
            )
            (root / "docs/specs/NE-TEST-01.md").write_text(
                "# NE-TEST-01\n\n```json\n"
                + json.dumps(
                    {
                        "id": "NE-TEST-01",
                        "tier": 2,
                        "owner": "files",
                        "scope": ["native-engine/windows/DoesNotExist.cs"],
                        "invariants": ["DOES-NOT-EXIST"],
                        "negativeCases": [],
                        "requiredScenarios": [],
                        "physicalAcceptance": [],
                        "nonGoals": [],
                    }
                )
                + "\n```\n",
                encoding="utf-8",
            )
            errs = check_contracts(root, policy)
            joined = "\n".join(errs)
            self.assertIn("expected 4096 but found 2048", joined)
            self.assertIn("DOES-NOT-EXIST", joined)
            self.assertIn("missing scope path", joined)

    def test_anti_weakening_bootstrap_and_semantic_rejection(self):
        with tempfile.TemporaryDirectory() as tmp:
            root, policy = _make_fixture_repo(tmp)
            # Bootstrap when base commit has no policy.json
            errs_boot, note = check_anti_weakening(root, policy, base="nonexistent-ref")
            self.assertEqual(errs_boot, [])
            self.assertIn("bootstrap", note)
            # Semantic weakening against HEAD
            weakened = json.loads(json.dumps(policy))
            weakened["grandfatheredLineCeilings"]["native-engine/windows/NativeHost.cs"] = 2
            weakened["boundaries"]["windowsOsShellAdapterAllowlist"].append("NativeHost.cs")
            weakened["loopBreak"]["maxReviewRounds"] = 5
            errs, _ = check_anti_weakening(root, weakened, base="HEAD")
            self.assertEqual(len(errs), 3, errs)

    def test_timeout_and_spawn_error_preserve_partial_evidence(self):
        with tempfile.TemporaryDirectory() as tmp:
            root, _ = _make_fixture_repo(tmp)
            run_dir = root / "build/native-harness/test-timeout"
            rec_to = run_step(
                root,
                run_dir,
                "slow-step",
                [sys.executable, "-B", "-c", "import sys,time; print('partial-marker', flush=True); time.sleep(2)"],
                timeout_sec=0.25,
            )
            self.assertEqual(rec_to["status"], "FAIL")
            self.assertEqual(rec_to["reason"], "timeout")
            self.assertIsNone(rec_to["exitCode"])
            self.assertIn(b"partial-marker", (run_dir / rec_to["stdoutPath"]).read_bytes())

            rec_sp = run_step(root, run_dir, "missing-bin", ["/nonexistent/knot-binary-xyz"], timeout_sec=5)
            self.assertEqual(rec_sp["status"], "FAIL")
            self.assertEqual(rec_sp["reason"], "spawn_error")

    def test_evidence_dirty_provisional_mutation_fail_and_symlink_refusal(self):
        with tempfile.TemporaryDirectory() as tmp:
            root, _ = _make_fixture_repo(tmp)
            run_dir = root / "build/native-harness/ev-1"
            step = run_step(root, run_dir, "ok-step", [sys.executable, "-B", "-c", "print('ok')"])
            head = _git(root, ["rev-parse", "HEAD"]).stdout.strip()
            tree = _git(root, ["rev-parse", "HEAD^{tree}"]).stdout.strip()
            rec_dirty = build_evidence_record(
                root,
                run_id="ev-1",
                suite="fast",
                before_fp="aaa",
                after_fp="aaa",
                git_state={"head": head, "tree": tree, "dirty": True},
                steps=[step],
                required_steps=["ok-step"],
            )
            self.assertEqual(rec_dirty["verdict"], "PROVISIONAL")
            self.assertFalse(rec_dirty["mergeReady"])
            self.assertEqual(rec_dirty["proofLanes"]["physical"], "NOT_RUN")
            write_evidence(root, run_dir, rec_dirty)
            self.assertEqual(verify_evidence_dir(root, run_dir, require_clean=False)["status"], "PASS")
            self.assertEqual(verify_evidence_dir(root, run_dir, require_clean=True)["status"], "FAIL")

            # Tampered physical PASS must fail verification
            rec_dirty["proofLanes"]["physical"] = "PASS"
            write_evidence(root, run_dir, rec_dirty)
            self.assertEqual(verify_evidence_dir(root, run_dir)["status"], "FAIL")

            # Source mutation during run must fail
            rec_mut = build_evidence_record(
                root,
                run_id="ev-1",
                suite="fast",
                before_fp="aaa",
                after_fp="bbb",
                git_state={"head": head, "tree": tree, "dirty": False},
                steps=[step],
                required_steps=["ok-step"],
            )
            self.assertEqual(rec_mut["verdict"], "FAIL")

            # Symlink in output path must fail closed
            (root / "build").mkdir(exist_ok=True)
            link_target = Path(tmp) / "outside"
            link_target.mkdir()
            (root / "build/native-harness-link").symlink_to(link_target)
            with self.assertRaises(ValueError):
                ensure_no_symlinks_under(root, "build/native-harness-link/ev")

    def test_loop_breaker_normalization_identical_aba_and_valves(self):
        with tempfile.TemporaryDirectory() as tmp:
            root, _ = _make_fixture_repo(tmp)
            s1, _ = failure_signature("test", "reconnect", "REC-1", "timeout", "SessionModel", "/tmp/run-1 2026-12-30T10:00:00Z pid=111", root=root)
            s2, _ = failure_signature("test", "reconnect", "REC-1", "timeout", "SessionModel", "/tmp/run-2 2026-12-30T11:22:33Z pid=999", root=root)
            self.assertEqual(s1, s2)

            r1 = record_and_check_loop(root, stage="test", scenario="reconnect", invariant="REC-1", error_code="timeout", symbol="SessionModel", detail="/tmp/a")
            self.assertFalse(r1["tripped"])
            r2 = record_and_check_loop(root, stage="test", scenario="reconnect", invariant="REC-1", error_code="timeout", symbol="SessionModel", detail="/tmp/b")
            self.assertTrue(r2["tripped"])
            self.assertIn("repeated 2 times", r2["reasons"][0])

            # A/B/A oscillation on a fresh scenario
            a1 = record_and_check_loop(root, stage="test", scenario="files", invariant="F1", error_code="eA", symbol="A")
            b1 = record_and_check_loop(root, stage="test", scenario="files", invariant="F1", error_code="eB", symbol="B")
            a2 = record_and_check_loop(root, stage="test", scenario="files", invariant="F1", error_code="eA", symbol="A")
            self.assertFalse(a1["tripped"])
            self.assertFalse(b1["tripped"])
            self.assertTrue(a2["tripped"])
            self.assertTrue(any("oscillation" in r for r in a2["reasons"]))

            # Review round & Tier 1 net LOC valves via CLI exit code 3
            code_rev = harness_main(["--root", str(root), "loop-check", "--stage", "review", "--scenario", "pr", "--review-round", "3", "--dry-run"])
            self.assertEqual(code_rev, EXIT_LOOP_BREAK)
            code_loc = harness_main(["--root", str(root), "loop-check", "--stage", "fix", "--scenario", "t1", "--tier", "1", "--net-prod-loc", "151", "--dry-run"])
            self.assertEqual(code_loc, EXIT_LOOP_BREAK)

    def test_doctor_reports_swift_build_hazard(self):
        with tempfile.TemporaryDirectory() as tmp:
            root, _ = _make_fixture_repo(tmp)
            (root / "native-engine/macos/.build").mkdir(parents=True)
            doc = run_doctor(root, strict_checkout=False)
            self.assertTrue(doc["swiftBuildHazardPresent"])
            self.assertEqual(doc["status"], "PASS")
            self.assertTrue(doc["laneBlockers"]["package"])
            doc_strict = run_doctor(root, strict_checkout=True)
            self.assertEqual(doc_strict["status"], "BLOCKED")

    def test_unknown_only_selector_fails_closed(self):
        with tempfile.TemporaryDirectory() as tmp:
            root, _ = _make_fixture_repo(tmp)
            with self.assertRaises(ValueError):
                run_checks(root, only=["nonexistent"])
            with self.assertRaises(ValueError):
                run_checks(root, only=[])
            self.assertEqual(harness_main(["--root", str(root), "check", "--only", "bogus"]), 2)

    def test_csharp5_static_guard_catches_cs6_and_ignores_strings_comments(self):
        with tempfile.TemporaryDirectory() as tmp:
            root, _ = _make_fixture_repo(tmp)
            clean_cs = root / "native-engine/windows/Clean.cs"
            clean_cs.write_text(
                '// $"comment" x?.y out var a nameof(X)\n'
                'class Clean { string s = "x?.y $" + @"??= nameof(Y)"; }\n',
                encoding="utf-8",
            )
            self.assertEqual(check_csharp5_syntax(root, [clean_cs]), [])
            bad_cs = root / "native-engine/windows/BadCs6.cs"
            bad_cs.write_text(
                'using static System.Math;\n'
                'class Bad { string f(string a) { int? n = a?.Length; string nm = nameof(Bad); int.TryParse(a, out var y); a ??= "z"; return $"v={n}{nm}{y}"; } }\n',
                encoding="utf-8",
            )
            errs = check_csharp5_syntax(root, [bad_cs])
            joined = "\n".join(errs)
            self.assertIn("interpolated string", joined)
            self.assertIn("null-conditional", joined)
            self.assertIn("null-coalescing assignment", joined)
            self.assertIn("out var", joined)
            self.assertIn("using static", joined)
            self.assertIn("nameof", joined)

    def test_wire_error_parity_detects_unmapped_windows_code(self):
        with tempfile.TemporaryDirectory() as tmp:
            root, _ = _make_fixture_repo(tmp)
            (root / "native-engine/windows/NativeHost.cs").write_text(
                'class Host { void F() { throw new ProtocolException("unmapped-code"); } }\n',
                encoding="utf-8",
            )
            (root / "native-engine/macos/Sources/KnotNativePreview/RecoveryStateMachine.swift").write_text(
                'enum NativeRecoveryPolicy {\n'
                '    static func issue(forHostErrorCode code: String) -> Int {\n'
                '        switch code {\n'
                '        case "timeout": return 1\n'
                '        default: return 0\n'
                '        }\n'
                '    }\n'
                '}\n',
                encoding="utf-8",
            )
            errs = check_wire_error_parity(root)
            self.assertEqual(len(errs), 1, errs)
            self.assertIn("unmapped-code", errs[0])

    def test_hardened_anti_weakening_and_evidence_integrity_reject_tampering(self):
        with tempfile.TemporaryDirectory() as tmp:
            root, policy = _make_fixture_repo(tmp)
            weak = json.loads(json.dumps(policy))
            weak["excludedPrefixes"].append("native-engine/windows/")
            weak["boundaries"]["macosCoreForbiddenImports"].remove("AppKit")
            weak["syntheticHookCeilings"]["native-engine/windows/NativeHost.cs"] = 1
            # Delete invariant ID from invariants.json
            (root / "native-engine/contracts/invariants.json").write_text(
                json.dumps({"schema": 1, "invariants": []}) + "\n", encoding="utf-8"
            )
            errs, _ = check_anti_weakening(root, weak, base="HEAD")
            joined = "\n".join(errs)
            self.assertIn("excludedPrefixes", joined)
            self.assertIn("macosCoreForbiddenImports", joined)
            self.assertIn("newly added syntheticHookCeilings", joined)
            self.assertIn("TREE-MAX-NODES", joined)

            # Empty steps / forged missingSteps / tampered stdout log digest must fail evidence verification
            run_dir = root / "build/native-harness/ev-tamper"
            step = run_step(root, run_dir, "ok-step", [sys.executable, "-B", "-c", "print('hello')"])
            head = _git(root, ["rev-parse", "HEAD"]).stdout.strip()
            tree = _git(root, ["rev-parse", "HEAD^{tree}"]).stdout.strip()
            rec = build_evidence_record(
                root, run_id="ev-tamper", suite="fast", before_fp="aaa", after_fp="aaa",
                git_state={"head": head, "tree": tree, "dirty": False},
                steps=[step], required_steps=["ok-step"],
            )
            write_evidence(root, run_dir, rec)
            self.assertEqual(verify_evidence_dir(root, run_dir, require_clean=True)["status"], "PASS")
            # Tamper stdout log bytes after recording SHA-256
            (run_dir / step["stdoutPath"]).write_bytes(b"tampered\n")
            res_sha = verify_evidence_dir(root, run_dir, require_clean=True)
            self.assertEqual(res_sha["status"], "FAIL")
            self.assertTrue(any("digest mismatch" in e for e in res_sha["errors"]))
            # Forged empty steps
            rec_empty = dict(rec, steps=[], missingSteps=[])
            write_evidence(root, run_dir, rec_empty)
            res_empty = verify_evidence_dir(root, run_dir, require_clean=True)
            self.assertEqual(res_empty["status"], "FAIL")
            self.assertTrue(any("non-empty" in e for e in res_empty["errors"]))


class WindowsCoreAssemblyTests(unittest.TestCase):
    def test_core_assembly_is_exactly_the_policy_core_ring(self):
        rings = load_policy(REPO_ROOT)["boundaries"]
        shell = set(rings["windowsUiAllowlist"]) | set(rings["windowsOsShellAdapterAllowlist"])
        self.assertEqual(windows_toolchains.WINDOWS_SHELL_SOURCES, shell)
        sources = sorted((REPO_ROOT / "native-engine/windows").glob("*.cs"))
        core = windows_toolchains.core_sources(sources)
        self.assertEqual({p.name for p in sources} - {p.name for p in core}, shell)
        self.assertIn("NativeHost.cs", {p.name for p in core})

    def test_only_the_core_library_compiles_without_ui_references(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "Microsoft.NET/Framework64/v4.0.30319").mkdir(parents=True)
            (root / "Microsoft.NET/Framework64/v4.0.30319/csc.exe").write_bytes(b"INERT")
            (root / "Reference Assemblies/Microsoft/Framework/.NETFramework/v4.8").mkdir(parents=True)
            runs = []
            builder = types.SimpleNamespace(output=root, input=lambda path: path,
                                            run=lambda label, argv, **_: runs.append([str(a) for a in argv]))
            with mock.patch.dict(os.environ, {"ProgramFiles(x86)": tmp, "SystemRoot": tmp}):
                def compile_as(main, target):
                    return windows_toolchains.run_csharp(builder, root, "Out", [root / "A.cs"], main, target, lambda path: None)
                self.assertEqual(compile_as(None, "library"), root / "Out.dll")
                self.assertEqual(compile_as("Knot.Main", "exe"), root / "Out.exe")
            library, program = runs
            names = [[Path(a).name for a in argv if a.startswith("/reference:")] for argv in runs]
            self.assertEqual(names[0], ["mscorlib.dll", "System.dll", "System.Core.dll", "System.Security.dll"])
            self.assertEqual(names[1], names[0] + ["System.Drawing.dll", "System.Windows.Forms.dll"])
            # Without both flags csc would add its default references by itself.
            self.assertTrue({"/noconfig", "/nostdlib+", "/target:library"} <= set(library))
            self.assertFalse([a for a in library if a.startswith("/main:")])
            self.assertIn("/main:Knot.Main", program)


if __name__ == "__main__":
    unittest.main()
