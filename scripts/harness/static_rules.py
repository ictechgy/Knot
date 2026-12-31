# SPDX-License-Identifier: GPL-3.0-only
"""Extra static verification rules: C# 5 syntax guard, wire error parity, contract ratchet."""
import json
import re
import sys
from pathlib import Path

sys.dont_write_bytecode = True

from . import POLICY_REL_PATH, run_git

CS_INTERP_RE = re.compile(r'(?:\$@|\$@|\@\$|\$)"')
CS_NULL_COND_RE = re.compile(r"\?(?:\.|\[)")
CS_NULL_ASSIGN_RE = re.compile(r"\?\?=")
CS_OUT_VAR_RE = re.compile(r"\bout\s+var\b")
CS_USING_STATIC_RE = re.compile(r"^\s*using\s+static\b", re.M)
CS_NAMEOF_RE = re.compile(r"\bnameof\s*\(")

WIN_ERROR_CODE_RE = re.compile(r'(?:SendError|new\s+ProtocolException)\s*\(\s*"([^"]+)"')
SWIFT_CASE_LITERAL_RE = re.compile(r'"([a-z0-9-]+)"')

# Internal-only sentinel code thrown on stopping sockets; suppressed before SendError.
WINDOWS_INTERNAL_ERROR_CODES = {"closed"}


def _strip_cs_comments_and_strings(src):
    """Return (code_without_strings_or_comments, interpolation_hits) preserving line numbers."""
    out = []
    interp_hits = []
    i = 0
    n = len(src)
    line = 1
    while i < n:
        ch = src[i]
        nxt = src[i + 1] if i + 1 < n else ""
        nxt2 = src[i + 2] if i + 2 < n else ""
        # Line comment
        if ch == "/" and nxt == "/":
            i += 2
            while i < n and src[i] != "\n":
                i += 1
            continue
        # Block comment
        if ch == "/" and nxt == "*":
            i += 2
            while i + 1 < n and not (src[i] == "*" and src[i + 1] == "/"):
                if src[i] == "\n":
                    out.append("\n")
                    line += 1
                i += 1
            i += 2
            continue
        # C# 6+ interpolated verbatim string: $@"..." or @$"..."
        if ((ch == "$" and nxt == "@") or (ch == "@" and nxt == "$")) and nxt2 == '"':
            interp_hits.append(line)
            i += 3
            while i < n:
                if src[i] == '"':
                    if i + 1 < n and src[i + 1] == '"':
                        i += 2
                        continue
                    i += 1
                    break
                if src[i] == "\n":
                    out.append("\n")
                    line += 1
                i += 1
            out.append(" ")
            continue
        # C# 6+ interpolated string: $"..."
        if ch == "$" and nxt == '"':
            interp_hits.append(line)
            i += 2
            while i < n:
                if src[i] == "\\" and i + 1 < n:
                    i += 2
                    continue
                if src[i] == '"':
                    i += 1
                    break
                if src[i] == "\n":
                    out.append("\n")
                    line += 1
                i += 1
            out.append(" ")
            continue
        # Verbatim string: @"..."
        if ch == "@" and nxt == '"':
            i += 2
            while i < n:
                if src[i] == '"':
                    if i + 1 < n and src[i + 1] == '"':
                        i += 2
                        continue
                    i += 1
                    break
                if src[i] == "\n":
                    out.append("\n")
                    line += 1
                i += 1
            out.append(" ")
            continue
        # Regular string literal
        if ch == '"':
            i += 1
            while i < n:
                if src[i] == "\\" and i + 1 < n:
                    i += 2
                    continue
                if src[i] == '"':
                    i += 1
                    break
                if src[i] == "\n":
                    out.append("\n")
                    line += 1
                i += 1
            out.append(" ")
            continue
        # Char literal
        if ch == "'":
            i += 1
            while i < n:
                if src[i] == "\\" and i + 1 < n:
                    i += 2
                    continue
                if src[i] == "'":
                    i += 1
                    break
                if src[i] == "\n":
                    out.append("\n")
                    line += 1
                i += 1
            out.append(" ")
            continue
        if ch == "\n":
            line += 1
        out.append(ch)
        i += 1
    return "".join(out), interp_hits


def check_csharp5_syntax(root, cs_files):
    """Detect C# 6+ syntax constructs rejected by .NET Framework 4.8 /langversion:5."""
    errors = []
    patterns = [
        (CS_NULL_COND_RE, "null-conditional operator (?./?[)"),
        (CS_NULL_ASSIGN_RE, "null-coalescing assignment (??=)"),
        (CS_OUT_VAR_RE, "inline 'out var' declaration"),
        (CS_USING_STATIC_RE, "'using static' directive"),
        (CS_NAMEOF_RE, "'nameof(...)' operator"),
    ]
    for p in cs_files:
        rel = p.relative_to(root).as_posix()
        src = p.read_text(encoding="utf-8")
        cleaned, interp_lines = _strip_cs_comments_and_strings(src)
        for lineno in interp_lines:
            errors.append(f"{rel}:{lineno}: C# 6+ interpolated string ($...) is forbidden under /langversion:5")
        for lineno, line_txt in enumerate(cleaned.splitlines(), 1):
            for pat, desc in patterns:
                if pat.search(line_txt):
                    errors.append(f"{rel}:{lineno}: C# 6+ {desc} is forbidden under /langversion:5")
    return errors


def _extract_swift_host_error_cases(swift_src):
    marker = "static func issue(forHostErrorCode"
    start = swift_src.find(marker)
    if start < 0:
        return None
    end = swift_src.find("\n    static func ", start + len(marker))
    body = swift_src[start:] if end < 0 else swift_src[start:end]
    handled = set()
    for line in body.splitlines():
        stripped = line.strip()
        if stripped.startswith("case "):
            handled.update(SWIFT_CASE_LITERAL_RE.findall(stripped))
    return handled


def check_wire_error_parity(root):
    """Verify every Windows wire error code is explicitly classified in Mac RecoveryStateMachine."""
    errors = []
    win_dir = root / "native-engine/windows"
    mac_file = root / "native-engine/macos/Sources/KnotNativePreview/RecoveryStateMachine.swift"
    if not (win_dir.is_dir() and mac_file.is_file()):
        return errors
    win_codes = {}
    for p in sorted(win_dir.glob("*.cs")):
        txt = p.read_text(encoding="utf-8")
        for match in WIN_ERROR_CODE_RE.finditer(txt):
            code = match.group(1)
            if code in WINDOWS_INTERNAL_ERROR_CODES:
                continue
            win_codes.setdefault(code, set()).add(p.name)
    mac_cases = _extract_swift_host_error_cases(mac_file.read_text(encoding="utf-8"))
    if mac_cases is None:
        return [f"{mac_file.relative_to(root).as_posix()}: issue(forHostErrorCode:) not found"]
    for code, files in sorted(win_codes.items()):
        if code not in mac_cases:
            errors.append(
                f"wire-error-parity: Windows error code '{code}' ({', '.join(sorted(files))}) "
                f"is not explicitly mapped in RecoveryStateMachine.issue(forHostErrorCode:)"
            )
    return errors


def check_anti_weakening(root, current_policy, base=None):
    if not base:
        return [], "skipped (no --base)"
    res = run_git(root, ["show", f"{base}:{POLICY_REL_PATH}"], check=False)
    if res.returncode != 0:
        return [], f"bootstrap ({POLICY_REL_PATH} absent at {base})"
    base_policy = json.loads(res.stdout)
    errors = []
    for k, old_cap in base_policy.get("lineCaps", {}).items():
        new_cap = current_policy.get("lineCaps", {}).get(k)
        if new_cap is None or new_cap > old_cap:
            errors.append(f"anti-weakening: lineCaps.{k} weakened ({old_cap} -> {new_cap})")
    for rel, old_n in base_policy.get("grandfatheredLineCeilings", {}).items():
        new_n = current_policy.get("grandfatheredLineCeilings", {}).get(rel)
        if new_n is not None and new_n > old_n:
            errors.append(f"anti-weakening: ceiling raised for {rel} ({old_n} -> {new_n})")
    new_gf = set(current_policy.get("grandfatheredLineCeilings", {})) - set(base_policy.get("grandfatheredLineCeilings", {}))
    if new_gf:
        errors.append(f"anti-weakening: newly grandfathered files forbidden: {sorted(new_gf)}")
    old_excl = set(base_policy.get("excludedPrefixes", []))
    new_excl = set(current_policy.get("excludedPrefixes", []))
    if new_excl - old_excl:
        errors.append(f"anti-weakening: excludedPrefixes expanded by {sorted(new_excl - old_excl)}")
    for key in ("macosPreviewUiAllowlist", "windowsUiAllowlist", "windowsOsShellAdapterAllowlist"):
        old_s = set(base_policy.get("boundaries", {}).get(key, []))
        new_s = set(current_policy.get("boundaries", {}).get(key, []))
        if new_s - old_s:
            errors.append(f"anti-weakening: {key} expanded by {sorted(new_s - old_s)}")
    for key in ("macosCoreForbiddenImports", "macosNonUiForbiddenImports", "windowsCoreForbiddenRefs"):
        old_f = set(base_policy.get("boundaries", {}).get(key, []))
        new_f = set(current_policy.get("boundaries", {}).get(key, []))
        if old_f - new_f:
            errors.append(f"anti-weakening: {key} weakened (removed {sorted(old_f - new_f)})")
    old_hooks = base_policy.get("syntheticHookCeilings", {})
    cur_hooks = current_policy.get("syntheticHookCeilings", {})
    for rel, old_c in old_hooks.items():
        new_c = cur_hooks.get(rel, 0)
        if new_c > old_c:
            errors.append(f"anti-weakening: syntheticHookCeilings[{rel}] raised ({old_c} -> {new_c})")
    new_hook_files = set(cur_hooks) - set(old_hooks)
    if new_hook_files:
        errors.append(f"anti-weakening: newly added syntheticHookCeilings forbidden: {sorted(new_hook_files)}")
    for k, old_v in base_policy.get("loopBreak", {}).items():
        new_v = current_policy.get("loopBreak", {}).get(k)
        if new_v is None or new_v > old_v:
            errors.append(f"anti-weakening: loopBreak.{k} weakened ({old_v} -> {new_v})")
    errors.extend(check_contracts_anti_weakening(root, current_policy["contractsFile"], base))
    return errors, f"compared against {base}"


def check_contracts_anti_weakening(root, contracts_rel, base):
    """Prevent silent deletion of invariant IDs from invariants.json compared to base."""
    res = run_git(root, ["show", f"{base}:{contracts_rel}"], check=False)
    if res.returncode != 0:
        return []
    base_data = json.loads(res.stdout)
    cur_data = json.loads((root / contracts_rel).read_text(encoding="utf-8"))
    old_ids = {inv["id"] for inv in base_data.get("invariants", [])}
    new_ids = {inv["id"] for inv in cur_data.get("invariants", [])}
    removed = sorted(old_ids - new_ids)
    if removed:
        return [f"anti-weakening: invariant IDs deleted from {contracts_rel}: {removed}"]
    return []
