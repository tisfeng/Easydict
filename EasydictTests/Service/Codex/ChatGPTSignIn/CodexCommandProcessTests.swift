//
//  CodexCommandProcessTests.swift
//  EasydictTests
//
//  Created by Alfred on 2026/09/07.
//

@testable import Easydict
import Foundation
import os
import Testing

// MARK: - CodexCommandProcessTests

@Suite("Codex command process")
struct CodexCommandProcessTests {
    @Test("drains stdin/stdout/stderr, preserves nonzero exit output, and rejects oversized output")
    func pipeIOExitCodeAndOutputLimit() async throws {
        let input = Data(repeating: 0x61, count: 1_048_576)
        let received = OSAllocatedUnfairLock(initialState: Data())
        let output = try await run(
            "/usr/bin/python3",
            [
                "-c",
                "import sys; sys.stdout.buffer.write(sys.stdin.buffer.read()); sys.stderr.buffer.write(b'e' * 262144)",
            ],
            input: input,
            stderrReceived: { chunk in received.withLock { $0.append(chunk) } }
        )
        #expect(output.exitCode == 0 && output.stdout == input && output.stderr.count == 262_144)
        #expect(received.withLock { $0 } == output.stderr)

        let nonzero = try await run(
            "/usr/bin/python3",
            ["-c", "import sys; sys.stdout.write('out'); sys.stderr.write('err'); raise SystemExit(7)"]
        )
        #expect(nonzero.exitCode == 7 && String(data: nonzero.stdout, encoding: .utf8) == "out")
        #expect(String(data: nonzero.stderr, encoding: .utf8) == "err")

        await #expect(throws: CodexServiceError.outputTooLarge) {
            try await run("/usr/bin/python3", ["-c", "import sys; sys.stdout.buffer.write(b'x' * (5 * 1024 * 1024))"])
        }
    }

    @Test("returns timeout after stopping the owned process group")
    func timesOutLongRunningCommand() async throws {
        await #expect(throws: CodexServiceError.timeout) {
            try await run("/usr/bin/python3", ["-c", "import time; time.sleep(10)"], timeout: 0.1)
        }
    }

    @Test("cancellation stops TERM-ignoring descendants without stopping sibling process groups")
    func cancellationStopsOwnedDescendantsOnly() async throws {
        try await withTemporaryDirectory { directory in
            let leaked = directory.appendingPathComponent("leaked"), ready = directory.appendingPathComponent("ready")
            let siblingReady = directory.appendingPathComponent("sibling-ready")
            let siblingDone = directory.appendingPathComponent("sibling-done")
            let cancelledProcess = CodexCommandProcess()
            let termScript = "(trap '' TERM; echo ready > \"$1\"; exec </dev/null >/dev/null 2>/dev/null; "
                + "sleep 1; echo x > \"$0\") & wait"
            let cancelledTask = Task {
                try await run(
                    "/bin/sh",
                    ["-c", termScript, leaked.path, ready.path],
                    directory: directory,
                    process: cancelledProcess
                )
            }
            let siblingTask = Task {
                try await run(
                    "/bin/sh",
                    ["-c", "echo ready > \"$1\"; sleep 0.7; echo done > \"$0\"", siblingDone.path, siblingReady.path],
                    directory: directory
                )
            }
            defer { cancelledTask.cancel(); siblingTask.cancel() }
            let deadline = Date().addingTimeInterval(3)
            while !FileManager.default.fileExists(atPath: ready.path)
                || !FileManager.default.fileExists(atPath: siblingReady.path) {
                guard Date() < deadline else { Issue.record("Timed out waiting for ready markers"); return }
                try await Task.sleep(for: .milliseconds(10))
            }
            cancelledProcess.cancel()
            await #expect(throws: CancellationError.self) { try await cancelledTask.value }

            let sibling = try await siblingTask.value
            try await Task.sleep(for: .milliseconds(450))
            #expect(sibling.exitCode == 0 && FileManager.default.fileExists(atPath: siblingDone.path))
            #expect(!FileManager.default.fileExists(atPath: leaked.path))
        }
    }

    @Test("cleans pipe-owning descendants after root exits")
    func cleansDescendantsAfterRootExit() async throws {
        try await withTemporaryDirectory { directory in
            let orphan = directory.appendingPathComponent("orphan")
            let output = try await run(
                "/bin/sh",
                ["-c", "(sleep 0.6; echo leaked > \"$0\") & exit 0", orphan.path],
                directory: directory,
                timeout: 3
            )
            #expect(output.exitCode == 0)
            try await Task.sleep(for: .milliseconds(750))
            #expect(!FileManager.default.fileExists(atPath: orphan.path))
        }
    }
}

private func run(
    _ executable: String,
    _ arguments: [String],
    directory: URL = FileManager.default.temporaryDirectory,
    input: Data = Data(),
    timeout: TimeInterval = 5,
    process: CodexCommandProcess = CodexCommandProcess(),
    stderrReceived: (@Sendable (Data) -> ())? = nil
) async throws
    -> CodexCommandProcess.Output {
    try await process.run(
        executable: URL(fileURLWithPath: executable),
        arguments: arguments,
        environment: ["PATH": "/usr/bin:/bin"],
        workingDirectory: directory,
        input: input,
        timeout: timeout,
        stderrReceived: stderrReceived
    )
}

private func withTemporaryDirectory<T: Sendable>(_ body: (URL) async throws -> T) async throws -> T {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    return try await body(directory)
}
