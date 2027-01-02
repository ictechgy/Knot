#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-only
"""Cross-build the pinned pairing crypto as static arm64 libraries for iOS or its simulator."""
from pathlib import Path
import argparse
import hashlib
import json
import os
import re
import shutil
import subprocess
import sys

sys.dont_write_bytecode = True
sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
from native_build.check_validators import validate_pairing_provenance

ROOT = Path(__file__).resolve().parent.parent.parent
DEPLOYMENT_TARGET = "18.0"
# SDK name -> (SDK directory name, platform number in the Mach-O LC_BUILD_VERSION command).
SDKS = {"iphonesimulator": ("iPhoneSimulator", "7"), "iphoneos": ("iPhoneOS", "2")}
LIBRARIES = ("libKnotNativePairing.a", "libcrypto.a")
MARKER = ".knot-ios-pairing.json"
# Compiler flags, SDKROOT and CMake variables of the calling shell must not reach the build.
KEPT_ENVIRONMENT = ("PATH", "HOME", "TMPDIR", "LANG", "DEVELOPER_DIR")


def digest(path):
    return hashlib.sha256(Path(path).read_bytes()).hexdigest()


def run(argv, timeout=120):
    environment = {name: os.environ[name] for name in KEPT_ENVIRONMENT if name in os.environ}
    result = subprocess.run([str(part) for part in argv], env=environment, stdout=subprocess.PIPE,
                            stderr=subprocess.STDOUT, timeout=timeout)
    text = result.stdout.decode("utf-8", errors="replace")
    if result.returncode:
        raise RuntimeError("Command failed: " + " ".join(map(str, argv)) + "\n" + text[-8000:])
    return text


def marker_text(sdk):
    return json.dumps({"owner": "KnotIOSPairing", "schema": 1, "sdk": sdk}) + "\n"


def check_output(output, sdk, root=ROOT):
    """Return the real output path, or refuse anything that is linked, tracked or not ours."""
    path = Path(os.path.abspath(output))
    if path.is_symlink():
        raise ValueError("Linked iOS pairing output is unsupported: " + str(path))
    path = path.parent.resolve() / path.name  # /tmp itself is a link on macOS
    if ".build" in path.parts:
        raise ValueError("iOS pairing output cannot be inside a .build directory")
    for ancestor in (path, *path.parents):
        # samefile also catches another spelling on a case-insensitive disk.
        if ancestor.exists() and os.path.samefile(ancestor, root):
            inside = path.relative_to(ancestor).parts
            if len(inside) < 2 or inside[0] != "build":
                raise ValueError("Output inside the repository must be below build/: " + str(path))
    if not path.exists():
        return path
    if not path.is_dir():
        raise ValueError("iOS pairing output is not a directory: " + str(path))
    marker = path / MARKER
    if marker.is_symlink() or marker.exists() and not marker.is_file():
        raise ValueError("iOS pairing ownership marker must be an ordinary file")
    if not marker.exists():
        if any(path.iterdir()):
            raise ValueError("Refusing a directory this script did not create: " + str(path))
    elif marker.read_text(encoding="utf-8") != marker_text(sdk):
        raise ValueError("Output belongs to another SDK; use one directory per SDK: " + str(path))
    for name in ("cmake", "ios-pairing.json", "KnotNativePairing-LICENSE.txt", *LIBRARIES):
        if (path / name).is_symlink():
            raise ValueError("Linked iOS pairing output is unsupported: " + name)
    return path


def check_sysroot(sdk, text):
    sysroot = Path(text.strip())
    if not sysroot.is_absolute() or not re.fullmatch(SDKS[sdk][0] + r"[0-9.]*\.sdk", sysroot.name):
        raise ValueError("xcrun returned another SDK for " + sdk + ": " + str(sysroot))
    if not sysroot.is_dir():
        raise ValueError("The " + sdk + " SDK is missing; install it with Xcode: " + str(sysroot))
    return sysroot


def configure_arguments(cmake, source, build, sysroot):
    return [
        cmake, "-S", source, "-B", build, "-DCMAKE_BUILD_TYPE=Release",
        "-DCMAKE_SYSTEM_NAME=iOS",
        "-DCMAKE_OSX_SYSROOT=" + str(sysroot),
        "-DCMAKE_OSX_ARCHITECTURES=arm64",
        "-DCMAKE_OSX_DEPLOYMENT_TARGET=" + DEPLOYMENT_TARGET,
        # Compiler probes stay libraries, so that nothing has to be signed or bundled.
        "-DCMAKE_TRY_COMPILE_TARGET_TYPE=STATIC_LIBRARY",
        "-DCMAKE_MACOSX_BUNDLE=OFF",  # upstream installs its tool without a bundle destination
        "-DOPENSSL_NO_ASM=ON", "-DBUILD_SHARED_LIBS=OFF", "-DBUILD_TESTING=OFF",
    ]


def check_library(sdk, name, architectures, load_commands):
    """Every object must be arm64, for the chosen platform, with the chosen minimum version."""
    platforms = re.findall(r"^\s*platform (\S+)$", load_commands, re.M)
    minimums = re.findall(r"^\s*minos (\S+)$", load_commands, re.M)
    if architectures.split() != ["arm64"]:
        raise ValueError(name + " is not arm64 only: " + architectures.strip())
    if not platforms or set(platforms) != {SDKS[sdk][1]} or set(minimums) != {DEPLOYMENT_TARGET}:
        raise ValueError(name + " was not built for " + sdk + " " + DEPLOYMENT_TARGET)
    return len(platforms)


def find_cmake(explicit):
    name = explicit or os.environ.get("KNOT_NATIVE_CMAKE") or shutil.which("cmake")
    if not name or not Path(name).is_file():
        raise ValueError("CMake 3.22+ is required; pass --cmake or set KNOT_NATIVE_CMAKE")
    cmake = Path(name).resolve()
    found = re.search(r"cmake version (\d+)\.(\d+)", run([cmake, "--version"]))
    if not found or tuple(map(int, found.groups())) < (3, 22):
        raise ValueError("The iOS pairing build requires CMake 3.22 or newer")
    return cmake


def pinned_sources(root=ROOT):
    """Hash what is compiled and compare the vendored BoringSSL with its pinned manifest."""
    pairing = root / "native-engine/pairing"
    files = sorted(path for path in pairing.rglob("*") if path.is_symlink() or path.is_file())
    if any(path.is_symlink() for path in files):
        raise ValueError("Linked pairing source is unsupported")
    sources = {path.relative_to(root).as_posix(): digest(path) for path in files}
    provenance = json.loads((pairing / "PROVENANCE.json").read_text(encoding="utf-8"))
    validate_pairing_provenance(provenance, sources)
    return sources, provenance


def build(sdk, output, cmake=None):
    output = check_output(output, sdk)
    sysroot = check_sysroot(sdk, run(["/usr/bin/xcrun", "--sdk", sdk, "--show-sdk-path"]))
    cmake = find_cmake(cmake)
    sources, provenance = pinned_sources()
    output.mkdir(parents=True, exist_ok=True)
    (output / MARKER).write_text(marker_text(sdk), encoding="utf-8")
    for name in ("ios-pairing.json", *LIBRARIES):  # no result of an earlier run survives a failure
        if (output / name).exists():
            (output / name).unlink()
    work = output / "cmake"
    if work.exists():
        shutil.rmtree(work)
    pairing = ROOT / "native-engine/pairing"
    print("Configuring " + sdk + " arm64, iOS " + DEPLOYMENT_TARGET, flush=True)
    run(configure_arguments(cmake, pairing, work, sysroot), timeout=600)
    print("Compiling the pinned BoringSSL and SPAKE2 bridge", flush=True)
    run([cmake, "--build", work, "--config", "Release", "--target", "KnotNativePairing", "crypto",
         "--parallel", str(min(8, os.cpu_count() or 4))], timeout=1200)
    record = {}
    for name in LIBRARIES:
        built = work / "lib" / name
        if not built.is_file():
            raise ValueError("iOS pairing library is missing: " + name)
        objects = check_library(sdk, name, run(["/usr/bin/xcrun", "lipo", "-archs", built]),
                                run(["/usr/bin/xcrun", "otool", "-l", built]))
        shutil.copyfile(built, output / name)
        record[name] = {"sha256": digest(output / name), "objects": objects}
    if pinned_sources()[0] != sources:
        raise ValueError("Pairing source changed during the iOS build")
    shutil.copyfile(pairing / "THIRD-PARTY-NOTICES.txt", output / "KnotNativePairing-LICENSE.txt")
    (output / "ios-pairing.json").write_text(json.dumps({
        "schema": 1, "sdk": sdk, "sysroot": sysroot.name, "architecture": "arm64",
        "deploymentTarget": DEPLOYMENT_TARGET, "upstreamCommit": provenance["commit"], "libraries": record,
        "scope": "Cross-compiled and inspected only; nothing was run on a simulator or device",
    }, indent=2) + "\n", encoding="utf-8")
    return output


def parse(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--sdk", required=True, choices=sorted(SDKS))
    parser.add_argument("--output", required=True, type=Path,
                        help="own directory outside the repository, or below its build/")
    parser.add_argument("--cmake", help="CMake 3.22+; default: KNOT_NATIVE_CMAKE, then PATH")
    return parser.parse_args(argv)


if __name__ == "__main__":
    arguments = parse()
    print("Ready: " + str(build(arguments.sdk, arguments.output, arguments.cmake)))
