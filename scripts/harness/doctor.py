# SPDX-License-Identifier: GPL-3.0-only
"""Read-only preflight doctor for the Knot Native Engine lean harness."""
import os
import platform
import shutil
import subprocess
import sys
from pathlib import Path

sys.dont_write_bytecode = True

from . import (
    HARNESS_BUILD_REL,
    ensure_no_symlinks_under,
    git_info,
    load_policy,
    make_run_id,
    policy_sha256,
    utc_now,
)

FORBIDDEN_PRIVACY_PREFIX = "/Users/coden/LocalAI/media-models"


def _cmd_version(argv):
    exe = shutil.which(argv[0]) if not os.path.isabs(argv[0]) else argv[0]
    if not exe or not os.path.exists(exe):
        return {"available": False, "path": None, "version": None}
    try:
        res = subprocess.run([exe, *argv[1:]], capture_output=True, text=True, timeout=10)
        line = (res.stdout.strip() or res.stderr.strip()).splitlines()
        return {
            "available": res.returncode == 0,
            "path": exe,
            "version": line[0] if line else "",
        }
    except (OSError, subprocess.SubprocessError) as exc:
        return {"available": False, "path": exe, "version": str(exc)}


def run_doctor(root, strict_checkout=False):
    root = Path(root).resolve()
    policy = load_policy(root)
    info = git_info(root)
    blockers = []
    warnings = []
    lane_blockers = {"package": [], "check_source_checkout": []}

    # 1. Privacy boundary guard
    if str(root).startswith(FORBIDDEN_PRIVACY_PREFIX):
        blockers.append("Refusing to run inside Local Media private project boundary.")

    # 2. Output directory symlink fail-closed check
    try:
        ensure_no_symlinks_under(root, HARNESS_BUILD_REL)
    except ValueError as exc:
        blockers.append(str(exc))

    # 3. Check native-engine/macos/.build hazard (never mutate or auto-delete)
    swift_build_dir = root / "native-engine/macos/.build"
    swift_build_exists = swift_build_dir.exists() or swift_build_dir.is_symlink()
    if swift_build_exists:
        msg = (
            "Detected native-engine/macos/.build (breaks check_source_checkout.py and "
            "release packaging). Run swift-focus with external --scratch-path or verify "
            "packaging in a clean clone."
        )
        lane_blockers["package"].append(msg)
        lane_blockers["check_source_checkout"].append(msg)
        if strict_checkout:
            blockers.append(msg)
        else:
            warnings.append(msg)

    if info["dirty"] and strict_checkout:
        blockers.append(
            f"Checkout has {len(info['dirtyEntries'])} dirty/untracked non-ignored entries."
        )

    # 4. Toolchain inventory
    tools = {
        "python3": {
            "available": sys.version_info >= (3, 9),
            "path": sys.executable,
            "version": platform.python_version(),
        },
        "git": _cmd_version(["git", "--version"]),
        "clang++": _cmd_version(["clang++", "--version"]),
        "cmake": _cmd_version([os.environ.get("KNOT_NATIVE_CMAKE", "cmake"), "--version"]),
    }
    if platform.system() == "Darwin":
        tools["swiftc"] = _cmd_version(["/usr/bin/swiftc", "--version"])
        tools["swift"] = _cmd_version(["/usr/bin/swift", "--version"])
    if not tools["python3"]["available"]:
        blockers.append("Python >= 3.9 is required.")
    if not tools["git"]["available"]:
        blockers.append("git is required.")

    # 5. Required files presence
    for rel in [policy["contractsFile"], policy["requiredSpecsDir"], "docs/HARNESS.md"]:
        if not (root / rel).exists():
            blockers.append(f"Missing required harness input: {rel}")

    status = "PASS" if not blockers else "BLOCKED"
    return {
        "schema": 1,
        "timestampUtc": utc_now(),
        "status": status,
        "suggestedRunId": make_run_id(info["head"]),
        "platform": f"{platform.system().lower()}-{platform.machine().lower()}",
        "head": info["head"],
        "tree": info["tree"],
        "dirty": info["dirty"],
        "dirtyEntryCount": len(info["dirtyEntries"]),
        "policySha256": policy_sha256(root),
        "swiftBuildHazardPresent": swift_build_exists,
        "tools": tools,
        "blockers": blockers,
        "laneBlockers": lane_blockers,
        "warnings": warnings,
    }
