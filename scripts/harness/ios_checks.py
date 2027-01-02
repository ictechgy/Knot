# SPDX-License-Identifier: GPL-3.0-only
"""Swift 6 typecheck of the shared core and every iOS source against the iOS simulator SDK."""
import platform
import sys
import tempfile
from pathlib import Path

sys.dont_write_bytecode = True

IOS_TARGET = "arm64-apple-ios18.0-simulator"


def run_ios_typecheck(root, run_dir, run_step):
    """Return the harness steps. On a Mac a missing SDK or source is a failed step, never a skip."""
    if platform.system() != "Darwin":
        print("ios-typecheck: skipped, the iOS SDK exists only on macOS", flush=True)
        return []
    mac_sources = root / "native-engine/macos/Sources"
    sdk_step = run_step(root, run_dir, "ios-typecheck-sdk",
                        ["/usr/bin/xcrun", "--sdk", "iphonesimulator", "--show-sdk-path"], timeout_sec=60)
    if sdk_step["status"] != "PASS":
        return [sdk_step]
    sdk = (run_dir / "steps/ios-typecheck-sdk/stdout.log").read_text(encoding="utf-8").strip()
    swiftc = [
        "/usr/bin/xcrun", "--sdk", "iphonesimulator", "swiftc", "-sdk", sdk, "-target", IOS_TARGET,
        "-swift-version", "6", "-parse-as-library",
        "-I", str(mac_sources / "CKnotPairing"), "-Xcc", f"-I{root / 'native-engine/pairing/include'}",
    ]
    # Without input files swiftc fails, so a moved or emptied folder cannot pass unnoticed.
    core = [str(path) for path in sorted((mac_sources / "KnotNativeCore").glob("*.swift"))]
    app = [str(path) for path in sorted((root / "native-engine/ios/Sources/KnotNativeIOS").glob("*.swift"))]
    with tempfile.TemporaryDirectory(prefix="knot-ios-tc-") as tmp:
        core_step = run_step(
            root, run_dir, "ios-typecheck-core",
            [*swiftc, "-emit-module", "-module-name", "KnotNativeCore",
             "-emit-module-path", str(Path(tmp) / "KnotNativeCore.swiftmodule"), *core], timeout_sec=180)
        if core_step["status"] != "PASS":
            return [sdk_step, core_step]
        app_step = run_step(
            root, run_dir, "ios-typecheck-app",
            [*swiftc, "-typecheck", "-module-name", "KnotNativeIOS", "-I", tmp, *app], timeout_sec=180)
    return [sdk_step, core_step, app_step]
