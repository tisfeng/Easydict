//
//  CodexComponentStoreTests.swift
//  EasydictTests
//
//  Created by Alfred on 2026/09/07.
//

import CryptoKit
import Defaults
@testable import Easydict
import Foundation
import Testing

// MARK: - CodexComponentStoreTests

/// Exercises pinned package download, validation and transactional installation.
/// Each download is served by a disposable loopback-only Python fixture.
@Suite("Codex component store", .serialized)
struct CodexComponentStoreTests {
    @Test("installs a verified package atomically and preserves a valid cache")
    func installsAndReusesVerifiedPackage() async throws {
        let setup = try ComponentFixture().makeStoreSetup()
        let first = try await setup.store.install { _ in }
        let executable = first.appendingPathComponent("bin/codex")
        let firstInode = try #require(fileInode(executable))
        let second = try await setup.store.install { _ in }

        #expect(first == setup.store.installedDirectory && second == first)
        #expect(try String(contentsOf: executable, encoding: .utf8) == ComponentFixture.executableContents)
        #expect(fileInode(executable) == firstInode && setup.server.requestCount == 2)
    }

    @Test("rejects a bad hash, a truncated archive and an HTTP failure", arguments: DownloadFault.allCases)
    func rejectsInvalidDownloads(fault: DownloadFault) async throws {
        let setup = try ComponentFixture().makeStoreSetup(
            behavior: fault.serverBehavior,
            archiveSHA256: fault == .wrongHash ? String(repeating: "0", count: 64) : nil
        )
        await #expect(throws: CodexServiceError.componentInvalid) { try await setup.store.install { _ in } }
        #expect(!FileManager.default.fileExists(atPath: setup.store.installedDirectory.path))
    }

    @Test("a late download cancellation never becomes an installation")
    func cancellationLateInDownloadDoesNotInstall() async throws {
        let setup = try ComponentFixture().makeStoreSetup(
            extraFiles: ["data/payload": pseudoRandomData(count: 1_048_576)],
            behavior: .slow
        )
        let installation = Task { try await setup.store.install { _ in } }
        try await waitForRequest(setup.server)
        try await Task.sleep(for: .milliseconds(750))

        installation.cancel()
        do {
            _ = try await installation.value
            Issue.record("A cancelled download unexpectedly installed a component.")
        } catch {
            #expect(error is CancellationError || (error as NSError).code == NSURLErrorCancelled)
        }
        #expect(!FileManager.default.fileExists(atPath: setup.store.installedDirectory.path))
    }

    @Test("rejects unsafe paths and links before archive extraction")
    func rejectsUnsafeArchiveEntriesBeforeExtraction() throws {
        let fixture = try ComponentFixture()
        let archive = try fixture.makeArchive()
        let store = fixture.store(archive: archive, downloadURL: URL(string: "http://127.0.0.1:9/package")!)

        for (names, details) in [
            ("./bin/codex\n../outside\n", "-rwxr-xr-x bin/codex\n-rw-r--r-- ../outside\n"),
            ("./bin/codex\n/absolute\n", "-rwxr-xr-x bin/codex\n-rw-r--r-- /absolute\n"),
            ("./bin/codex\nhashmanifest\n", "lrwxr-xr-x bin/codex -> /outside\n-rw-r--r-- hashmanifest\n"),
        ] {
            #expect(throws: CodexServiceError.componentInvalid) {
                try store.validateArchiveEntries(names: names, details: details)
            }
        }
    }

    @Test("detects tampered installed file and replaces damaged cached package")
    func detectsAndReplacesTamperedPackage() async throws {
        let setup = try ComponentFixture().makeStoreSetup()
        let installed = try await setup.store.install { _ in }
        let executable = installed.appendingPathComponent("bin/codex")
        try "#!/bin/sh\necho tampered\n".write(to: executable, atomically: true, encoding: .utf8)

        await #expect(throws: CodexServiceError.componentInvalid) { try await setup.store.verifyInstalled() }

        let repaired = try await setup.store.install { _ in }
        let verified = try await setup.store.verifyInstalled()
        #expect(repaired == installed && verified == installed)
        #expect(try String(contentsOf: executable, encoding: .utf8) == ComponentFixture.executableContents)
    }

    @Test("a missing component check exposes recovery without downloading or touching an account")
    @MainActor
    func missingComponentCheckStopsAtDownloadRecovery() async throws {
        let setup = try ComponentFixture().makeStoreSetup()
        let account = unexpectedRuntimeAccount()
        let manager = CodexComponentManager(storeFactory: { setup.store }, account: account)

        manager.refresh()
        try await waitUntil { !manager.isBusy }

        #expect(componentManagerIsMissing(manager) && setup.server.requestCount == 0)
        #expect(!account.isBusy && account.errorMessage == nil)
    }

    @Test("a component that becomes invalid clears verification without claiming the account signed out")
    @MainActor
    func invalidComponentClearsVerificationAndKeepsAuthentication() async throws {
        try await withAccountFixture(initiallySignedIn: true, release: .current) { runtimeFixture in
            try await withManagedConfiguration { _, configuration in
                let setup = try ComponentFixture().makeStoreSetup()
                let installed = try await setup.store.install { _ in }
                let account = runtimeFixture.account()
                let manager = CodexComponentManager(storeFactory: { setup.store }, account: account)

                manager.refresh()
                try await waitUntil { !manager.isBusy && manager.isReady }
                try await waitUntil { !account.isBusy && account.isSignedIn }
                account.validate(configuration: configuration)
                try await waitUntil { !account.isBusy && account.isValidated(configuration: configuration) }
                try "#!/bin/sh\necho tampered\n".write(
                    to: installed.appendingPathComponent("bin/codex"),
                    atomically: true,
                    encoding: .utf8
                )

                manager.refresh()
                try await waitUntil { !manager.isBusy }

                #expect(componentManagerIsMissing(manager) && !account.isValidated(configuration: configuration))
                #expect(account.isSignedIn && account.errorMessage == nil && setup.server.requestCount == 1)
            }
        }
    }

    @Test("a successful component refresh updates a stale signed-in account to login recovery")
    @MainActor
    func successfulComponentRefreshUpdatesStaleAccountStatus() async throws {
        try await withAccountFixture(initiallySignedIn: true, release: .current) { runtimeFixture in
            try await withManagedConfiguration { _, configuration in
                let setup = try ComponentFixture().makeStoreSetup()
                _ = try await setup.store.install { _ in }
                let account = runtimeFixture.account()
                let manager = CodexComponentManager(storeFactory: { setup.store }, account: account)

                manager.refresh()
                try await waitUntil { !manager.isBusy }
                try await waitUntil { !account.isBusy && account.isSignedIn }
                account.validate(configuration: configuration)
                try await waitUntil { !account.isBusy && account.isValidated(configuration: configuration) }
                let execBeforeLoss = runtimeFixture.invocationCount("exec")
                let statusBeforeLoss = runtimeFixture.invocationCount("status")

                try runtimeFixture.setSignedIn(false)
                await #expect(throws: CodexServiceError.loginRequired) {
                    try await CodexConnectionCheck().run(
                        prompt: "Translate Hello into Simplified Chinese.",
                        model: CodexRuntimeRelease.current.defaultModel, effort: "high",
                        runtime: runtimeFixture.runtime()
                    )
                }
                #expect(account.isSignedIn && account.isValidated(configuration: configuration))

                manager.refresh()
                try await waitUntil { !manager.isBusy }
                try await waitUntil { !account.isBusy && accountIsSignedOut(account) }

                #expect(!account.isValidated(configuration: configuration))
                #expect(runtimeFixture.invocationCount("exec") == execBeforeLoss && runtimeFixture
                    .invocationCount("login") == 0)
                #expect(runtimeFixture.invocationCount("status") == statusBeforeLoss + 2 && setup.server
                    .requestCount == 1)
            }
        }
    }

    @Test("overlapping settings refreshes reuse the same component check")
    @MainActor
    func overlappingRefreshesReuseOneCheck() async throws {
        let setup = try ComponentFixture().makeStoreSetup()
        let gate = AsyncTestGate(), calls = AsyncCallCounter()
        let account = unexpectedRuntimeAccount()
        let manager = CodexComponentManager(
            storeFactory: { await calls.record(); await gate.wait(); return setup.store },
            account: account
        )

        manager.refresh(); manager.refresh()
        try await gate.waitUntilWaiting()
        #expect(await calls.count == 1)

        await gate.release()
        try await waitUntil { !manager.isBusy }
        #expect(componentManagerIsMissing(manager) && setup.server.requestCount == 0 && account.errorMessage == nil)
    }

    @Test("canceling a read-only component check preserves availability and does not restart it")
    @MainActor
    func cancellingComponentCheckDoesNotRestart() async throws {
        let setup = try ComponentFixture().makeStoreSetup()
        let gate = AsyncTestGate(), calls = AsyncCallCounter()
        let account = unexpectedRuntimeAccount()
        let manager = CodexComponentManager(storeFactory: {
            await calls.record()
            if await calls.count == 2 { await gate.wait() }
            return setup.store
        }, account: account)

        manager.refresh()
        try await waitUntil { !manager.isBusy }
        #expect(componentManagerIsMissing(manager))

        manager.refresh()
        try await gate.waitUntilWaiting()
        manager.cancel()
        await gate.release()
        try await waitUntil { !manager.isBusy }

        #expect(await calls.count == 2 && componentManagerIsMissing(manager))
        #expect(setup.server.requestCount == 0 && account.errorMessage == nil)
    }

    @Test("canceling an installation rechecks the actual component result")
    @MainActor
    func cancellingInstallRechecksActualComponent() async throws {
        let setup = try ComponentFixture().makeStoreSetup(
            extraFiles: ["data/payload": pseudoRandomData(count: 1_048_576)],
            behavior: .slow
        )
        let calls = AsyncCallCounter()
        let account = unexpectedRuntimeAccount()
        let manager = CodexComponentManager(
            storeFactory: { await calls.record(); return setup.store },
            account: account
        )

        manager.download(origin: "first-window")
        try await waitForRequest(setup.server)
        try await Task.sleep(for: .milliseconds(750))
        manager.cancel()
        try await waitUntil { !manager.isBusy }

        #expect(await calls.count == 2 && componentManagerIsMissing(manager))
        #expect(setup.server.requestCount == 1 && !account.isBusy && account.errorMessage == nil)
    }

    @Test("canceling a component check does not interrupt an independent managed translation")
    @MainActor
    func cancellingComponentCheckDoesNotCancelTranslation() async throws {
        try await withAccountFixture(initiallySignedIn: true, validationDelay: 2, release: .current) { runtimeFixture in
            let setup = try ComponentFixture().makeStoreSetup()
            let gate = AsyncTestGate()
            let manager = CodexComponentManager(
                storeFactory: { await gate.wait(); return setup.store },
                account: runtimeFixture.account()
            )
            let translationTask = Task {
                try await CodexConnectionCheck().run(
                    prompt: "Translate Hello into Simplified Chinese.",
                    model: CodexRuntimeRelease.current.defaultModel, effort: "high", runtime: runtimeFixture.runtime()
                )
            }
            try await waitUntil { runtimeFixture.invocationCount("exec") == 1 }

            manager.refresh()
            try await gate.waitUntilWaiting()
            manager.cancel()
            await gate.release()
            try await waitUntil { !manager.isBusy }
            let result = try await translationTask.value

            #expect(result.text == "你好" && setup.server.requestCount == 0)
        }
    }

    @Test("a component refresh does not preempt an existing account operation")
    @MainActor
    func refreshDoesNotPreemptBusyAccount() async throws {
        try await withAccountFixture(firstStatusDelayedAndSignedIn: true, release: .current) { fixture in
            let calls = AsyncCallCounter()
            let account = fixture.account()
            let manager = CodexComponentManager(
                storeFactory: { await calls.record(); throw ComponentFixtureError.unexpectedComponentStoreAccess },
                account: account
            )

            account.refresh()
            try await waitUntil { fixture.invocationCount("status") == 1 }
            manager.refresh()
            try await Task.sleep(for: .milliseconds(100))

            #expect(await calls.isEmpty && !manager.isBusy && componentManagerIsUnknown(manager))
            account.cancelCurrentOperation()
            try await waitUntil { !account.isBusy }
        }
    }
}

// MARK: - DownloadFault

enum DownloadFault: CaseIterable, Sendable {
    case wrongHash, truncated, httpFailure

    // MARK: Internal

    var serverBehavior: HTTPBehavior {
        switch self {
        case .wrongHash: .normal
        case .truncated: .truncated
        case .httpFailure: .failure
        }
    }
}

// MARK: - HTTPBehavior

enum HTTPBehavior: String, Sendable {
    case normal, truncated, failure, slow
}

// MARK: - StoreSetup

private struct StoreSetup {
    let fixture: ComponentFixture
    let server: ComponentHTTPServer
    let store: CodexComponentStore
}

// MARK: - ComponentFixture

private final class ComponentFixture {
    // MARK: Lifecycle

    init() throws {
        let tmp = FileManager.default.temporaryDirectory.path
        let physicalTmp = tmp.hasPrefix("/var/") ? "/private" + tmp : tmp
        self.directory = URL(fileURLWithPath: physicalTmp, isDirectory: true)
            .appendingPathComponent("Easydict-CodexComponentTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    deinit { try? FileManager.default.removeItem(at: directory) }

    // MARK: Internal

    static let executableContents = "#!/bin/sh\necho fixture-codex\n"

    let directory: URL

    func makeStoreSetup(
        extraFiles: [String: Data] = [:], behavior: HTTPBehavior = .normal, archiveSHA256: String? = nil
    ) throws
        -> StoreSetup {
        let archive = try makeArchive(extraFiles: extraFiles)
        let server = try ComponentHTTPServer(directory: directory, archiveURL: archive.url, behavior: behavior)
        return StoreSetup(
            fixture: self,
            server: server,
            store: store(archive: archive, downloadURL: server.url, archiveSHA256: archiveSHA256)
        )
    }

    func makeArchive(extraFiles: [String: Data] = [:]) throws -> FixtureArchive {
        let payload = directory.appendingPathComponent("payload-\(UUID().uuidString)", isDirectory: true)
        var contents = [
            "bin/codex": Data(Self.executableContents.utf8),
            "hashmanifest": Data("fixture-manifest\n".utf8),
        ]
        contents.merge(extraFiles) { _, extra in extra }
        for (path, data) in contents {
            let file = payload.appendingPathComponent(path)
            try FileManager.default.createDirectory(
                at: file.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try data.write(to: file)
        }
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o755],
            ofItemAtPath: payload.appendingPathComponent("bin/codex").path
        )

        let archive = directory.appendingPathComponent("package-\(UUID().uuidString).tar.gz")
        let entries = Set(contents.keys.compactMap { $0.split(separator: "/").first.map(String.init) }).sorted()
        try runProcess(executable: "/usr/bin/tar", arguments: ["-czf", archive.path, "-C", payload.path] + entries)
        let hashes = try contents.keys.reduce(into: [String: String]()) { result, path in
            result[path] = sha256(try Data(contentsOf: payload.appendingPathComponent(path)))
        }
        let directories = Set(contents.keys.compactMap { path -> String? in
            let parent = (path as NSString).deletingLastPathComponent
            return parent.isEmpty ? nil : parent
        }).sorted()
        return FixtureArchive(url: archive, files: hashes, directories: directories)
    }

    func store(archive: FixtureArchive, downloadURL: URL, archiveSHA256: String? = nil) -> CodexComponentStore {
        let archiveData = try! Data(contentsOf: archive.url)
        let archiveSize = Int64(try! archive.url.resourceValues(forKeys: [.fileSizeKey]).fileSize!)
        let package = CodexRuntimeDescriptor.Package(
            target: "aarch64-apple-darwin", archiveSHA256: archiveSHA256 ?? sha256(archiveData),
            archiveSize: archiveSize, files: archive.files, directories: archive.directories, signatureRequirements: [:]
        )
        let descriptor = CodexRuntimeDescriptor(
            release: .legacy, architecture: .appleSilicon, package: package,
            catalogURL: try! CodexRuntimeDescriptor.load(release: .legacy).catalogURL, downloadURL: downloadURL
        )
        return CodexComponentStore(descriptor: descriptor, root: directory.appendingPathComponent("components"))
    }
}

// MARK: - FixtureArchive

private struct FixtureArchive {
    let url: URL
    let files: [String: String]
    let directories: [String]
}

// MARK: - ComponentHTTPServer

private final class ComponentHTTPServer {
    // MARK: Lifecycle

    init(directory: URL, archiveURL: URL, behavior: HTTPBehavior) throws {
        let scriptURL = directory.appendingPathComponent("server-\(UUID().uuidString).py")
        let portURL = directory.appendingPathComponent("port-\(UUID().uuidString)")
        self.requestsURL = directory.appendingPathComponent("requests-\(UUID().uuidString)")
        try Self.script.write(to: scriptURL, atomically: true, encoding: .utf8)

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        process.arguments = ["-u", scriptURL.path, archiveURL.path, behavior.rawValue, portURL.path, requestsURL.path]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        self.process = process
        do {
            try waitForFile(portURL)
            guard let port = Int(try String(contentsOf: portURL, encoding: .utf8)
                .trimmingCharacters(in: .whitespacesAndNewlines)) else {
                throw ComponentFixtureError.invalidServerPort
            }
            self.url = URL(string: "http://127.0.0.1:\(port)/package")!
        } catch {
            process.terminate()
            throw error
        }
    }

    deinit { if process.isRunning { process.terminate() } }

    // MARK: Internal

    let url: URL

    var requestCount: Int {
        guard let content = try? String(contentsOf: requestsURL, encoding: .utf8) else { return 0 }
        return content.split(separator: "\n").count
    }

    // MARK: Private

    private static let script = """
    import http.server, os, pathlib, sys, time
    archive, behavior, port_path, requests_path = sys.argv[1:]
    class Handler(http.server.BaseHTTPRequestHandler):
        def do_GET(self):
            pathlib.Path(requests_path).open("a").write("request\\n")
            if behavior == "failure": self.send_response(500); self.end_headers(); return
            body = pathlib.Path(archive).read_bytes()
            if behavior == "truncated": body = body[:max(1, len(body) // 2)]
            self.send_response(200); self.send_header("Content-Length", str(len(body))); self.end_headers()
            if behavior == "slow":
                for offset in range(0, len(body), 16384):
                    self.wfile.write(body[offset:offset + 16384]); self.wfile.flush(); time.sleep(0.015)
            else: self.wfile.write(body)
        def log_message(self, format, *args): pass
    server = http.server.HTTPServer(("127.0.0.1", 0), Handler)
    pending = port_path + ".pending"; pathlib.Path(pending).write_text(str(server.server_port))
    os.replace(pending, port_path); server.serve_forever()
    """

    private let process: Process
    private let requestsURL: URL
}

// MARK: - ComponentFixtureError

private enum ComponentFixtureError: Error {
    case invalidServerPort, waitTimedOut, unexpectedAccountRuntimeAccess, unexpectedComponentStoreAccess
}

@MainActor
private func unexpectedRuntimeAccount() -> CodexAccount {
    CodexAccount(
        runtimeFactory: { throw ComponentFixtureError.unexpectedAccountRuntimeAccess },
        coordinator: CodexRequestCoordinator()
    )
}

private func runProcess(executable: String, arguments: [String]) throws {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: executable)
    process.arguments = arguments
    process.standardOutput = FileHandle.nullDevice
    process.standardError = FileHandle.nullDevice
    try process.run(); process.waitUntilExit()
    guard process.terminationStatus == 0 else { throw ComponentFixtureError.waitTimedOut }
}

private func pseudoRandomData(count: Int) -> Data {
    var state: UInt64 = 0xC0DEC0DE
    var data = Data()
    data.reserveCapacity(count)
    for _ in 0 ..< count {
        state = state &* 6_364_136_223_846_793_005 &+ 1
        data.append(UInt8(truncatingIfNeeded: state >> 24))
    }
    return data
}

private func sha256(_ data: Data) -> String {
    SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
}

private func fileInode(_ url: URL) -> UInt64? {
    (try? FileManager.default.attributesOfItem(atPath: url.path)[.systemFileNumber] as? NSNumber)?.uint64Value
}

private func waitForFile(_ url: URL, timeout: TimeInterval = 3) throws {
    let deadline = Date().addingTimeInterval(timeout)
    while !FileManager.default.fileExists(atPath: url.path) {
        guard Date() < deadline else { throw ComponentFixtureError.waitTimedOut }
        Thread.sleep(forTimeInterval: 0.01)
    }
}

private func waitForRequest(_ server: ComponentHTTPServer, timeout: TimeInterval = 3) async throws {
    try await waitUntilAsync(timeout: timeout, pollMilliseconds: 10) { server.requestCount > 0 }
}

@MainActor
private func componentManagerIsMissing(_ manager: CodexComponentManager) -> Bool {
    if case .missing = manager.state { return true }; return false
}

@MainActor
private func componentManagerIsUnknown(_ manager: CodexComponentManager) -> Bool {
    if case .unknown = manager.state { return true }; return false
}
