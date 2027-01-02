# SPDX-License-Identifier: GPL-3.0-only
"""Deterministic test & synthetic E2E driver with timeout partial-evidence capture."""
import hashlib
import os
import platform
import shutil
import subprocess
import sys
import tempfile
import time
from pathlib import Path

sys.dont_write_bytecode = True

from . import (
    HARNESS_BUILD_REL,
    atomic_write_json,
    ensure_no_symlinks_under,
    load_policy,
    make_run_id,
    tree_fingerprint,
    utc_now,
)
from .checks import run_checks
from .evidence import build_evidence_record, write_evidence
from .ios_checks import run_ios_typecheck
from .swift_checks import run_swift_typecheck

CPP_SANITIZER_SUITES = [
    ("cpp-h264-parser", ["h264.cpp", "h264_parser_test.cpp"]),
    ("cpp-media-pacing", ["media_pacing_test.cpp"]),
    ("cpp-media-activation", ["media_activation_test.cpp"]),
    ("cpp-audio-convert", ["audio_convert_test.cpp"]),
]


def _write_bytes(path, data):
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_bytes(data)
    return hashlib.sha256(data).hexdigest()


def run_step(root, run_dir, step_id, argv, *, timeout_sec=120, env_extra=None, cwd=None):
    step_dir = ensure_no_symlinks_under(root, run_dir / "steps" / step_id)
    step_dir.mkdir(parents=True, exist_ok=True)
    started = utc_now()
    t0 = time.monotonic()
    env = os.environ.copy()
    env["PYTHONDONTWRITEBYTECODE"] = "1"
    if env_extra:
        env.update(env_extra)

    # Write STARTED marker first so hard kills are visible as INCOMPLETE.
    atomic_write_json(step_dir / "result.json", {
        "id": step_id,
        "status": "STARTED",
        "startedUtc": started,
        "argv": argv,
        "timeoutSec": timeout_sec,
    })

    stdout_bytes = b""
    stderr_bytes = b""
    exit_code = None
    status = "FAIL"
    reason = "unknown"
    try:
        proc = subprocess.run(
            argv,
            cwd=cwd or root,
            env=env,
            capture_output=True,
            timeout=timeout_sec,
        )
        stdout_bytes = proc.stdout or b""
        stderr_bytes = proc.stderr or b""
        exit_code = proc.returncode
        status = "PASS" if exit_code == 0 else "FAIL"
        reason = "ok" if exit_code == 0 else "nonzero_exit"
    except subprocess.TimeoutExpired as exc:
        stdout_bytes = exc.stdout if isinstance(exc.stdout, bytes) else (exc.stdout or "").encode("utf-8")
        stderr_bytes = exc.stderr if isinstance(exc.stderr, bytes) else (exc.stderr or "").encode("utf-8")
        status = "FAIL"
        reason = "timeout"
    except OSError as exc:
        stderr_bytes = str(exc).encode("utf-8")
        status = "FAIL"
        reason = "spawn_error"

    duration_ms = int((time.monotonic() - t0) * 1000)
    out_sha = _write_bytes(step_dir / "stdout.log", stdout_bytes)
    err_sha = _write_bytes(step_dir / "stderr.log", stderr_bytes)
    rec = {
        "id": step_id,
        "status": status,
        "reason": reason,
        "exitCode": exit_code,
        "startedUtc": started,
        "durationMs": duration_ms,
        "timeoutSec": timeout_sec,
        "argv": argv,
        "stdoutPath": f"steps/{step_id}/stdout.log",
        "stderrPath": f"steps/{step_id}/stderr.log",
        "stdoutSha256": out_sha,
        "stderrSha256": err_sha,
        "requiredSkips": 0,
    }
    atomic_write_json(step_dir / "result.json", rec)
    return rec


def _run_cpp_sanitizers(root, run_dir):
    media_dir = root / "native-engine/windows/media"
    compiler = shutil.which("clang++") or shutil.which("g++")
    if not compiler:
        return [
            {
                "id": "cpp-sanitizers-toolchain",
                "status": "FAIL",
                "reason": "spawn_error",
                "exitCode": None,
                "startedUtc": utc_now(),
                "durationMs": 0,
                "timeoutSec": 10,
                "argv": ["clang++"],
                "requiredSkips": 0,
            }
        ]
    steps = []
    with tempfile.TemporaryDirectory(prefix="knot-cpp-san-") as tmp:
        tmp_path = Path(tmp)
        for step_id, sources in CPP_SANITIZER_SUITES:
            out_bin = tmp_path / step_id
            compile_argv = [
                compiler,
                "-std=c++17",
                "-O1",
                "-g",
                "-Wall",
                "-Wextra",
                "-Werror",
                "-fsanitize=address,undefined",
                "-fno-omit-frame-pointer",
                *[str(media_dir / s) for s in sources],
                "-o",
                str(out_bin),
            ]
            c_rec = run_step(root, run_dir, f"{step_id}-compile", compile_argv, timeout_sec=60)
            steps.append(c_rec)
            if c_rec["status"] == "PASS":
                r_rec = run_step(root, run_dir, f"{step_id}-run", [str(out_bin)], timeout_sec=60)
                steps.append(r_rec)
    return steps


def _run_fast_suite(root, run_dir, base=None):
    steps = []
    # 1. Static/boundary/ratchet/contract/anti-weakening checks
    check_argv = [sys.executable, "-B", "-m", "scripts.harness", "check"]
    if base:
        check_argv.extend(["--base", base])
    steps.append(run_step(root, run_dir, "harness-check", check_argv, timeout_sec=90))
    # 2. Harness self-tests + existing native Python tests
    py_tests = [
        ("test-native-harness", "test_native_harness.py"),
        ("test-source-checkout", "test_source_checkout.py"),
        ("test-build-snapshot", "test_build_snapshot.py"),
        ("test-build-native-engine", "test_build_native_engine.py"),
        ("test-native-updates", "test_native_updates.py"),
        ("test-ios-pairing", "test_ios_pairing.py"),
    ]
    for sid, pattern in py_tests:
        argv = [sys.executable, "-B", "-m", "unittest", "discover", "-s", "scripts/tests", "-p", pattern]
        steps.append(run_step(root, run_dir, sid, argv, timeout_sec=120))
    # 3. Full Swift 6 typecheck of every macOS target + Tests (zero cmake/.build dependency)
    steps.extend(run_swift_typecheck(root, run_dir, run_step))
    # 4. Swift 6 typecheck of the same core and every iOS source against the iOS simulator SDK
    steps.extend(run_ios_typecheck(root, run_dir, run_step))
    return steps


def _run_swift_focus(root, run_dir, test_filter=None):
    if platform.system() != "Darwin":
        return [run_step(root, run_dir, "swift-focus-platform", ["false"], timeout_sec=10)]
    pairing_dir = os.environ.get("KNOT_NATIVE_PAIRING_LIBDIR") or str(root / "build/native-engine/macos/pairing/lib")
    scratch = Path(tempfile.mkdtemp(prefix="knot-swift-focus-"))
    try:
        argv = [
            "/usr/bin/swift",
            "test",
            "--package-path",
            "native-engine/macos",
            "--scratch-path",
            str(scratch),
            "--disable-index-store",
        ]
        if test_filter:
            argv.extend(["--filter", test_filter])
        return [
            run_step(
                root,
                run_dir,
                "swift-focus",
                argv,
                timeout_sec=300,
                env_extra={"KNOT_NATIVE_PAIRING_LIBDIR": pairing_dir},
            )
        ]
    finally:
        shutil.rmtree(scratch, ignore_errors=True)


def run_drive(root, suite, *, run_id=None, base=None, test_filter=None):
    root = Path(root).resolve()
    policy = load_policy(root)
    if suite not in policy["allowedSuites"]:
        raise ValueError(f"Suite '{suite}' not in allowedSuites {policy['allowedSuites']}")
    before_fp, git_state = tree_fingerprint(root)
    rid = run_id or make_run_id(git_state["head"])
    run_dir = ensure_no_symlinks_under(root, HARNESS_BUILD_REL / rid)
    run_dir.mkdir(parents=True, exist_ok=True)

    if suite == "fast":
        steps = _run_fast_suite(root, run_dir, base=base)
        required = [s["id"] for s in steps]
    elif suite == "cpp-sanitizers":
        steps = _run_cpp_sanitizers(root, run_dir)
        required = [f"{sid}-compile" for sid, _ in CPP_SANITIZER_SUITES] + [
            f"{sid}-run" for sid, _ in CPP_SANITIZER_SUITES
        ]
    elif suite == "swift-focus":
        steps = _run_swift_focus(root, run_dir, test_filter=test_filter)
        required = ["swift-focus"]
    elif suite == "package":
        plat = "macos" if platform.system() == "Darwin" else "windows"
        steps = [
            run_step(
                root,
                run_dir,
                f"package-{plat}",
                [sys.executable, "-B", "scripts/build_native_engine.py", "--platform", plat],
                timeout_sec=1500,
            )
        ]
        required = [f"package-{plat}"]
    else:
        raise ValueError(f"Unhandled suite: {suite}")

    after_fp, after_state = tree_fingerprint(root)
    record = build_evidence_record(
        root,
        run_id=rid,
        suite=suite,
        before_fp=before_fp,
        after_fp=after_fp,
        git_state=after_state,
        steps=steps,
        required_steps=required,
    )
    ev_path, ev_sha = write_evidence(root, run_dir, record)
    return {
        "runId": rid,
        "runDir": str(run_dir.relative_to(root).as_posix()),
        "evidencePath": str(ev_path.relative_to(root).as_posix()),
        "evidenceSha256": ev_sha,
        "record": record,
    }
