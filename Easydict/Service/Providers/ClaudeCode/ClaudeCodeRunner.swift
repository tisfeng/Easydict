//
//  ClaudeCodeRunner.swift
//  Easydict
//
//  Created by choykarl on 2026/04/08.
//  Copyright © 2026 izual. All rights reserved.
//

import Defaults
import Foundation

// MARK: - ClaudeCodeRunner

/// Wraps `claude -p --print` for streaming translation and `initialize` probing for model discovery.
enum ClaudeCodeRunner {
    // MARK: Internal

    static let defaultModel = "sonnet"

    static func detectBinaryPath() -> String? {
        locator.detectPath()
    }

    static func buildArguments(
        systemPrompt: String?,
        model: String = ClaudeCodeRunner.defaultModel,
        effort: String? = nil,
        speed: CLIResponseSpeed = .automatic
    )
        -> [String] {
        var arguments = [
            "--print", "--verbose", "--input-format", "stream-json",
            "--output-format", "stream-json", "--include-partial-messages",
            "--no-session-persistence", "--tools", "",
            "--strict-mcp-config", "--setting-sources", "",
        ]
        let trimmedModel = model.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedModel.isEmpty { arguments += ["--model", trimmedModel] }
        if let effort = effort?.trimmingCharacters(in: .whitespacesAndNewlines), !effort.isEmpty {
            arguments += ["--effort", effort]
        }
        if speed != .automatic {
            arguments += ["--settings", #"{"fastMode":\#(speed == .fast)}"#]
        }
        if let systemPrompt, !systemPrompt.isEmpty { arguments += ["--system-prompt", systemPrompt] }
        return arguments
    }

    static func fetchModelCatalog() async throws -> CLIModelCatalogSnapshot {
        guard let binaryPath = locator.detectPath() else { throw ClaudeCodeError.notInstalled }
        let execution = resolveExecutionEnvironment()
        let response = try await probeInitialize(binaryPath: binaryPath, environment: execution.environment)
        let outer = response["response"] as? [String: Any]
        if outer?["subtype"] as? String == "error",
           let errorMessage = outer?["error"] as? String,
           !errorMessage.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            throw ClaudeCodeError.cliError(message: errorMessage)
        }
        let catalog = parseInitializeCatalog(from: response, configuredDefaultModel: execution.defaultModel)
        guard !catalog.models.isEmpty else {
            throw ClaudeCodeError.cliError(message: I18nHelper.localizedString("service.claude_code.cli_error.unknown"))
        }
        return CLIModelCatalogSnapshot(
            models: catalog.models,
            defaultModelID: catalog.defaultModelID,
            fetchedAt: Date()
        )
    }

    static func run(
        prompt: (systemPrompt: String?, conversationPrompt: String),
        image: OCRImageInput? = nil,
        model: String,
        speed: CLIResponseSpeed,
        execution: ExecutionEnvironment,
        onDelta: @escaping @Sendable (String) -> ()
    ) async throws
        -> CLITokenUsage? {
        guard let binaryPath = locator.detectPath() else { throw ClaudeCodeError.notInstalled }
        try Task.checkCancellation()

        let trimmedModel = model.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveModel: String
        if !trimmedModel.isEmpty {
            effectiveModel = trimmedModel
        } else if let envModel = execution.environment["ANTHROPIC_MODEL"]?
            .trimmingCharacters(in: .whitespacesAndNewlines),
            !envModel.isEmpty {
            // Omit `--model` so Claude CLI respects `ANTHROPIC_MODEL`.
            effectiveModel = ""
        } else {
            effectiveModel = execution.defaultModel ?? ""
        }

        let arguments = buildArguments(
            systemPrompt: prompt.systemPrompt,
            model: effectiveModel,
            effort: execution.environment["CLAUDE_CODE_EFFORT_LEVEL"],
            speed: speed
        )
        var state = ClaudeCodeStreamState()
        let decoder = JSONDecoder()
        let startedAt = ProcessInfo.processInfo.systemUptime

        let launch = Launch(binary: binaryPath, arguments: arguments, environment: execution.environment)
        let worker = try pool.take(launch)
        defer { worker.process.terminate() }
        try Task.checkCancellation()
        var completion: CLIStreamingResult?
        try await withTaskCancellationHandler {
            do {
                let content: Any = if let image {
                    image.anthropicContent(prompt: prompt.conversationPrompt)
                } else {
                    prompt.conversationPrompt
                }
                try worker.process.send([
                    "type": "user",
                    "message": ["role": "user", "content": content],
                ])
            } catch {
                try Task.checkCancellation()
                throw error
            }
            worker.process.finishInput()
            for await event in worker.events {
                switch event {
                case let .line(line):
                    if let delta = state.consume(line: line, decoder: decoder) { onDelta(delta) }
                case let .exit(result):
                    completion = result
                }
            }
        } onCancel: {
            worker.process.terminate()
        }
        try Task.checkCancellation()
        guard let result = completion else { throw ClaudeCodeError.cliError(message: "Missing CLI result") }

        let usage = state.usage
        #if AGENT_CLI_DEBUG
        let usageLine = usage.map {
            "in \($0.inputTokens) · cache-write \($0.cacheCreationInputTokens) · "
                + "cache-read \($0.cacheReadInputTokens) · out \($0.outputTokens)"
        } ?? ""
        CLIDebugFileLogger(
            logDirectory: { AppPathManager.current.claudeCodeLogDirectory },
            command: "\(binaryPath) --print --input-format stream-json",
            prompt: prompt.conversationPrompt
        ).writeCompletion(
            stderr: result.stderr,
            exitCode: result.exitCode,
            duration: ProcessInfo.processInfo.systemUptime - startedAt,
            usage: usageLine
        )
        #endif

        if result.wasCancelled { throw CancellationError() }
        if result.exitCode != 0 { throw state.resolveError(stderr: result.stderr) }
        pool.prepare(launch)
        return usage
    }

    static func configure(enabled: Bool) {
        pool.configure(enabled: enabled, lifetime: Defaults[.claudeIdleLifetime])
    }

    static func shutdownSync() {
        pool.shutdownSync()
    }

    // MARK: Private

    private struct Launch: Equatable, Sendable {
        let binary: String
        let arguments: [String]
        let environment: [String: String]
    }

    /// Each worker accepts exactly one translation. Keeping a conversation open leaks previous input.
    private final class Worker: Sendable {
        // MARK: Lifecycle

        init(_ launch: Launch) throws {
            self.launch = launch
            let (stream, sink) = AsyncStream<Event>.makeStream()
            self.events = stream
            try pool.start(
                process,
                launch: launch,
                messageReceived: { data in
                    if let line = String(data: data, encoding: .utf8) { sink.yield(.line(line)) }
                },
                terminated: { [weak process] data, code in
                    sink.yield(.exit(CLIStreamingResult(
                        exitCode: code,
                        stderr: String(data: data, encoding: .utf8) ?? "",
                        wasCancelled: process?.isTerminatedState ?? false
                    )))
                    sink.finish()
                }
            )
            try process.send([
                "type": "control_request", "request_id": "init", "request": ["subtype": "initialize"],
            ])
        }

        // MARK: Internal

        enum Event: Sendable {
            case line(String)
            case exit(CLIStreamingResult)
        }

        let process = CLIJSONLProcess()
        let events: AsyncStream<Event>
        let launch: Launch
    }

    /// The lock protects the idle worker, child registry and shutdown state.
    /// Launch processes and wait for them outside the lock.
    private final class WorkerPool: @unchecked Sendable {
        // MARK: Internal

        func configure(enabled: Bool, lifetime: CLIIdleLifetime) {
            let discardedWorker = lock.withLock { () -> Worker? in
                guard !shuttingDown, self.enabled != enabled || self.lifetime != lifetime else { return nil }
                self.enabled = enabled
                self.lifetime = lifetime
                generation += 1
                expiry?.cancel()
                expiry = nil
                var discarded: Worker?
                if !enabled {
                    discarded = spare
                    spare = nil
                }
                if let spare { scheduleExpiry(spare) }
                return discarded
            }
            discardedWorker?.process.terminate()
        }

        func take(_ launch: Launch) throws -> Worker {
            let worker = try lock.withLock {
                guard !shuttingDown else { throw CancellationError() }
                generation += 1
                expiry?.cancel()
                defer { spare = nil }
                return spare
            }
            if let worker, worker.launch == launch, worker.process.isRunning { return worker }
            return try Worker(launch)
        }

        func prepare(_ launch: Launch) {
            let ticket = lock.withLock { enabled && spare == nil ? generation : nil }
            guard let ticket else { return }
            Task.detached(priority: .utility) { [self] in
                guard let worker = try? Worker(launch) else { return }
                let accepted = lock.withLock {
                    guard generation == ticket, spare == nil, enabled else { return false }
                    spare = worker
                    scheduleExpiry(worker)
                    return true
                }
                if !accepted {
                    worker.process.terminate()
                }
            }
        }

        func start(
            _ process: CLIJSONLProcess,
            launch: Launch,
            messageReceived: @escaping @Sendable (Data) -> (),
            terminated: @escaping @Sendable (Data, Int) -> ()
        ) throws {
            try lock.withLock {
                guard !shuttingDown else { throw CancellationError() }
                starting.enter()
            }
            defer { starting.leave() }
            try process.start(
                preventSuddenTermination: true,
                configure: { child in
                    child.executableURL = URL(fileURLWithPath: launch.binary)
                    child.arguments = launch.arguments
                    child.environment = launch.environment
                    child.currentDirectoryURL = FileManager.default.temporaryDirectory
                    lock.withLock { children.add(child) }
                },
                messageReceived: messageReceived,
                terminated: terminated
            )
        }

        func shutdownSync() {
            lock.withLock {
                shuttingDown = true
                enabled = false
                generation += 1
                expiry?.cancel()
                expiry = nil
            }
            // A launch admitted before shutdown may not have reached Process.run() yet.
            starting.wait()
            let processes = lock.withLock { children.allObjects }
            CLIJSONLProcess.terminateAndWait(processes)
            lock.withLock { spare = nil }
        }

        // MARK: Private

        private let lock = NSLock()
        private let starting = DispatchGroup()
        // Cancellation drops the transport's handle before its delayed SIGKILL runs.
        private let children = NSHashTable<Process>.weakObjects()
        private var shuttingDown = false
        private var enabled = true
        private var lifetime = CLIIdleLifetime.defaultLifetime
        private var spare: Worker?
        private var expiry: Task<(), Never>?
        private var generation = 0

        private func scheduleExpiry(_ worker: Worker) {
            guard lifetime != .forever else { return }
            let seconds = lifetime.rawValue
            expiry = Task { [weak self, weak worker] in
                try? await Task.sleep(for: .seconds(seconds))
                self?.lock.withLock {
                    if !Task.isCancelled, self?.spare === worker { self?.spare = nil }
                }
            }
        }
    }

    private static let pool = WorkerPool()

    private static let locator = CLIExecutableLocator(
        binaryName: "claude",
        fallbackPaths: [
            "\(NSHomeDirectory())/.local/bin/claude",
            "\(NSHomeDirectory())/.claude/local/claude",
            "/usr/local/bin/claude",
            "/opt/homebrew/bin/claude",
        ]
    )

    private static func probeInitialize(
        binaryPath: String,
        environment: [String: String]
    ) async throws
        -> [String: Any] {
        final class ContinuationBox: @unchecked Sendable {
            func set(_ continuation: CheckedContinuation<[String: Any], Error>) {
                lock.withLock { self.continuation = continuation }
            }

            func resume(with result: Result<[String: Any], Error>) {
                let captured = lock.withLock { () -> CheckedContinuation<[String: Any], Error>? in
                    defer { continuation = nil }
                    return continuation
                }
                captured?.resume(with: result)
            }

            private let lock = NSLock()
            private var continuation: CheckedContinuation<[String: Any], Error>?
        }

        let process = CLIJSONLProcess(queueLabel: "com.easydict.claude-probe-io")
        defer { process.terminate() }

        let requestID = "init-\(UUID().uuidString)"
        let box = ContinuationBox()

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                box.set(continuation)
                let timeoutWork = DispatchWorkItem {
                    process.terminate()
                    box.resume(with: .failure(URLError(.timedOut)))
                }
                DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 10, execute: timeoutWork)

                do {
                    try pool.start(
                        process,
                        launch: Launch(
                            binary: binaryPath,
                            arguments: [
                                "--input-format", "stream-json", "--output-format", "stream-json",
                                "--verbose", "--no-session-persistence",
                                "--tools", "", "--strict-mcp-config", "--setting-sources", "",
                            ],
                            environment: environment
                        ),
                        messageReceived: { data in
                            guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                                  json["type"] as? String == "control_response",
                                  (json["request_id"] as? String) == requestID
                                  || ((json["response"] as? [String: Any])?["request_id"] as? String) == requestID
                            else { return }
                            timeoutWork.cancel()
                            box.resume(with: .success(json))
                        },
                        terminated: { stderrData, _ in
                            timeoutWork.cancel()
                            let stderr = String(data: stderrData, encoding: .utf8) ?? ""
                            box.resume(with: .failure(parseClaudeCodeError(fromStdout: "", stderr: stderr)))
                        }
                    )
                    try process.send([
                        "type": "control_request",
                        "request_id": requestID,
                        "request": ["subtype": "initialize"],
                    ])
                } catch {
                    timeoutWork.cancel()
                    box.resume(with: .failure(error))
                }
            }
        } onCancel: {
            process.terminate()
        }
    }
}
