//
//  ClaudeCodeRunner.swift
//  Easydict
//

import Foundation

// MARK: - ClaudeCodeRunner

/// Wraps `claude -p --print` for streaming translation and `initialize` probing for model discovery.
final class ClaudeCodeRunner: @unchecked Sendable {
    // MARK: Lifecycle

    init() {}

    // MARK: Internal

    static let defaultModel = "sonnet"

    static let debugChannel = CLIDebugChannel(
        id: "claude-code",
        logDirectory: { AppPathManager.current.claudeCodeLogDirectory },
        windowTitle: { String(localized: "service.claude_code.debug_log.window_title") },
        clearTitle: { String(localized: "service.claude_code.debug_log.clear") },
        showInFinderTitle: { String(localized: "service.claude_code.debug_log.show_in_finder") }
    )

    private(set) var tokenUsage: CLITokenUsage?

    static func detectBinaryPath() -> String? {
        locator.detectPath()
    }

    /// Builds arguments for an isolated one-shot `claude` translation run.
    static func buildArguments(
        prompt: String,
        systemPrompt: String?,
        model: String = ClaudeCodeRunner.defaultModel,
        effort: String? = nil
    )
        -> [String] {
        var arguments = [
            "-p", prompt,
            "--print",
            "--verbose",
            "--output-format", "stream-json",
            "--include-partial-messages",
            "--no-session-persistence",
            "--tools", "",
            "--strict-mcp-config",
            "--setting-sources", "",
        ]
        let trimmedModel = model.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedModel.isEmpty {
            arguments += ["--model", trimmedModel]
        }
        if let effort = effort?.trimmingCharacters(in: .whitespacesAndNewlines), !effort.isEmpty {
            arguments += ["--effort", effort]
        }
        if let systemPrompt, !systemPrompt.isEmpty {
            arguments += ["--system-prompt", systemPrompt]
        }
        return arguments
    }

    /// Loads allowlisted `env` variables from `~/.claude/settings.json` for auth/proxy passthrough.
    static func loadClaudeSettingsEnvironment(settingsURL: URL? = nil) -> [String: String] {
        let resolvedSettingsURL = settingsURL
            ?? URL(fileURLWithPath: NSHomeDirectory())
            .appendingPathComponent(".claude")
            .appendingPathComponent("settings.json")

        guard let settingsData = try? Data(contentsOf: resolvedSettingsURL),
              let settings = try? JSONDecoder().decode(ClaudeUserSettings.self, from: settingsData),
              let environment = settings.env
        else {
            return [:]
        }
        return environment
    }

    /// Builds the child environment, always overriding external `CLAUDE_CODE_EFFORT_LEVEL`.
    static func buildProcessEnvironment(
        settingsURL: URL? = nil,
        inheritedEnvironment: [String: String] = ProcessInfo.processInfo.environment,
        effort: String? = nil
    )
        -> [String: String] {
        var processEnvironment = inheritedEnvironment
        for (key, value) in loadClaudeSettingsEnvironment(settingsURL: settingsURL) {
            processEnvironment[key] = value
        }

        // Easydict controls reasoning effort exclusively; never inherit shell/settings effort overrides.
        processEnvironment.removeValue(forKey: "CLAUDE_CODE_EFFORT_LEVEL")
        if let effort = effort?.trimmingCharacters(in: .whitespacesAndNewlines), !effort.isEmpty {
            processEnvironment["CLAUDE_CODE_EFFORT_LEVEL"] = effort
        }
        return processEnvironment
    }

    /// Parses `models` from a Claude CLI `control_response` (`initialize`) payload.
    ///
    /// Supports the Anthropic Agent SDK wire envelope (`response.response.models`) as well as
    /// flat test payloads (`response.models` / `models`).
    static func parseInitializeModels(from root: [String: Any]) -> [CLIModel] {
        let outer = (root["response"] as? [String: Any]) ?? root
        if outer["subtype"] as? String == "error" {
            return []
        }
        let inner = (outer["response"] as? [String: Any]) ?? outer
        guard let entries = inner["models"] as? [[String: Any]] else { return [] }

        var seen = Set<String>()
        var parsed: [CLIModel] = []
        for entry in entries {
            let rawID = (entry["value"] as? String ?? entry["id"] as? String)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !rawID.isEmpty, seen.insert(rawID).inserted else { continue }

            let supportsEffort = entry["supportsEffort"] as? Bool ?? true
            let rawEfforts = entry["supportedEffortLevels"] as? [String] ?? []
            let efforts: [String] = if supportsEffort {
                rawEfforts.isEmpty
                    ? CLIReasoningEffort.fallbackEfforts
                    : CLIReasoningEffort.normalizedEfforts(rawEfforts)
            } else {
                []
            }

            parsed.append(CLIModel(
                id: rawID,
                displayName: entry["displayName"] as? String,
                supportedReasoningEfforts: efforts,
                isDefault: rawID == defaultModel,
                supportsImages: true
            ))
        }

        if !parsed.isEmpty, !parsed.contains(where: \.isDefault) {
            let first = parsed[0]
            parsed[0] = CLIModel(
                id: first.id,
                displayName: first.displayName,
                supportedReasoningEfforts: first.supportedReasoningEfforts,
                isDefault: true,
                supportsImages: first.supportsImages
            )
        }
        return parsed
    }

    /// Queries available models from `claude` via `stream-json` `initialize` handshake.
    static func fetchModelCatalog() async throws -> CLIModelCatalogSnapshot {
        guard let binaryPath = locator.detectPath() else {
            throw ClaudeCodeError.notInstalled
        }
        let environment = buildProcessEnvironment()
        let response = try await probeInitialize(binaryPath: binaryPath, environment: environment)
        let outer = response["response"] as? [String: Any]
        if outer?["subtype"] as? String == "error",
           let errorMessage = outer?["error"] as? String,
           !errorMessage.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            throw ClaudeCodeError.cliError(message: errorMessage)
        }
        let models = parseInitializeModels(from: response)
        guard !models.isEmpty else {
            throw ClaudeCodeError.cliError(message: String(localized: "service.claude_code.cli_error.unknown"))
        }
        return CLIModelCatalogSnapshot(models: models, fetchedAt: Date())
    }

    /// Runs `claude -p --print` with isolated flags and forwards text delta chunks as they arrive.
    func run(
        prompt: String,
        systemPrompt: String? = nil,
        model: String = ClaudeCodeRunner.defaultModel,
        effort: String? = nil,
        onDelta: @escaping @Sendable (String) -> ()
    ) async throws
        -> CLITokenUsage? {
        guard let binaryPath = Self.locator.detectPath() else {
            throw ClaudeCodeError.notInstalled
        }
        try Task.checkCancellation()

        let logger: CLIRunLogger?
        #if AGENT_CLI_DEBUG
        logger = CLIRunLogger(
            channel: Self.debugChannel,
            command: "\(binaryPath) -p <prompt>",
            prompt: prompt
        )
        #else
        logger = nil
        #endif

        let invocation = CLIInvocation(
            executableURL: URL(fileURLWithPath: binaryPath),
            arguments: Self.buildArguments(
                prompt: prompt,
                systemPrompt: systemPrompt,
                model: model,
                effort: effort
            ),
            environment: Self.buildProcessEnvironment(effort: effort),
            workingDirectoryURL: FileManager.default.temporaryDirectory
        )

        let state = LineState()
        let result = try await processRunner.run(invocation, logger: logger) { line in
            if let delta = state.stream.consume(line: line, decoder: state.decoder) {
                onDelta(delta)
            }
            return .continueReading
        }

        let usage = state.stream.usage
        tokenUsage = usage

        if result.wasCancelled {
            throw CancellationError()
        }
        if let readError = result.readError {
            throw readError
        }
        if result.exitCode != 0 {
            throw state.stream.resolveError(stderr: result.stderr)
        }
        return usage
    }

    func cancel() {
        processRunner.cancel()
    }

    // MARK: Private

    private struct ClaudeUserSettings: Decodable {
        let env: [String: String]?
    }

    private final class LineState: @unchecked Sendable {
        let decoder = JSONDecoder()
        var stream = ClaudeCodeStreamState()
    }

    private final class ProbeBox: @unchecked Sendable {
        // MARK: Internal

        func finish(_ continuation: CheckedContinuation<[String: Any], Error>, result: Result<[String: Any], Error>) {
            let shouldResume = lock.withLock { () -> Bool in
                guard !finished else { return false }
                finished = true
                return true
            }
            if shouldResume {
                continuation.resume(with: result)
            }
        }

        // MARK: Private

        private let lock = NSLock()
        private var finished = false
    }

    private static let locator = CLIExecutableLocator(
        binaryName: "claude",
        fallbackPaths: [
            "\(NSHomeDirectory())/.local/bin/claude",
            "\(NSHomeDirectory())/.claude/local/claude",
            "/usr/local/bin/claude",
            "/opt/homebrew/bin/claude",
        ]
    )

    private let processRunner = CLIProcessRunner()

    private static func probeInitialize(
        binaryPath: String,
        environment: [String: String]
    ) async throws
        -> [String: Any] {
        let process = CLIJSONLProcess(queueLabel: "com.easydict.claude-probe-io")
        defer { process.terminate() }

        let requestID = "init-\(UUID().uuidString)"
        let box = ProbeBox()

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let timeoutWork = DispatchWorkItem {
                    process.terminate()
                    box.finish(continuation, result: .failure(URLError(.timedOut)))
                }
                DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 10, execute: timeoutWork)

                do {
                    try process.start(
                        configure: { child in
                            child.executableURL = URL(fileURLWithPath: binaryPath)
                            child.arguments = [
                                "--input-format", "stream-json",
                                "--output-format", "stream-json",
                                "--verbose",
                                "--no-session-persistence",
                                "--tools", "",
                                "--strict-mcp-config",
                                "--setting-sources", "",
                            ]
                            child.environment = environment
                            child.currentDirectoryURL = FileManager.default.temporaryDirectory
                        },
                        messageReceived: { data in
                            guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                                  json["type"] as? String == "control_response",
                                  (json["request_id"] as? String) == requestID
                                  || ((json["response"] as? [String: Any])?["request_id"] as? String) == requestID
                            else { return }
                            timeoutWork.cancel()
                            box.finish(continuation, result: .success(json))
                        },
                        terminated: { stderrData in
                            timeoutWork.cancel()
                            let stderr = String(data: stderrData, encoding: .utf8) ?? ""
                            let err = parseError(fromStdout: "", stderr: stderr)
                            box.finish(continuation, result: .failure(err))
                        }
                    )
                    try process.send([
                        "type": "control_request",
                        "request_id": requestID,
                        "request": ["subtype": "initialize"],
                    ])
                } catch {
                    timeoutWork.cancel()
                    box.finish(continuation, result: .failure(error))
                }
            }
        } onCancel: {
            process.terminate()
        }
    }
}
