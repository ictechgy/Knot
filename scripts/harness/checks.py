# SPDX-License-Identifier: GPL-3.0-only
"""Deterministic Hard Gates: encoding, syntax, 3-ring boundaries, ratchets, contracts, anti-weakening."""
import ast
import json
import platform
import re
import shutil
import subprocess
import sys
from pathlib import Path

sys.dont_write_bytecode = True

from . import load_policy, run_git
from .static_rules import (
    check_anti_weakening,
    check_csharp5_syntax,
    check_wire_error_parity,
)

TEXT_SUFFIXES = {".swift", ".cs", ".cpp", ".h", ".py", ".yml", ".yaml", ".json", ".md", ".kt", ".kts", ".xml"}
CODE_SUFFIXES = {".swift", ".cs", ".cpp", ".h", ".py", ".kt"}
SYNTHETIC_HOOK_RE = re.compile(
    r"\b(synthetic[A-Za-z0-9_]*|fixtureMode|Fixture[A-Za-z0-9_]*|simulated[A-Za-z0-9_]*)\b"
)
# Access-level imports such as `public import AppKit` count too.
SWIFT_IMPORT_RE = re.compile(r"^\s*(?:@\w+(?:\([^)\n]*\))?\s+)*(?:(?:public|package|internal|fileprivate|private)\s+)?import\s+(?:typealias|struct|class|enum|protocol|let|var|func)?\s*([A-Za-z0-9_]+)", re.M)
# macOS targets next to the Preview root that never show UI, so they have no allowlist.
NON_UI_TARGETS = ("KnotNativeApple", "KnotNativeHost")
# The Android module that stays plain JVM. Qualified uses without an import count too.
ANDROID_CORE_ROOT = "native-engine/android/core"
ANDROID_REF_RE = re.compile(r"(?<![\w.])androidx?\.\w+")
FENCED_JSON_RE = re.compile(r"```json\s*\n(.*?)\n```", re.S)


def _is_excluded(rel, policy):
    return any(rel.startswith(p) for p in policy["excludedPrefixes"]) or "/__pycache__/" in f"/{rel}/"


def _first_party_files(root, policy, suffixes):
    roots = ["native-engine", "scripts", "docs/specs", ".agents/skills/verify-knot-native", ".github/workflows"]
    extra = ["AGENTS.md", "docs/HARNESS.md"]
    found = []
    for name in extra:
        p = root / name
        if p.is_file() and p.suffix in suffixes:
            found.append(p)
    for base in roots:
        b = root / base
        if not b.exists():
            continue
        for p in sorted(b.rglob("*")):
            if not p.is_file() or p.is_symlink() or p.suffix not in suffixes:
                continue
            rel = p.relative_to(root).as_posix()
            if not _is_excluded(rel, policy):
                found.append(p)
    return sorted(set(found))


def check_encoding(root, policy):
    errors = []
    for p in _first_party_files(root, policy, TEXT_SUFFIXES):
        rel = p.relative_to(root).as_posix()
        raw = p.read_bytes()
        if raw.startswith(b"\xef\xbb\xbf"):
            errors.append(f"{rel}: UTF-8 BOM is forbidden")
        if b"\x00" in raw:
            errors.append(f"{rel}: NUL byte is forbidden")
        if b"\r" in raw:
            errors.append(f"{rel}: CR/CRLF line ending is forbidden (use LF)")
        try:
            raw.decode("utf-8")
        except UnicodeDecodeError as exc:
            errors.append(f"{rel}: invalid UTF-8 ({exc})")
    return errors


def check_diff(root, base=None):
    errors = []
    res = run_git(root, ["diff", "--check"], check=False)
    if res.returncode != 0:
        errors.append("git diff --check failed:\n" + (res.stdout + res.stderr).strip()[:600])
    if base:
        res2 = run_git(root, ["diff", "--check", f"{base}..HEAD"], check=False)
        if res2.returncode != 0:
            errors.append(f"git diff --check {base}..HEAD failed:\n" + (res2.stdout + res2.stderr).strip()[:600])
    return errors


def check_syntax(root, policy):
    errors = []
    py_files = [p for p in _first_party_files(root, policy, {".py"})]
    for p in py_files:
        rel = p.relative_to(root).as_posix()
        try:
            src = p.read_text(encoding="utf-8")
            ast.parse(src, filename=rel)
            compile(src, rel, "exec")
        except SyntaxError as exc:
            errors.append(f"{rel}:{exc.lineno}: Python syntax error: {exc.msg}")
    json_files = [p for p in _first_party_files(root, policy, {".json"})]
    for p in json_files:
        rel = p.relative_to(root).as_posix()
        try:
            json.loads(p.read_text(encoding="utf-8"))
        except json.JSONDecodeError as exc:
            errors.append(f"{rel}:{exc.lineno}: invalid JSON: {exc.msg}")
    cs_files = [
        p for p in _first_party_files(root, policy, {".cs"})
        if p.relative_to(root).as_posix().startswith("native-engine/")
    ]
    errors.extend(check_csharp5_syntax(root, cs_files))
    if platform.system() == "Darwin" and shutil.which("/usr/bin/swiftc"):
        swift_files = [p for p in _first_party_files(root, policy, {".swift"}) if p.relative_to(root).as_posix().startswith("native-engine/macos/Sources/")]
        if swift_files:
            res = subprocess.run(
                ["/usr/bin/swiftc", "-frontend", "-parse", "-swift-version", "6", *[str(p) for p in swift_files]],
                capture_output=True,
                text=True,
            )
            if res.returncode != 0:
                errors.append("swiftc -frontend -parse failed:\n" + (res.stderr or res.stdout).strip()[:800])
    return errors


def check_boundaries(root, policy):
    errors = []
    b = policy["boundaries"]
    # 1. macOS KnotNativeCore ring
    core_dir = root / b["macosCoreRoot"]
    core_forbidden = set(b["macosCoreForbiddenImports"])
    if core_dir.exists():
        for p in sorted(core_dir.rglob("*.swift")):
            rel = p.relative_to(root).as_posix()
            for mod in SWIFT_IMPORT_RE.findall(p.read_text(encoding="utf-8")):
                if mod in core_forbidden:
                    errors.append(f"{rel}: forbidden import '{mod}' in KnotNativeCore (keep Core pure)")
    # 2. macOS KnotNativePreview non-UI ring
    prev_dir = root / b["macosPreviewRoot"]
    ui_allow = set(b["macosPreviewUiAllowlist"])
    non_ui_forbidden = set(b["macosNonUiForbiddenImports"])
    if prev_dir.exists():
        for p in sorted(prev_dir.rglob("*.swift")):
            if p.name in ui_allow:
                continue
            rel = p.relative_to(root).as_posix()
            for mod in SWIFT_IMPORT_RE.findall(p.read_text(encoding="utf-8")):
                if mod in non_ui_forbidden:
                    errors.append(f"{rel}: forbidden UI import '{mod}' in non-UI Preview file")
    for target in NON_UI_TARGETS:
        for p in sorted((prev_dir.parent / target).rglob("*.swift")):
            rel = p.relative_to(root).as_posix()
            for mod in SWIFT_IMPORT_RE.findall(p.read_text(encoding="utf-8")):
                if mod in non_ui_forbidden:
                    errors.append(f"{rel}: forbidden UI import '{mod}' in {target}")
    # 3. Windows C# 3-ring isolation (core_host vs frozen os_shell_adapters vs ui)
    win_dir = root / b["windowsRoot"]
    win_allowed = set(b["windowsUiAllowlist"]) | set(b["windowsOsShellAdapterAllowlist"])
    win_forbidden = b["windowsCoreForbiddenRefs"]
    if win_dir.exists():
        for p in sorted(win_dir.glob("*.cs")):
            if p.name in win_allowed:
                continue
            rel = p.relative_to(root).as_posix()
            txt = p.read_text(encoding="utf-8")
            for ref in win_forbidden:
                if ref in txt:
                    errors.append(f"{rel}: forbidden WinForms/Drawing ref '{ref}' in core Windows file")
    # 4. Android :core ring (pure Kotlin/JVM; Android types stay in :pairing-jni, :media and :app)
    for p in sorted((root / ANDROID_CORE_ROOT).rglob("*.kt")):
        rel = p.relative_to(root).as_posix()
        for ref in sorted(set(ANDROID_REF_RE.findall(p.read_text(encoding="utf-8")))):
            errors.append(f"{rel}: forbidden Android ref '{ref}' in pure Kotlin :core")
    return errors


def check_ratchets(root, policy):
    errors = []
    ratchet_hints = []
    caps = policy["lineCaps"]
    ceilings = policy["grandfatheredLineCeilings"]
    for p in _first_party_files(root, policy, CODE_SUFFIXES):
        rel = p.relative_to(root).as_posix()
        if not (rel.startswith("native-engine/") or rel.startswith("scripts/")):
            continue
        n = len(p.read_bytes().splitlines())
        is_harness = rel.startswith("scripts/harness/")
        is_test = ("/Tests/" in rel or "/tests/" in rel or "/src/test/" in rel or "_test." in rel or p.name.startswith("test_") or "/VisualFixtures/" in rel)
        cap = caps["harnessPython"] if is_harness else (caps["test"] if is_test else caps["production"])
        if rel in ceilings:
            if n > ceilings[rel]:
                errors.append(f"{rel}: {n} lines exceeds grandfathered ceiling {ceilings[rel]} (no net growth)")
            elif n < ceilings[rel]:
                ratchet_hints.append(f"{rel}: shrunk {ceilings[rel]} -> {n} (lower ceiling in policy.json)")
        elif n > cap:
            errors.append(f"{rel}: {n} lines exceeds cap {cap} (split into smaller modules)")
    # Synthetic / fixture hook ratchet in production Swift/C#
    hook_ceilings = policy["syntheticHookCeilings"]
    for p in _first_party_files(root, policy, {".swift", ".cs"}):
        rel = p.relative_to(root).as_posix()
        if not (rel.startswith("native-engine/macos/Sources/") or rel.startswith("native-engine/windows/")):
            continue
        if "/Tests/" in rel or "/tests/" in rel or "/VisualFixtures/" in rel:
            continue
        count = len(SYNTHETIC_HOOK_RE.findall(p.read_text(encoding="utf-8")))
        allowed = hook_ceilings.get(rel, 0)
        if count > allowed:
            errors.append(f"{rel}: synthetic/fixture hooks={count} exceeds ratchet ceiling {allowed}")
    return errors, ratchet_hints


def check_contracts(root, policy):
    errors = []
    cpath = root / policy["contractsFile"]
    data = json.loads(cpath.read_text(encoding="utf-8"))
    seen_ids = set()
    for inv in data.get("invariants", []):
        inv_id = inv["id"]
        if inv_id in seen_ids:
            errors.append(f"contracts: duplicate invariant ID '{inv_id}'")
        seen_ids.add(inv_id)
        platforms = inv.get("platforms", [])
        bindings = inv.get("bindings", {})
        test_refs = inv.get("testRefs", [])
        if not platforms:
            errors.append(f"{inv_id}: platforms list must be non-empty")
        if not bindings:
            errors.append(f"{inv_id}: bindings map must be non-empty")
        if set(platforms) != set(bindings.keys()):
            errors.append(
                f"{inv_id}: platforms {sorted(platforms)} do not match bindings {sorted(bindings.keys())}"
            )
        if not test_refs:
            errors.append(f"{inv_id}: testRefs list must be non-empty")
        for plat, binding in bindings.items():
            fpath = root / binding["file"]
            if not fpath.is_file():
                errors.append(f"{inv_id} ({plat}): missing bound file {binding['file']}")
                continue
            m = re.search(binding["pattern"], fpath.read_text(encoding="utf-8"))
            if not m:
                errors.append(f"{inv_id} ({plat}): declaration not found in {binding['file']}")
                continue
            raw_val = m.group(1)
            if inv["kind"] == "int":
                actual = int(raw_val.replace("_", ""))
            elif inv["kind"] == "int_list":
                actual = [int(x.strip().replace("_", "")) for x in raw_val.split(",") if x.strip()]
            else:
                actual = raw_val
            if actual != inv["value"]:
                errors.append(f"{inv_id} ({plat}): expected {inv['value']} but found {actual} in {binding['file']}")
        for tref in test_refs:
            if not (root / tref).is_file():
                errors.append(f"{inv_id}: missing testRef {tref}")
    errors.extend(check_wire_error_parity(root))
    # Verify spec cards under docs/specs/*.md (excluding _template.md)
    sdir = root / policy["requiredSpecsDir"]
    required_keys = {"id", "tier", "owner", "scope", "invariants", "negativeCases", "requiredScenarios", "physicalAcceptance", "nonGoals"}
    spec_ids = set()
    for sp in sorted(sdir.glob("*.md")):
        if sp.name.startswith("_"):
            continue
        rel = sp.relative_to(root).as_posix()
        n = len(sp.read_bytes().splitlines())
        if n > 80:
            errors.append(f"{rel}: spec card {n} lines exceeds 80-line cap")
        m = FENCED_JSON_RE.search(sp.read_text(encoding="utf-8"))
        if not m:
            errors.append(f"{rel}: missing fenced ```json metadata block")
            continue
        card = json.loads(m.group(1))
        missing = sorted(required_keys - set(card.keys()))
        if missing:
            errors.append(f"{rel}: missing spec card keys {missing}")
        if card.get("id") in spec_ids:
            errors.append(f"{rel}: duplicate spec card ID {card.get('id')}")
        spec_ids.add(card.get("id"))
        scope_entries = card.get("scope", [])
        if not scope_entries:
            errors.append(f"{rel}: spec card scope must be non-empty")
        for s_entry in scope_entries:
            if not (root / s_entry).exists():
                errors.append(f"{rel}: missing scope path '{s_entry}'")
        for iid in card.get("invariants", []):
            if iid not in seen_ids:
                errors.append(f"{rel}: unknown invariant ID '{iid}' not in {policy['contractsFile']}")
    return errors


def run_checks(root, only=None, base=None):
    root = Path(root).resolve()
    policy = load_policy(root)
    all_checks = ["encoding", "diff", "syntax", "boundaries", "ratchet", "contracts", "anti-weakening"]
    if only is not None:
        if not only:
            raise ValueError("Empty --only check selector is invalid")
        unknown = sorted(set(only) - set(all_checks))
        if unknown:
            raise ValueError(f"Unknown check(s) in --only: {unknown}; valid: {all_checks}")
        selected = [c for c in all_checks if c in only]
    else:
        selected = list(all_checks)
    results = {}
    ratchet_hints = []
    anti_weakening_note = ""
    for name in selected:
        if name == "encoding":
            errs = check_encoding(root, policy)
        elif name == "diff":
            errs = check_diff(root, base=base)
        elif name == "syntax":
            errs = check_syntax(root, policy)
        elif name == "boundaries":
            errs = check_boundaries(root, policy)
        elif name == "ratchet":
            errs, ratchet_hints = check_ratchets(root, policy)
        elif name == "contracts":
            errs = check_contracts(root, policy)
        elif name == "anti-weakening":
            errs, anti_weakening_note = check_anti_weakening(root, policy, base=base)
        else:
            errs = [f"Unknown check: {name}"]
        results[name] = {"status": "PASS" if not errs else "FAIL", "errors": errs}
    failed = [k for k, v in results.items() if v["status"] != "PASS"]
    return {
        "schema": 1,
        "status": "PASS" if not failed else "FAIL",
        "selected": selected,
        "failedChecks": failed,
        "results": results,
        "ratchetHints": ratchet_hints,
        "antiWeakeningNote": anti_weakening_note,
    }
