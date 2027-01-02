# SPDX-License-Identifier: GPL-3.0-only
"""Run the iOS viewer against the Mac host over loopback and keep a checked record of it."""
from pathlib import Path
import json
import re
import sys
import tempfile

sys.dont_write_bytecode = True

TESTS = "native-engine/ios/Tests/KnotNativeIOSTests"
RECORD = "native-ios-loopback-checks.json"


def declared_tests(text):
    names = re.findall(r"^\s*@Test(?:\([^\n]*\))?\s+func (\w+)\(", text, re.M)
    if not names or len(names) != len(set(names)) or len(names) != len(re.findall(r"@Test\b", text)):
        raise ValueError("iOS loopback tests could not be counted")
    if re.search(r"\.(?:disabled|enabled)\(|withKnownIssue", text):
        raise ValueError("iOS loopback tests cannot be switched off")
    return names


def validate_loopback_output(names, output):
    """A green exit is not enough: each declared test must have run and passed."""
    text = output.decode("utf-8", errors="replace")
    passed = set(re.findall(r"Test (\w+)\(\) passed after", text))
    total = re.findall(r"Test run with (\d+) tests? in \d+ suites? passed", text)
    missing = sorted(set(names) - passed)
    if missing:
        raise ValueError("iOS loopback tests did not pass: " + ", ".join(missing))
    if total != [str(len(names))] or re.search(r"Test (?:run|\w+\(\)).*(?:skipped|failed)", text):
        raise ValueError("iOS loopback test run is incomplete")


def run_ios_loopback(builder, root, environment, digest_fn):
    """SwiftPM scratch stays outside the checkout: no .build and nothing in the products."""
    engine = root / "native-engine"
    names = declared_tests("\n".join(path.read_text(encoding="utf-8")
                                     for path in sorted((root / TESTS).glob("*.swift"))))
    inputs = [builder.input(path) for path in [
        engine / "Package.swift", engine / "pairing/include/knot_pairing.h",
        engine / "macos/Sources/CKnotPairing/module.modulemap", engine / "macos/Sources/CKnotPairing/shim.h",
        *sorted((engine / "macos/Sources").rglob("*.swift")),
        *sorted((engine / "ios").rglob("*.swift")),
    ]]
    with tempfile.TemporaryDirectory(prefix="knot-ios-loopback-") as scratch:
        output = builder.run("native-ios-loopback-checks", [
            "/usr/bin/swift", "test", "--package-path", engine, "--scratch-path", scratch, "--disable-index-store",
        ], timeout=600, env=environment, command_inputs=inputs)
    validate_loopback_output(names, output)
    record = builder.output / RECORD
    record.write_text(json.dumps({
        "schema": 1, "status": "passed", "tests": names,
        "sourceManifest": {path.relative_to(root).as_posix(): digest_fn(path) for path in inputs},
        "libraries": {name: digest_fn(builder.output / name) for name in ["libKnotNativePairing.a", "libcrypto.a"]},
        "scope": "iOS viewer code and Mac host in one macOS process over loopback, with made-up screen, "
                 "input and Keychain; no iPhone, iPad, screen capture or real Keychain",
    }, indent=2) + "\n", encoding="utf-8")
    return record
