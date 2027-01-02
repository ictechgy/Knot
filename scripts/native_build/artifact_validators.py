# SPDX-License-Identifier: GPL-3.0-only
"""Pure filesystem, codec, timer, compiler, and PNG artifact validators for native builds."""
from pathlib import Path
import json
import os
import stat
import struct
import sys
import zlib

sys.dont_write_bytecode = True


def output_stat(path):
    """Inspect the entry, including broken links, without resolving its target."""
    try:
        return path.lstat()
    except FileNotFoundError:
        return None


def linked_output(info):
    # Junctions and other Windows reparse points need not be POSIX symlinks.
    return stat.S_ISLNK(info.st_mode) or bool(getattr(info, "st_file_attributes", 0) & 0x400)


def ordinary_output(info):
    return not linked_output(info) and stat.S_ISREG(info.st_mode) and info.st_nlink == 1


def remove_output_entry(path, stat_fn=None):
    """Remove owned scratch entries without descending through any kind of link."""
    stat_call = stat_fn or output_stat
    info = stat_call(path)
    if info is None:
        return
    if linked_output(info):
        if stat.S_ISDIR(info.st_mode) or getattr(info, "st_file_attributes", 0) & 0x10:
            path.rmdir()  # Windows directory reparse point; remove the entry only.
        else:
            path.unlink()
    elif stat.S_ISDIR(info.st_mode):
        for child in path.iterdir():
            remove_output_entry(child, stat_fn=stat_call)
        path.rmdir()
    else:
        path.unlink()


def validate_output_tree(path, stat_fn=None):
    stat_call = stat_fn or output_stat
    info = stat_call(path)
    if info is None:
        return
    if linked_output(info):
        raise ValueError("Linked or reparse native output is unsupported: " + str(path))
    if stat.S_ISDIR(info.st_mode):
        for child in path.iterdir():
            validate_output_tree(child, stat_fn=stat_call)
    elif not ordinary_output(info):
        raise ValueError("Non-regular or shared native output is unsupported: " + str(path))


EVIDENCE_SEAL_FILES = (
    "NATIVE-BUILD.json", "SHA256SUMS", "NATIVE-INPUTS.json", "native-ui-visual-checks.json",
    "native-cpp-checks.json", "native-host-checks.json", "native-installer-metadata.json",
    "native-pairing-crypto-checks.json", "native-pairing-managed-checks.json",
    "synthetic-codec.json", "synthetic-codec-4k.json", "synthetic-4k60.json", "synthetic-reconfigure.json",
    "native-wait-checks.json", "native-audio-conversion-checks.json", "native-ios-loopback-checks.json",
)


def prepare_output_workspace(output, root, stat_fn=None):
    stat_call = stat_fn or output_stat
    resolved_output = Path(os.path.abspath(output))
    if resolved_output == root or not resolved_output.is_relative_to(root / "build"):
        raise ValueError("Native outputs must be in this checkout's build directory")
    directory = root
    for part in resolved_output.relative_to(root).parts:
        directory = directory / part
        info = stat_call(directory)
        if info is not None and (linked_output(info) or not stat.S_ISDIR(info.st_mode)):
            raise ValueError("Linked, reparse or non-directory native build output is unsupported")
    marker = resolved_output / ".native-build-owned.json"
    marker_info = stat_call(marker)
    if marker_info is not None and not ordinary_output(marker_info):
        raise ValueError("Native build ownership marker must be an ordinary unshared file")
    if resolved_output.exists() and any(resolved_output.iterdir()) and marker_info is None:
        raise ValueError("Refusing an existing output directory without our ownership marker")
    resolved_output.mkdir(parents=True, exist_ok=True)
    if marker_info is not None:
        if json.loads(marker.read_text()) != {"owner": "KnotNativeBuild", "schema": 1}:
            raise ValueError("Native build ownership marker differs")
    else:
        marker.write_text(json.dumps({"owner": "KnotNativeBuild", "schema": 1}) + "\n")
    unsafe_seals = []
    for name in EVIDENCE_SEAL_FILES:
        path = resolved_output / name
        info = stat_call(path)
        if info is not None and stat.S_ISDIR(info.st_mode) and not linked_output(info):
            unsafe_seals.append(path)
        else:
            remove_output_entry(path, stat_fn=stat_call)
    if unsafe_seals:
        raise ValueError("Non-file native completion record is unsupported: " + str(unsafe_seals[0]))
    owned_directories = [resolved_output / name for name in ["evidence", "visuals"]]
    for directory in owned_directories:
        info = stat_call(directory)
        if info is not None and (linked_output(info) or not stat.S_ISDIR(info.st_mode)):
            raise ValueError("Linked or non-directory native evidence output is unsupported")
    for directory in owned_directories:
        remove_output_entry(directory, stat_fn=stat_call)
    for name in ["swift", "dmg-input"]:
        directory = resolved_output / name
        info = stat_call(directory)
        if info is not None and (linked_output(info) or not stat.S_ISDIR(info.st_mode)):
            raise ValueError("Linked or non-directory native scratch output is unsupported")
        remove_output_entry(directory, stat_fn=stat_call)
    validate_output_tree(resolved_output, stat_fn=stat_call)
    return resolved_output


def validate_wait_measurement(record):
    if (record.get("schema") != 1 or record.get("status") != "PASS" or
            record.get("freshSyntheticOnly") is not True or
            any(record.get(key) is not False for key in ["captureInvoked", "inputInvoked", "codecInvoked"]) or
            record.get("clock") != "QueryPerformanceCounter" or record.get("iterations") != 64 or
            record.get("requestedMicros") != 1000 or
            any(record.get(key) is not True for key in ["unstartedRejected", "expiredBudgetSkipped",
                "idempotentStartSingleHandle", "handlesRestored"])):
        raise ValueError("Wait evidence must identify fresh bounded timer measurement without device acceptance")
    for method in ["baselineSleep1", "ownedHighResolutionTimer"]:
        row = record.get(method)
        keys = ["p50Micros", "p95Micros", "maximumMicros", "totalMicros", "over16667Micros"]
        if (not isinstance(row, dict) or any(type(row.get(key)) is not int or row[key] < 0 for key in keys) or
                not row["p50Micros"] <= row["p95Micros"] <= row["maximumMicros"] <= row["totalMicros"] or
                row["totalMicros"] > 64 * row["maximumMicros"] or row["over16667Micros"] > 64):
            raise ValueError("Wait evidence must contain consistent measured timer distributions")


def decoded_every_frame(record, frames):
    # Claimed only after the real decoder returned every frame as a matching BGRA picture.
    return (record.get("decoderChecks") is True and type(record.get("decodedFrames")) is int and
            record["decodedFrames"] == frames)


def validate_codec_fixture(record, fixture, width, height, fps, frames, bitrate, *, budgets=False):
    profile = {"width": width, "height": height, "fps": fps, "bitrate": bitrate, "frames": frames}
    if (type(record.get("v")) is not int or record["v"] != 1 or record.get("synthetic") is not True or
            record.get("captureInvoked") is not False or record.get("hardwareEncoder") is not False or
            record.get("codec") != "h264-annexb" or
            any(type(record.get(key)) is not int or record[key] != value for key, value in profile.items()) or
            record.get("parserChecks") is not True or not budgets and not decoded_every_frame(record, frames) or
            type(record.get("keyframes")) is not int or not (1 if budgets else 2) <= record["keyframes"] <= frames or
            not fixture.is_file() or fixture.is_symlink() or not fixture.stat().st_size):
        raise ValueError("Codec evidence must prove its exact fresh software-only synthetic profile")
    if budgets and (record.get("encoderCapacity") != 2 or type(record.get("peakOutputScratchBytes")) is not int or
            not 0 <= record["peakOutputScratchBytes"] <= 24883200 or
            type(record.get("peakEncoderInFlight")) is not int or
            not 1 <= record["peakEncoderInFlight"] <= 2):
        raise ValueError("Codec evidence exceeds its bounded synthetic encoder budgets")


def validate_four_k_fixture(record, fixture, fps, frames):
    try:
        validate_codec_fixture(record, fixture, 3840, 2160, fps, frames, 40000000, budgets=True)
    except ValueError as error:
        raise ValueError("4K codec evidence must prove its exact fresh software-only synthetic profile") from error


def validate_reconfiguration_fixture(record, fixture):
    if (type(record.get("v")) is not int or record["v"] != 1 or
            record.get("synthetic") is not True or record.get("captureInvoked") is not False or
            record.get("hardwareEncoder") is not False or record.get("codec") != "h264-annexb" or
            any(record.get(key) is not True for key in ["parserChecks", "reconfigurationFixture", "drainChecks", "emptyDrainChecks"]) or
            type(record.get("frames")) is not int or record["frames"] != 36 or not decoded_every_frame(record, 36) or
            type(record.get("keyframes")) is not int or not 3 <= record["keyframes"] <= 36 or
            not fixture.is_file() or fixture.is_symlink() or not 0 < fixture.stat().st_size <= 64 * 1024 * 1024):
        raise ValueError("Reconfiguration evidence must prove three drained software-only synthetic epochs")
    segments, units = record.get("segments"), record.get("accessUnits")
    if not isinstance(segments, list) or len(segments) != 3 or not isinstance(units, list) or len(units) != 36:
        raise ValueError("Reconfiguration segment/AU count differs")
    profiles = [(320, 180, 30, 2000000), (640, 360, 60, 4000000), (320, 180, 30, 2000000)]
    offset, timestamp, keyframes = 0, 0, 0
    for epoch, (segment, profile) in enumerate(zip(segments, profiles)):
        expected = dict(epoch=epoch, width=profile[0], height=profile[1], fps=profile[2], bitrate=profile[3],
                        frames=12, firstSequence=epoch * 12 + 1)
        if (not isinstance(segment, dict) or any(type(segment.get(k)) is not int or segment[k] != v for k, v in expected.items()) or
                segment.get("drainComplete") is not True or segment.get("firstOutputIDR") is not True or
                type(segment.get("drainInFlight")) is not int or not 1 <= segment["drainInFlight"] <= 2):
            raise ValueError("Reconfiguration epoch/profile/drain contract differs")
        for index, unit in enumerate(units[epoch * 12:(epoch + 1) * 12]):
            sequence = epoch * 12 + index + 1
            if (not isinstance(unit, dict) or any(type(unit.get(k)) is not int for k in
                    ["sequence", "offset", "length", "flags", "timestampMicros", "epoch"]) or
                    unit["sequence"] != sequence or unit["epoch"] != epoch or unit["offset"] != offset or
                    not 1 <= unit["length"] <= 4194287 or unit["flags"] not in (0, 1) or
                    index == 0 and unit["flags"] != 1 or unit["timestampMicros"] <= timestamp):
                raise ValueError("Reconfiguration AU order, bounds or first IDR differs")
            offset += unit["length"]; timestamp = unit["timestampMicros"]; keyframes += unit["flags"]
    if offset != fixture.stat().st_size or keyframes != record["keyframes"]:
        raise ValueError("Reconfiguration AU byte coverage or keyframe count differs")


def inno_compiler():
    if "INNO_COMPILER" in os.environ:
        explicit = os.environ["INNO_COMPILER"]
        if not explicit or not Path(explicit).is_file():
            raise ValueError("Explicit INNO_COMPILER is not a compiler file; fix the override instead of falling back")
        return Path(explicit)
    candidates = [Path(os.environ[key]) / version / "ISCC.exe"
                  for key in ["ProgramFiles", "ProgramFiles(x86)"] if os.environ.get(key)
                  for version in ["Inno Setup 7", "Inno Setup 6"]]
    compiler = next((path for path in candidates if path.is_file()), None)
    if compiler is None:
        raise ValueError("Inno Setup compiler is required for the native experiment installer")
    return compiler


def png_dimensions(data):
    """Bound and validate a fresh fixture PNG without third-party image code."""
    if not 1024 <= len(data) <= 32 * 1024 * 1024 or data[:8] != b"\x89PNG\r\n\x1a\n":
        raise ValueError("UI fixture must be an ordinary nonempty PNG")
    at, dimensions, image_data, ended = 8, None, False, False
    while at < len(data):
        if at + 12 > len(data):
            raise ValueError("Truncated UI fixture PNG")
        size, kind = struct.unpack_from(">I4s", data, at)
        if size > 32 * 1024 * 1024 or at + 12 + size > len(data):
            raise ValueError("Oversized or truncated UI fixture PNG chunk")
        body = data[at + 8:at + 8 + size]
        if zlib.crc32(kind + body) & 0xffffffff != struct.unpack_from(">I", data, at + 8 + size)[0]:
            raise ValueError("UI fixture PNG checksum differs")
        if dimensions is None:
            if kind != b"IHDR" or size != 13:
                raise ValueError("UI fixture PNG has no initial dimensions")
            width, height = struct.unpack_from(">II", body)
            if not 320 <= width <= 8192 or not 240 <= height <= 8192 or width * height > 20_000_000:
                raise ValueError("UI fixture dimensions are outside the bounded preview scope")
            dimensions = width, height
        elif kind == b"IHDR":
            raise ValueError("Duplicate UI fixture PNG dimensions")
        if kind == b"IDAT":
            image_data = image_data or size > 0
        if kind == b"IEND":
            if size != 0 or at + 12 != len(data):
                raise ValueError("UI fixture PNG has trailing data")
            ended = True
            break
        at += 12 + size
    if not dimensions or not image_data or not ended:
        raise ValueError("UI fixture PNG is incomplete")
    return dimensions
