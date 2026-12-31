# SPDX-License-Identifier: GPL-3.0-only
"""HEAD-bound atomic evidence verification and Loop Break circuit breaker."""
import hashlib
import json
import os
import re
import sys
from pathlib import Path

sys.dont_write_bytecode = True

from . import (
    HARNESS_BUILD_REL,
    atomic_write_json,
    ensure_no_symlinks_under,
    git_info,
    load_policy,
    policy_sha256,
    utc_now,
)

LEDGER_REL = HARNESS_BUILD_REL / "ledger.jsonl"
TIMESTAMP_RE = re.compile(r"\b\d{4}-\d{2}-\d{2}[T ]\d{2}:\d{2}:\d{2}(?:\.\d+)?Z?\b")
TEMP_PATH_RE = re.compile(r"(?:/var/folders/[^\s'\"]+|/tmp/[^\s'\"]+|[A-Za-z]:\\Users\\[^\s'\"]+\\Temp\\[^\s'\"]+)")
PID_RE = re.compile(r"\bpid[=:\s]+\d+\b", re.I)
UUID_RE = re.compile(r"\b[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\b", re.I)


def normalize_failure_text(text, root=None):
    out = (text or "").replace("\r\n", "\n").replace("\r", "\n")
    if root:
        out = out.replace(str(Path(root).resolve()), "<REPO>")
    out = TEMP_PATH_RE.sub("<TMP>", out)
    out = TIMESTAMP_RE.sub("<TS>", out)
    out = UUID_RE.sub("<UUID>", out)
    out = PID_RE.sub("pid=<PID>", out)
    return " ".join(out.strip().split())


def failure_signature(stage, scenario, invariant, error_code, symbol, detail="", root=None):
    norm = "|".join(
        normalize_failure_text(part, root=root)
        for part in (stage, scenario, invariant, error_code, symbol, detail[:160])
    )
    return hashlib.sha256(norm.encode("utf-8")).hexdigest(), norm


def load_ledger(root):
    ledger_path = ensure_no_symlinks_under(root, LEDGER_REL)
    if not ledger_path.exists():
        return []
    entries = []
    for line in ledger_path.read_text(encoding="utf-8").splitlines():
        if line.strip():
            entries.append(json.loads(line))
    return entries


def record_and_check_loop(
    root,
    *,
    stage,
    scenario,
    invariant="",
    error_code="fail",
    symbol="",
    detail="",
    review_round=0,
    tier=2,
    net_prod_loc=0,
    record=True,
):
    root = Path(root).resolve()
    policy = load_policy(root)
    lb = policy["loopBreak"]
    sig, normalized = failure_signature(stage, scenario, invariant, error_code, symbol, detail, root=root)
    history = load_ledger(root)
    target_key = f"{stage}:{scenario}:{invariant or 'none'}"
    same_target = [e for e in history if e.get("targetKey") == target_key]
    prior_sigs = [e["signature"] for e in same_target]
    all_sigs = prior_sigs + [sig]

    reasons = []
    max_ident = lb["maxConsecutiveIdenticalSignatures"]
    if len(all_sigs) >= max_ident and len(set(all_sigs[-max_ident:])) == 1:
        reasons.append(f"identical failure signature repeated {max_ident} times consecutively ({sig[:12]})")
    if len(all_sigs) >= 3 and all_sigs[-3] == all_sigs[-1] and all_sigs[-2] != all_sigs[-1]:
        reasons.append(f"A/B/A failure oscillation detected across last 3 attempts ({sig[:12]})")
    if len(same_target) + 1 > lb["maxPatchRoundsPerTarget"] and not reasons:
        reasons.append(
            f"patch attempts ({len(same_target) + 1}) exceeded maxPatchRoundsPerTarget ({lb['maxPatchRoundsPerTarget']})"
        )
    if review_round > lb["maxReviewRounds"]:
        reasons.append(f"review round {review_round} exceeded maxReviewRounds ({lb['maxReviewRounds']})")
    if tier == 1 and net_prod_loc > lb["maxTier1NetProdLoc"]:
        reasons.append(
            f"Tier 1 bug-fix net production LOC ({net_prod_loc}) exceeded valve ({lb['maxTier1NetProdLoc']}); escalate to Tier 2 modular extraction"
        )

    entry = {
        "timestampUtc": utc_now(),
        "targetKey": target_key,
        "stage": stage,
        "scenario": scenario,
        "invariant": invariant,
        "errorCode": error_code,
        "symbol": symbol,
        "signature": sig,
        "normalized": normalized,
        "reviewRound": review_round,
        "tier": tier,
        "netProdLoc": net_prod_loc,
        "tripped": bool(reasons),
        "reasons": reasons,
    }
    if record:
        ledger_path = ensure_no_symlinks_under(root, LEDGER_REL)
        ledger_path.parent.mkdir(parents=True, exist_ok=True)
        with open(ledger_path, "a", encoding="utf-8") as handle:
            handle.write(json.dumps(entry, sort_keys=True, ensure_ascii=False) + "\n")
            handle.flush()
            os.fsync(handle.fileno())
    return {
        "schema": 1,
        "status": "HALT" if reasons else "CONTINUE",
        "tripped": bool(reasons),
        "reasons": reasons,
        "signature": sig,
        "attemptCount": len(same_target) + 1,
        "entry": entry,
    }


def build_evidence_record(
    root,
    *,
    run_id,
    suite,
    before_fp,
    after_fp,
    git_state,
    steps,
    required_steps,
):
    root = Path(root).resolve()
    source_mutated = before_fp != after_fp
    step_map = {s["id"]: s for s in steps}
    missing = [sid for sid in required_steps if sid not in step_map]
    bad_steps = [
        s["id"]
        for s in steps
        if s["status"] != "PASS" or s.get("requiredSkips", 0) > 0
    ]
    if source_mutated or missing or bad_steps:
        synthetic_verdict = "FAIL"
    elif git_state["dirty"]:
        synthetic_verdict = "PROVISIONAL"
    else:
        synthetic_verdict = "PASS"

    return {
        "schema": 1,
        "runId": run_id,
        "suite": suite,
        "timestampUtc": utc_now(),
        "head": git_state["head"],
        "tree": git_state["tree"],
        "dirty": git_state["dirty"],
        "beforeTreeFingerprint": before_fp,
        "afterTreeFingerprint": after_fp,
        "sourceMutatedDuringRun": source_mutated,
        "policySha256": policy_sha256(root),
        "requiredSteps": list(required_steps),
        "missingSteps": missing,
        "steps": steps,
        "proofLanes": {
            "synthetic": synthetic_verdict,
            "osBoundary": "NOT_RUN",
            "packaged": "PASS" if (suite == "package" and synthetic_verdict == "PASS") else "NOT_RUN",
            "physical": "NOT_RUN",
        },
        "verdict": synthetic_verdict,
        "mergeReady": synthetic_verdict == "PASS",
    }


def write_evidence(root, run_dir, record):
    run_dir = ensure_no_symlinks_under(root, run_dir)
    ev_path = ensure_no_symlinks_under(root, run_dir / "evidence.json")
    digest = atomic_write_json(ev_path, record)
    return ev_path, digest


def verify_evidence_dir(root, run_dir, require_clean=False):
    run_dir = ensure_no_symlinks_under(root, run_dir)
    root = Path(root).resolve()
    ev_path = ensure_no_symlinks_under(root, run_dir / "evidence.json")
    errors = []
    if not ev_path.is_file():
        return {"status": "FAIL", "errors": [f"Missing evidence file: {ev_path}"]}
    rec = json.loads(ev_path.read_text(encoding="utf-8"))
    cur = git_info(root)
    if rec.get("schema") != 1:
        errors.append("Invalid evidence schema")
    if rec.get("head") != cur["head"]:
        errors.append(f"Stale HEAD: evidence={rec.get('head')} current={cur['head']}")
    if rec.get("tree") != cur["tree"]:
        errors.append(f"Stale tree: evidence={rec.get('tree')} current={cur['tree']}")
    if rec.get("policySha256") != policy_sha256(root):
        errors.append("Policy SHA-256 mismatch since evidence was generated")
    if rec.get("sourceMutatedDuringRun") or rec.get("beforeTreeFingerprint") != rec.get("afterTreeFingerprint"):
        errors.append("Source tree mutated unexpectedly during read-only run")
    required_steps = rec.get("requiredSteps")
    steps = rec.get("steps")
    if not isinstance(required_steps, list) or not required_steps:
        errors.append("Evidence requiredSteps must be a non-empty list")
        required_steps = []
    if not isinstance(steps, list) or not steps:
        errors.append("Evidence steps must be a non-empty list")
        steps = []
    seen_step_ids = set()
    for step in steps:
        sid = step.get("id")
        if not sid:
            errors.append("Step missing id")
            continue
        if sid in seen_step_ids:
            errors.append(f"Duplicate step id in evidence: {sid}")
        seen_step_ids.add(sid)
        if step.get("status") != "PASS":
            errors.append(f"Step {sid} did not pass ({step.get('status')}, reason={step.get('reason')})")
        if step.get("exitCode") != 0:
            errors.append(f"Step {sid} reported non-zero exitCode={step.get('exitCode')}")
        if step.get("requiredSkips", 0) > 0:
            errors.append(f"Step {sid} reported requiredSkips={step.get('requiredSkips')}")
        for path_key, sha_key in (("stdoutPath", "stdoutSha256"), ("stderrPath", "stderrSha256")):
            rel = step.get(path_key)
            if not rel:
                errors.append(f"Step {sid} missing {path_key}")
                continue
            artifact = ensure_no_symlinks_under(run_dir, rel)
            if not artifact.is_file():
                errors.append(f"Step {sid} missing artifact {rel}")
                continue
            expected_sha = step.get(sha_key)
            actual_sha = hashlib.sha256(artifact.read_bytes()).hexdigest()
            if expected_sha != actual_sha:
                errors.append(f"Step {sid} {path_key} digest mismatch")
    actual_missing = [sid for sid in required_steps if sid not in seen_step_ids]
    if rec.get("missingSteps") or actual_missing:
        errors.append(f"Missing required steps: {sorted(set(rec.get('missingSteps') or []) | set(actual_missing))}")
    if rec.get("proofLanes", {}).get("physical") == "PASS":
        errors.append("Automated evidence cannot promote physical lane to PASS")
    if require_clean and rec.get("dirty"):
        errors.append("Dirty checkout evidence is PROVISIONAL and cannot pass strict verification")
    expected_verdict = "PROVISIONAL" if rec.get("dirty") else "PASS"
    if rec.get("verdict") != expected_verdict:
        errors.append(f"Evidence verdict is {rec.get('verdict')} (expected {expected_verdict})")
    if rec.get("mergeReady") != (expected_verdict == "PASS"):
        errors.append("Evidence mergeReady flag inconsistent with verdict")
    return {
        "schema": 1,
        "status": "PASS" if not errors else "FAIL",
        "verdict": rec.get("verdict"),
        "head": rec.get("head"),
        "dirty": rec.get("dirty"),
        "proofLanes": rec.get("proofLanes"),
        "errors": errors,
    }
