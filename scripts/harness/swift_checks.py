# SPDX-License-Identifier: GPL-3.0-only
"""Swift 6 typecheck of every macOS target in dependency order, then of the tests."""
import os
import platform
import shutil
import subprocess
import sys
import tempfile

sys.dont_write_bytecode = True

# Each module is built with only the earlier ones in reach, so an import that points
# the wrong way, such as the host using the viewer, fails here as it does in SwiftPM.
MODULES = (
    ("swift-typecheck-core", "KnotNativeCore"),
    ("swift-typecheck-apple", "KnotNativeApple"),
    ("swift-typecheck-host", "KnotNativeHost"),
    ("swift-typecheck-preview", "KnotNativePreview"),
)


def run_swift_typecheck(root, run_dir, run_step):
    """Return the harness steps, stopping at the first target that does not compile."""
    if platform.system() != "Darwin" or not shutil.which("/usr/bin/swiftc"):
        return []
    sources = root / "native-engine/macos/Sources"
    test_dir = root / "native-engine/macos/Tests/KnotNativeCoreTests"
    ck_dir = sources / "CKnotPairing"
    pi_dir = root / "native-engine/pairing/include"
    if not all(path.is_dir() for path in (sources / "KnotNativeCore", sources / "KnotNativePreview", ck_dir, pi_dir)):
        return []
    steps = []
    with tempfile.TemporaryDirectory(prefix="knot-swift-tc-") as tmp:
        common = ["-I", tmp, "-I", str(ck_dir), "-Xcc", f"-I{pi_dir}"]
        for step_id, module in MODULES:
            # Without input files swiftc fails, so a moved or emptied target cannot pass unnoticed.
            files = [str(path) for path in sorted((sources / module).glob("*.swift"))]
            step = run_step(
                root, run_dir, step_id,
                ["/usr/bin/swiftc", "-swift-version", "6", "-enable-testing", "-parse-as-library",
                 "-emit-module", "-module-name", module, *common, *files, "-o", f"{tmp}/{module}.swiftmodule"],
                timeout_sec=120,
            )
            steps.append(step)
            if step["status"] != "PASS":
                return steps
        test_files = [str(path) for path in sorted(test_dir.glob("*.swift"))] if test_dir.is_dir() else []
        if not test_files:
            return steps
        plat = subprocess.check_output(["xcrun", "--show-sdk-platform-path"], text=True).strip()
        dev = subprocess.check_output(["xcode-select", "-p"], text=True).strip()
        testing_lib = f"{dev}/Toolchains/XcodeDefault.xctoolchain/usr/lib/swift/macosx/testing"
        plugin_dir = f"{dev}/Toolchains/XcodeDefault.xctoolchain/usr/lib/swift/host/plugins/testing"
        argv = [
            "/usr/bin/swiftc", "-swift-version", "6", "-typecheck", "-parse-as-library", *common,
            "-F", f"{plat}/Developer/Library/Frameworks", "-I", f"{plat}/Developer/usr/lib",
            "-F", testing_lib, "-I", testing_lib,
        ]
        if os.path.isdir(plugin_dir):
            argv.extend(["-plugin-path", plugin_dir])
        steps.append(run_step(root, run_dir, "swift-typecheck-tests", [*argv, *test_files], timeout_sec=180))
    return steps
