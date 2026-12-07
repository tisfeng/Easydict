//
//  CodexCommandProcessTests.swift
//  EasydictTests
//
//  Created by Alfred on 2026/09/07.
//

@testable import Easydict
import Foundation
import Testing

// MARK: - CodexCommandProcessTests

@Suite("Codex command process")
struct CodexCommandProcessTests {
    @Test("drains long stdin and simultaneous stdout and stderr")
    func drainsAllPipesWithoutTruncatingInput() async throws {
        let input = Data(repeating: 0x61, count: 1_048_576)
        let received = DataCollector()
        let output = try await runPython(
            "import sys; data = sys.stdin.buffer.read(); sys.stdout.buffer.write(data); sys.stderr.buffer.write(b'e' * 262144)",
            input: input, stderrReceived: { received.append($0) }
        )
        #expect(output.exitCode == 0 && output.stdout == input && output.stderr.count == 262_144 && received
            .data == output.stderr)
    }

    @Test("returns timeout after stopping the owned process group")
    func timesOutLongRunningCommand() async throws {
        await #expect(throws: CodexServiceError.timeout) {
            try await runPython("import time; time.sleep(10)", timeout: 0.1)
        }
    }

    @Test("cancellation stops inherited and TERM-ignoring descendants without stopping sibling process groups")
    func cancellationStopsOwnedDescendants() async throws {
        try await withTemporaryDirectory { directory in
            // Inherited child
            let childMarker = directory.appendingPathComponent("cancelled-child")
            let childProcess = CodexCommandProcess()
            let childTask = Task {
                try await runShell(
                    "(sleep 1; echo leaked > \"$0\") & wait",
                    arguments: [childMarker.path],
                    directory: directory,
                    process: childProcess
                )
            }
            try await Task.sleep(for: .milliseconds(150))
            childProcess.cancel()
            await #expect(throws: CancellationError.self) { try await childTask.value }

            // TERM-ignoring detached-output child
            let termMarker = directory.appendingPathComponent("term-ignoring-cancelled")
            let termReady = directory.appendingPathComponent("term-ignoring-ready")
            let termProcess = CodexCommandProcess()
            let termTask = Task {
                try await runShell(
                    "(trap '' TERM; echo ready > \"$1\"; exec </dev/null >/dev/null 2>/dev/null; sleep 1; echo leaked > \"$0\") & wait",
                    arguments: [termMarker.path, termReady.path], directory: directory, process: termProcess
                )
            }
            try await waitForFile(termReady)
            termProcess.cancel()
            await #expect(throws: CancellationError.self) { try await termTask.value }

            try await Task.sleep(for: .milliseconds(1_100))
            #expect(!FileManager.default.fileExists(atPath: childMarker.path))
            #expect(!FileManager.default.fileExists(atPath: termMarker.path))
        }
    }

    @Test("cancelling one invocation leaves another process group running")
    func cancellationDoesNotStopAnotherProcess() async throws {
        try await withTemporaryDirectory { directory in
            let cancelledMarker = directory.appendingPathComponent("cancelled")
            let completedMarker = directory.appendingPathComponent("completed")
            let cancelledProcess = CodexCommandProcess()
            let cancelledTask = Task {
                try await runShell(
                    "sleep $1; echo done > \"$0\"",
                    arguments: [cancelledMarker.path, "1"],
                    directory: directory,
                    process: cancelledProcess
                )
            }
            let completedTask = Task {
                try await runShell(
                    "sleep $1; echo done > \"$0\"",
                    arguments: [completedMarker.path, "0.4"],
                    directory: directory,
                    process: CodexCommandProcess()
                )
            }
            try await Task.sleep(for: .milliseconds(150))
            cancelledProcess.cancel()
            await #expect(throws: CancellationError.self) { try await cancelledTask.value }
            let completed = try await completedTask.value
            #expect(completed.exitCode == 0 && !FileManager.default
                .fileExists(atPath: cancelledMarker.path) && FileManager.default
                .fileExists(atPath: completedMarker.path))
        }
    }

    @Test("cleans pipe-owning and TERM-ignoring descendants after root exits")
    func cleansDescendantsAfterRootExit() async throws {
        try await withTemporaryDirectory { directory in
            let pipeMarker = directory.appendingPathComponent("orphan")
            let pipeOut = try await runShell(
                "(sleep 1; echo leaked > \"$0\") & exit 0",
                arguments: [pipeMarker.path],
                directory: directory,
                timeout: 3
            )
            #expect(pipeOut.exitCode == 0)

            let termMarker = directory.appendingPathComponent("term-ignoring-orphan")
            let termReady = directory.appendingPathComponent("term-ignoring-orphan-ready")
            let script = """
            (exec 3>"$1"; trap '' TERM; exec </dev/null >/dev/null 2>/dev/null
            echo ready >&3; exec 3>&-; sleep 1; echo leaked > "$0") &
            while [ ! -e "$1" ]; do sleep 0.01; done; exit 0
            """
            let termOut = try await runShell(
                script,
                arguments: [termMarker.path, termReady.path],
                directory: directory,
                timeout: 3
            )
            #expect(termOut.exitCode == 0)

            try await Task.sleep(for: .milliseconds(1_100))
            #expect(!FileManager.default.fileExists(atPath: pipeMarker.path))
            #expect(!FileManager.default.fileExists(atPath: termMarker.path))
        }
    }

    @Test("fails on oversized output and preserves output on nonzero exit")
    func outputLimitsAndNonzeroExit() async throws {
        await #expect(throws: CodexServiceError.outputTooLarge) {
            try await runPython("import sys; sys.stdout.buffer.write(b'x' * (5 * 1024 * 1024))", timeout: 5)
        }
        let output =
            try await runPython("import sys; sys.stdout.write('out'); sys.stderr.write('err'); raise SystemExit(7)")
        #expect(output.exitCode == 7 && String(data: output.stdout, encoding: .utf8) == "out" && String(
            data: output.stderr,
            encoding: .utf8
        ) == "err")
    }
}

private let processEnvironment = ["PATH": "/usr/bin:/bin"]

private func runPython(
    _ script: String, input: Data = Data(), timeout: TimeInterval = 5, stderrReceived: (@Sendable (Data) -> ())? = nil
) async throws
    -> CodexCommandProcess.Output {
    try await CodexCommandProcess().run(
        executable: URL(fileURLWithPath: "/usr/bin/python3"), arguments: ["-c", script],
        environment: processEnvironment, workingDirectory: FileManager.default.temporaryDirectory,
        input: input, timeout: timeout, stderrReceived: stderrReceived
    )
}

private func runShell(
    _ script: String, arguments: [String], directory: URL, timeout: TimeInterval = 5,
    process: CodexCommandProcess = CodexCommandProcess()
) async throws
    -> CodexCommandProcess.Output {
    try await process.run(
        executable: URL(fileURLWithPath: "/bin/sh"), arguments: ["-c", script] + arguments,
        environment: processEnvironment, workingDirectory: directory, timeout: timeout
    )
}

private func withTemporaryDirectory<T: Sendable>(_ body: (URL) async throws -> T) async throws -> T {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    return try await body(directory)
}

private func waitForFile(_ url: URL, timeout: TimeInterval = 3) async throws {
    try await waitUntilAsync(timeout: timeout, pollMilliseconds: 10) {
        FileManager.default.fileExists(atPath: url.path)
    }
}

// MARK: - DataCollector

private final class DataCollector: @unchecked Sendable {
    // MARK: Internal

    var data: Data { lock.withLock { storage } }

    func append(_ chunk: Data) { lock.withLock { storage.append(chunk) } }

    // MARK: Private

    private let lock = NSLock()
    private var storage = Data()
}
