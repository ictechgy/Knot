// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import Darwin

enum NativeUpdateRecoveryGate {
    /// Used by the helper catch itself; TERM/CANCEL is checked again after a
    /// potentially slow canonical verification, immediately before reopening.
    static func reopen(isRevoked: () -> Bool, validateCanonical: () -> Bool, relaunch: () -> Void) -> Bool {
        guard !isRevoked(), validateCanonical(), !isRevoked() else { return false }
        relaunch(); return true
    }
}

/// Helper-only cooperative TERM handling and exact command-child supervision.
/// No PID scans or process-name kills. Lack of a drain proof suppresses cleanup.
final class NativeUpdateHelperContext: @unchecked Sendable {
    let stage: URL, nonce: String
    private let lock = NSLock()
    private var terminated = false
    private var source: DispatchSourceSignal?
    private(set) var writersConfirmed = true
    init(stage: URL, nonce: String, installSignalHandlers: Bool = true) throws {
        self.stage = stage; self.nonce = nonce
        if installSignalHandlers {
            signal(SIGTERM, SIG_IGN); signal(SIGPIPE, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .global(qos: .utility))
            source.setEventHandler { [weak self] in
                self?.requestTermination()
            }
            source.resume(); self.source = source
        }
        try Data(nonce.utf8).write(to: stage.appendingPathComponent("started-" + nonce), options: .withoutOverwriting)
    }
    deinit { source?.cancel() }
    func requestTermination() { lock.lock(); terminated = true; lock.unlock() }
    var isRevoked: Bool {
        lock.lock(); let stopping = terminated; lock.unlock()
        return stopping || FileManager.default.fileExists(atPath: stage.appendingPathComponent("cancel-" + nonce).path)
    }
    func check() throws { guard !isRevoked else { throw NativeUpdateError.installation } }

    func command(_ path: String, _ args: [String]) throws -> String {
        try check()
        let process = Process(), pipe = Pipe(); process.executableURL = URL(fileURLWithPath: path); process.arguments = args
        process.standardOutput = pipe; process.standardError = FileHandle.nullDevice; process.standardInput = FileHandle.nullDevice
        try process.run(); try pipe.fileHandleForWriting.close()
        defer { try? pipe.fileHandleForReading.close() }
        let fd = pipe.fileHandleForReading.fileDescriptor, flags = fcntl(pipe.fileHandleForReading.fileDescriptor, F_GETFL)
        var data = Data(), buffer = [UInt8](repeating: 0, count: 65_536), eof = false
        do {
            guard flags >= 0, fcntl(fd, F_SETFL, flags | O_NONBLOCK) == 0 else { throw NativeUpdateError.installation }
            let deadline = Date().addingTimeInterval(1800)
            while !eof || process.isRunning {
                try check(); guard Date() < deadline else { throw NativeUpdateError.installation }
                let count = buffer.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, $0.count) }
                if count > 0 {
                    guard data.count <= 8 * 1024 * 1024 - count else { throw NativeUpdateError.installation }
                    data.append(contentsOf: buffer.prefix(count))
                } else if count == 0 { eof = true }
                else if errno != EAGAIN && errno != EWOULDBLOCK && errno != EINTR { throw NativeUpdateError.installation }
                if !eof || process.isRunning { Thread.sleep(forTimeInterval: 0.025) }
            }
            process.waitUntilExit(); guard process.terminationStatus == 0 else { throw NativeUpdateError.installation }
            return String(decoding: data, as: UTF8.self)
        } catch {
            let stopped = NativeUpdateChildShutdown.stop(isRunning: { process.isRunning }, terminate: { process.terminate() },
                kill: { _ = Darwin.kill(process.processIdentifier, SIGKILL) })
            // EOF also proves no inherited output writer remains. A command
            // whose completion cannot be proved must never license stage sweep.
            var drained = eof
            if stopped, !drained {
                for _ in 0..<80 {
                    let count = buffer.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, $0.count) }
                    if count == 0 { drained = true; break }
                    if count < 0, errno != EAGAIN && errno != EWOULDBLOCK && errno != EINTR { break }
                    Thread.sleep(forTimeInterval: 0.025)
                }
            }
            if !stopped || !drained { writersConfirmed = false }
            throw error
        }
    }
}

/// Dispatch before creating any windows. This helper never initializes session/capture/file adapters.
enum NativeUpdateHandoff {
    static func runIfRequested() {
        let a = CommandLine.arguments
        guard a.count > 1, a[1] == "--knot-native-update-v2" else { return }
        do { try run(a); exit(0) } catch { exit(1) }
    }
    private static func run(_ a: [String]) throws {
        guard a.count == 6, let pid = Int32(a[2]), pid > 1, NativeUpdateAcknowledgement.validNonce(a[5]) else { throw NativeUpdateError.installation }
        let app = URL(fileURLWithPath: a[3]).standardizedFileURL, stage = URL(fileURLWithPath: a[4]).standardizedFileURL
        guard app.path == app.resolvingSymlinksInPath().path, app.lastPathComponent == "Knot Native Preview.app",
              stage.path == stage.resolvingSymlinksInPath().path, stage.lastPathComponent.hasPrefix("knot-native-update-"),
              stage.deletingLastPathComponent().path == FileManager.default.temporaryDirectory.resolvingSymlinksInPath().path,
              let config = NativeUpdateConfiguration.load(stage.appendingPathComponent("NativeUpdateConfig.txt")), config.configured else { throw NativeUpdateError.installation }
        var info = stat()
        guard lstat(stage.path, &info) == 0, info.st_uid == geteuid(), info.st_mode & 0o077 == 0 else { throw NativeUpdateError.installation }
        let context = try NativeUpdateHelperContext(stage: stage, nonce: a[5])
        var ownedReplacement: URL?, published = false
        defer {
            if !published {
                if let ownedReplacement { try? FileManager.default.removeItem(at: ownedReplacement) }
                if context.writersConfirmed, ownedReplacement == nil || !FileManager.default.fileExists(atPath: ownedReplacement!.path) {
                    try? Data(a[5].utf8).write(to: stage.appendingPathComponent("cleanup-" + a[5]), options: .withoutOverwriting)
                }
            }
        }
        try context.check()
        let manifest = try NativeUpdateManifest.verify(Data(contentsOf: stage.appendingPathComponent("manifest.feed")), configuration: config, platform: "macos-arm64")
        let package = stage.appendingPathComponent("payload.zip"); try manifest.verifyFile(package)
        guard let installed = Bundle(url: app), installed.bundleIdentifier == "org.knot.native-preview",
              let installedVersion = installed.object(forInfoDictionaryKey: "KnotNativeVersion") as? String,
              try NativeUpdateManifest.versionBuild(installedVersion) < manifest.build else { throw NativeUpdateError.downgrade }
        let names = try context.command("/usr/bin/zipinfo", ["-1", package.path])
        let listing = try context.command("/usr/bin/zipinfo", ["-l", package.path])
        try NativeUpdateArchiveInventory.validate(names: names, listing: listing)
        let extraction = stage.appendingPathComponent("expanded"); try FileManager.default.createDirectory(at: extraction, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        _ = try context.command("/usr/bin/ditto", ["-x", "-k", package.path, extraction.path])
        let candidate = extraction.appendingPathComponent(app.lastPathComponent)
        guard let replacement = Bundle(url: candidate), replacement.bundleIdentifier == installed.bundleIdentifier,
              replacement.object(forInfoDictionaryKey: "KnotNativeVersion") as? String == manifest.version else { throw NativeUpdateError.installation }
        _ = try context.command("/usr/bin/codesign", ["--verify", "--deep", "--strict", candidate.path])
        let transaction = try NativeUpdateTransaction.prepare(candidate: candidate, destination: app, onReplacement: { ownedReplacement = $0 }) { copied in
            guard let bundle = Bundle(url: copied), bundle.bundleIdentifier == installed.bundleIdentifier,
                  bundle.object(forInfoDictionaryKey: "KnotNativeVersion") as? String == manifest.version else { throw NativeUpdateError.installation }
            _ = try context.command("/usr/bin/codesign", ["--verify", "--deep", "--strict", copied.path])
        }
        // Every validation and same-volume atomic-exchange capability check above
        // must finish before the parent is allowed to leave its working window.
        try FileHandle.standardOutput.write(contentsOf: NativeUpdateAcknowledgement.receipt(a[5]))
        // COMMIT is explicit. EOF alone never authorizes publication. After
        // COMMIT, EOF binds the wait to the actual parent-owned pipe, not just a
        // recyclable numeric PID. A cancellation marker wins before publish.
        try NativeUpdateAcknowledgement.waitForCommitAndParentExit(readDescriptor: STDIN_FILENO, nonce: a[5])
        // The complete COMMIT plus EOF is the process-lifetime proof. A
        // recycled numeric PID must not strand an otherwise validated update.
        do {
            try context.check()
            try transaction.publish(); published = true
            _ = try context.command("/usr/bin/open", [app.path, "--args", "--knot-native-update-resume"])
            transaction.discardPreparedCopy()
            try? FileManager.default.removeItem(at: stage)
        } catch {
            // Parent is known gone and atomic publication preserves a complete
            // canonical app. Revalidate that code before best-effort reopening.
            _ = NativeUpdateRecoveryGate.reopen(isRevoked: { context.isRevoked }, validateCanonical: {
                guard let canonical = Bundle(url: app), canonical.bundleIdentifier == installed.bundleIdentifier,
                      let version = canonical.object(forInfoDictionaryKey: "KnotNativeVersion") as? String,
                      version == installedVersion || version == manifest.version else { return false }
                return (try? command("/usr/bin/codesign", ["--verify", "--deep", "--strict", app.path])) != nil
            }, relaunch: {
                _ = try? command("/usr/bin/open", [app.path, "--args", "--knot-native-update-resume"])
            })
            throw error
        }
    }
    private static func command(_ path: String, _ args: [String]) throws -> String {
        let process = Process(), pipe = Pipe(); process.executableURL = URL(fileURLWithPath: path); process.arguments = args
        process.standardOutput = pipe; process.standardError = FileHandle.nullDevice
        try process.run(); var data = Data()
        while let chunk = try pipe.fileHandleForReading.read(upToCount: 65_536), !chunk.isEmpty {
            guard data.count <= 8 * 1024 * 1024 - chunk.count else { process.terminate(); throw NativeUpdateError.installation }
            data.append(chunk)
        }
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw NativeUpdateError.installation }
        return String(decoding: data, as: UTF8.self)
    }
}

/// One nonce-bound message on an inherited, owned pipe. Reads are nonblocking
/// and yield between attempts, so helper validation never blocks the app UI.
enum NativeUpdateAcknowledgement {
    static func validNonce(_ value: String) -> Bool {
        value.utf8.count == 72 && value.utf8.allSatisfy { (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0) || $0 == 45 }
    }
    static func receipt(_ nonce: String) -> Data { Data(("KNOT-NATIVE-UPDATE-READY-1\n" + nonce + "\n").utf8) }
    static func commit(_ nonce: String) -> Data { Data(("KNOT-NATIVE-UPDATE-COMMIT-1\n" + nonce + "\n").utf8) }
    /// Helper-only blocking wait. Parent failure closes this pipe without a
    /// complete COMMIT; normal EOF after COMMIT means that lifetime ended.
    static func waitForCommitAndParentExit(readDescriptor: Int32, nonce: String, timeout: TimeInterval = 180) throws {
        let flags = fcntl(readDescriptor, F_GETFL), expected = commit(nonce)
        guard validNonce(nonce), timeout > 0, flags >= 0,
              fcntl(readDescriptor, F_SETFL, flags | O_NONBLOCK) == 0 else { throw NativeUpdateError.installation }
        let deadline = Date().addingTimeInterval(timeout)
        var received = Data(), buffer = [UInt8](repeating: 0, count: 257)
        while Date() < deadline {
            let count = buffer.withUnsafeMutableBytes { Darwin.read(readDescriptor, $0.baseAddress, $0.count) }
            if count > 0 {
                received.append(contentsOf: buffer.prefix(count))
                guard received.count <= expected.count, expected.starts(with: received) else { throw NativeUpdateError.installation }
            } else if count == 0 {
                guard received == expected else { throw NativeUpdateError.installation }; return
            } else if errno != EAGAIN && errno != EWOULDBLOCK && errno != EINTR { throw NativeUpdateError.installation }
            Thread.sleep(forTimeInterval: 0.025)
        }
        throw NativeUpdateError.installation
    }
    static func wait(readDescriptor: Int32, expected: Data, timeout: Duration = .seconds(45)) async throws {
        let flags = fcntl(readDescriptor, F_GETFL)
        guard flags >= 0, fcntl(readDescriptor, F_SETFL, flags | O_NONBLOCK) == 0,
              !expected.isEmpty, expected.count <= 256 else { throw NativeUpdateError.installation }
        let deadline = ContinuousClock.now.advanced(by: timeout)
        var received = Data(), buffer = [UInt8](repeating: 0, count: 257)
        while true {
            try Task.checkCancellation()
            guard ContinuousClock.now < deadline else { throw NativeUpdateError.installation }
            let count = buffer.withUnsafeMutableBytes { Darwin.read(readDescriptor, $0.baseAddress, $0.count) }
            if count > 0 {
                received.append(contentsOf: buffer.prefix(count))
                guard received.count <= expected.count, expected.starts(with: received) else { throw NativeUpdateError.installation }
                if received.count == expected.count { return }
            } else if count == 0 { throw NativeUpdateError.installation }
            else if errno != EAGAIN && errno != EWOULDBLOCK && errno != EINTR { throw NativeUpdateError.installation }
            try await Task.sleep(for: .milliseconds(25))
        }
    }
}

enum NativeUpdateArchiveInventory {
    static func validate(names: String, listing: String) throws {
        let rows = names.split(separator: "\n", omittingEmptySubsequences: true)
        var unique = Set<String>()
        guard !rows.isEmpty, rows.count <= 10_000 else { throw NativeUpdateError.installation }
        for row in rows {
            let name = String(row), parts = name.split(separator: "/", omittingEmptySubsequences: false)
            guard name.hasPrefix("Knot Native Preview.app/"), !name.contains("\\"), !parts.contains(".."), !parts.contains("."),
                  parts.dropLast().allSatisfy({ !$0.isEmpty }),
                  name.utf8.allSatisfy({ $0 >= 32 && $0 != 127 }),
                  unique.insert(name.precomposedStringWithCanonicalMapping.lowercased()).inserted else { throw NativeUpdateError.installation }
        }
        var expandedBytes: Int64 = 0, entryCount = 0
        for row in listing.split(separator: "\n") {
            guard let first = row.first, ["-", "d", "l", "b", "c", "p", "s"].contains(first) else { continue }
            let fields = row.split(whereSeparator: { $0 == " " || $0 == "\t" })
            guard ["-", "d"].contains(first), fields.count >= 5, let size = Int64(fields[3]), size >= 0,
                  size <= 1024 * 1024 * 1024 - expandedBytes else { throw NativeUpdateError.installation }
            expandedBytes += size; entryCount += 1
        }
        guard entryCount == rows.count else { throw NativeUpdateError.installation }
    }
}

/// Prepared update and installed app always remain two complete directories.
/// Publish performs one kernel namespace exchange; there is no old->backup gap.
struct NativeUpdateTransaction {
    let destination: URL, replacement: URL
    private let installedIdentity: Identity, preparedIdentity: Identity, parentIdentity: Identity
    struct Identity: Equatable {
        let device: dev_t, inode: ino_t
        static func directory(_ path: URL, owned: Bool = true) throws -> Identity {
            var value = stat()
            guard path.standardizedFileURL.path == path.resolvingSymlinksInPath().path,
                  lstat(path.path, &value) == 0, value.st_mode & S_IFMT == S_IFDIR,
                  !owned || value.st_uid == geteuid() else { throw NativeUpdateError.installation }
            return Identity(device: value.st_dev, inode: value.st_ino)
        }
    }
    static func exchange(_ a: URL, _ b: URL) throws {
        guard renameatx_np(AT_FDCWD, a.path, AT_FDCWD, b.path, UInt32(RENAME_SWAP)) == 0 else { throw NativeUpdateError.installation }
    }
    static func probeAtomicExchange(in parent: URL) throws {
        let a = parent.appendingPathComponent(".knot-native-swap-probe-" + UUID().uuidString)
        let b = parent.appendingPathComponent(".knot-native-swap-probe-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: a, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: a); try? FileManager.default.removeItem(at: b) }
        try FileManager.default.createDirectory(at: b, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let ai = try Identity.directory(a), bi = try Identity.directory(b)
        try exchange(a, b)
        guard try Identity.directory(a) == bi, try Identity.directory(b) == ai else { throw NativeUpdateError.installation }
    }
    static func prepare(candidate: URL, destination: URL,
                        probe: (URL) throws -> Void = NativeUpdateTransaction.probeAtomicExchange,
                        onReplacement: (URL) -> Void = { _ in }, validate: (URL) throws -> Void) throws -> NativeUpdateTransaction {
        let parent = destination.deletingLastPathComponent()
        let installed = try Identity.directory(destination), parentIdentity = try Identity.directory(parent, owned: false)
        _ = try Identity.directory(candidate)
        try probe(parent)
        let replacement = parent.appendingPathComponent(".knot-native-update-" + UUID().uuidString + ".app")
        onReplacement(replacement)
        do {
            try FileManager.default.copyItem(at: candidate, to: replacement)
            try validate(replacement)
            let prepared = try Identity.directory(replacement)
            guard prepared.device == installed.device else { throw NativeUpdateError.installation }
            return Self(destination: destination, replacement: replacement, installedIdentity: installed,
                        preparedIdentity: prepared, parentIdentity: parentIdentity)
        } catch { try? FileManager.default.removeItem(at: replacement); throw error }
    }
    func publish(exchange: (URL, URL) throws -> Void = NativeUpdateTransaction.exchange) throws {
        guard try Identity.directory(destination) == installedIdentity,
              try Identity.directory(replacement) == preparedIdentity,
              try Identity.directory(destination.deletingLastPathComponent(), owned: false) == parentIdentity else { throw NativeUpdateError.installation }
        try exchange(destination, replacement)
    }
    func discardPreparedCopy() { try? FileManager.default.removeItem(at: replacement) }
}
