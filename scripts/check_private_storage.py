#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-only
"""Exercise production private storage using only fresh synthetic /private/tmp files.

The vendor package-private implementation and loader are source-extracted, with
in-memory defaults/crypto stand-ins. No UserDefaults, Keychain, GUI, network, or
existing credentials are accessed. A keygen wrapper records invocation, and only
runs the real tool after all unsafe-path tests have proved the gate stays closed.
"""
from pathlib import Path
import os
import subprocess
import sys
import tempfile

sys.dont_write_bytecode = True
from private_storage_rules import STORAGE_RULES

ROOT = Path(__file__).resolve().parent.parent
if sys.platform != "darwin":
    raise SystemExit("private-storage checks require Darwin extended ACLs")

# One Swift source file; its helpers and storage rules are in private_storage_rules.py.
HARNESS = STORAGE_RULES + r'''// A published identity must never become a fresh install, even if every file is gone.
for hasPEMs in [false, true] {
    let base = try fresh("published-missing-\(hasPEMs)")
    if hasPEMs {
        try FileIdentityStore.write(Data("CERT".utf8), account: IdentityManager.accountCert, base: base)
        try FileIdentityStore.write(Data("KEY".utf8), account: IdentityManager.accountKey, base: base)
    }
    let manager = IdentityManager(base)
    manager.defaults!.set(IdentityManager.fileStorageVersion, forKey: IdentityManager.fileStorageFlag)
    manager.defaults!.set("LEGACY-CERT", forKey: IdentityKey.certificate)
    manager.defaults!.set("LEGACY-KEY", forKey: IdentityKey.privateKey)
    try incomplete("published identity missing components") { _ = try manager.load() }
    try expect(manager.generations == 0 && manager.uidGenerations == 0 && manager.cached == nil,
               "published identity regenerated or cached replacement material")
    try expect(manager.defaults!.string(forKey: IdentityKey.privateKey) == "LEGACY-KEY" &&
               manager.defaults!.integer(forKey: IdentityManager.fileStorageFlag) == IdentityManager.fileStorageVersion,
               "refusal changed recovery defaults or initialized flag")
    try expect(try FileIdentityStore.read(account: IdentityManager.accountUID, base: base) == nil,
               "refusal wrote a replacement UID")
    try expect(try FileIdentityStore.read(account: IdentityManager.accountKey, base: base) == (hasPEMs ? Data("KEY".utf8) : nil),
               "refusal changed existing or absent key bytes")
}
let legacyPEMs = try fresh("unpublished-pems")
try FileIdentityStore.write(Data("CERT".utf8), account: IdentityManager.accountCert, base: legacyPEMs)
try FileIdentityStore.write(Data("KEY".utf8), account: IdentityManager.accountKey, base: legacyPEMs)
let legacyManager = IdentityManager(legacyPEMs)
try expect(try legacyManager.load().certPEM == "CERT" && legacyManager.generations == 0 && legacyManager.uidGenerations == 1,
           "unpublished migration no longer preserves its valid PEM pair")
// Missing material has a distinct recovery error. Exercise every refused subset
// of the three components, preserving both file bytes and in-memory defaults.
// Mask 0 without a flag is a fresh install; mask 3 without a flag remains the
// explicit valid-PEM legacy migration above. Neither contract changes here.
let components = [(IdentityManager.accountCert, Data("CERT".utf8)),
                  (IdentityManager.accountKey, Data("KEY".utf8)),
                  (IdentityManager.accountUID, Data("UID".utf8))]
for established in [false, true] {
    for mask in 0..<7 where established || (mask != 0 && mask != 3) {
        let base = try fresh("incomplete-matrix-\(established)-\(mask)")
        for (index, component) in components.enumerated() where mask & (1 << index) != 0 {
            try FileIdentityStore.write(component.1, account: component.0, base: base)
        }
        let manager = IdentityManager(base)
        if established { manager.defaults!.set(IdentityManager.fileStorageVersion, forKey: IdentityManager.fileStorageFlag) }
        manager.defaults!.set("RECOVERY-CERT", forKey: IdentityKey.certificate)
        manager.defaults!.set("RECOVERY-KEY", forKey: IdentityKey.privateKey)
        manager.defaults!.set("RECOVERY-UID", forKey: IdentityKey.uniqueID)
        manager.defaults!.set("unrelated", forKey: "other-setting")
        let beforeDefaults = NSDictionary(dictionary: manager.defaults!.values)
        let beforeEntries = try FileManager.default.contentsOfDirectory(atPath: base.path)
        try incomplete("component mask \(mask), established \(established)") { _ = try manager.load() }
        try expect(manager.generations == 0 && manager.uidGenerations == 0 && manager.cached == nil,
                   "incomplete identity generated or cached replacement material")
        try expect(beforeDefaults.isEqual(NSDictionary(dictionary: manager.defaults!.values)),
                   "incomplete identity changed defaults or initialized flag")
        try expect(try FileManager.default.contentsOfDirectory(atPath: base.path) == beforeEntries,
                   "incomplete identity created or removed a storage directory")
        for (index, component) in components.enumerated() {
            let expected: Data? = mask & (1 << index) != 0 ? component.1 : nil
            try expect(try FileIdentityStore.read(account: component.0, base: base) == expected,
                       "incomplete identity changed existing or absent component bytes")
        }
    }
}
// Invalid bytes remain unsafeStorage even when a different component is missing.
for (index, component) in [(IdentityManager.accountCert, Data()),
                            (IdentityManager.accountKey, Data([0xff])),
                            (IdentityManager.accountUID, Data(" \n".utf8))].enumerated() {
    let base = try fresh("malformed-partial-\(index)")
    try FileIdentityStore.write(component.1, account: component.0, base: base)
    let manager = IdentityManager(base)
    try refused("malformed partial bytes") { _ = try manager.load() }
    try expect(manager.generations == 0 && manager.uidGenerations == 0,
               "malformed partial identity regenerated material")
    try expect(try FileIdentityStore.read(account: component.0, base: base) == component.1,
               "malformed partial bytes changed")
}
// Valid UTF-8 can still fail PEM parsing, RSA strength, or cert/key matching.
// Both local validation boundaries must preserve all material and defaults.
let validationCases: [(String, String, String, FixtureValidationFailure)] = [
    ("bad-cert", "NOT-A-CERTIFICATE", "KEY", .unsafeStorage),
    ("bad-key", "CERT", "NOT-A-PRIVATE-KEY", .unsafeStorage),
    ("weak-cert", "WEAK-CERT", "KEY", .unsafeStorage),
    ("weak-key", "CERT", "WEAK-KEY", .unsafeStorage),
    ("mismatch", "CERT", "MISMATCHED-KEY", .unsafeStorage),
    ("unexpected", "UNEXPECTED-ERROR", "KEY", .unexpected),
    ("noncrypto", "NONCRYPTO-ERROR", "KEY", .nonCrypto),
]
for (name, cert, key, expectedFailure) in validationCases {
    for version in [0, 1] {
        for prewrite in [false, true] {
            let label = "\(name), flag \(version), prewrite \(prewrite)"
            let base = try fresh("pem-validation-\(name)-\(version)-\(prewrite)")
            let stored = [(IdentityManager.accountCert, Data((prewrite ? "CERT" : cert).utf8)),
                          (IdentityManager.accountKey, Data((prewrite ? "KEY" : key).utf8)),
                          (IdentityManager.accountUID, Data("UID".utf8))]
            for (account, bytes) in stored { try FileIdentityStore.write(bytes, account: account, base: base) }
            let manager = IdentityManager(base)
            manager.defaults!.set(version, forKey: IdentityManager.fileStorageFlag)
            manager.defaults!.set("RECOVERY-CERT", forKey: IdentityKey.certificate)
            manager.defaults!.set("RECOVERY-KEY", forKey: IdentityKey.privateKey)
            manager.defaults!.set("RECOVERY-UID", forKey: IdentityKey.uniqueID)
            manager.defaults!.set("unrelated", forKey: "other-setting")
            let beforeDefaults = NSDictionary(dictionary: manager.defaults!.values)
            let directory = base.appendingPathComponent("Glimmer/Identity")
            let beforeEntries = try FileManager.default.contentsOfDirectory(atPath: directory.path).sorted()
            try validationFailure(expectedFailure, label) {
                if prewrite {
                    try manager.writeIdentityToFileStore(.init(uniqueID: "REPLACEMENT-UID", certPEM: cert, keyPEM: key))
                } else {
                    _ = try manager.load()
                }
            }
            try expect(manager.generations == 0 && manager.uidGenerations == 0 && manager.cached == nil,
                       "local PEM refusal generated or cached replacement material: \(label)")
            try expect(beforeDefaults.isEqual(NSDictionary(dictionary: manager.defaults!.values)),
                       "local PEM refusal changed defaults or initialized flag: \(label)")
            try expect(try FileManager.default.contentsOfDirectory(atPath: directory.path).sorted() == beforeEntries,
                       "local PEM refusal changed storage entries: \(label)")
            for (account, bytes) in stored {
                try expect(try FileIdentityStore.read(account: account, base: base) == bytes,
                           "local PEM refusal changed component bytes: \(label)")
            }
        }
    }
}
// Abruptly kill real child processes after every staged file, before publication,
// and after publication. No stack unwinding/cleanup runs in these children.
for emptyDestination in [false, true] {
    for point in ["after-stage-1", "after-stage-2", "after-stage-3", "before-publish", "after-publish"] {
        for killed in [false, true] {
            let label = "\(emptyDestination)-\(point)-\(killed)"
            let base = try fresh("fresh-publication-" + label)
            if emptyDestination { _ = try identityRoot(base) }
            try publicationChild(base, (killed ? "crash-" : "throw-") + point, killed: killed)
            let published = point == "after-publish"
            try expect(try canonicalBytes(base) == (published ? generatedComponents : [nil, nil, nil]),
                       "crash/failure exposed partial canonical identity: \(label)")
            let glimmer = base.appendingPathComponent("Glimmer")
            let stages = try FileManager.default.contentsOfDirectory(atPath: glimmer.path).filter { $0.hasPrefix(".identity-") }
            try expect(stages.count == (killed && !published ? 1 : 0), "wrong retained stage count: \(label)")
            var orphanBytes: [String: Data] = [:]
            if let stageName = stages.first {
                let stageURL = glimmer.appendingPathComponent(stageName)
                let stageFD = try IdentityPrivateStorage.directory(stageURL, create: false)!
                defer { close(stageFD) }
                let entries = try IdentityPrivateStorage.entries(stageFD)
                try expect(entries.isSubset(of: [FileIdentityStore.certFileName, FileIdentityStore.keyFileName, FileIdentityStore.uidFileName]),
                           "crash orphan contains unexpected files")
                for name in entries {
                    let bytes = try IdentityPrivateStorage.read(stageFD, name: name, maximumBytes: name == FileIdentityStore.uidFileName ? 4096 : 64 * 1024)!
                    orphanBytes[stageName + "/" + name] = bytes
                }
                try expect(entries.count == (point == "after-stage-1" ? 1 : point == "after-stage-2" ? 2 : 3),
                           "crash did not occur at the requested stage boundary")
            }
            if emptyDestination && !published {
                let empty = try IdentityPrivateStorage.directory(base.appendingPathComponent("Glimmer/Identity"), create: false)!
                defer { close(empty) }
                try expect(try IdentityPrivateStorage.entries(empty).isEmpty, "failed publication replaced/filled empty destination")
            }
            let retry = IdentityManager(base)
            _ = try retry.load()
            try expect(retry.generations == (published ? 0 : 1) && retry.uidGenerations == (published ? 0 : 1),
                       "retry adopted an orphan or regenerated a published identity: \(label)")
            try expect(try canonicalBytes(base) == generatedComponents, "retry did not publish/adopt complete identity: \(label)")
            try expect(retry.defaults!.integer(forKey: IdentityManager.fileStorageFlag) == IdentityManager.fileStorageVersion,
                       "successful retry did not advance flag")
            for (name, bytes) in orphanBytes { try unchanged(glimmer.appendingPathComponent(name), bytes, "retry changed unadopted orphan") }
        }
    }
    let syncBase = try fresh("fresh-parent-sync-failure-\(emptyDestination)")
    if emptyDestination { _ = try identityRoot(syncBase) }
    try publicationChild(syncBase, "parent-sync-failure")
    try expect(try canonicalBytes(syncBase) == generatedComponents, "parent fsync failure rolled back complete canonical identity")
    let syncRetry = IdentityManager(syncBase); _ = try syncRetry.load()
    try expect(syncRetry.generations == 0 && syncRetry.uidGenerations == 0, "parent fsync failure caused identity replacement")
    for point in ["before-publish", "at-rename"] {
        let base = try fresh("fresh-race-\(emptyDestination)-\(point)")
        if emptyDestination { _ = try identityRoot(base) }
        try publicationChild(base, "race-" + point)
        try unchanged(base.appendingPathComponent("Glimmer/Identity/racing-material"), Data("RACING-MATERIAL".utf8),
                      "publication replaced racing canonical bytes")
        try expect(try canonicalBytes(base) == [nil, nil, nil], "racing destination received partial identity")
        let retry = IdentityManager(base)
        try refused("racing unknown canonical content") { _ = try retry.load() }
        try expect(retry.generations == 0 && retry.uidGenerations == 0, "racing content was treated as a new install")
    }
}
let swappedEmpty = try fresh("fresh-swapped-empty")
_ = try identityRoot(swappedEmpty)
try publicationChild(swappedEmpty, "swap-before-publish")
try expect(try FileManager.default.contentsOfDirectory(atPath: swappedEmpty.appendingPathComponent("Glimmer").path).sorted() == ["Identity", "held-empty"],
           "empty destination inode swap was published or removed")
let unknownStage = try fresh("fresh-unknown-stage")
try publicationChild(unknownStage, "extra-stage-after-stage-1")
let retainedStage = try FileManager.default.contentsOfDirectory(atPath: unknownStage.appendingPathComponent("Glimmer").path)
try expect(retainedStage.count == 1 && retainedStage[0].hasPrefix(".identity-"), "cleanup removed/replaced stage with unknown entry")
let retainedURL = unknownStage.appendingPathComponent("Glimmer/" + retainedStage[0])
try expect(try FileManager.default.contentsOfDirectory(atPath: retainedURL.path) == ["unexpected"], "cleanup retained known staged secrets or removed unknown bytes")
try unchanged(retainedURL.appendingPathComponent("unexpected"), Data("UNEXPECTED-STAGE-CONTENT".utf8), "cleanup removed unknown stage bytes")
for version in [0, 1] {
    let base = try fresh("fresh-unknown-entry-\(version)")
    let directory = try identityRoot(base), unknown = directory.appendingPathComponent("unknown")
    try writeFixture(Data("DO-NOT-ADOPT".utf8), unknown)
    let manager = IdentityManager(base); manager.defaults!.set(version, forKey: IdentityManager.fileStorageFlag)
    let beforeDefaults = NSDictionary(dictionary: manager.defaults!.values)
    if version == 0 { try refused("unknown identity entries") { _ = try manager.load() } }
    else { try incomplete("established identity remains incomplete") { _ = try manager.load() } }
    try expect(manager.generations == 0 && manager.uidGenerations == 0 && manager.cached == nil,
               "unknown identity entries permitted generation")
    try expect(beforeDefaults.isEqual(NSDictionary(dictionary: manager.defaults!.values)), "unknown entries changed defaults/flag")
    try unchanged(unknown, Data("DO-NOT-ADOPT".utf8), "unknown identity entry changed")
}
for index in 0..<3 {
    for empty in [false, true] {
        let base = try fresh("fresh-size-validation-\(index)-\(empty)")
        var bytes = [Data("CERT".utf8), Data("KEY".utf8), Data("UID".utf8)]
        bytes[index] = empty ? Data() : Data(repeating: 65, count: index == 2 ? 4097 : 64 * 1024 + 1)
        try refused("fresh identity component size") {
            try FileIdentityStore.publishFresh(certificate: bytes[0], privateKey: bytes[1], uniqueID: bytes[2], base: base)
        }
        try expect(try FileManager.default.contentsOfDirectory(atPath: base.path).isEmpty, "size refusal created storage/stage")
    }
}
try noKeygen("all refusal tests precede real keygen")
let sshBase = try fresh("ssh-success"), generated = try SSHKeyManager.generate(in: sshBase)
try expect(generated.publicKey.hasPrefix("ssh-ed25519 "), "fresh SSH key success")
try expect(FileManager.default.fileExists(atPath: marker.path), "wrapper proves successful keygen invocation")
var keyStat = stat(); guard lstat(generated.privateKey.path, &keyStat) == 0 else { fatalError("generated key") }
try expect(keyStat.st_mode & 0o777 == 0o600 && keyStat.st_nlink == 1, "generated private key mode/link")
for mask in ["027", "002", "077"] {
    setenv("DESKBRIDGE_FIXTURE_UMASK", mask, 1)
    let base = try fresh("ssh-umask-" + mask)
    let key = try SSHKeyManager.generate(in: base)
    var pub = stat(), priv = stat()
    guard lstat(key.privateKey.path + ".pub", &pub) == 0, lstat(key.privateKey.path, &priv) == 0 else { fatalError("umask key fixture") }
    try expect(pub.st_mode & 0o7777 == 0o600 && priv.st_mode & 0o7777 == 0o600,
               "child umask must preserve successful private key publication")
}
unsetenv("DESKBRIDGE_FIXTURE_UMASK")
for keepExtra in [false, true] {
    setenv("DESKBRIDGE_FIXTURE_FAIL", "1", 1)
    if keepExtra { setenv("DESKBRIDGE_FIXTURE_EXTRA", "1", 1) }
    let base = try fresh("ssh-partial-failure-\(keepExtra)")
    var failed = false
    do { _ = try SSHKeyManager.generate(in: base) } catch { failed = true }
    unsetenv("DESKBRIDGE_FIXTURE_FAIL"); unsetenv("DESKBRIDGE_FIXTURE_EXTRA")
    try expect(failed, "nonzero keygen status was published")
    let children = try FileManager.default.contentsOfDirectory(at: base.appendingPathComponent("SSH"), includingPropertiesForKeys: nil)
    if keepExtra {
        try expect(children.count == 1, "unexpected content was recursively deleted")
        let remaining = try FileManager.default.contentsOfDirectory(atPath: children[0].path)
        try expect(remaining == ["unexpected"], "partial private/public keys survived failure cleanup")
    } else {
        try expect(children.isEmpty, "failed keygen left an orphan private generation")
    }
}
print("private storage checks passed: \(checks) synthetic assertions")
'''

with tempfile.TemporaryDirectory(prefix="deskbridge-private-storage-", dir="/private/tmp") as temporary:
    temp = Path(temporary)
    os.chmod(temp, 0o700)
    fixture = temp / "fixtures"
    fixture.mkdir(mode=0o700)
    wrapper = temp / "keygen-fixture"
    # Paths are generated locally and passed as argv; no user data is interpolated.
    wrapper.write_text('''#!/bin/sh
printf invoked > "$DESKBRIDGE_FIXTURE_MARKER"
umask "${DESKBRIDGE_FIXTURE_UMASK:-022}"
/usr/bin/ssh-keygen "$@" || exit $?
if [ "${DESKBRIDGE_FIXTURE_EXTRA:-0}" = 1 ]; then
  while [ "$#" -gt 0 ]; do
    if [ "$1" = -f ]; then printf synthetic > "${2%/*}/unexpected"; break; fi
    shift
  done
fi
if [ "${DESKBRIDGE_FIXTURE_FAIL:-0}" = 1 ]; then exit 1; fi
''')
    wrapper.chmod(0o700)
    identity = (ROOT / "Vendor/Glimmer/GlimmerEngine/Network/Identity.swift").read_text()
    extracted = identity.split("// MARK: - IdentityManager", 1)[0]
    extracted = extracted.replace("private enum IdentityPrivateStorage", "enum IdentityPrivateStorage")
    checkpoints = {
        '            files.append((name, try IdentityPrivateStorage.exclusiveFile(stage, name: name, data: data, maximumBytes: maximumBytes)))':
        '            files.append((name, try IdentityPrivateStorage.exclusiveFile(stage, name: name, data: data, maximumBytes: maximumBytes)))\n            try FixturePublication.checkpoint("after-stage-\\(files.count)")',
        '        guard fsync(stage) == 0 else { throw IdentityStorageError.unsafeStorage }':
        '        guard fsync(stage) == 0 else { throw IdentityStorageError.unsafeStorage }\n        try FixturePublication.checkpoint("before-publish")',
        '        guard renameat(glimmer, stageName, glimmer, "Identity") == 0 else { throw IdentityStorageError.unsafeStorage }':
        '        try FixturePublication.checkpoint("at-rename")\n        guard renameat(glimmer, stageName, glimmer, "Identity") == 0 else { throw IdentityStorageError.unsafeStorage }',
        '        published = true': '        published = true\n        try FixturePublication.checkpoint("after-publish")',
        '        guard fsync(glimmer) == 0 else { throw IdentityStorageError.unsafeStorage }':
        '        guard FixturePublication.parentSync(glimmer) == 0 else { throw IdentityStorageError.unsafeStorage }',
    }
    for original, replacement in checkpoints.items():
        assert extracted.count(original) == 1, f"publication checkpoint drift: {original}"
        extracted = extracted.replace(original, replacement)
    # Compile the actual public error cases too; do not mirror their taxonomy.
    extracted += "\npublic enum IdentityStorageError" + identity.split("public enum IdentityStorageError", 1)[1]
    loading = (ROOT / "Vendor/Glimmer/GlimmerEngine/Network/Identity+Loading.swift").read_text()
    loading = loading.replace("UserDefaults", "FixtureDefaults")
    ssh = (ROOT / "Sources/DeskBridgeCore/SSHKeyManager.swift").read_text()
    ssh = ssh.replace('URL(fileURLWithPath: "/usr/bin/ssh-keygen")', 'URL(fileURLWithPath: CommandLine.arguments[2])')
    for name, source in [("IdentityStore.swift", extracted), ("IdentityLoading.swift", loading), ("SSHKeyManager.swift", ssh), ("main.swift", HARNESS)]:
        (temp / name).write_text(source)
    binary = temp / "check"
    subprocess.run(["/usr/bin/swiftc", "-package-name", "PrivateStorageSyntheticChecks", "-o", str(binary),
                    str(ROOT / "Sources/DeskBridgeCore/CorePrivateStorage.swift"),
                    str(ROOT / "Sources/DeskBridgeCore/SavedSettings.swift"),
                    str(temp / "IdentityStore.swift"), str(temp / "IdentityLoading.swift"),
                    str(temp / "SSHKeyManager.swift"), str(temp / "main.swift")], check=True, timeout=60)
    environment = os.environ.copy()
    environment["DESKBRIDGE_FIXTURE_MARKER"] = str(fixture / "keygen-invoked")
    subprocess.run([str(binary), str(fixture), str(wrapper)], check=True, timeout=30, env=environment)
