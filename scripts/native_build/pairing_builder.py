# SPDX-License-Identifier: GPL-3.0-only
"""Pinned BoringSSL/SPAKE2 pairing crypto build and verification helper."""
from pathlib import Path
import hashlib
import json
import os
import re
import shutil
import sys

sys.dont_write_bytecode = True
from native_build.check_validators import (
    validate_pairing_crypto_checks,
    validate_pairing_provenance,
)


def build_pairing_crypto(builder, root, digest_fn):
    source = root / "native-engine/pairing"
    provenance_path = builder.input(source / "PROVENANCE.json")
    provenance = json.loads(provenance_path.read_text())
    vendored = validate_pairing_provenance(provenance, builder.sources)
    cmake_name = os.environ.get("KNOT_NATIVE_CMAKE") or shutil.which("cmake")
    if not cmake_name or not Path(cmake_name).is_file():
        raise ValueError("CMake3.22+ is required; set KNOT_NATIVE_CMAKE to its trusted executable")
    cmake = Path(cmake_name).resolve()
    version = builder.run("pairing-cmake-version", [cmake, "--version"]).decode("utf-8-sig")
    found = re.search(r"cmake version (\d+)\.(\d+)", version)
    if not found or tuple(map(int, found.groups())) < (3, 22):
        raise ValueError("Native pairing crypto requires CMake3.22 or newer")
    build = builder.output / "pairing"
    if build.is_symlink() or build.exists() and not build.is_dir():
        raise ValueError("Unsupported native pairing build output")
    if build.exists():
        shutil.rmtree(build)
    configure = [
        cmake, "-S", source, "-B", build, "-DCMAKE_BUILD_TYPE=Release",
        "-DOPENSSL_NO_ASM=ON", "-DBUILD_SHARED_LIBS=OFF", "-DBUILD_TESTING=OFF",
    ]
    if builder.platform == "macos":
        configure.extend(["-DCMAKE_OSX_ARCHITECTURES=arm64", "-DCMAKE_OSX_DEPLOYMENT_TARGET=26.0"])
    else:
        # Match the installed MSVC instance instead of assuming one VS release
        # remains present on the runner or a contributor's machine.
        installer = Path(os.environ["ProgramFiles(x86)"]) / "Microsoft Visual Studio/Installer/vswhere.exe"
        instances = json.loads(builder.run("pairing-find-visual-studio", [
            installer, "-latest", "-products", "*",
            "-requires", "Microsoft.VisualStudio.Component.VC.Tools.x86.x64", "-format", "json",
        ]).decode("utf-8-sig"))
        capabilities = json.loads(builder.run("pairing-cmake-capabilities", [cmake, "-E", "capabilities"]).decode("utf-8-sig"))
        if not isinstance(instances, list) or len(instances) != 1:
            raise ValueError("One installed Visual Studio C++ x64 instance is required")
        instance = instances[0]
        major = str(instance.get("installationVersion", "")).split(".")[0]
        generators = [
            item["name"] for item in capabilities.get("generators", [])
            if re.fullmatch(r"Visual Studio " + re.escape(major) + r" [0-9]{4}", item.get("name", ""))
        ]
        installation = Path(instance.get("installationPath", ""))
        if not major.isdigit() or len(generators) != 1 or not installation.is_dir():
            raise ValueError("Installed MSVC release needs a matching supported CMake generator")
        configure.extend(["-G", generators[0], "-A", "x64", "-DCMAKE_GENERATOR_INSTANCE=" + str(installation)])
    inputs = [builder.input(path) for path in [
        source / "CMakeLists.txt", source / "knot_pairing.cpp",
        source / "include/knot_pairing.h", provenance_path,
        source / "tests/crypto_checks.cpp", source / "tests/upstream_main.cpp",
    ]]
    builder.run("configure-native-pairing", configure, timeout=600, command_inputs=inputs)
    builder.run("compile-native-pairing", [
        cmake, "--build", build, "--config", "Release", "--target",
        "KnotNativePairing", "KnotPairingCryptoChecks", "KnotPairingUpstreamSpakeChecks", "--parallel", "4",
    ], timeout=1200, command_inputs=inputs)
    extension = ".exe" if builder.platform == "windows" else ""
    checked = json.loads(builder.run(
        "native-pairing-crypto-checks",
        [build / "bin" / ("KnotPairingCryptoChecks" + extension)], timeout=120,
    ).decode("utf-8-sig"))
    upstream = builder.run(
        "native-pairing-upstream-spake-checks",
        [build / "bin" / ("KnotPairingUpstreamSpakeChecks" + extension)], timeout=120,
    )
    validate_pairing_crypto_checks(checked, upstream)
    if builder.platform == "windows":
        libraries = [builder.output / "KnotNativePairing.dll"]
        shutil.copy2(build / "bin/KnotNativePairing.dll", libraries[0])
    else:
        libraries = [builder.output / name for name in ["libKnotNativePairing.a", "libcrypto.a"]]
        for path in libraries:
            shutil.copy2(build / "lib" / path.name, path)
    license_path = builder.output / "KnotNativePairing-LICENSE.txt"
    shutil.copy2(builder.input(source / "THIRD-PARTY-NOTICES.txt"), license_path)
    record = builder.output / "native-pairing-crypto-checks.json"
    record.write_text(json.dumps({
        "schema": 1, "status": "passed", "platform": builder.platform,
        "upstreamCommit": provenance["commit"], "upstreamTree": provenance["tree"],
        "archiveSHA256": provenance["archive"]["sha256"], "vendorFiles": len(vendored),
        "provenanceSHA256": digest_fn(provenance_path), "checks": checked,
        "upstreamTests": 6, "upstreamOutputSHA256": hashlib.sha256(upstream).hexdigest(),
        "libraries": {path.name: {"sha256": digest_fn(path), "bytes": path.stat().st_size} for path in libraries},
        "scope": "Actual pinned crypto implementation and fresh synthetic checks; no device capture/input or peer authorization",
    }, indent=2) + "\n")
    return [*libraries, record, license_path]
