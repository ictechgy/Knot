# SPDX-License-Identifier: GPL-3.0-only
"""Shared utilities for the Knot Native Engine lean verification harness."""
import hashlib
import json
import os
import subprocess
import sys
import tempfile
from datetime import datetime, timezone
from pathlib import Path

sys.dont_write_bytecode = True

POLICY_REL_PATH = "scripts/harness/policy.json"
HARNESS_BUILD_REL = Path("build/native-harness")
EXIT_PASS = 0
EXIT_FAIL = 1
EXIT_ENV_OR_EVIDENCE = 2
EXIT_LOOP_BREAK = 3


def repo_root(start=None):
    if start is not None:
        return Path(start).resolve()
    return Path(__file__).resolve().parent.parent.parent


def load_policy(root):
    path = Path(root) / POLICY_REL_PATH
    data = json.loads(path.read_text(encoding="utf-8"))
    if data.get("schema") != 1:
        raise ValueError(f"Unsupported harness policy schema: {data.get('schema')}")
    return data


def policy_sha256(root):
    return hashlib.sha256((Path(root) / POLICY_REL_PATH).read_bytes()).hexdigest()


def run_git(root, args, check=True):
    return subprocess.run(
        ["git", "--no-optional-locks", *args],
        cwd=root,
        capture_output=True,
        text=True,
        check=check,
    )


def git_info(root):
    head = run_git(root, ["rev-parse", "HEAD"]).stdout.strip()
    tree = run_git(root, ["rev-parse", "HEAD^{tree}"]).stdout.strip()
    status = run_git(root, ["status", "--porcelain=v1", "-uall"]).stdout
    tracked_diff = run_git(root, ["diff", "HEAD", "--"]).stdout
    # Ignore untracked .omx/.omc/build bookkeeping when determining tracked dirtiness,
    # while recording all non-ignored untracked files separately.
    dirty_lines = []
    for line in status.splitlines():
        if not line:
            continue
        code = line[:2]
        path_part = line[3:].strip()
        if code == "??" and (
            path_part.startswith(".omx/")
            or path_part.startswith(".omc/")
            or path_part.startswith("build/")
        ):
            continue
        dirty_lines.append(line)
    return {
        "head": head,
        "tree": tree,
        "dirty": bool(dirty_lines),
        "dirtyEntries": dirty_lines,
        "trackedDiffSha256": hashlib.sha256(tracked_diff.encode("utf-8")).hexdigest(),
    }


def tree_fingerprint(root):
    info = git_info(root)
    payload = json.dumps(
        {
            "head": info["head"],
            "tree": info["tree"],
            "dirtyEntries": sorted(info["dirtyEntries"]),
            "trackedDiffSha256": info["trackedDiffSha256"],
        },
        sort_keys=True,
        separators=(",", ":"),
    )
    return hashlib.sha256(payload.encode("utf-8")).hexdigest(), info


def ensure_no_symlinks_under(root, target):
    raw_root = Path(root)
    root_path = raw_root.resolve()
    target_path = Path(target)
    if not target_path.is_absolute():
        rel = target_path
    else:
        try:
            rel = target_path.relative_to(root_path)
        except ValueError:
            rel = target_path.relative_to(raw_root)
    if ".." in rel.parts:
        raise ValueError(f"Refusing path traversal outside repo root: {rel.as_posix()}")
    cur = root_path
    for part in rel.parts:
        cur = cur / part
        if cur.is_symlink():
            raise ValueError(f"Refusing symlink path in harness output: {rel.as_posix()}")
    return root_path / rel


def atomic_write_json(path, payload):
    path = Path(path)
    path.parent.mkdir(parents=True, exist_ok=True)
    raw = (json.dumps(payload, indent=2, sort_keys=True, ensure_ascii=False) + "\n").encode("utf-8")
    fd, tmp_name = tempfile.mkstemp(prefix=".tmp-", suffix=".json", dir=str(path.parent))
    try:
        with os.fdopen(fd, "wb") as handle:
            handle.write(raw)
            handle.flush()
            os.fsync(handle.fileno())
        os.replace(tmp_name, path)
    except Exception:
        if os.path.exists(tmp_name):
            os.unlink(tmp_name)
        raise
    return hashlib.sha256(raw).hexdigest()


def make_run_id(head):
    stamp = datetime.now(timezone.utc).strftime("%Y%m%dT%H%M%SZ")
    return f"{head[:8]}-{stamp}-{os.getpid()}"


def utc_now():
    return datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
