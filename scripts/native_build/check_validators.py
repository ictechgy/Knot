# SPDX-License-Identifier: GPL-3.0-only
"""Pairing provenance, host checks, and installer metadata validators."""
import re
import sys

sys.dont_write_bytecode = True

PINNED_BORINGSSL_COMMIT = "ed9209cff8b5a2fbc6c10050f29b3355048bda85"
PINNED_BORINGSSL_TREE = "81d696d1f8cbc5a4b635bac55105a6f97b7a538c"
PINNED_BORINGSSL_ARCHIVE_SHA256 = "4e3d008e36c65c7cfdde0909879e1b113cae8a8cbd6f445c22209a37c239fc16"

REQUIRED_HOST_CHECK_COUNTS = (
    ("actualFreshExplorerInputFixtures", 1),
    ("actualFreshExplorerOleFixtures", 1),
    ("actualFreshTreeFixtures", 9),
    ("actualFreshTreeTlsFixtures", 28),
    ("actualPersistentCertificateFixtures", 3),
    ("actualCrossProcessCertificateLeaseFixtures", 1),
    ("actualFreshAudioFixtures", 13),
    ("actualFreshAudioTlsFixtures", 30),
    ("actualSyntheticAudioCaptureFixtures", 6),
    ("actualFreshAudioHostFixtures", 3),
    ("actualFreshVideoControlTlsFixtures", 8),
)


def validate_pairing_provenance(provenance, sources):
    if (provenance.get("commit") != PINNED_BORINGSSL_COMMIT or
            provenance.get("tree") != PINNED_BORINGSSL_TREE or
            provenance.get("archive", {}).get("sha256") != PINNED_BORINGSSL_ARCHIVE_SHA256):
        raise ValueError("Native pairing crypto provenance differs from the pinned source")
    vendor_prefix = "native-engine/pairing/vendor/boringssl/"
    vendored = {
        key[len(vendor_prefix):]: value
        for key, value in sources.items()
        if key.startswith(vendor_prefix)
    }
    if not vendored or vendored != provenance.get("files"):
        raise ValueError("Native pairing vendor bytes differ from their complete pinned manifest")
    return vendored


def validate_pairing_crypto_checks(checked, upstream_bytes):
    if (checked.get("status") != "passed" or checked.get("freshSyntheticOnly") is not True or
            any(checked.get(key) is not False for key in ["networkInvoked", "captureInvoked", "actualInputInvoked"]) or
            checked.get("abiVersion") != 2 or type(checked.get("checks")) is not int or checked["checks"] < 85 or
            any(checked.get(key) is not True for key in
                ["hkdfKnownAnswer", "aesGcmKnownAnswer", "mutualConfirmation", "replayRejected"])):
        raise ValueError("Native pairing crypto checks did not prove the required synthetic contract")
    if not re.search(rb"\[\s*PASSED\s*\]\s+6 tests?\.", upstream_bytes):
        raise ValueError("Pinned upstream SPAKE2 checks did not complete all six tests")


def validate_managed_crypto_checks(managed_result):
    if (managed_result.get("status") != "passed" or managed_result.get("checks") != 7 or
            managed_result.get("freshSyntheticOnly") is not True or
            any(managed_result.get(key) is not False for key in
                ["networkInvoked", "captureInvoked", "actualInputInvoked"])):
        raise ValueError("Native pairing managed bridge did not pass its actual synthetic ABI checks")


def validate_host_checks(parsed):
    if (parsed.get("status") != "passed" or parsed.get("freshSyntheticOnly") is not True or
            parsed.get("actualCapture") is not False or parsed.get("actualSendInput") is not False or
            parsed.get("actualAudioCapture") is not False or parsed.get("actualAudioPlayback") is not False):
        raise ValueError("Native host checks must prove their fresh/inert capture and input scope")
    for key, minimum in REQUIRED_HOST_CHECK_COUNTS:
        if type(parsed.get(key)) is not int or parsed[key] < minimum:
            raise ValueError("Native host folder/Explorer checks incomplete: " + key)


def validate_installer_metadata(inspected, version, numeric_version):
    expected_parts = [int(part) for part in numeric_version.split(".")]
    if (inspected.get("status") != "passed" or inspected.get("productName") != "Knot Native Preview" or
            inspected.get("productVersion") != version or inspected.get("fileVersion") != numeric_version or
            inspected.get("fileParts") != expected_parts or inspected.get("productParts") != expected_parts or
            inspected.get("inspectionOnly") is not True or inspected.get("installerExecuted") is not False):
        raise ValueError("Native installer version metadata differs from the checked preview version")
