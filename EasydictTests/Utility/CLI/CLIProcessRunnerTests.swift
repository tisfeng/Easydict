//
//  CLIProcessRunnerTests.swift
//  EasydictTests
//

@testable import Easydict
import Foundation
import Testing

// MARK: - CLIProcessRunnerTests

@Suite("CLIProcessRunner")
struct CLIProcessRunnerTests {
    // MARK: Internal

    // MARK: - CLILineBuffer

    @Test("CLILineBuffer preserves split multi-byte UTF-8, skips empty lines, and flushes EOF remainder")
    func lineBufferHandlesUTF8AndRemainder() {
        var buffer = CLILineBuffer()
        let fullBytes = Data("你好\n\n世界".utf8)
        // Split inside the 3-byte UTF-8 sequence for "好"
        let splitIndex = 4
        let firstChunk = Data(fullBytes.prefix(splitIndex))
        let secondChunk = Data(fullBytes.suffix(fullBytes.count - splitIndex))

        #expect(buffer.append(firstChunk).isEmpty)
        #expect(buffer.append(secondChunk) == ["你好"])
        #expect(buffer.flushRemainder() == "世界")
        #expect(buffer.flushRemainder() == nil)
    }

    // MARK: - CLIProcessRunner

    @Test("streams stdout lines and captures non-zero stderr")
    func streamsStdoutAndCapturesStderr() async throws {
        let runner = CLIProcessRunner()
        let collected = LockedLines()
        let result = try await runner.run(
            shellInvocation("printf 'first\\nsecond\\n'; printf 'err-msg\\n' >&2; exit 2")
        ) { line in
            collected.append(line)
            return .continueReading
        }

        #expect(collected.snapshot() == ["first", "second"])
        #expect(result.exitCode == 2)
        #expect(!result.wasCancelled)
        #expect(result.stderr.trimmingCharacters(in: .whitespacesAndNewlines) == "err-msg")
        #expect(result.readError == nil)
        #expect(result.abortError == nil)
    }

    @Test("handles large concurrent stdout and stderr without deadlock and caps UTF-8 stderr")
    func largeStdoutAndCappedStderr() async throws {
        let runner = CLIProcessRunner()
        let collected = LockedLines()
        let maxStderrBytes = 4096
        let script = """
        python3 -c '
        import sys
        for i in range(400):
            sys.stdout.write(f"line-{i:04d}-" + ("a" * 350) + "\\n")
        sys.stdout.flush()
        sys.stderr.buffer.write(("错" * 6000).encode("utf-8"))
        sys.stderr.flush()
        '
        """
        let result = try await runner.run(
            shellInvocation(script, maxStderrBytes: maxStderrBytes)
        ) { line in
            collected.append(line)
            return .continueReading
        }

        #expect(result.exitCode == 0)
        #expect(collected.snapshot().count == 400)
        #expect(!result.stderr.isEmpty && result.stderr.contains("错"))
    }

    @Test("delivers large stdin without deadlock and survives fast exit without SIGPIPE")
    func largeStdinAndEarlyExit() async throws {
        let largePrompt = String(repeating: "译文测试-", count: 25_000)
        let echoRunner = CLIProcessRunner()
        let echoed = LockedLines()
        let echoResult = try await echoRunner.run(
            shellInvocation("cat; printf '\\n'", stdinData: Data(largePrompt.utf8))
        ) { line in
            echoed.append(line)
            return .continueReading
        }
        #expect(echoResult.exitCode == 0)
        #expect(echoed.snapshot().joined() == largePrompt)

        let fastExitRunner = CLIProcessRunner()
        let fastResult = try await fastExitRunner.run(
            shellInvocation("exit 0", stdinData: Data(repeating: 0x41, count: 200_000))
        ) { _ in .continueReading }
        #expect(fastResult.exitCode == 0)
        #expect(!fastResult.wasCancelled)
    }

    @Test("cancel stops pre-launch and running processes promptly")
    func preLaunchAndMidRunCancel() async throws {
        let preCancelled = CLIProcessRunner()
        preCancelled.cancel()
        let preResult = try await preCancelled.run(shellInvocation("echo should-not-run")) { _ in
            .continueReading
        }
        #expect(preResult.wasCancelled)

        let running = CLIProcessRunner()
        let started = LockedFlag()
        let cancelTask = Task {
            let deadline = Date().addingTimeInterval(5)
            while !started.isSet(), Date() < deadline {
                try await Task.sleep(nanoseconds: 10_000_000)
            }
            running.cancel()
        }
        let result = try await running.run(shellInvocation("echo ready; exec sleep 10")) { line in
            if line == "ready" { started.set() }
            return .continueReading
        }
        _ = await cancelTask.result
        #expect(started.isSet())
        #expect(result.wasCancelled && result.duration < 3)
    }

    @Test("abort directive stops further line delivery and surfaces abortError promptly")
    func abortDirectiveTerminatesEarly() async throws {
        enum SampleAbort: Error, Equatable { case stopped }

        let runner = CLIProcessRunner()
        let collected = LockedLines()
        let result = try await runner.run(
            shellInvocation("echo one; echo trigger; echo two; exec sleep 5")
        ) { line in
            collected.append(line)
            if line == "trigger" {
                return .abort(SampleAbort.stopped)
            }
            return .continueReading
        }

        #expect(collected.snapshot() == ["one", "trigger"])
        #expect(result.abortError as? SampleAbort == .stopped)
        #expect(result.duration < 3)
    }

    // MARK: - CLIJSONLProcess

    @Test("CLIJSONLProcess frames lines, serializes large async writes, and caps stderr")
    func jsonlProcessFramesWritesAndCapsStderr() async throws {
        let jsonl = CLIJSONLProcess(maximumStderrSize: 128)
        let lines = LockedLines()
        let terminated = LockedFlag()
        let exitStderr = LockedLines()

        try jsonl.start(
            configure: { process in
                process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
                process.arguments = [
                    "-u", "-c",
                    """
                    import json, sys
                    sys.stderr.write("E" * 512)
                    sys.stderr.flush()
                    for raw in sys.stdin:
                        obj = json.loads(raw)
                        if obj.get("op") == "quit":
                            sys.stdout.write(json.dumps({"bye": True}) + "\\n")
                            sys.stdout.flush()
                            break
                        sys.stdout.write(json.dumps({"id": obj["id"], "len": len(obj["body"])}) + "\\n")
                        sys.stdout.flush()
                    """,
                ]
            },
            messageReceived: { data in
                if let text = String(data: data, encoding: .utf8) {
                    lines.append(text)
                }
            },
            terminated: { stderr in
                exitStderr.append(String(data: stderr, encoding: .utf8) ?? "")
                terminated.set()
            }
        )

        let largeBody = String(repeating: "x", count: 120_000)
        try jsonl.send(["id": 1, "body": largeBody])
        try jsonl.send(["id": 2, "body": "second"])
        try jsonl.send(["op": "quit"])

        let deadline = Date().addingTimeInterval(5)
        while !terminated.isSet(), Date() < deadline {
            try await Task.sleep(nanoseconds: 20_000_000)
        }

        #expect(terminated.isSet())
        let received = lines.snapshot()
        #expect(received.count == 3)
        #expect(received.first?.contains("120000") == true)
        #expect(received.dropFirst().first?.contains("\"id\": 2") == true || received.dropFirst().first?
            .contains("\"id\":2") == true)
        #expect(received.last?.contains("bye") == true)
        #expect((exitStderr.snapshot().first?.utf8.count ?? 0) == 128)
    }

    @Test("CLIStreamBridge prevents superseded request from overwriting newer tokenUsage")
    func streamBridgeIgnoresSupersededUsage() async throws {
        let bridge = CLIStreamBridge()
        let recordedUsage = LockedLines()
        let firstEntered = LockedFlag()
        let releaseFirst = LockedFlag()

        let stream1 = bridge.makeStream(
            cancelPrevious: {},
            prepareNewRequest: { recordedUsage.append("reset-1") },
            run: { _ in
                firstEntered.set()
                let deadline = Date().addingTimeInterval(5)
                while !releaseFirst.isSet(), Date() < deadline {
                    try? await Task.sleep(nanoseconds: 10_000_000)
                }
                return "usage-1"
            },
            onCancel: {},
            onUsage: { value in
                if let value { recordedUsage.append(value) }
            }
        )

        let waitDeadline = Date().addingTimeInterval(5)
        while !firstEntered.isSet(), Date() < waitDeadline {
            try await Task.sleep(nanoseconds: 10_000_000)
        }

        let stream2 = bridge.makeStream(
            cancelPrevious: {},
            prepareNewRequest: { recordedUsage.append("reset-2") },
            run: { yield in
                yield("ok")
                return "usage-2"
            },
            onCancel: {},
            onUsage: { value in
                if let value { recordedUsage.append(value) }
            }
        )

        var chunks: [String] = []
        for try await chunk in stream2 {
            chunks.append(chunk)
        }
        releaseFirst.set()
        await #expect(throws: CancellationError.self) {
            for try await _ in stream1 {}
        }

        #expect(chunks == ["ok"])
        #expect(recordedUsage.snapshot() == ["reset-1", "reset-2", "usage-2"])
    }

    @Test("CLIReasoningEffort strips minimal/default and resolves lowest supported tier")
    func reasoningEffortResolution() {
        #expect(CLIReasoningEffort.normalizedEfforts(["max", "minimal", "low", "default", "none"]) == [
            "none", "low", "max",
        ])
        #expect(CLIReasoningEffort.resolvedEffort(saved: "minimal", supported: ["low", "medium", "high"]) == "low")
        #expect(CLIReasoningEffort.resolvedEffort(saved: "", supported: ["none", "low", "medium"]) == "none")
        #expect(CLIReasoningEffort.resolvedEffort(saved: "high", supported: ["low", "high"]) == "high")
        #expect(CLIReasoningEffort.resolvedEffort(saved: "high", supported: []) == nil)
    }

    @Test("CLIJSONRPCConnection correlates requests, notifications, and remote errors")
    func jsonRPCConnectionRoundTrip() async throws {
        let connection = CLIJSONRPCConnection(queueLabel: "com.easydict.test-rpc", includeJSONRPCVersion: true)
        let notes = LockedLines()
        _ = try await connection.connect(
            configure: { process in
                process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
                process.arguments = [
                    "-u", "-c",
                    """
                    import json, sys
                    for raw in sys.stdin:
                        obj = json.loads(raw)
                        method = obj.get("method")
                        if method == "ping":
                            sys.stdout.write(json.dumps({"jsonrpc":"2.0","method":"event","params":{"v":1}}) + "\\n")
                            sys.stdout.write(json.dumps({"jsonrpc":"2.0","id":obj["id"],"result":{"ok":True}}) + "\\n")
                        elif method == "fail":
                            sys.stdout.write(json.dumps({"jsonrpc":"2.0","id":obj["id"],"error":{"message":"boom"}}) + "\\n")
                        elif method == "empty":
                            sys.stdout.write(json.dumps({"jsonrpc":"2.0","id":obj["id"]}) + "\\n")
                        sys.stdout.flush()
                    """,
                ]
            },
            onMessage: { _, message in
                if case let .notification(method, params) = message {
                    notes.append("\(method):\(params["v"] ?? "")")
                }
            },
            onTerminated: { _, _ in }
        )

        let res = try await connection.sendRequest(method: "ping", params: [:])
        #expect(res["ok"] as? Bool == true)
        await #expect(throws: CLIJSONRPCError.remoteError("boom")) {
            _ = try await connection.sendRequest(method: "fail", params: [:])
        }
        await #expect(throws: CLIJSONRPCError.invalidResponse) {
            _ = try await connection.sendRequest(method: "empty", params: [:])
        }
        await connection.close()
        #expect(notes.snapshot() == ["event:1"])
    }

    // MARK: Private

    private func shellInvocation(
        _ script: String,
        stdinData: Data? = nil,
        maxStderrBytes: Int = 1_048_576
    )
        -> CLIInvocation {
        CLIInvocation(
            executableURL: URL(fileURLWithPath: "/bin/sh"),
            arguments: ["-c", script],
            environment: ProcessInfo.processInfo.environment,
            workingDirectoryURL: FileManager.default.temporaryDirectory,
            stdinData: stdinData,
            maxStderrBytes: maxStderrBytes
        )
    }
}

// MARK: - LockedLines

private final class LockedLines: @unchecked Sendable {
    // MARK: Internal

    func append(_ line: String) {
        lock.withLock { lines.append(line) }
    }

    func snapshot() -> [String] {
        lock.withLock { lines }
    }

    // MARK: Private

    private let lock = NSLock()
    private var lines: [String] = []
}

// MARK: - LockedFlag

private final class LockedFlag: @unchecked Sendable {
    // MARK: Internal

    func set() {
        lock.withLock { value = true }
    }

    func isSet() -> Bool {
        lock.withLock { value }
    }

    // MARK: Private

    private let lock = NSLock()
    private var value = false
}
