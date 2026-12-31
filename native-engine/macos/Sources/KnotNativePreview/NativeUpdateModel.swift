// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import AppKit
import Darwin
import Combine

private final class NativeUpdateDownloadLimit: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    let maximum: Int64
    init(_ maximum: Int64) { self.maximum = maximum }
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) { completionHandler(nil) }
    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64,
                    totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        if totalBytesWritten > maximum || totalBytesExpectedToWrite > maximum { downloadTask.cancel() }
    }
    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {}
}

/// The object owns only a newly launched helper and its inherited pipes.
/// Failed handoff revokes its nonce before closing the process-lifetime pipe.
final class NativePreparedUpdate: @unchecked Sendable {
    let process: Process, output: Pipe, input: Pipe, stage: URL, nonce: String
    init(process: Process, output: Pipe, input: Pipe, stage: URL, nonce: String) {
        self.process = process; self.output = output; self.input = input; self.stage = stage; self.nonce = nonce
    }
    func commit() throws { try input.fileHandleForWriting.write(contentsOf: NativeUpdateAcknowledgement.commit(nonce)) }
    private static let cancellationQueue = DispatchQueue(label: "org.knot.native-update.cancel", qos: .utility, attributes: .concurrent)
    func cancel() async -> Bool {
        // A dedicated blocking queue preserves shutdown even when the caller is
        // cancelled, without parking a Swift cooperative-pool thread for grace.
        await withCheckedContinuation { continuation in
            Self.cancellationQueue.async { continuation.resume(returning: self.cancelSynchronously()) }
        }
    }
    private func cancelSynchronously() -> Bool {
        try? Data(nonce.utf8).write(to: stage.appendingPathComponent("cancel-" + nonce), options: .withoutOverwriting)
        try? input.fileHandleForWriting.close()
        let stopped = NativeUpdateChildShutdown.stop(
            isRunning: { self.process.isRunning }, terminate: { self.process.terminate() },
            kill: { _ = Darwin.kill(self.process.processIdentifier, SIGKILL) }, polls: 1800)
        if stopped { closePipes() }
        // A dead helper is not by itself proof that its tool children drained.
        // The helper writes cleanup only after command supervision and removal
        // of any incomplete sibling copy. Forced termination retains the stage.
        let started = stage.appendingPathComponent("started-" + nonce)
        let cleanup = stage.appendingPathComponent("cleanup-" + nonce)
        return stopped && (!FileManager.default.fileExists(atPath: started.path) || (try? Data(contentsOf: cleanup)) == Data(nonce.utf8))
    }
    func closePipes() {
        try? input.fileHandleForReading.close(); try? input.fileHandleForWriting.close()
        try? output.fileHandleForReading.close(); try? output.fileHandleForWriting.close()
    }
}

/// Synchronous owned-child shutdown runs only on a detached worker. Injected
/// clocks/children let tests prove cancelled callers still observe the grace.
enum NativeUpdateChildShutdown {
    static func stop(isRunning: () -> Bool, terminate: () -> Void, kill: () -> Void,
                     pause: () -> Void = { Thread.sleep(forTimeInterval: 0.025) }, polls: Int = 80, killPolls: Int = 80) -> Bool {
        if !isRunning() { return true }
        terminate()
        for _ in 0..<polls { if !isRunning() { return true }; pause() }
        if isRunning() { kill() }
        for _ in 0..<killPolls { if !isRunning() { return true }; pause() }
        return !isRunning()
    }
}

struct NativeUpdateUnconfirmedCancellation: Error {
    let prepared: NativePreparedUpdate
}

struct NativeUpdateInstallation: Sendable {
    let app: URL, executable: URL, configuration: URL
    @MainActor static func current() -> NativeUpdateInstallation? {
        guard let executable = Bundle.main.executableURL,
              let configuration = Bundle.main.url(forResource: "NativeUpdateConfig", withExtension: "txt") else { return nil }
        return Self(app: Bundle.main.bundleURL, executable: executable, configuration: configuration)
    }
}

@MainActor final class NativeUpdateModel: ObservableObject {
    @Published private(set) var status = "자동 업데이트 배포가 아직 구성되지 않았습니다."
    @Published private(set) var available = false
    @Published private(set) var checking = false
    let configured: Bool
    private let configuration: NativeUpdateConfiguration?
    private var pending: (NativeUpdateManifest, URL)?
    private var checks: Task<Void, Never>?
    private var operation: Task<Void, Never>?
    private var generation: UInt64 = 0
    private let download: @Sendable (NativeUpdateConfiguration) async throws -> (NativeUpdateManifest, URL)
    private let now: @Sendable () -> Int64
    private let installation: @MainActor () -> NativeUpdateInstallation?
    private let prepareInstallation: @Sendable (NativeUpdateManifest, URL, NativeUpdateConfiguration, URL, URL, URL) async throws -> NativePreparedUpdate
    private let terminateApplication: @MainActor () -> Void
    // Keep the parent's lifetime writer open through the actual process exit.
    private var committedHandoff: NativePreparedUpdate?
    private var unconfirmedHandoff: NativePreparedUpdate?
    init(configuration: NativeUpdateConfiguration? = NativeUpdateConfiguration.load(),
         download: (@Sendable (NativeUpdateConfiguration) async throws -> (NativeUpdateManifest, URL))? = nil,
         now: @escaping @Sendable () -> Int64 = { Int64(Date().timeIntervalSince1970) },
         installation: (@MainActor () -> NativeUpdateInstallation?)? = nil,
         prepare: (@Sendable (NativeUpdateManifest, URL, NativeUpdateConfiguration, URL, URL, URL) async throws -> NativePreparedUpdate)? = nil,
         terminate: (@MainActor () -> Void)? = nil) {
        self.configuration = configuration; configured = configuration?.configured == true
        self.download = download ?? Self.prepareDownload; self.now = now
        self.installation = installation ?? NativeUpdateInstallation.current
        self.prepareInstallation = prepare ?? Self.prepareInstall
        self.terminateApplication = terminate ?? { NSApp.terminate(nil) }
        if configured { status = "새 버전을 자동으로 확인합니다." }
    }
    func startAutomaticChecks() {
        guard configured, checks == nil else { return }
        checks = Task { [weak self] in
            while !Task.isCancelled {
                self?.check()
                do { try await Task.sleep(for: .seconds(86_400)) } catch { break }
            }
        }
    }
    func stop() {
        checks?.cancel(); checks = nil
        // Once COMMIT transfers ownership, normal application shutdown must not
        // delete files still used by the helper or close its lifetime pipe.
        guard committedHandoff == nil else { return }
        generation &+= 1; operation?.cancel(); operation = nil; checking = false
        discardPending(synchronously: true)
    }
    private func discardPending(synchronously: Bool = false) {
        let owned = pending?.1; pending = nil; available = false
        if let owned {
            // Shutdown must finish unlinking the inactive payload before the
            // process exits. This is metadata cleanup, never a hash or copy.
            if synchronously { try? FileManager.default.removeItem(at: owned) }
            else { Task.detached { try? FileManager.default.removeItem(at: owned) } }
        }
    }
    func check() {
        guard configured, let configuration, !checking, committedHandoff == nil, unconfirmedHandoff == nil else { return }
        if let (manifest, _) = pending, manifest.expires <= now() { discardPending() }
        guard pending == nil else { return }
        checking = true; status = "업데이트를 확인하고 있습니다."
        generation &+= 1; let run = generation
        let download = self.download
        operation = Task { [weak self] in
            let worker = Task.detached { try await download(configuration) }
            do {
                let result = try await withTaskCancellationHandler(operation: { try await worker.value }, onCancel: { worker.cancel() })
                guard let self, self.generation == run, !Task.isCancelled else {
                    Task.detached { try? FileManager.default.removeItem(at: result.1) }; return
                }
                self.pending = result; self.available = true; self.checking = false; self.operation = nil
                self.status = "\(result.0.version) 준비 완료 · 설치 후 자동으로 다시 엽니다."
            } catch {
                guard let self, self.generation == run else { return }
                self.checking = false; self.operation = nil
                if case NativeUpdateError.downgrade = error { self.status = "현재 최신 버전을 사용하고 있습니다." }
                else if !(error is CancellationError) { self.status = "업데이트를 확인하지 못했습니다. 현재 버전은 계속 사용할 수 있습니다." }
            }
        }
    }
    func install(beforeExit: @escaping @MainActor () -> Void) {
        guard let (manifest, stage) = pending, !checking, committedHandoff == nil, unconfirmedHandoff == nil, let configuration,
              let installation = installation(), installation.app.pathExtension == "app", !installation.app.path.hasPrefix("/Volumes/"),
              FileManager.default.isWritableFile(atPath: installation.app.deletingLastPathComponent().path) else {
            if !checking, committedHandoff == nil { discardPending() }
            status = "설치된 앱을 업데이트하려면 쓰기 가능한 Applications 폴더로 옮겨 주세요."; return
        }
        // The operation now owns this stage. stop() cannot remove it while a
        // hash, copy, or helper is still using it. Failure permits a fresh check.
        pending = nil; available = false
        checking = true; status = "업데이트를 설치할 준비를 하고 있습니다."
        generation &+= 1; let run = generation
        let app = installation.app.resolvingSymlinksInPath(), prepare = prepareInstallation
        operation = Task { [weak self] in
            let worker = Task.detached { try await prepare(manifest, stage, configuration, installation.executable, installation.configuration, app) }
            do {
                let prepared = try await withTaskCancellationHandler(operation: { try await worker.value }, onCancel: { worker.cancel() })
                guard let self, self.generation == run, !Task.isCancelled else {
                    if await prepared.cancel() { Task.detached { try? FileManager.default.removeItem(at: stage) } }; return
                }
                do { try prepared.commit() }
                catch {
                    if await prepared.cancel() { Task.detached { try? FileManager.default.removeItem(at: stage) } }
                    else { throw NativeUpdateUnconfirmedCancellation(prepared: prepared) }
                    throw error
                }
                self.committedHandoff = prepared; self.checking = false; self.operation = nil
                self.checks?.cancel(); self.checks = nil
                beforeExit(); self.terminateApplication()
            } catch {
                guard let self, self.generation == run else { return }
                self.checking = false; self.operation = nil
                if let uncertain = error as? NativeUpdateUnconfirmedCancellation {
                    self.unconfirmedHandoff = uncertain.prepared
                    self.status = "업데이트 작업의 취소를 확인하지 못해 추가 업데이트를 중단했습니다. 현재 앱은 계속 사용할 수 있습니다."
                } else {
                    self.status = "업데이트 준비를 취소했습니다. 현재 앱은 계속 사용할 수 있으며 새 버전을 다시 확인할 수 있습니다."
                }
            }
        }
    }
    private nonisolated static func prepareDownload(_ configuration: NativeUpdateConfiguration) async throws -> (NativeUpdateManifest, URL) {
        let directory = try privateStage(); var retained = false
        defer { if !retained { try? FileManager.default.removeItem(at: directory) } }
        let envelopeURL = try await download(try NativeUpdateManifest.https(configuration.macFeed), maximum: 16_384, to: directory.appendingPathComponent("manifest.feed"))
        let manifest = try NativeUpdateManifest.verify(Data(contentsOf: envelopeURL), configuration: configuration, platform: "macos-arm64")
        let package = try await download(manifest.url, maximum: manifest.bytes, to: directory.appendingPathComponent("payload.zip"))
        try manifest.verifyFile(package); try Task.checkCancellation(); retained = true
        return (manifest, directory)
    }
    private nonisolated static func prepareInstall(manifest: NativeUpdateManifest, stage: URL, configuration: NativeUpdateConfiguration,
                                                   executable: URL, configURL: URL, app: URL) async throws -> NativePreparedUpdate {
        let process = Process(), output = Pipe(), input = Pipe(), nonce = UUID().uuidString + UUID().uuidString
        let prepared = NativePreparedUpdate(process: process, output: output, input: input, stage: stage, nonce: nonce)
        do {
            try Task.checkCancellation()
            let fresh = try NativeUpdateManifest.verify(Data(contentsOf: stage.appendingPathComponent("manifest.feed")), configuration: configuration, platform: "macos-arm64")
            guard fresh.build == manifest.build else { throw NativeUpdateError.invalid }
            try fresh.verifyFile(stage.appendingPathComponent("payload.zip")); try Task.checkCancellation()
            let helper = stage.appendingPathComponent("KnotNativeUpdateHandoff")
            try FileManager.default.copyItem(at: executable, to: helper)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: helper.path)
            try FileManager.default.copyItem(at: configURL, to: stage.appendingPathComponent("NativeUpdateConfig.txt"))
            process.executableURL = helper
            process.arguments = ["--knot-native-update-v2", String(getpid()), app.path, stage.path, nonce]
            process.standardOutput = output; process.standardInput = input; process.standardError = FileHandle.nullDevice
            try process.run(); try output.fileHandleForWriting.close(); try input.fileHandleForReading.close()
            try await NativeUpdateAcknowledgement.wait(readDescriptor: output.fileHandleForReading.fileDescriptor,
                                                       expected: NativeUpdateAcknowledgement.receipt(nonce))
            try Task.checkCancellation(); guard process.isRunning else { throw NativeUpdateError.installation }
            return prepared
        } catch {
            if await prepared.cancel() { try? FileManager.default.removeItem(at: stage) }
            else { throw NativeUpdateUnconfirmedCancellation(prepared: prepared) }
            throw error
        }
    }
    private nonisolated static func privateStage() throws -> URL {
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("knot-native-update-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        return root
    }
    private nonisolated static func download(_ url: URL, maximum: Int64, to target: URL) async throws -> URL {
        let config = URLSessionConfiguration.ephemeral; config.timeoutIntervalForRequest = 60; config.timeoutIntervalForResource = 1800
        config.urlCache = nil; config.httpCookieStorage = nil; config.httpShouldSetCookies = false
        let session = URLSession(configuration: config, delegate: NativeUpdateDownloadLimit(maximum), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let (temporary, response) = try await session.download(from: url)
        defer { try? FileManager.default.removeItem(at: temporary) }
        guard let response = response as? HTTPURLResponse, response.statusCode == 200,
              response.url == url, response.expectedContentLength <= maximum,
              (try temporary.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? Int.max) <= maximum else { throw NativeUpdateError.download }
        try Task.checkCancellation(); try FileManager.default.moveItem(at: temporary, to: target)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: target.path)
        return target
    }
}
