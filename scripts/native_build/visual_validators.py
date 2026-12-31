# SPDX-License-Identifier: GPL-3.0-only
"""Visual fixture report validation extracted from scripts/build_native_engine.py."""
from pathlib import Path
import hashlib
import json
import re
import sys

sys.dont_write_bytecode = True
from native_build.artifact_validators import png_dimensions

MACOS_REQUIRED_VISUALS = frozenset(
    "mac-" + name + ".png"
    for name in [
        "idle", "reviewed", "approval", "streaming", "input-paused", "failed", "help", "compact", "dark",
        "fullscreen-text-rejected", "searching", "empty", "nearby", "number", "number-working", "number-error",
        "nearby-compact", "number-compact", "number-dark", "help-compact", "files", "files-compact",
        "files-fullscreen", "files-working", "files-error", "files-empty", "saved-devices",
        "saved-devices-compact", "number-remembered", "work-tools", "files-complete", "files-retry",
        "certificate-policy", "certificate-pin-mismatch", "audio-on", "audio-muted", "audio-unavailable",
        "audio-on-compact", "audio-muted-compact", "audio-unavailable-compact", "audio-connecting",
        "audio-connecting-compact", "fullscreen-audio-connecting-controls", "wake-reconnect",
        "wake-reconnect-compact", "sleep-recovery-compact", "storage-error", "storage-error-compact",
        "storage-streaming", "storage-streaming-compact", "fullscreen-storage-error",
        "fullscreen-storage-error-controls", "fullscreen-audio-on-controls", "fullscreen-audio-muted-controls",
        "fullscreen-audio-unavailable-controls", "video-settings", "video-settings-compact",
        "video-settings-dark", "video-streaming", "video-paused-auto", "video-paused-manual-compact",
        "fullscreen-video-applying", "fullscreen-video-paused", "video-rollback-settings",
        "video-unsupported-settings",
    ]
)

WINDOWS_REQUIRED_VISUALS = frozenset(
    "windows-" + name + ".png"
    for name in [
        "idle", "invitation", "request", "preparing", "sharing", "failure", "help",
        "short-idle", "short-code", "short-code-compact", "short-help-compact",
        "short-idle-scale150", "short-idle-scale200", "files-sharing", "files-sharing-compact",
        "files-unavailable", "certificate-migration", "certificate-migration-compact",
        "audio-ready", "audio-ready-compact", "audio-sharing", "audio-sharing-scale200",
    ]
)


def validate_visual_checks_report(platform, version, directory):
    report_path = Path(directory) / "visual-checks.json"
    if not report_path.is_file() or report_path.is_symlink() or report_path.stat().st_size > 2 * 1024 * 1024:
        raise ValueError("Fresh UI renderer report is missing or unsafe")
    raw = report_path.read_bytes()
    report = json.loads(raw.decode("utf-8-sig"))
    false_flags = [
        "productionEntryInvoked", "networkInvoked", "clipboardInvoked",
        "certificateCreationInvoked", "captureInvoked", "actualInputInvoked",
        "screenCaptureInvoked", "existingUserUIRead",
    ]
    if (report.get("schema") != 1 or report.get("status") != "passed" or
            report.get("freshSyntheticOnly") is not True or
            any(report.get(flag) is not False for flag in false_flags) or
            type(report.get("syntheticWindowsShown")) is not bool or
            (platform == "macos" and report.get("syntheticWindowsShown") is not False) or
            report.get("visualAcceptance") != "manual-review-required" or
            not isinstance(report.get("renderMethod"), str) or not report["renderMethod"].strip()):
        raise ValueError("UI checks must identify fresh synthetic rendering without production effects")
    if platform == "windows":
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
    if platform == "macos" and (type(report.get("fileAdaptersInvoked")) is not int or report["fileAdaptersInvoked"] != 0):
        raise ValueError("Mac UI checks must measure zero file adapter invocations")
    if platform == "macos" and (report.get("audioDeviceInvoked") is not False or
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
        if row.get("appBuildVersion") != version:
            raise ValueError("UI fixture must show the exact source build")
        if platform == "windows" and row.get("buildVersionVisible") is not True:
            raise ValueError("Windows UI must keep its full build version visible")
        if platform == "macos" and "storage-" in name and row.get("storageWarningVisible") is not True:
            raise ValueError("Mac storage fixture must retain its recovery warning")
        if platform == "macos" and name.startswith(("mac-video-", "mac-fullscreen-video-")):
            if row.get("videoControlVisible") is not True or row.get("videoControlSyntheticOnly") is not True:
                raise ValueError("Video control UI state must use the inert negotiated model")
            expected_paused = "paused" in name
            expected_applying = "applying" in name
            if row.get("videoControlPaused") is not expected_paused or row.get("videoControlApplying") is not expected_applying:
                raise ValueError("Video pause/applying UI differs from authored state")
        image = Path(directory) / name
        if not image.is_file() or image.is_symlink() or image.stat().st_size > 32 * 1024 * 1024:
            raise ValueError("UI fixture image is missing or unsafe")
        data = image.read_bytes()
        width, height = png_dimensions(data)
        if (row.get("sha256") != hashlib.sha256(data).hexdigest() or row.get("bytes") != len(data) or
                row.get("width") != width or row.get("height") != height):
            raise ValueError("UI fixture image bytes differ from the renderer report")
    required = MACOS_REQUIRED_VISUALS if platform == "macos" else WINDOWS_REQUIRED_VISUALS
    if not required.issubset(names):
        raise ValueError("UI fixture omitted a required task state")
    return raw, report
