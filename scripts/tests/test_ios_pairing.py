# SPDX-License-Identifier: GPL-3.0-only
"""iOS pairing cross-build, loopback record and SDK typecheck rules. Needs no CMake and no iOS SDK."""
from pathlib import Path
from unittest import mock
import contextlib
import io
import os
import sys
import tempfile
import unittest

sys.dont_write_bytecode = True
ROOT = Path(__file__).resolve().parents[2]
sys.path[:0] = [str(ROOT / "scripts"), str(ROOT)]
from native_build import ios_loopback, ios_pairing
from scripts.harness import ios_checks

GREEN = "✔ Test first() passed after 0.1 seconds.\n✔ Test second() passed after 0.1 seconds.\n"
TOTAL = "✔ Test run with 2 tests in 1 suite passed after 0.2 seconds.\n"


class TemporaryCase(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.base = Path(temporary.name).resolve()
        self.root = self.base / "repo"
        self.root.mkdir()


class CommandLineTests(unittest.TestCase):
    def test_sdk_and_output_are_required_and_limited(self):
        parsed = ios_pairing.parse(["--sdk", "iphoneos", "--output", "/tmp/out"])
        self.assertEqual((parsed.sdk, parsed.output, parsed.cmake), ("iphoneos", Path("/tmp/out"), None))
        for argv in ([], ["--sdk", "iphoneos"], ["--output", "/tmp/out"],
                     ["--sdk", "macosx", "--output", "/tmp/out"]):
            with self.subTest(argv=argv), contextlib.redirect_stderr(io.StringIO()):
                with self.assertRaises(SystemExit):
                    ios_pairing.parse(argv)

    def test_cmake_gets_every_ios_setting_explicitly(self):
        arguments = ios_pairing.configure_arguments("cmake", "src", "out", "/X/iPhoneOS18.0.sdk")
        self.assertEqual(arguments[:5], ["cmake", "-S", "src", "-B", "out"])
        for wanted in ("-DCMAKE_SYSTEM_NAME=iOS", "-DCMAKE_OSX_SYSROOT=/X/iPhoneOS18.0.sdk",
                       "-DCMAKE_OSX_ARCHITECTURES=arm64", "-DCMAKE_OSX_DEPLOYMENT_TARGET=18.0",
                       "-DCMAKE_BUILD_TYPE=Release", "-DOPENSSL_NO_ASM=ON", "-DBUILD_SHARED_LIBS=OFF"):
            self.assertEqual(arguments.count(wanted), 1, wanted)

    def test_flags_of_the_calling_shell_do_not_reach_the_build(self):
        done = mock.Mock(returncode=0, stdout=b"ok")
        with mock.patch.dict(os.environ, {"CFLAGS": "-DX", "SDKROOT": "/wrong", "PATH": "/usr/bin"}):
            with mock.patch.object(ios_pairing.subprocess, "run", return_value=done) as run:
                self.assertEqual(ios_pairing.run(["tool"]), "ok")
        environment = run.call_args.kwargs["env"]
        self.assertEqual(environment["PATH"], "/usr/bin")
        self.assertFalse({"CFLAGS", "SDKROOT"} & set(environment))

    def test_missing_or_old_cmake_is_refused(self):
        with self.assertRaisesRegex(ValueError, "required"):
            ios_pairing.find_cmake("/missing/cmake")
        with mock.patch.object(ios_pairing, "run", return_value="cmake version 3.21.9"):
            with self.assertRaisesRegex(ValueError, "3.22"):
                ios_pairing.find_cmake(sys.executable)


class SdkTests(TemporaryCase):
    def test_sysroot_must_exist_and_belong_to_the_sdk(self):
        phone = self.base / "iPhoneOS18.0.sdk"
        phone.mkdir()
        self.assertEqual(ios_pairing.check_sysroot("iphoneos", str(phone) + "\n"), phone)
        for sdk, text in (("iphonesimulator", str(phone)), ("iphoneos", ""), ("iphoneos", phone.name),
                          ("iphoneos", str(self.base / "iPhoneOS19.0.sdk"))):
            with self.subTest(sdk=sdk, text=text), self.assertRaises(ValueError):
                ios_pairing.check_sysroot(sdk, text)

    def test_every_object_must_match_architecture_platform_and_version(self):
        good = " platform 7\n    minos 18.0\n platform 7\n    minos 18.0\n"
        self.assertEqual(ios_pairing.check_library("iphonesimulator", "x.a", "arm64\n", good), 2)
        for sdk, archs, text in (("iphoneos", "arm64", good), ("iphonesimulator", "x86_64 arm64", good),
                                 ("iphonesimulator", "arm64", good.replace("18.0", "26.0", 1)),
                                 ("iphonesimulator", "arm64", good + " platform 1\n"),
                                 ("iphonesimulator", "arm64", "")):
            with self.subTest(sdk=sdk, archs=archs, text=text), self.assertRaises(ValueError):
                ios_pairing.check_library(sdk, "x.a", archs, text)


class OutputTests(TemporaryCase):
    def check(self, path, sdk="iphoneos"):
        return ios_pairing.check_output(path, sdk, root=self.root)

    def test_output_never_lands_in_the_tracked_tree(self):
        self.assertEqual(self.check(self.base / "out"), self.base / "out")
        self.assertEqual(self.check(self.root / "build/ios"), self.root / "build/ios")
        for relative in (".", "build", "native-engine/ios/out", "build/../native-engine", ".build/x", "build/.build/x"):
            with self.subTest(relative=relative), self.assertRaises(ValueError):
                self.check(self.root / relative)

    def test_links_are_refused(self):
        real = self.base / "real"
        real.mkdir()
        (self.base / "link").symlink_to(real, target_is_directory=True)
        with self.assertRaisesRegex(ValueError, "Linked"):
            self.check(self.base / "link")
        (self.base / "tree").symlink_to(self.root, target_is_directory=True)
        with self.assertRaisesRegex(ValueError, "inside the repository"):
            self.check(self.base / "tree/native-engine")
        (real / ios_pairing.MARKER).write_text(ios_pairing.marker_text("iphoneos"))
        (real / "cmake").symlink_to(self.root, target_is_directory=True)
        with self.assertRaisesRegex(ValueError, "Linked"):
            self.check(real)

    def test_only_an_own_directory_of_the_same_sdk_is_reused(self):
        out = self.base / "out"
        out.mkdir()
        self.check(out)
        (out / "photo.jpg").write_text("not ours")
        with self.assertRaisesRegex(ValueError, "did not create"):
            self.check(out)
        (out / ios_pairing.MARKER).write_text(ios_pairing.marker_text("iphoneos"))
        self.assertEqual(self.check(out), out)
        with self.assertRaisesRegex(ValueError, "another SDK"):
            self.check(out, sdk="iphonesimulator")
        self.assertEqual((out / "photo.jpg").read_text(), "not ours")


class LoopbackRecordTests(unittest.TestCase):
    def test_declared_tests_are_counted_and_cannot_be_switched_off(self):
        source = "@Test func first() {}\n    @Test func second() async throws {}\n"
        self.assertEqual(ios_loopback.declared_tests(source), ["first", "second"])
        for bad in ("", source + "@Test func first() {}", source + "@Test(.disabled()) func third() {}",
                    source + "@Test @MainActor func third() {}"):
            with self.subTest(bad=bad), self.assertRaises(ValueError):
                ios_loopback.declared_tests(bad)
        shipped = "".join(path.read_text(encoding="utf-8") for path in (ROOT / ios_loopback.TESTS).glob("*.swift"))
        self.assertGreaterEqual(len(ios_loopback.declared_tests(shipped)), 12)

    def test_a_green_exit_needs_every_test(self):
        ios_loopback.validate_loopback_output(["first", "second"], (GREEN + TOTAL).encode())
        for names, text in ((["first", "second"], GREEN), (["first", "second", "third"], GREEN + TOTAL),
                            (["first"], GREEN + TOTAL), (["first", "second"], TOTAL),
                            (["first", "second"], "➜ Test third() skipped\n" + GREEN + TOTAL)):
            with self.subTest(names=names, text=text), self.assertRaises(ValueError):
                ios_loopback.validate_loopback_output(names, text.encode())


class TypecheckStepTests(TemporaryCase):
    def steps(self, failing=None, system="Darwin"):
        calls = []

        def run_step(_root, run_dir, step, argv, **_options):
            calls.append((step, argv))
            log = run_dir / "steps" / step / "stdout.log"
            log.parent.mkdir(parents=True)
            log.write_text("/X/iPhoneSimulator18.0.sdk\n")
            return {"id": step, "status": "FAIL" if step == failing else "PASS"}

        with tempfile.TemporaryDirectory() as run_dir, contextlib.redirect_stdout(io.StringIO()) as shown:
            with mock.patch.object(ios_checks.platform, "system", return_value=system):
                result = ios_checks.run_ios_typecheck(ROOT, Path(run_dir), run_step)
        return result, calls, shown.getvalue()

    def test_core_and_app_are_checked_with_every_source(self):
        result, calls, _ = self.steps()
        self.assertEqual([step["id"] for step in result],
                         ["ios-typecheck-sdk", "ios-typecheck-core", "ios-typecheck-app"])
        for _, argv in calls[1:]:
            self.assertIn("arm64-apple-ios18.0-simulator", argv)
            self.assertEqual(argv[argv.index("-swift-version") + 1], "6")
        self.assertTrue(any(part.endswith("/PairingCrypto.swift") for part in calls[1][1]))
        names = {Path(part).name for part in calls[2][1] if part.endswith(".swift")}
        self.assertEqual(names, {p.name for p in (ROOT / "native-engine/ios/Sources/KnotNativeIOS").iterdir()})

    def test_failure_is_kept_and_only_other_systems_skip_aloud(self):
        for failing, count in (("ios-typecheck-sdk", 1), ("ios-typecheck-core", 2), ("ios-typecheck-app", 3)):
            result, _, _ = self.steps(failing=failing)
            self.assertEqual((len(result), result[-1]["status"]), (count, "FAIL"))
        result, calls, shown = self.steps(system="Linux")
        self.assertEqual((result, calls), ([], []))
        self.assertIn("skipped", shown)


if __name__ == "__main__":
    unittest.main()
