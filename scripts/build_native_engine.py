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
    prepare_output_workspace,
    remove_output_entry as _remove_output_entry,
    validate_codec_fixture,
    validate_four_k_fixture,
    validate_output_tree as _validate_output_tree,
    validate_reconfiguration_fixture,
    validate_wait_measurement,
)
from native_build.check_validators import (
    validate_host_checks,
    validate_installer_metadata,
    validate_managed_crypto_checks,
    validate_pairing_crypto_checks,
    validate_pairing_provenance,
)
from native_build.ios_loopback import run_ios_loopback
from native_build.pairing_builder import build_pairing_crypto
from native_build.visual_validators import validate_visual_checks_report
from native_build.windows_toolchains import core_sources, run_csharp, run_msvc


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
        # Single-writer owned build workspace; check pre-existing entries before
        # any compiler/copy writes and start a fresh evidence epoch.
        self.output = prepare_output_workspace(output, ROOT, stat_fn=output_stat)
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
        raw, report = validate_visual_checks_report(self.platform, VERSION, directory)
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
        return build_pairing_crypto(self, ROOT, digest)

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
        ios_record = run_ios_loopback(self, ROOT, swift_environment, digest)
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
        return [zip_path, dmg, cpp_record, self.output / "native-audio-conversion-checks.json", ios_record, visual_record, *crypto_products]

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
        return run_msvc(self, label, arguments)

    def csharp(self, label, sources, main, target):
        return run_csharp(self, ROOT, label, sources, main, target, write_native_update_resource)

    def windows(self):
        media = ROOT / "native-engine/windows/media"
        self.input(media / "media_limits.h")
        self.input(media / "media_wait.h")
        self.input(media / "kn_decoder.h")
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
        cpp = [media / n for n in ["media.cpp", "capture.cpp", "encoder.cpp", "h264.cpp", "audio.cpp", "decoder.cpp"]]
        self.msvc("compile-native-media", [*common, "/LD", "/DKN_MEDIA_EXPORTS", *map(self.input, cpp),
                  "/Fe:" + str(self.output / "KnotNativeMedia.dll"), "/link", *libs])
        self.msvc("compile-native-codec-checks", [*common, *map(self.input, [media / "synthetic_codec_test.cpp",
                  media / "encoder.cpp", media / "decoder.cpp", media / "h264.cpp"]), "/Fe:" + str(self.output / "KnotNativeMediaSynthetic.exe"),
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
        # Compiler proof only, never shipped: the host core builds without WinForms or
        # Drawing. The app stays one file because its updater copies and runs just the exe.
        self.csharp("KnotNativeCore", core_sources(sources), None, "library")
        executable = self.csharp("Knot-Native-Preview", sources, "Knot.NativePreview.Program", "winexe")
        managed_crypto = self.csharp("KnotNativePairingBridgeChecks",
            sources + [self.input(ROOT / "native-engine/pairing/tests/ManagedCryptoChecks.cs")],
            "Knot.NativePreview.NativePairingBridgeChecks", "exe")
        managed_result = json.loads(self.run("native-pairing-managed-checks", [managed_crypto],
                                             timeout=120).decode("utf-8-sig"))
        validate_managed_crypto_checks(managed_result)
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
        validate_host_checks(parsed)
        (self.output / "native-host-checks.json").write_text(json.dumps(parsed, indent=2) + "\n")
        if public_pin.read_text().strip() != digest(public_certificate):
            raise ValueError("Fresh Windows certificate pin differs from exported public DER")
        if persistent_pin.read_text().strip() != digest(persistent_certificate):
            raise ValueError("Fresh production-path persistent certificate pin differs from public DER")
        validate_native_file_vectors(file_vectors)
        visuals = self.visual_directory()
        visual_fixture = ROOT / "native-engine/windows/tests/NativeVisualFixtures.cs"
        button_checks = ROOT / "native-engine/windows/tests/PreviewButtonPaintChecks.cs"
        form_fixture = ROOT / "native-engine/windows/tests/PreviewFormFixture.cs"
        visual_checks = self.csharp("KnotNativeVisualFixtures", sources + [visual_fixture, button_checks, form_fixture],
                                    "Knot.NativePreview.NativeVisualFixtures", "exe")
        brand_icon = self.input(ROOT / "Assets/Brand/AppIcon.ico")
        visual_inputs = [*sources, visual_fixture, button_checks, form_fixture, brand_icon]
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
        validate_installer_metadata(inspected, VERSION, NUMERIC_VERSION)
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
