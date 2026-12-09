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

/// Exercises pinned package download, validation, transactional installation,
/// and manager/account coordination against a disposable loopback server.
@Suite("Codex component store", .serialized)
struct CodexComponentStoreTests {
    @Test("installs atomically, cancels cleanly, preserves valid cache, and replaces tampered package")
    func installsReusesAndRepairsTamperedPackage() async throws {
        let fixture = try ComponentFixture()
        let (_, cancelStore) = try fixture.makeStore()
        let (reachedUnpack, cont) = AsyncStream<()>.makeStream()
        let cancelledInstall = Task { try await cancelStore.install { if $0 == nil { cont.yield() } } }
        for await _ in reachedUnpack { cancelledInstall.cancel(); break }
        await #expect(throws: CancellationError.self) { _ = try await cancelledInstall.value }
        #expect(!FileManager.default.fileExists(atPath: cancelStore.installedDirectory.path))

        let (_, store) = try fixture.makeStore()
        let first = try await store.install { _ in }
        let executable = first.appendingPathComponent("bin/codex")
        let firstInode = try #require(fileInode(executable))
        let second = try await store.install { _ in }
        #expect(first == store.installedDirectory && second == first && fileInode(executable) == firstInode)

        try "#!/bin/sh\necho tampered\n".write(to: executable, atomically: true, encoding: .utf8)
        await #expect(throws: CodexServiceError.componentInvalid) { try await store.verifyInstalled() }

        let repaired = try await store.install { _ in }
        let verified = try await store.verifyInstalled()
        #expect(repaired == first && verified == first)
        #expect(try String(contentsOf: executable, encoding: .utf8) == ComponentFixture.executableContents)
    }

    @Test("rejects a bad hash, a truncated archive, and an HTTP failure", arguments: DownloadFault.allCases)
    func rejectsInvalidDownloads(fault: DownloadFault) async throws {
        let fixture = try ComponentFixture()
        let (_, store) = try fixture.makeStore(
            behavior: fault.rawValue,
            archiveSHA256: fault == .wrongHash ? String(repeating: "0", count: 64) : nil
        )
        await #expect(throws: CodexServiceError.componentInvalid) { try await store.install { _ in } }
        #expect(!FileManager.default.fileExists(atPath: store.installedDirectory.path))
    }

    @Test("rejects unsafe paths and links before archive extraction")
    func rejectsUnsafeArchiveEntriesBeforeExtraction() throws {
        let descriptor = try ComponentFixture.makeDescriptor(
            archiveSHA256: String(repeating: "a", count: 64),
            archiveSize: 1,
            files: [:],
            url: URL(string: "http://127.0.0.1:9/package")!
        )
        let store = CodexComponentStore(descriptor: descriptor, root: FileManager.default.temporaryDirectory)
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

    @Test("component manager coordinates missing, ready, tampered, and stale sign-in states")
    @MainActor
    func componentManagerCoordinatesLifecycleStates() async throws {
        let fixture = try ComponentFixture()
        let (requestsURL, store) = try fixture.makeStore()
        let unreadyAccount = CodexAccount(
            runtimeFactory: { throw CancellationError() },
            coordinator: CodexRequestCoordinator()
        )
        let unreadyManager = CodexComponentManager(storeFactory: { store }, account: unreadyAccount)
        unreadyManager.refresh()
        try await waitUntil { !unreadyManager.isBusy }
        #expect(isMissing(unreadyManager) && ((try? String(contentsOf: requestsURL, encoding: .utf8)) ?? "").isEmpty)
        #expect(!unreadyAccount.isBusy && unreadyAccount.errorMessage == nil)

        let runtimeFixture = try AccountFixture(initiallySignedIn: true, release: .current)
        try await withManagedConfiguration { _, configuration in
            let installed = try await store.install { _ in }
            let account = runtimeFixture.account()
            let manager = CodexComponentManager(storeFactory: { store }, account: account)
            manager.refresh()
            try await waitUntil { !manager.isBusy && manager.isReady && !account.isBusy && account.isSignedIn }
            account.validate(configuration: configuration)
            try await waitUntil { !account.isBusy && account.isValidated(configuration: configuration) }

            try "#!/bin/sh\necho tampered\n".write(
                to: installed.appendingPathComponent("bin/codex"),
                atomically: true,
                encoding: .utf8
            )
            manager.refresh()
            try await waitUntil { !manager.isBusy }
            #expect(isMissing(manager) && !account.isValidated(configuration: configuration) && account
                .isSignedIn && account.errorMessage == nil)

            _ = try await store.install { _ in }
            try runtimeFixture.setSignedIn(false)
            manager.refresh()
            try await waitUntil { !manager.isBusy && !account.isBusy && accountIsSignedOut(account) }
            #expect(manager.isReady && !account.isValidated(configuration: configuration))
        }
    }
}

// MARK: - DownloadFault

enum DownloadFault: String, CaseIterable, Sendable { case wrongHash = "normal", truncated, httpFailure = "failure" }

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

    deinit {
        serverProcesses.filter(\.isRunning).forEach { $0.terminate() }
        try? FileManager.default.removeItem(at: directory)
    }

    // MARK: Internal

    static let executableContents = "#!/bin/sh\necho fixture-codex\n"

    static func makeDescriptor(
        archiveSHA256: String,
        archiveSize: Int64,
        files: [String: String],
        url: URL
    ) throws
        -> CodexRuntimeDescriptor {
        CodexRuntimeDescriptor(
            release: .legacy,
            architecture: .appleSilicon,
            package: .init(
                target: "aarch64-apple-darwin",
                archiveSHA256: archiveSHA256,
                archiveSize: archiveSize,
                files: files,
                directories: ["bin"],
                signatureRequirements: [:]
            ),
            catalogURL: try CodexRuntimeDescriptor.load(release: .legacy).catalogURL,
            downloadURL: url
        )
    }

    func makeStore(
        behavior: String = "normal",
        archiveSHA256: String? = nil
    ) throws
        -> (requestsURL: URL, store: CodexComponentStore) {
        let payload = directory.appendingPathComponent("payload-\(UUID().uuidString)", isDirectory: true)
        let contents = [
            "bin/codex": Data(Self.executableContents.utf8),
            "hashmanifest": Data("fixture-manifest\n".utf8),
        ]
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
        let tar = Process()
        tar.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
        tar.arguments = ["-czf", archive.path, "-C", payload.path, "bin", "hashmanifest"]
        try tar.run(); tar.waitUntilExit()
        guard tar.terminationStatus == 0 else { throw CancellationError() }

        let archiveData = try Data(contentsOf: archive)
        let (requestsURL, url) = try startServer(archiveURL: archive, behavior: behavior)
        let descriptor = try Self.makeDescriptor(
            archiveSHA256: archiveSHA256 ?? sha256(archiveData),
            archiveSize: Int64(archiveData.count),
            files: contents.mapValues(sha256),
            url: url
        )
        return (
            requestsURL,
            CodexComponentStore(descriptor: descriptor, root: directory.appendingPathComponent("components"))
        )
    }

    // MARK: Private

    private static let script = """
    import http.server, os, pathlib, sys
    archive, behavior, port_path, requests_path = sys.argv[1:]
    class Handler(http.server.BaseHTTPRequestHandler):
        def do_GET(self):
            pathlib.Path(requests_path).open("a").write("request\\n")
            if behavior == "failure": self.send_response(500); self.end_headers(); return
            body = pathlib.Path(archive).read_bytes()
            if behavior == "truncated": body = body[:max(1, len(body) // 2)]
            self.send_response(200); self.send_header("Content-Length", str(len(body))); self.end_headers(); self.wfile.write(body)
        def log_message(self, format, *args): pass
    s = http.server.HTTPServer(("127.0.0.1", 0), Handler)
    p = port_path + ".pending"; pathlib.Path(p).write_text(str(s.server_port)); os.replace(p, port_path); s.serve_forever()
    """

    private let directory: URL
    private var serverProcesses: [Process] = []

    private func startServer(archiveURL: URL, behavior: String) throws -> (URL, URL) {
        let scriptURL = directory.appendingPathComponent("server-\(UUID().uuidString).py")
        let portURL = directory.appendingPathComponent("port-\(UUID().uuidString)")
        let requestsURL = directory.appendingPathComponent("requests-\(UUID().uuidString)")
        try Self.script.write(to: scriptURL, atomically: true, encoding: .utf8)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        process.arguments = ["-u", scriptURL.path, archiveURL.path, behavior, portURL.path, requestsURL.path]
        process.standardOutput = FileHandle.nullDevice; process.standardError = FileHandle.nullDevice
        try process.run(); serverProcesses.append(process)
        let deadline = Date().addingTimeInterval(3)
        while !FileManager.default.fileExists(atPath: portURL.path) {
            guard Date() < deadline else { throw CancellationError() }
            Thread.sleep(forTimeInterval: 0.01)
        }
        guard let port = Int(try String(contentsOf: portURL, encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines)) else {
            throw CancellationError()
        }
        return (requestsURL, URL(string: "http://127.0.0.1:\(port)/package")!)
    }
}

private func sha256(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }
private func fileInode(_ url: URL)
    -> UInt64? { (try? FileManager.default.attributesOfItem(atPath: url.path)[.systemFileNumber] as? NSNumber)?
    .uint64Value
}

@MainActor
private func isMissing(_ manager: CodexComponentManager) -> Bool { if case .missing = manager
    .state { return true }; return false
}
