#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-only
"""Build the independent engine and fresh synthetic UI fixtures; never run production GUI/capture."""
from pathlib import Path
import argparse
import base64
import hashlib
import json
import os
import plistlib
import re
import shutil
import stat
import struct
import subprocess
import sys
import unicodedata
import zlib
from datetime import datetime, timezone

sys.dont_write_bytecode = True
from build_snapshot import source_snapshot, validate_corresponding_source
from native_updates import build_resource as native_update_resource
from native_build.wire_validators import (
    validate_audio_conversion,
    validate_native_file_vectors,
    validate_native_tree_vectors,
)
from native_build.artifact_validators import (
    inno_compiler,
    linked_output,
    ordinary_output,
    output_stat,
    png_dimensions,
    remove_output_entry as _remove_output_entry,
    validate_codec_fixture,
    validate_four_k_fixture,
    validate_output_tree as _validate_output_tree,
    validate_reconfiguration_fixture,
    validate_wait_measurement,
)


def remove_output_entry(path):
    return _remove_output_entry(path, stat_fn=output_stat)


def validate_output_tree(path):
    return _validate_output_tree(path, stat_fn=output_stat)

ROOT = Path(__file__).resolve().parent.parent
VERSION = "0.1.0-native.19"
VERSION_BASE, PREVIEW_BUILD = VERSION.split("-native.", 1)
NUMERIC_VERSION = VERSION_BASE + "." + PREVIEW_BUILD


def digest(path):
    return hashlib.sha256(Path(path).read_bytes()).hexdigest()


def write_native_update_resource(destination):
    # Canonical LF is part of both native configuration parsers. Text-mode writes
    # translate LF to CRLF on Windows, making the embedded version invalid.
    Path(destination).write_bytes(native_update_resource(ROOT, VERSION).encode("utf-8"))


class Builder:
    def __init__(self, platform, output, media_only=False):
        self.platform = platform
        self.media_only = media_only
        # This is a single-writer, owned build workspace. Check pre-existing
        # entries before any compiler/copy writes; this is not a defense against
        # concurrent hostile filesystem replacement during a build.
        self.output = Path(os.path.abspath(output))
        if self.output == ROOT or not self.output.is_relative_to(ROOT / "build"):
            raise ValueError("Native outputs must be in this checkout's build directory")
        directory = ROOT
        for part in self.output.relative_to(ROOT).parts:
            directory = directory / part
            info = output_stat(directory)
            if info is not None and (linked_output(info) or not stat.S_ISDIR(info.st_mode)):
                raise ValueError("Linked, reparse or non-directory native build output is unsupported")
        marker = self.output / ".native-build-owned.json"
        marker_info = output_stat(marker)
        if marker_info is not None and not ordinary_output(marker_info):
            raise ValueError("Native build ownership marker must be an ordinary unshared file")
        if self.output.exists() and any(self.output.iterdir()) and marker_info is None:
            raise ValueError("Refusing an existing output directory without our ownership marker")
        self.output.mkdir(parents=True, exist_ok=True)
        if marker_info is not None:
            if json.loads(marker.read_text()) != {"owner": "KnotNativeBuild", "schema": 1}:
                raise ValueError("Native build ownership marker differs")
        else:
            marker.write_text(json.dumps({"owner": "KnotNativeBuild", "schema": 1}) + "\n")
        # Start a fresh evidence epoch, including substep reports. A failed
        # rebuild must not pair new inputs with a previous run's passed JSON.
        unsafe_seals = []
        for name in ["NATIVE-BUILD.json", "SHA256SUMS", "NATIVE-INPUTS.json", "native-ui-visual-checks.json",
                     "native-cpp-checks.json", "native-host-checks.json", "native-installer-metadata.json",
                     "native-pairing-crypto-checks.json", "native-pairing-managed-checks.json",
                     "synthetic-codec.json", "synthetic-codec-4k.json", "synthetic-4k60.json", "synthetic-reconfigure.json",
                     "native-wait-checks.json", "native-audio-conversion-checks.json"]:
            path = self.output / name
            info = output_stat(path)
            if info is not None and stat.S_ISDIR(info.st_mode) and not linked_output(info):
                unsafe_seals.append(path)
            else:
                remove_output_entry(path)
        if unsafe_seals:
            raise ValueError("Non-file native completion record is unsupported: " + str(unsafe_seals[0]))
        # These directories contain owned per-step success records too. Refuse
        # links/files rather than following them or deleting an external target.
        owned_directories = [self.output / name for name in ["evidence", "visuals"]]
        for directory in owned_directories:
            info = output_stat(directory)
            if info is not None and (linked_output(info) or not stat.S_ISDIR(info.st_mode)):
                raise ValueError("Linked or non-directory native evidence output is unsupported")
        for directory in owned_directories:
            remove_output_entry(directory)
        # SwiftPM and DMG staging legitimately create internal and Applications
        # links. Discard these owned scratch trees without following any links;
        # all retained destinations must be ordinary entries before reuse.
        for name in ["swift", "dmg-input"]:
            directory = self.output / name
            info = output_stat(directory)
            if info is not None and (linked_output(info) or not stat.S_ISDIR(info.st_mode)):
                raise ValueError("Linked or non-directory native scratch output is unsupported")
            remove_output_entry(directory)
        validate_output_tree(self.output)
        self.evidence = self.output / "evidence"
        self.evidence.mkdir()
        self.commands = []
        self.sources = source_snapshot(ROOT)
        validate_corresponding_source(ROOT, self.sources)
        self.head = subprocess.check_output(["git", "rev-parse", "HEAD"], cwd=ROOT, text=True).strip()
        (self.output / "NATIVE-INPUTS.json").write_text(json.dumps({
            "schema": 1, "head": self.head, "sourceManifest": self.sources,
            "scope": "Build inputs only; not successful checks or runtime acceptance"
        }, indent=2) + "\n")

    def run(self, label, argv, cwd=None, env=None, timeout=600, command_inputs=()):
        print(label, flush=True)
        start = datetime.now(timezone.utc).isoformat()
        result = subprocess.run([str(x) for x in argv], cwd=cwd or ROOT, env=env,
                                capture_output=True, timeout=timeout)
        (self.evidence / (label + ".stdout")).write_bytes(result.stdout)
        (self.evidence / (label + ".stderr")).write_bytes(result.stderr)
        self.commands.append({"label": label, "argv": [str(x) for x in argv],
                              "cwd": str(cwd or ROOT), "startedUTC": start,
                              "endedUTC": datetime.now(timezone.utc).isoformat(),
                              "exitCode": result.returncode,
                              "commandInputs": {p.name: digest(p) for p in command_inputs},
                              "stdoutSHA256": hashlib.sha256(result.stdout).hexdigest(),
                              "stderrSHA256": hashlib.sha256(result.stderr).hexdigest()})
        (self.evidence / "invocations.json").write_text(json.dumps(self.commands, indent=2) + "\n")
        if result.returncode:
            sys.stderr.write(result.stdout.decode("utf-8", errors="replace")[-12000:])
            sys.stderr.write(result.stderr.decode("utf-8", errors="replace")[-12000:])
            raise RuntimeError("Native build/check failed: " + label)
        return result.stdout

    def input(self, path):
        relative = Path(path).relative_to(ROOT).as_posix()
        if self.sources.get(relative) != digest(path):
            raise ValueError("Uncommitted or changed compiler input: " + relative)
        return path

    def visual_directory(self):
        path = self.output / "visuals"
        if path.is_symlink() or path.exists() and not path.is_dir():
            raise ValueError("Linked or non-directory native visual output is unsupported")
        if path.exists():
            shutil.rmtree(path)
        path.mkdir()
        return path

    def record_visual_checks(self, directory, source_inputs):
        report_path = directory / "visual-checks.json"
        if not report_path.is_file() or report_path.is_symlink() or report_path.stat().st_size > 2 * 1024 * 1024:
            raise ValueError("Fresh UI renderer report is missing or unsafe")
        raw = report_path.read_bytes()
        report = json.loads(raw.decode("utf-8-sig"))
        false_flags = ["productionEntryInvoked", "networkInvoked", "clipboardInvoked",
                       "certificateCreationInvoked", "captureInvoked", "actualInputInvoked",
                       "screenCaptureInvoked", "existingUserUIRead"]
        if (report.get("schema") != 1 or report.get("status") != "passed" or
                report.get("freshSyntheticOnly") is not True or
                any(report.get(flag) is not False for flag in false_flags) or
                type(report.get("syntheticWindowsShown")) is not bool or
                (self.platform == "macos" and report.get("syntheticWindowsShown") is not False) or
                report.get("visualAcceptance") != "manual-review-required" or
                not isinstance(report.get("renderMethod"), str) or not report["renderMethod"].strip()):
            raise ValueError("UI checks must identify fresh synthetic rendering without production effects")
        if self.platform == "windows":
            monitor = report.get("monitorIllustrationChecks")
            measurements = {"boundsCases": 6, "rasterCases": 36, "minimumDpi": 96, "maximumDpi": 288}
            if (not isinstance(monitor, dict) or monitor.get("status") != "PASS" or
                    any(type(monitor.get(key)) is not int or monitor[key] != value
                        for key, value in measurements.items()) or
                    any(monitor.get(key) is not True for key in
                        ["centered", "paneAspectPreserved", "panesContained",
                         "sameBoundsDpiPixelIdentity", "degenerateBoundsSkipped"]) or
                    not isinstance(monitor.get("scope"), str) or not monitor["scope"].strip()):
                raise ValueError("Windows monitor illustration needs fresh measured geometry and DPI raster checks")
            buttons = report.get("buttonSurfaceChecks")
            if (not isinstance(buttons, dict) or buttons.get("status") != "PASS" or
                    any(type(buttons.get(key)) is not int or buttons[key] != value for key, value in
                        {"rasterCases": 600, "repaintCases": 20, "partialClipCases": 20,
                         "minimumDpi": 96, "maximumDpi": 288, "buttonKinds": 4}.items()) or
                    any(buttons.get(key) is not True for key in
                        ["opaqueCorners", "parentBackdrop", "transparentAncestors", "partialClipPreserved",
                         "actualGraphicsDpi", "allPixelsInitialized", "freshSyntheticOnly"]) or
                    type(buttons.get("inheritedOpaqueObserved")) is not bool or
                    any(buttons.get(key) is not False for key in
                        ["productionEntryInvoked", "actualInputInvoked", "screenCaptureInvoked"])):
                raise ValueError("Windows buttons need complete-surface, parent-background and clipped-repaint pixel checks")
        rows = report.get("images")
        if self.platform == "macos" and (type(report.get("fileAdaptersInvoked")) is not int or report["fileAdaptersInvoked"] != 0):
            raise ValueError("Mac UI checks must measure zero file adapter invocations")
        if self.platform == "macos" and (report.get("audioDeviceInvoked") is not False or
                report.get("audioEngineInvoked") is not False or type(report.get("audioAdaptersInvoked")) is not int or
                report["audioAdaptersInvoked"] != 0):
            raise ValueError("Mac audio UI fixtures must never invoke audio devices or output engines")
        if not isinstance(rows, list) or not 7 <= len(rows) <= 96:
            raise ValueError("UI fixture state coverage is missing or excessive")
        names = set()
        for row in rows:
            name = row.get("name") if isinstance(row, dict) else None
            if not isinstance(name, str) or not re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9._-]{0,95}\.png", name):
                raise ValueError("Unsafe UI fixture image name")
            if name.casefold() in names:
                raise ValueError("Duplicate UI fixture image name")
            names.add(name.casefold())
            if row.get("appBuildVersion") != VERSION:
                raise ValueError("UI fixture must show the exact source build")
            if self.platform == "windows" and row.get("buildVersionVisible") is not True:
                raise ValueError("Windows UI must keep its full build version visible")
            if self.platform == "macos" and "storage-" in name and row.get("storageWarningVisible") is not True:
                raise ValueError("Mac storage fixture must retain its recovery warning")
            if self.platform == "macos" and name.startswith(("mac-video-", "mac-fullscreen-video-")):
                if row.get("videoControlVisible") is not True or row.get("videoControlSyntheticOnly") is not True:
                    raise ValueError("Video control UI state must use the inert negotiated model")
                expected_paused = "paused" in name
                expected_applying = "applying" in name
                if row.get("videoControlPaused") is not expected_paused or row.get("videoControlApplying") is not expected_applying:
                    raise ValueError("Video pause/applying UI differs from authored state")
            image = directory / name
            if not image.is_file() or image.is_symlink() or image.stat().st_size > 32 * 1024 * 1024:
                raise ValueError("UI fixture image is missing or unsafe")
            data = image.read_bytes()
            width, height = png_dimensions(data)
            if (row.get("sha256") != hashlib.sha256(data).hexdigest() or row.get("bytes") != len(data) or
                    row.get("width") != width or row.get("height") != height):
                raise ValueError("UI fixture image bytes differ from the renderer report")
        required = ({"mac-" + name + ".png" for name in
                     ["idle", "reviewed", "approval", "streaming", "input-paused", "failed", "help", "compact", "dark", "fullscreen-text-rejected",
                      "searching", "empty", "nearby", "number", "number-working", "number-error",
                      "nearby-compact", "number-compact", "number-dark", "help-compact",
                      "files", "files-compact", "files-fullscreen", "files-working", "files-error", "files-empty",
                      "saved-devices", "saved-devices-compact", "number-remembered", "work-tools", "files-complete", "files-retry", "certificate-policy", "certificate-pin-mismatch",
                      "audio-on", "audio-muted", "audio-unavailable", "audio-on-compact", "audio-muted-compact", "audio-unavailable-compact",
                      "audio-connecting", "audio-connecting-compact", "fullscreen-audio-connecting-controls",
                      "wake-reconnect", "wake-reconnect-compact",
                      "sleep-recovery-compact", "storage-error", "storage-error-compact", "storage-streaming",
                      "storage-streaming-compact", "fullscreen-storage-error", "fullscreen-storage-error-controls",
                      "fullscreen-audio-on-controls", "fullscreen-audio-muted-controls", "fullscreen-audio-unavailable-controls",
                      "video-settings", "video-settings-compact", "video-settings-dark", "video-streaming", "video-paused-auto",
                      "video-paused-manual-compact", "fullscreen-video-applying", "fullscreen-video-paused", "video-rollback-settings", "video-unsupported-settings"]}
                    if self.platform == "macos" else
                    {"windows-" + name + ".png" for name in
                     ["idle", "invitation", "request", "preparing", "sharing", "failure", "help",
                      "short-idle", "short-code", "short-code-compact", "short-help-compact",
                      "short-idle-scale150", "short-idle-scale200", "files-sharing", "files-sharing-compact", "files-unavailable", "certificate-migration", "certificate-migration-compact",
                      "audio-ready", "audio-ready-compact", "audio-sharing", "audio-sharing-scale200"]})
        if not required.issubset(names):
            raise ValueError("UI fixture omitted a required task state")
        bound_sources = {self.input(path).relative_to(ROOT).as_posix(): digest(path) for path in source_inputs}
        record = {"schema": 1, "status": "passed", "platform": self.platform,
                  "head": self.head, "invocationLabel": "native-ui-visual-checks",
                  "sourceManifest": bound_sources, "rendererReportSHA256": hashlib.sha256(raw).hexdigest(),
                  "rendererReport": report, "imageDirectory": "visuals",
                  "visualAcceptance": "manual-review-required",
                  "scope": "Fresh synthetic UI rendering/layout and image-byte checks only; visual and physical-device acceptance are separate"}
        path = self.output / "native-ui-visual-checks.json"
        path.write_text(json.dumps(record, ensure_ascii=False, indent=2) + "\n")
        return path

    def pairing_crypto(self):
        source = ROOT / "native-engine/pairing"
        provenance_path = self.input(source / "PROVENANCE.json")
        provenance = json.loads(provenance_path.read_text())
        if (provenance.get("commit") != "ed9209cff8b5a2fbc6c10050f29b3355048bda85" or
                provenance.get("tree") != "81d696d1f8cbc5a4b635bac55105a6f97b7a538c" or
                provenance.get("archive", {}).get("sha256") !=
                "4e3d008e36c65c7cfdde0909879e1b113cae8a8cbd6f445c22209a37c239fc16"):
            raise ValueError("Native pairing crypto provenance differs from the pinned source")
        vendor_prefix = "native-engine/pairing/vendor/boringssl/"
        vendored = {key[len(vendor_prefix):]: value for key, value in self.sources.items()
                    if key.startswith(vendor_prefix)}
        if not vendored or vendored != provenance.get("files"):
            raise ValueError("Native pairing vendor bytes differ from their complete pinned manifest")
        cmake_name = os.environ.get("KNOT_NATIVE_CMAKE") or shutil.which("cmake")
        if not cmake_name or not Path(cmake_name).is_file():
            raise ValueError("CMake3.22+ is required; set KNOT_NATIVE_CMAKE to its trusted executable")
        cmake = Path(cmake_name).resolve()
        version = self.run("pairing-cmake-version", [cmake, "--version"]).decode("utf-8-sig")
        found = re.search(r"cmake version (\d+)\.(\d+)", version)
        if not found or tuple(map(int, found.groups())) < (3, 22):
            raise ValueError("Native pairing crypto requires CMake3.22 or newer")
        build = self.output / "pairing"
        if build.is_symlink() or build.exists() and not build.is_dir():
            raise ValueError("Unsupported native pairing build output")
        if build.exists():
            shutil.rmtree(build)
        configure = [cmake, "-S", source, "-B", build, "-DCMAKE_BUILD_TYPE=Release",
                     "-DOPENSSL_NO_ASM=ON", "-DBUILD_SHARED_LIBS=OFF", "-DBUILD_TESTING=OFF"]
        if self.platform == "macos":
            configure.extend(["-DCMAKE_OSX_ARCHITECTURES=arm64", "-DCMAKE_OSX_DEPLOYMENT_TARGET=26.0"])
        else:
            # Match the installed MSVC instance instead of assuming one VS release
            # remains present on the runner or a contributor's machine.
            installer = Path(os.environ["ProgramFiles(x86)"]) / "Microsoft Visual Studio/Installer/vswhere.exe"
            instances = json.loads(self.run("pairing-find-visual-studio", [installer, "-latest", "-products", "*",
                "-requires", "Microsoft.VisualStudio.Component.VC.Tools.x86.x64", "-format", "json"]).decode("utf-8-sig"))
            capabilities = json.loads(self.run("pairing-cmake-capabilities", [cmake, "-E", "capabilities"]).decode("utf-8-sig"))
            if not isinstance(instances, list) or len(instances) != 1:
                raise ValueError("One installed Visual Studio C++ x64 instance is required")
            instance = instances[0]
            major = str(instance.get("installationVersion", "")).split(".")[0]
            generators = [item["name"] for item in capabilities.get("generators", [])
                          if re.fullmatch(r"Visual Studio " + re.escape(major) + r" [0-9]{4}", item.get("name", ""))]
            installation = Path(instance.get("installationPath", ""))
            if not major.isdigit() or len(generators) != 1 or not installation.is_dir():
                raise ValueError("Installed MSVC release needs a matching supported CMake generator")
            configure.extend(["-G", generators[0], "-A", "x64", "-DCMAKE_GENERATOR_INSTANCE=" + str(installation)])
        inputs = [self.input(path) for path in [source / "CMakeLists.txt", source / "knot_pairing.cpp",
                  source / "include/knot_pairing.h", provenance_path,
                  source / "tests/crypto_checks.cpp", source / "tests/upstream_main.cpp"]]
        self.run("configure-native-pairing", configure, timeout=600, command_inputs=inputs)
        self.run("compile-native-pairing", [cmake, "--build", build, "--config", "Release", "--target",
                 "KnotNativePairing", "KnotPairingCryptoChecks", "KnotPairingUpstreamSpakeChecks", "--parallel", "4"],
                 timeout=1200, command_inputs=inputs)
        extension = ".exe" if self.platform == "windows" else ""
        checked = json.loads(self.run("native-pairing-crypto-checks",
                            [build / "bin" / ("KnotPairingCryptoChecks" + extension)], timeout=120).decode("utf-8-sig"))
        if (checked.get("status") != "passed" or checked.get("freshSyntheticOnly") is not True or
                any(checked.get(key) is not False for key in ["networkInvoked", "captureInvoked", "actualInputInvoked"]) or
                checked.get("abiVersion") != 2 or type(checked.get("checks")) is not int or checked["checks"] < 85 or
                any(checked.get(key) is not True for key in
                    ["hkdfKnownAnswer", "aesGcmKnownAnswer", "mutualConfirmation", "replayRejected"])):
            raise ValueError("Native pairing crypto checks did not prove the required synthetic contract")
        upstream = self.run("native-pairing-upstream-spake-checks",
                            [build / "bin" / ("KnotPairingUpstreamSpakeChecks" + extension)], timeout=120)
        if not re.search(rb"\[\s*PASSED\s*\]\s+6 tests?\.", upstream):
            raise ValueError("Pinned upstream SPAKE2 checks did not complete all six tests")
        if self.platform == "windows":
            libraries = [self.output / "KnotNativePairing.dll"]
            shutil.copy2(build / "bin/KnotNativePairing.dll", libraries[0])
        else:
            libraries = [self.output / name for name in ["libKnotNativePairing.a", "libcrypto.a"]]
            for path in libraries:
                shutil.copy2(build / "lib" / path.name, path)
        license_path = self.output / "KnotNativePairing-LICENSE.txt"
        shutil.copy2(self.input(source / "THIRD-PARTY-NOTICES.txt"), license_path)
        record = self.output / "native-pairing-crypto-checks.json"
        record.write_text(json.dumps({"schema": 1, "status": "passed", "platform": self.platform,
            "upstreamCommit": provenance["commit"], "upstreamTree": provenance["tree"],
            "archiveSHA256": provenance["archive"]["sha256"], "vendorFiles": len(vendored),
            "provenanceSHA256": digest(provenance_path), "checks": checked,
            "upstreamTests": 6, "upstreamOutputSHA256": hashlib.sha256(upstream).hexdigest(),
            "libraries": {path.name: {"sha256": digest(path), "bytes": path.stat().st_size} for path in libraries},
            "scope": "Actual pinned crypto implementation and fresh synthetic checks; no device capture/input or peer authorization"
        }, indent=2) + "\n")
        return [*libraries, record, license_path]

    def macos(self):
        package = ROOT / "native-engine/macos"
        scratch = self.output / "swift"
        media = ROOT / "native-engine/windows/media"
        self.input(media / "media_limits.h")
        crypto_products = self.pairing_crypto()
        swift_environment = dict(os.environ, KNOT_NATIVE_PAIRING_LIBDIR=str(self.output))
        parser_checks = self.output / "KnotNativeParserChecks"
        self.run("compile-native-parser-checks", ["/usr/bin/clang++", "-std=c++17", "-O1", "-g",
                 "-Wall", "-Wextra", "-Werror", "-fsanitize=address,undefined", "-fno-omit-frame-pointer",
                 self.input(media / "h264.cpp"), self.input(media / "h264_parser_test.cpp"), "-o", parser_checks])
        self.run("native-parser-checks", [parser_checks], timeout=60)
        pacing_checks = self.output / "KnotNativePacingChecks"
        self.run("compile-native-pacing-checks", ["/usr/bin/clang++", "-std=c++17", "-O1", "-g",
                 "-Wall", "-Wextra", "-Werror", "-fsanitize=address,undefined", "-fno-omit-frame-pointer",
                 self.input(media / "media_pacing_test.cpp"), "-o", pacing_checks])
        self.run("native-pacing-checks", [pacing_checks], timeout=60)
        activation_checks = self.output / "KnotNativeActivationChecks"
        self.run("compile-native-activation-checks", ["/usr/bin/clang++", "-std=c++17", "-O1", "-g",
                 "-Wall", "-Wextra", "-Werror", "-fsanitize=address,undefined", "-fno-omit-frame-pointer",
                 self.input(media / "media_activation_test.cpp"), "-o", activation_checks])
        self.run("native-activation-checks", [activation_checks], timeout=60)
        audio_checks = self.output / "KnotNativeAudioConversionChecks"
        self.input(media / "audio_convert.h")
        self.run("compile-native-audio-conversion-checks", ["/usr/bin/clang++", "-std=c++17", "-O1", "-g",
                 "-Wall", "-Wextra", "-Werror", "-fsanitize=address,undefined", "-fno-omit-frame-pointer",
                 self.input(media / "audio_convert_test.cpp"), "-o", audio_checks])
        self.record_audio_conversion(audio_checks)
        cpp_record = self.record_cpp_checks()
        self.run("swift-version", ["/usr/bin/swift", "--version"])
        self.run("swift-build", ["/usr/bin/swift", "build", "--package-path", package,
                                 "--scratch-path", scratch, "-c", "release"], env=swift_environment)
        self.run("swift-checks", ["/usr/bin/swift", "test", "--package-path", package,
                                  "--scratch-path", scratch, "-c", "release"], timeout=600, env=swift_environment)
        binary_dir = Path(self.run("swift-bin-path", ["/usr/bin/swift", "build", "--package-path", package,
                                                     "--scratch-path", scratch, "-c", "release",
                                                     "--show-bin-path"], env=swift_environment).decode().strip())
        visuals = self.visual_directory()
        renderer = self.input(ROOT / "scripts/render_native_visual_fixture.py")
        visual_inputs = [renderer, package / "Package.swift", ROOT / "Assets/Brand/AppIcon.icns",
                         package / "Sources/CKnotPairing/module.modulemap", package / "Sources/CKnotPairing/shim.h",
                         ROOT / "native-engine/pairing/include/knot_pairing.h", ROOT / "native-engine/pairing/knot_pairing.cpp",
                         ROOT / "native-engine/pairing/CMakeLists.txt", ROOT / "native-engine/pairing/PROVENANCE.json",
                         *sorted((package / "Sources").rglob("*.swift")),
                         *sorted((package / "VisualFixtures").rglob("*.swift"))]
        self.run("native-ui-visual-checks", [sys.executable, renderer, "--output", visuals, "--build-version", VERSION],
                 timeout=600, env=swift_environment, command_inputs=[self.input(path) for path in visual_inputs])
        visual_record = self.record_visual_checks(visuals, visual_inputs)
        app = self.output / "Knot Native Preview.app"
        if app.exists():
            shutil.rmtree(app)
        executable = app / "Contents/MacOS/KnotNativePreview"
        executable.parent.mkdir(parents=True)
        resources = app / "Contents/Resources"
        resources.mkdir()
        shutil.copy2(binary_dir / "KnotNativePreview", executable)
        executable.chmod(0o755)
        shutil.copy2(self.input(ROOT / "Assets/Brand/AppIcon.icns"), resources / "AppIcon.icns")
        shutil.copy2(self.input(ROOT / "LICENSE"), resources / "LICENSE")
        shutil.copy2(self.output / "KnotNativePairing-LICENSE.txt", resources / "KnotNativePairing-LICENSE.txt")
        self.input(ROOT / "scripts/native_updates.py")
        self.input(ROOT / "packaging/updates/native-publisher.json")
        write_native_update_resource(resources / "NativeUpdateConfig.txt")
        info = {"CFBundleExecutable": "KnotNativePreview", "CFBundleIdentifier": "org.knot.native-preview",
                "CFBundleName": "Knot Native Preview", "CFBundleDisplayName": "Knot Native Preview",
                "CFBundlePackageType": "APPL", "CFBundleVersion": PREVIEW_BUILD, "CFBundleShortVersionString": VERSION_BASE,
                "KnotNativeVersion": VERSION, "CFBundleIconFile": "AppIcon", "LSMinimumSystemVersion": "26.0",
                "NSHighResolutionCapable": True, "NSPrincipalClass": "NSApplication",
                "NSLocalNetworkUsageDescription": "Find and connect to the Windows PC you choose on your private network."}
        (app / "Contents/Info.plist").write_bytes(plistlib.dumps(info))
        self.run("sign-native-app", ["/usr/bin/codesign", "--force", "--sign", "-", app])
        self.run("verify-native-app", ["/usr/bin/codesign", "--verify", "--deep", "--strict", app])
        deps = self.run("inspect-native-dependencies", ["/usr/bin/otool", "-L", executable]).decode()
        if any(x in deps for x in ["Glimmer", "Sunshine", "Moonlight", "Sparkle", "libcrypto.", "libssl."]):
            raise ValueError("Experiment accidentally links a production engine")
        zip_path = self.output / ("Knot-Native-" + VERSION + "-macos-arm64.zip")
        self.run("zip-native-app", ["/usr/bin/ditto", "-c", "-k", "--keepParent", app, zip_path])
        image_root = self.output / "dmg-input"
        if image_root.exists():
            shutil.rmtree(image_root)
        image_root.mkdir()
        self.run("stage-native-dmg", ["/usr/bin/ditto", app, image_root / app.name])
        (image_root / "Applications").symlink_to("/Applications")
        dmg = self.output / ("Knot-Native-" + VERSION + "-macos-arm64.dmg")
        self.run("native-dmg", ["/usr/bin/hdiutil", "create", "-ov", "-format", "UDZO", "-volname",
                                "Knot Native Preview", "-srcfolder", image_root, dmg])
        self.run("verify-native-dmg", ["/usr/bin/hdiutil", "verify", dmg])
        return [zip_path, dmg, cpp_record, self.output / "native-audio-conversion-checks.json", visual_record, *crypto_products]

    def record_cpp_checks(self):
        path = self.output / "native-cpp-checks.json"
        path.write_text(json.dumps({"schema": 1, "status": "passed", "platform": self.platform,
            "invocationLabels": ["native-parser-checks", "native-pacing-checks", "native-activation-checks", "native-audio-conversion-checks"],
            "sanitizers": "address,undefined" if self.platform == "macos" else "none",
            "scope": "Fresh portable parser/pacing/activation/audio conversion checks; no capture, audio playback, hardware encoder or input"
        }, indent=2) + "\n")
        return path

    def record_audio_conversion(self, executable):
        value = json.loads(self.run("native-audio-conversion-checks", [executable], timeout=60).decode("utf-8-sig"))
        validate_audio_conversion(value)
        (self.output / "native-audio-conversion-checks.json").write_text(json.dumps(value, indent=2) + "\n")

    def msvc(self, label, arguments):
        installer = Path(os.environ["ProgramFiles(x86)"]) / "Microsoft Visual Studio/Installer/vswhere.exe"
        vs = Path(self.run("find-visual-studio-" + label, [installer, "-latest", "-products", "*", "-requires",
                        "Microsoft.VisualStudio.Component.VC.Tools.x86.x64", "-property", "installationPath"]).decode("utf-8-sig").strip())
        if not vs.is_dir():
            raise ValueError("Visual Studio C++ x64 tools are required")
        compilers = sorted((vs / "VC/Tools/MSVC").glob("*/bin/Hostx64/x64/cl.exe"))
        if not compilers:
            raise ValueError("MSVC cl.exe is unavailable")
        compiler = compilers[-1]
        rsp = self.output / (label + ".rsp")
        rsp.write_text("\n".join(subprocess.list2cmdline([str(a)]) for a in arguments) + "\n", encoding="utf-16")
        cmd = self.output / (label + ".cmd")
        # All paths are our immutable checkout or a trusted vswhere result. A
        # response file keeps compiler inputs out of cmd.exe's command syntax.
        for p in [vs, compiler, rsp]:
            if any(c in str(p) for c in '\r\n%!&|<>^"'):
                raise ValueError("Unsupported shell metacharacter in native tool path")
        cmd.write_text('@echo off\ncall "' + str(vs / "Common7/Tools/VsDevCmd.bat") +
                       '" -arch=x64 -host_arch=x64 >nul\nif errorlevel 1 exit /b 1\n"' +
                       str(compiler) + '" @"' + str(rsp) + '"\nexit /b %errorlevel%\n', encoding="utf-8")
        recorded_inputs = []
        for path in [cmd, rsp]:
            recorded = self.evidence / path.name
            shutil.copy2(path, recorded)
            recorded_inputs.append(recorded)
        self.run(label, [os.environ.get("COMSPEC", "cmd.exe"), "/d", "/c", str(cmd)],
                 cwd=self.output, command_inputs=recorded_inputs)

    def csharp(self, label, sources, main, target):
        refs = Path(os.environ["ProgramFiles(x86)"]) / "Reference Assemblies/Microsoft/Framework/.NETFramework/v4.8"
        compiler = Path(os.environ["SystemRoot"]) / "Microsoft.NET/Framework64/v4.0.30319/csc.exe"
        if not compiler.is_file() or not refs.is_dir():
            raise ValueError(".NET Framework 4.8 x64 compiler/reference assemblies required")
        argv = [compiler, "/nologo", "/noconfig", "/nostdlib+", "/langversion:5", "/platform:x64",
                "/optimize+", "/target:" + target, "/main:" + main, "/out:" + str(self.output / (label + ".exe"))]
        self.input(ROOT / "scripts/native_updates.py")
        self.input(ROOT / "packaging/updates/native-publisher.json")
        update_config = self.output / "native-update-config.txt"
        write_native_update_resource(update_config)
        argv.append("/resource:" + str(update_config) + ",KnotNativeUpdateConfig")
        for name in ["mscorlib", "System", "System.Core", "System.Security", "System.Drawing", "System.Windows.Forms"]:
            argv.append("/reference:" + str(refs / (name + ".dll")))
        if target == "winexe":
            argv.extend(["/win32icon:" + str(self.input(ROOT / "Assets/Brand/AppIcon.ico")),
                         "/win32manifest:" + str(self.input(ROOT / "native-engine/windows/Native.manifest"))])
        argv.extend(self.input(p) for p in sources)
        self.run("compile-" + label, argv, command_inputs=[update_config])
        return self.output / (label + ".exe")

    def windows(self):
        media = ROOT / "native-engine/windows/media"
        self.input(media / "media_limits.h")
        self.input(media / "media_wait.h")
        crypto_products = self.pairing_crypto() if not self.media_only else []
        libs = ["d3d11.lib", "dxgi.lib", "mfplat.lib", "mf.lib", "mfuuid.lib", "ole32.lib",
                "oleaut32.lib", "uuid.lib", "user32.lib", "strmiids.lib"]
        common = ["/nologo", "/EHsc", "/std:c++17", "/O2", "/MT", "/W4", "/utf-8", "/DUNICODE", "/D_UNICODE",
                  "/D_WIN32_WINNT=0x0A00", "/I" + str(media)]
        parser_checks = self.output / "KnotNativeParserChecks.exe"
        self.msvc("compile-native-parser-checks", [*common, *map(self.input,
                  [media / "h264.cpp", media / "h264_parser_test.cpp"]), "/Fe:" + str(parser_checks)])
        self.run("native-parser-checks", [parser_checks], timeout=60)
        pacing_checks = self.output / "KnotNativePacingChecks.exe"
        self.msvc("compile-native-pacing-checks", [*common, self.input(media / "media_pacing_test.cpp"),
                  "/Fe:" + str(pacing_checks)])
        self.run("native-pacing-checks", [pacing_checks], timeout=60)
        activation_checks = self.output / "KnotNativeActivationChecks.exe"
        self.msvc("compile-native-activation-checks", [*common, self.input(media / "media_activation_test.cpp"),
                  "/Fe:" + str(activation_checks)])
        self.run("native-activation-checks", [activation_checks], timeout=60)
        self.input(media / "audio_convert.h")
        self.input(media / "kn_audio.h")
        audio_checks = self.output / "KnotNativeAudioConversionChecks.exe"
        self.msvc("compile-native-audio-conversion-checks", [*common, self.input(media / "audio_convert_test.cpp"),
                  "/Fe:" + str(audio_checks)])
        self.record_audio_conversion(audio_checks)
        wait_checks = self.output / "KnotNativeWaitChecks.exe"
        self.msvc("compile-native-wait-checks", [*common, self.input(media / "media_wait_test.cpp"),
                  "/Fe:" + str(wait_checks)])
        wait_record = self.output / "native-wait-checks.json"
        self.run("native-wait-checks", [wait_checks, "--json", wait_record], timeout=60)
        validate_wait_measurement(json.loads(wait_record.read_text()))
        cpp_record = self.record_cpp_checks()
        cpp = [media / n for n in ["media.cpp", "capture.cpp", "encoder.cpp", "h264.cpp", "audio.cpp"]]
        self.msvc("compile-native-media", [*common, "/LD", "/DKN_MEDIA_EXPORTS", *map(self.input, cpp),
                  "/Fe:" + str(self.output / "KnotNativeMedia.dll"), "/link", *libs])
        self.msvc("compile-native-codec-checks", [*common, *map(self.input, [media / "synthetic_codec_test.cpp",
                  media / "encoder.cpp", media / "h264.cpp"]), "/Fe:" + str(self.output / "KnotNativeMediaSynthetic.exe"),
                  "/link", *libs])
        fixture = self.output / "synthetic.h264"
        fixture_record = self.output / "synthetic-codec.json"
        self.run("native-synthetic-codec", [self.output / "KnotNativeMediaSynthetic.exe", "--software", fixture, fixture_record])
        native_record = json.loads(fixture_record.read_text())
        validate_codec_fixture(native_record, fixture, 320, 180, 30, 120, 2000000)
        fixture_4k = self.output / "synthetic-4k.h264"
        fixture_record_4k = self.output / "synthetic-codec-4k.json"
        self.run("native-media-synthetic-4k", [self.output / "KnotNativeMediaSynthetic.exe", "--software-4k",
                                             fixture_4k, fixture_record_4k], timeout=180)
        native_record_4k = json.loads(fixture_record_4k.read_text())
        validate_four_k_fixture(native_record_4k, fixture_4k, 30, 6)
        fixture_4k60 = self.output / "synthetic-4k60.h264"
        fixture_record_4k60 = self.output / "synthetic-4k60.json"
        self.run("native-media-synthetic-4k60", [self.output / "KnotNativeMediaSynthetic.exe", "--software-4k60",
                                               fixture_4k60, fixture_record_4k60], timeout=180)
        validate_four_k_fixture(json.loads(fixture_record_4k60.read_text()), fixture_4k60, 60, 12)
        fixture_reconfigure = self.output / "synthetic-reconfigure.h264"
        fixture_record_reconfigure = self.output / "synthetic-reconfigure.json"
        self.run("native-media-synthetic-reconfigure", [self.output / "KnotNativeMediaSynthetic.exe", "--software-reconfigure",
                  fixture_reconfigure, fixture_record_reconfigure], timeout=180)
        validate_reconfiguration_fixture(json.loads(fixture_record_reconfigure.read_text()), fixture_reconfigure)
        if self.media_only:
            return [self.output / "KnotNativeMedia.dll", fixture, fixture_record, fixture_4k, fixture_record_4k,
                    fixture_4k60, fixture_record_4k60, fixture_reconfigure, fixture_record_reconfigure,
                    wait_record, cpp_record, self.output / "native-audio-conversion-checks.json"]
        sources = sorted((ROOT / "native-engine/windows").glob("*.cs"))
        executable = self.csharp("Knot-Native-Preview", sources, "Knot.NativePreview.Program", "winexe")
        managed_crypto = self.csharp("KnotNativePairingBridgeChecks",
            sources + [self.input(ROOT / "native-engine/pairing/tests/ManagedCryptoChecks.cs")],
            "Knot.NativePreview.NativePairingBridgeChecks", "exe")
        managed_result = json.loads(self.run("native-pairing-managed-checks", [managed_crypto],
                                             timeout=120).decode("utf-8-sig"))
        if (managed_result.get("status") != "passed" or managed_result.get("checks") != 7 or
                managed_result.get("freshSyntheticOnly") is not True or
                any(managed_result.get(key) is not False for key in
                    ["networkInvoked", "captureInvoked", "actualInputInvoked"])):
            raise ValueError("Native pairing managed bridge did not pass its actual synthetic ABI checks")
        managed_record = self.output / "native-pairing-managed-checks.json"
        managed_record.write_text(json.dumps(managed_result, indent=2) + "\n")
        checks = self.csharp("KnotNativeChecks", sources + sorted((ROOT / "native-engine/windows/tests").glob("*.cs")),
                             "Knot.NativePreview.NativeChecks", "exe")
        public_certificate = self.output / "native-test-public.cer"
        public_pin = self.output / "native-test-public.sha256"
        persistent_certificate = self.output / "persistent-certificate.cer"
        persistent_pin = self.output / "persistent-certificate.sha256"
        # NativeChecks deliberately creates only a new, owned fixture file.
        public_certificate.unlink(missing_ok=True)
        public_pin.unlink(missing_ok=True)
        persistent_certificate.unlink(missing_ok=True)
        persistent_pin.unlink(missing_ok=True)
        file_vectors = self.output / "native-file-vectors.json"
        file_vectors.unlink(missing_ok=True)
        result = self.run("native-host-checks", [checks, "--export-certificate", public_certificate,
                          "--export-persistent-certificate", persistent_certificate],
                          timeout=300).decode("utf-8-sig").strip()
        parsed = json.loads(result)
        if (parsed.get("status") != "passed" or parsed.get("freshSyntheticOnly") is not True or
                parsed.get("actualCapture") is not False or parsed.get("actualSendInput") is not False or
                parsed.get("actualAudioCapture") is not False or parsed.get("actualAudioPlayback") is not False):
            raise ValueError("Native host checks must prove their fresh/inert capture and input scope")
        for key, minimum in [("actualFreshExplorerInputFixtures", 1), ("actualFreshExplorerOleFixtures", 1),
                             ("actualFreshTreeFixtures", 9), ("actualFreshTreeTlsFixtures", 28), ("actualPersistentCertificateFixtures", 3),
                             ("actualCrossProcessCertificateLeaseFixtures", 1), ("actualFreshAudioFixtures", 13),
                             ("actualFreshAudioTlsFixtures", 30), ("actualSyntheticAudioCaptureFixtures", 6),
                             ("actualFreshAudioHostFixtures", 3), ("actualFreshVideoControlTlsFixtures", 8)]:
            if type(parsed.get(key)) is not int or parsed[key] < minimum:
                raise ValueError("Native host folder/Explorer checks incomplete: " + key)
        (self.output / "native-host-checks.json").write_text(json.dumps(parsed, indent=2) + "\n")
        if public_pin.read_text().strip() != digest(public_certificate):
            raise ValueError("Fresh Windows certificate pin differs from exported public DER")
        if persistent_pin.read_text().strip() != digest(persistent_certificate):
            raise ValueError("Fresh production-path persistent certificate pin differs from public DER")
        validate_native_file_vectors(file_vectors)
        visuals = self.visual_directory()
        visual_fixture = ROOT / "native-engine/windows/tests/NativeVisualFixtures.cs"
        button_checks = ROOT / "native-engine/windows/tests/PreviewButtonPaintChecks.cs"
        visual_checks = self.csharp("KnotNativeVisualFixtures", sources + [visual_fixture, button_checks],
                                    "Knot.NativePreview.NativeVisualFixtures", "exe")
        brand_icon = self.input(ROOT / "Assets/Brand/AppIcon.ico")
        visual_inputs = [*sources, visual_fixture, button_checks, brand_icon]
        self.run("native-ui-visual-checks", [visual_checks, "--output", visuals, "--brand-icon", brand_icon],
                 timeout=180, command_inputs=[self.input(path) for path in visual_inputs])
        visual_record = self.record_visual_checks(visuals, visual_inputs)
        shutil.copy2(self.input(ROOT / "Assets/Brand/AppIcon.ico"), self.output / "AppIcon.ico")
        shutil.copy2(self.input(ROOT / "LICENSE"), self.output / "LICENSE")
        iscc = inno_compiler()
        self.run("native-installer", [iscc, "/DNativeOutput=" + str(self.output), "/DNativeVersion=" + VERSION,
                                       "/DNativeNumericVersion=" + NUMERIC_VERSION,
                                       self.input(ROOT / "native-engine/windows/Native.iss")])
        setup = self.output / ("Knot-Native-" + VERSION + "-windows-x64-setup.exe")
        if not setup.is_file():
            raise ValueError("Native installer output is missing")
        installer_metadata = self.output / "native-installer-metadata.json"
        installer_metadata.unlink(missing_ok=True)
        inspected = json.loads(self.run("native-installer-metadata", ["powershell.exe", "-NoProfile", "-NonInteractive",
            "-File", self.input(ROOT / "scripts/verify_native_installer.ps1"), "-Installer", setup,
            "-ExpectedVersion", VERSION, "-ExpectedNumericVersion", NUMERIC_VERSION], timeout=60).decode("utf-8-sig"))
        expected_parts = [int(part) for part in NUMERIC_VERSION.split(".")]
        if (inspected.get("status") != "passed" or inspected.get("productName") != "Knot Native Preview" or
                inspected.get("productVersion") != VERSION or inspected.get("fileVersion") != NUMERIC_VERSION or
                inspected.get("fileParts") != expected_parts or inspected.get("productParts") != expected_parts or
                inspected.get("inspectionOnly") is not True or inspected.get("installerExecuted") is not False):
            raise ValueError("Native installer version metadata differs from the checked preview version")
        installer_metadata.write_text(json.dumps(inspected, indent=2) + "\n")
        return [executable, self.output / "KnotNativeMedia.dll", setup, fixture, fixture_record, fixture_4k, fixture_record_4k,
                fixture_4k60, fixture_record_4k60, fixture_reconfigure, fixture_record_reconfigure,
                wait_record, self.output / "native-audio-conversion-checks.json",
                self.output / "native-host-checks.json", public_certificate, public_pin, persistent_certificate, persistent_pin, file_vectors, cpp_record, installer_metadata,
                visual_record, managed_record, *crypto_products]

    def finish(self, files):
        if source_snapshot(ROOT) != self.sources:
            raise ValueError("Source changed during native build")
        source = self.output / ("Knot-Native-" + VERSION + "-source.tar.gz")
        self.run("native-corresponding-source", ["git", "-c", "core.autocrlf=false", "-c", "core.eol=lf",
                 "archive", "--format=tar.gz", "--prefix=Knot-Native-source/", "--output", source, self.head])
        files = [*files, source, self.output / "NATIVE-INPUTS.json"]
        record = {"schema": 1, "version": VERSION, "platform": self.platform, "head": self.head,
                  "mode": "media-only" if self.media_only else "complete-experiment",
                  "checksPassed": True, "sourceManifest": self.sources, "invocations": self.commands,
                  "products": {p.name: {"sha256": digest(p), "bytes": p.stat().st_size} for p in files},
                  "scope": "Compiled independent engine plus fresh synthetic/TLS/codec checks; no production capture or input",
                  "acceptance": {"hardwareCaptureTested": False, "hardwareEncodeTested": False,
                                 "actualAudioCaptureTested": False, "actualAudioPlaybackTested": False,
                                 "realWindowsHomeTested": False, "twoDeviceStreamingTested": False,
                                 "trustedSigning": False, "productionFallbackModified": False}}
        (self.output / "NATIVE-BUILD.json").write_text(json.dumps(record, indent=2) + "\n")
        files.append(self.output / "NATIVE-BUILD.json")
        (self.output / "SHA256SUMS").write_text("".join(digest(p) + "  " + p.name + "\n" for p in files))
        print("Native experiment built and checked: " + str(self.output), flush=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--platform", required=True, choices=["macos", "windows"])
    parser.add_argument("--output", type=Path)
    parser.add_argument("--media-only", action="store_true", help="Compile Windows DLL and run synthetic codec only; no host app proof")
    args = parser.parse_args()
    if args.media_only and args.platform != "windows":
        parser.error("--media-only requires --platform windows")
    builder = Builder(args.platform, args.output or ROOT / "build/native-engine" / args.platform, args.media_only)
    builder.finish(builder.macos() if args.platform == "macos" else builder.windows())


if __name__ == "__main__":
    main()
