#!/usr/bin/env python3
"""Render the actual native preview UI from fresh, inert, offscreen state only."""
from pathlib import Path
import argparse
import hashlib
import json
import os
import plistlib
import re
import shutil
import struct
import subprocess
import tempfile
import uuid

ROOT = Path(__file__).resolve().parent.parent
# Authored fixture identity, never inferred from an installed app or preferences.
SYNTHETIC_BUILD_VERSION = "0.1.0-native.19"


def digest(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--output", type=Path, required=True)
    parser.add_argument("--build-version", default=SYNTHETIC_BUILD_VERSION,
                        help="Authored version from this source build, never an installed app")
    args = parser.parse_args()
    if not re.fullmatch(r"0\.1\.0-native\.[1-9][0-9]{0,4}", args.build_version) or int(args.build_version.rsplit(".", 1)[1]) > 65535:
        raise SystemExit("Invalid authored fixture build")
    output = args.output.resolve()
    output.mkdir(parents=True, exist_ok=True)
    marker = output / ".native-visual-owned.json"
    ownership = {"owner": "KnotNativeVisualFixture", "schema": 1}
    if marker.exists():
        if json.loads(marker.read_text()) != ownership:
            raise SystemExit("Visual output ownership differs")
    elif any(output.iterdir()):
        raise SystemExit("Refusing a nonempty visual output without this fixture's ownership marker")
    else:
        marker.write_text(json.dumps(ownership) + "\n")
    report_path = output / "visual-checks.json"
    report_path.unlink(missing_ok=True)
    sources = sorted((ROOT / "native-engine/macos/Sources").rglob("*.swift"))
    fixture = ROOT / "native-engine/macos/VisualFixtures/NativeVisualFixture.swift"
    asset = ROOT / "Assets/Brand/AppIcon.icns"
    module = ROOT / "native-engine/macos/Sources/CKnotPairing"
    crypto = ROOT / "native-engine/pairing"
    crypto_inputs = [module / "module.modulemap", module / "shim.h", crypto / "include/knot_pairing.h",
                     crypto / "knot_pairing.cpp", crypto / "CMakeLists.txt", crypto / "PROVENANCE.json"]
    library_directory = Path(os.environ.get("KNOT_NATIVE_PAIRING_LIBDIR",
        str(ROOT / "build/native-engine/macos/pairing/lib"))).resolve()
    if not any(library_directory.is_relative_to(parent) for parent in [ROOT / "build", ROOT / ".omx"]):
        raise SystemExit("Pairing libraries must be in this checkout's owned build/evidence directories")
    libraries = [library_directory / name for name in ["libKnotNativePairing.a", "libcrypto.a"]]
    if any(not p.is_file() or p.is_symlink() for p in libraries):
        raise SystemExit("Build the owned native pairing static libraries before rendering")
    library_manifest = {p.name: digest(p) for p in libraries}
    inputs = [*sources, ROOT / "native-engine/macos/Package.swift", fixture, asset, *crypto_inputs, Path(__file__).resolve()]
    source_manifest = {p.relative_to(ROOT).as_posix(): digest(p) for p in inputs}
    records = []

    def run(label, argv, timeout=240, expected_exit=0):
        result = subprocess.run(list(map(str, argv)), cwd=ROOT, capture_output=True, timeout=timeout)
        (output / (label + ".stdout")).write_bytes(result.stdout)
        (output / (label + ".stderr")).write_bytes(result.stderr)
        records.append({"label": label, "argv": list(map(str, argv)), "cwd": str(ROOT),
                        "exitCode": result.returncode, "expectedExitCode": expected_exit,
                        "stdoutSHA256": hashlib.sha256(result.stdout).hexdigest(),
                        "stderrSHA256": hashlib.sha256(result.stderr).hexdigest()})
        (output / "invocations.json").write_text(json.dumps(records, indent=2) + "\n")
        if result.returncode != expected_exit:
            raise SystemExit("Unexpected fixture exit for " + label + ": " + result.stderr.decode(errors="replace"))
        print(label + ": passed", flush=True)
        return result.stdout

    sdk = subprocess.check_output(["/usr/bin/xcrun", "--sdk", "macosx", "--show-sdk-path"], text=True).strip()
    with tempfile.TemporaryDirectory(prefix="knot-native-visual-") as temporary:
        fresh = Path(temporary)
        common = ["-swift-version", "6", "-target", "arm64-apple-macosx26.0", "-sdk", sdk, "-I", module,
                  "-O", "-module-cache-path", fresh / "module-cache"]
        modules = []
        # In dependency order, as in Package.swift.
        for name in ["KnotNativeCore", "KnotNativeApple", "KnotNativeHost"]:
            library = fresh / ("lib" + name + ".a")
            run("compile-visual-" + name.removeprefix("KnotNative").lower(), ["/usr/bin/swiftc", "-parse-as-library",
                "-emit-library", "-static", "-emit-module", "-module-name", name, *common, "-I", fresh,
                *sorted((ROOT / "native-engine/macos/Sources" / name).glob("*.swift")),
                "-emit-module-path", fresh / (name + ".swiftmodule"), "-o", library])
            modules.insert(0, library)
        bundle = fresh / "KnotNativeVisualFixture.app"
        executable = bundle / "Contents/MacOS/KnotNativeVisualFixture"
        executable.parent.mkdir(parents=True)
        resources = bundle / "Contents/Resources"
        resources.mkdir()
        shutil.copyfile(asset, resources / "AppIcon.icns")
        (bundle / "Contents/Info.plist").write_bytes(plistlib.dumps({
            "CFBundleExecutable": executable.name, "CFBundleIdentifier": "org.knot.native-visual-fixture." + uuid.uuid4().hex,
            "CFBundleName": "KnotNativeVisualFixture", "CFBundlePackageType": "APPL", "CFBundleIconFile": "AppIcon",
            "KnotNativeVersion": args.build_version,
            "LSMinimumSystemVersion": "26.0", "LSUIElement": True, "NSHighResolutionCapable": True}))
        ui = [p for p in sorted((ROOT / "native-engine/macos/Sources/KnotNativePreview").glob("*.swift")) if p.name != "App.swift"]
        run("compile-visual-ui", ["/usr/bin/swiftc", "-parse-as-library", "-module-name", "KnotNativeVisualFixture",
            *common, "-I", fresh, *modules, *libraries, "-lc++", *ui, fixture, "-o", executable])
        probe = json.loads(run("reject-media-adapter-probe", [executable, "--probe-media-adapter-rejection"],
                               timeout=30, expected_exit=3))
        if (probe.get("schema") != 1 or probe.get("status") != "rejected" or probe.get("probe") != "media-adapter" or
                type(probe.get("adapterInvocations")) is not int or probe["adapterInvocations"] != 1 or
                probe.get("freshSyntheticOnly") is not True or probe.get("networkInvoked") is not False or
                probe.get("productionEntryInvoked") is not False):
            raise SystemExit("Inert media-adapter negative probe did not prove its expected rejection")
        run("render-offscreen-ui", [executable, output], timeout=120)

    rendered = json.loads((output / "render-result.json").read_text())
    effects = ["productionEntryInvoked", "networkInvoked", "clipboardInvoked", "certificateCreationInvoked",
               "captureInvoked", "actualInputInvoked", "screenCaptureInvoked", "syntheticWindowsShown", "existingUserUIRead",
               "audioDeviceInvoked", "audioEngineInvoked"]
    if rendered.get("freshSyntheticOnly") is not True or any(rendered.get(key) is not False for key in effects):
        raise SystemExit("Visual fixture effect contract failed")
    if (type(rendered.get("mediaAdaptersInvoked")) is not int or rendered["mediaAdaptersInvoked"] != 0 or
            type(rendered.get("fileAdaptersInvoked")) is not int or rendered["fileAdaptersInvoked"] != 0 or
            type(rendered.get("audioAdaptersInvoked")) is not int or rendered["audioAdaptersInvoked"] != 0 or
            type(rendered.get("modelPhaseChecks")) is not int or rendered["modelPhaseChecks"] != len(rendered["images"])):
        raise SystemExit("Visual fixture did not measure adapter attempts and intended model phases")
    for row in rendered["images"]:
        if row.get("appBuildVersion") != args.build_version:
            raise SystemExit("Visual fixture omitted its exact authored build identity")
        if row.get("storageWarningVisible") is not row["state"].startswith("storage-"):
            raise SystemExit("Visual fixture did not retain the expected storage warning")
        if type(row.get("fileAdaptersInvoked")) is not int or row["fileAdaptersInvoked"] != 0:
            raise SystemExit("Visual fixture invoked a file operation while rendering")
        if (not isinstance(row.get("expectedPhase"), str) or not row["expectedPhase"] or
                row.get("observedPhase") != row["expectedPhase"]):
            raise SystemExit("Visual fixture changed the intended model phase")
        path = output / row["name"]
        data = path.read_bytes()
        if data[:8] != b"\x89PNG\r\n\x1a\n" or struct.unpack(">II", data[16:24]) != (row["width"], row["height"]) or len(data) < 10_000:
            raise SystemExit("Missing/blank or invalid visual image: " + row["name"])
        row.update(sha256=hashlib.sha256(data).hexdigest(), bytes=len(data))
    if any(digest(p) != source_manifest[p.relative_to(ROOT).as_posix()] for p in inputs):
        raise SystemExit("Visual source changed during rendering")
    if any(digest(p) != library_manifest[p.name] for p in libraries):
        raise SystemExit("Pairing libraries changed during rendering")
    rendered.update(status="passed", visualAcceptance="manual-review-required", sourceManifest=source_manifest,
                    pairingLibraries=library_manifest,
                    invocationManifestSHA256=digest(output / "invocations.json"))
    report_path.write_text(json.dumps(rendered, ensure_ascii=False, indent=2) + "\n")
    print("Fresh offscreen native UI renders: " + str(output), flush=True)


if __name__ == "__main__":
    main()
