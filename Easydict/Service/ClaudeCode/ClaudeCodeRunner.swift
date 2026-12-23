//
//  ClaudeCodeRunner.swift
//  Easydict
//
//  Copyright © 2026 izual. All rights reserved.
//

import Defaults
import Foundation

// MARK: - ClaudeCodeRunner

/// Wraps `claude -p --print` for streaming translation and `initialize` probing for model discovery.
enum ClaudeCodeRunner {
    // MARK: Internal

    struct ExecutionEnvironment: Equatable {
        let environment: [String: String]
        let defaultModel: String?
    }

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

    /// Loads one snapshot of `~/.claude/settings.json` (cached by mtime/size) for env and model resolution.
    static func resolveExecutionEnvironment(effort: String? = nil) -> ExecutionEnvironment {
        let settings = loadCachedSettings()
        var env = childEnvironment(
            inherited: ProcessInfo.processInfo.environment,
            loginShell: CLIEnvironment.sharedLoginShellEnvironment() ?? [:],
            settings: settings?.env ?? [:]
        )
        // Easydict controls reasoning effort exclusively; never inherit shell/settings effort overrides.
        env.removeValue(forKey: "CLAUDE_CODE_EFFORT_LEVEL")
        if let effort = effort?.trimmingCharacters(in: .whitespacesAndNewlines), !effort.isEmpty {
            env["CLAUDE_CODE_EFFORT_LEVEL"] = effort
        }

        let defaultModel: String?
        if let envModel = env["ANTHROPIC_MODEL"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !envModel.isEmpty {
            defaultModel = envModel
        } else if let fileModel = settings?.model?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !fileModel.isEmpty,
                  fileModel != "default" {
            defaultModel = fileModel
        } else {
            defaultModel = nil
        }
        return ExecutionEnvironment(environment: env, defaultModel: defaultModel)
    }

    /// Parses models, resolved aliases, and default ID from a Claude `initialize` payload.
    static func parseInitializeCatalog(
        from root: [String: Any],
        configuredDefaultModel: String? = nil
    )
        -> (models: [CLIModel], defaultModelID: String?) {
        let outer = (root["response"] as? [String: Any]) ?? root
        if outer["subtype"] as? String == "error" { return ([], nil) }
        let inner = (outer["response"] as? [String: Any]) ?? outer
        guard let entries = inner["models"] as? [[String: Any]] else { return ([], nil) }

        var seen = Set<String>()
        var defaultResolvedModel: String?
        var parsedEntries: [(id: String, aliases: [String], efforts: [String], fast: Bool)] = []

        for entry in entries {
            let rawID = (entry["value"] as? String ?? entry["id"] as? String)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !rawID.isEmpty else { continue }

            let resolvedID = (entry["resolvedModel"] as? String)?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if rawID == "default" {
                if let resolvedID, !resolvedID.isEmpty { defaultResolvedModel = resolvedID }
                continue
            }
            guard seen.insert(rawID).inserted else { continue }

            let rawEfforts = entry["supportedEffortLevels"] as? [String] ?? []
            let supportsEffort = (entry["supportsEffort"] as? Bool == true) || !rawEfforts.isEmpty
            let efforts = supportsEffort
                ? (rawEfforts.isEmpty ? CLIReasoningEffort.fallbackEfforts : rawEfforts)
                : []
            let aliases = (resolvedID != nil && !resolvedID!.isEmpty && resolvedID != rawID) ? [resolvedID!] : []
            parsedEntries.append((rawID, aliases, efforts, entry["supportsFastMode"] as? Bool == true))
        }

        let trimmedConfigured = configuredDefaultModel?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let resolvedDefaultID: String? = if !trimmedConfigured.isEmpty, trimmedConfigured != "default" {
            parsedEntries.first { $0.id == trimmedConfigured || $0.aliases.contains(trimmedConfigured) }?.id
                ?? trimmedConfigured
        } else if let defaultResolvedModel, !defaultResolvedModel.isEmpty {
            parsedEntries.first { $0.id == defaultResolvedModel || $0.aliases.contains(defaultResolvedModel) }?.id
                ?? defaultResolvedModel
        } else {
            parsedEntries.first(where: { $0.id == defaultModel })?.id ?? parsedEntries.first?.id
        }

        let models = parsedEntries.map { entry in
            CLIModel(
                id: entry.id,
                aliases: entry.aliases,
                supportedReasoningEfforts: entry.efforts,
                isDefault: entry.id == resolvedDefaultID,
                supportsFastMode: entry.fast,
                supportsImages: true
            )
        }
        return (models, resolvedDefaultID)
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

    private struct ClaudeUserSettings: Decodable {
        let env: [String: String]?
        let model: String?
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
    private static let settingsLock = NSLock()
    private nonisolated(unsafe) static var cachedSettings: (
        path: String, modified: Date, size: Int, settings: ClaudeUserSettings?
    )?

    private static func loadCachedSettings() -> ClaudeUserSettings? {
        let settingsURL = URL(fileURLWithPath: NSHomeDirectory())
            .appendingPathComponent(".claude")
            .appendingPathComponent("settings.json")
        guard FileManager.default.fileExists(atPath: settingsURL.path) else { return nil }
        let meta = try? settingsURL.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])

        if let modified = meta?.contentModificationDate, let size = meta?.fileSize {
            if let hit = settingsLock.withLock({ cachedSettings }),
               hit.path == settingsURL.path, hit.modified == modified, hit.size == size {
                return hit.settings
            }
        }

        let decoded = (try? Data(contentsOf: settingsURL)).flatMap {
            try? JSONDecoder().decode(ClaudeUserSettings.self, from: $0)
        }
        if let modified = meta?.contentModificationDate, let size = meta?.fileSize {
            settingsLock.withLock { cachedSettings = (settingsURL.path, modified, size, decoded) }
        }
        return decoded
    }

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

// MARK: - Child Environment

extension ClaudeCodeRunner {
    // MARK: Internal

    /// Keep the provider and its credentials together, even when a higher-priority source is incomplete.
    static func childEnvironment(
        inherited: [String: String],
        loginShell: [String: String],
        settings: [String: String]
    )
        -> [String: String] {
        var env = CLIEnvironment.merge(
            inherited: inherited.filter { runtimeKeys.contains($0.key) || shellKeys.contains($0.key) },
            loginShell: loginShell,
            allowedKeys: shellKeys
        )
        env.merge(settings) { _, value in value }
        let providerKeys = shellProviderKeys.union(hostProviderKeys)
        let cloudKeys = bedrockKeys + vertexKeys
        let credentialKeys = bedrockCredentials.union(["GOOGLE_APPLICATION_CREDENTIALS"])
        guard providerKeys.union(credentialKeys).union(cloudKeys).isDisjoint(with: settings.keys) else { return env }

        let useShell = providerKeys.isDisjoint(with: inherited.keys)
        let source = useShell ? loginShell : inherited
        var allowed = useShell ? shellProviderKeys : providerKeys
        // Cloud credentials are host-only and belong to the selected backend.
        if source["CLAUDE_CODE_USE_BEDROCK"] == "1" {
            allowed.formUnion(bedrockKeys)
            if !useShell { allowed.formUnion(bedrockCredentials) }
        }
        if source["CLAUDE_CODE_USE_VERTEX"] == "1" {
            allowed.formUnion(vertexKeys)
            if !useShell { allowed.insert("GOOGLE_APPLICATION_CREDENTIALS") }
        }
        env.merge(source.filter { allowed.contains($0.key) }) { _, value in value }
        return env
    }

    // MARK: Private

    private static let runtimeKeys: Set<String> = [
        "HOME", "USER", "LOGNAME", "SHELL", "TMPDIR", "LANG", "LC_ALL", "LC_CTYPE", "CLAUDE_CONFIG_DIR",
    ]

    private static let shellProviderKeys: Set<String> = [
        "ANTHROPIC_API_KEY",
        "ANTHROPIC_AUTH_TOKEN",
        "ANTHROPIC_BASE_URL",
        "CLAUDE_CODE_USE_BEDROCK",
        "CLAUDE_CODE_USE_VERTEX",
        "CLAUDE_CODE_USE_FOUNDRY",
    ]

    private static let hostProviderKeys = [
        "CLAUDE_CODE_OAUTH_TOKEN",
        "ANTHROPIC_BEDROCK_BASE_URL",
        "ANTHROPIC_VERTEX_BASE_URL",
        "ANTHROPIC_FOUNDRY_BASE_URL",
        "ANTHROPIC_FOUNDRY_API_KEY",
        "ANTHROPIC_FOUNDRY_RESOURCE",
    ]

    private static let bedrockCredentials: Set<String> = [
        "AWS_BEARER_TOKEN_BEDROCK", "AWS_ACCESS_KEY_ID", "AWS_SECRET_ACCESS_KEY", "AWS_SESSION_TOKEN",
    ]

    private static let bedrockKeys = [
        "AWS_PROFILE",
        "AWS_REGION",
        "AWS_DEFAULT_REGION",
    ]

    private static let vertexKeys = [
        "CLOUD_ML_REGION",
        "ANTHROPIC_VERTEX_PROJECT_ID",
    ]

    private static let shellKeys = [
        "PATH",
        "ANTHROPIC_MODEL",
        "SSL_CERT_FILE",
        "NODE_EXTRA_CA_CERTS",
        "HTTPS_PROXY",
        "HTTP_PROXY",
        "ALL_PROXY",
        "NO_PROXY",
        "https_proxy",
        "http_proxy",
        "all_proxy",
        "no_proxy",
    ]
}
