//
//  GitHubCopilotRunner.swift
//  Easydict
//
//  Created by tisfeng on 2026/09/24.
//

import Foundation

// MARK: - GitHubCopilotRunner

/// Wraps one `copilot -p` subprocess and delivers streaming text deltas.
///
/// The CLI emits one JSON event per line under `--output-format json`. The runner extracts
/// `assistant.message_delta` text and forwards it to callers; every other event type is
/// retained as a control line for post-exit error, fallback, and usage parsing.
///
/// Each instance represents exactly one subprocess invocation. Create a new instance per request.
final class GitHubCopilotRunner: @unchecked Sendable {
    // MARK: Lifecycle

    init() {}

    // MARK: Internal

    /// Disposable per-request directories: a redirected CLI home and an empty working directory.
    struct Sandbox {
        let root: URL
        let homeDirectory: URL
        let workingDirectory: URL
        let logDirectory: URL
    }

    /// Placeholder tool name passed to `--available-tools`.
    ///
    /// `--available-tools` is an allowlist that hides every tool not named in it, so naming a
    /// tool that does not exist removes the tool surface entirely. Verified against
    /// Copilot CLI 1.0.86: the reported `tool_count` drops from 19 to 0.
    static let disabledToolsSentinel = "__easydict_tools_disabled__"

    static let debugChannel = CLIDebugChannel(
        id: "github-copilot",
        logDirectory: { AppPathManager.current.githubCopilotLogDirectory },
        windowTitle: { String(localized: "service.github_copilot.debug_log.window_title") },
        clearTitle: { String(localized: "service.github_copilot.debug_log.clear") },
        showInFinderTitle: { String(localized: "service.github_copilot.debug_log.show_in_finder") }
    )

    /// Usage populated when the subprocess terminates normally.
    /// `nil` when the process has not finished or the `result` event was absent.
    private(set) var tokenUsage: GitHubCopilotUsage?

    /// Returns the detected `copilot` binary path, or `nil` if not found.
    static func detectBinaryPath() -> String? {
        locator.detectPath()
    }

    /// Builds the argument list for one `copilot -p` invocation.
    static func buildArguments(
        prompt: String,
        model: String,
        effort: String?,
        isolationArguments: [String],
        logDirectoryPath: String
    )
        -> [String] {
        var arguments = [
            "-p", prompt,
            "--output-format", "json",
            "--no-color",
            "--log-dir", logDirectoryPath,
        ] + isolationArguments
        let trimmedModel = model.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedModel.isEmpty {
            arguments += ["--model", trimmedModel]
        }
        if let effort, !effort.isEmpty {
            arguments += ["--reasoning-effort", effort]
        }
        // Variadic; keep last so it cannot consume another flag as a tool name.
        arguments += ["--available-tools", disabledToolsSentinel]
        return arguments
    }

    /// Builds the subprocess environment.
    ///
    /// `COPILOT_HOME` is redirected to a disposable per-request directory so session state
    /// does not accumulate in the user's own CLI state, and `COPILOT_ALLOW_ALL` is stripped.
    static func buildProcessEnvironment(
        homeDirectoryPath: String,
        inheritedEnvironment: [String: String] = ProcessInfo.processInfo.environment
    )
        -> [String: String] {
        var environment = inheritedEnvironment
        environment["COPILOT_HOME"] = homeDirectoryPath
        environment.removeValue(forKey: "COPILOT_ALLOW_ALL")
        return environment
    }

    /// Creates the disposable sandbox for one invocation.
    static func makeSandboxDirectory() throws -> Sandbox {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("easydict-copilot-\(UUID().uuidString)", isDirectory: true)
        let home = root.appendingPathComponent("home", isDirectory: true)
        let working = root.appendingPathComponent("work", isDirectory: true)
        let logs = root.appendingPathComponent("logs", isDirectory: true)
        do {
            for directory in [root, home, working, logs] {
                try FileManager.default.createDirectory(
                    at: directory, withIntermediateDirectories: true,
                    attributes: [.posixPermissions: 0o700]
                )
            }
        } catch {
            try? FileManager.default.removeItem(at: root)
            throw error
        }
        return Sandbox(root: root, homeDirectory: home, workingDirectory: working, logDirectory: logs)
    }

    /// Removes the sandbox, discarding sessions, logs, and caches written during the run.
    static func removeSandbox(_ sandbox: Sandbox) {
        do {
            try FileManager.default.removeItem(at: sandbox.root)
        } catch let error as NSError where error.code == NSFileNoSuchFileError {
            // Already gone; nothing to clean up.
        } catch {
            logError("Failed to remove GitHub Copilot sandbox at \(sandbox.root.path): \(error)")
        }
    }

    /// Runs `copilot` via persistent ACP session when supported, falling back to one-shot `-p`
    /// if ACP initialization fails before any text arrives.
    ///
    /// - Throws: `GitHubCopilotError.unexpectedToolUse` if the CLI reports a tool request
    ///   despite the removed tool surface.
    func run(
        prompt: String,
        model: String,
        effort: String?,
        models: [GitHubCopilotModel],
        onDelta: @escaping @Sendable (String) -> ()
    ) async throws
        -> GitHubCopilotUsage? {
        guard let binaryPath = Self.locator.detectPath() else {
            throw GitHubCopilotError.notInstalled
        }
        try checkNotCancelled()

        let environment = GitHubCopilotEnvironment.resolve()
        try checkNotCancelled()

        let resolvedModel = model.isEmpty
            ? try GitHubCopilotEnvironment.defaultModel(environment: environment) : model
        // Resolve CLI defaults from local settings before checking saved capabilities.
        // Unknown models omit the override; translation never refreshes the catalog.
        let supportedEfforts = models.first { $0.id == resolvedModel && $0.isAvailable }?
            .reasoningEfforts ?? []
        let resolvedEffort = effort.flatMap { supportedEfforts.contains($0) ? $0 : nil }

        let capabilities = try GitHubCopilotEnvironment.capabilities(
            binary: binaryPath,
            workingDirectory: FileManager.default.temporaryDirectory,
            environment: environment
        )
        try checkNotCancelled()

        let params = GitHubCopilotRequestParameters(
            prompt: prompt,
            model: resolvedModel,
            effort: resolvedEffort,
            binaryPath: binaryPath,
            environment: environment,
            isolationArguments: capabilities.isolationArguments
        )

        if capabilities.supportsACP {
            let yieldTracker = YieldTracker()
            do {
                let usage = try await runViaACP(params) { delta in
                    yieldTracker.markYielded()
                    onDelta(delta)
                }
                tokenUsage = usage
                return usage
            } catch let fallbackError as GitHubCopilotACPFallbackError where !yieldTracker.didYield() {
                try checkNotCancelled()
                logWarn(
                    "GitHub Copilot ACP failed before streaming, falling back to -p: "
                        + "\(fallbackError.underlying.localizedDescription)"
                )
            }
        }

        return try await runOneShot(params, onDelta: onDelta)
    }

    /// Terminates any active ACP request or one-shot subprocess.
    func cancel() {
        let cancelACP = cancelStateLock.withLock { () -> (@Sendable () -> ())? in
            isCancelled = true
            let hook = cancelHook
            cancelHook = nil
            return hook
        }
        cancelACP?()
        processRunner.cancel()
    }

    // MARK: Private

    /// Mutable parsing state accessed only on `CLIProcessRunner`'s serial output queue
    /// and after `processRunner.run` completes.
    private final class LineState: @unchecked Sendable {
        let decoder = JSONDecoder()
        var stream = GitHubCopilotStreamState()
    }

    /// Tracks whether at least one text delta was already delivered to the caller.
    private final class YieldTracker: @unchecked Sendable {
        // MARK: Internal

        func markYielded() { lock.withLock { yielded = true } }
        func didYield() -> Bool { lock.withLock { yielded } }

        // MARK: Private

        private let lock = NSLock()
        private var yielded = false
    }

    private static let locator = CLIExecutableLocator(
        binaryName: "copilot",
        fallbackPaths: [
            "/opt/homebrew/bin/copilot",
            "/usr/local/bin/copilot",
            "\(NSHomeDirectory())/.local/bin/copilot",
        ]
    )

    private let processRunner = CLIProcessRunner()
    private let cancelStateLock = NSLock()
    private var isCancelled = false
    private var cancelHook: (@Sendable () -> ())?

    private func checkNotCancelled() throws {
        try Task.checkCancellation()
        if cancelStateLock.withLock({ isCancelled }) {
            throw CancellationError()
        }
    }

    private func makeDebugLogger(command: String, prompt: String) -> CLIRunLogger? {
        #if AGENT_CLI_DEBUG
        CLIRunLogger(channel: Self.debugChannel, command: command, prompt: prompt)
        #else
        nil
        #endif
    }

    private func runViaACP(
        _ params: GitHubCopilotRequestParameters,
        onDelta: @escaping @Sendable (String) -> ()
    ) async throws
        -> GitHubCopilotUsage? {
        let logger = makeDebugLogger(command: "\(params.binaryPath) --acp --stdio", prompt: params.prompt)
        let task = Task {
            try await GitHubCopilotACPClient.shared.run(params, logger: logger, onDelta: onDelta)
        }
        let cancelledBeforeRegister = cancelStateLock.withLock { () -> Bool in
            if isCancelled { return true }
            cancelHook = { task.cancel() }
            return false
        }
        if cancelledBeforeRegister {
            task.cancel()
        }
        defer {
            cancelStateLock.withLock { cancelHook = nil }
        }
        return try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
    }

    private func runOneShot(
        _ params: GitHubCopilotRequestParameters,
        onDelta: @escaping @Sendable (String) -> ()
    ) async throws
        -> GitHubCopilotUsage? {
        let sandbox = try Self.makeSandboxDirectory()
        defer { Self.removeSandbox(sandbox) }
        try GitHubCopilotEnvironment.prepareAuthentication(
            in: sandbox.homeDirectory, environment: params.environment
        )

        let logger = makeDebugLogger(command: "\(params.binaryPath) -p <prompt>", prompt: params.prompt)
        let processEnvironment = Self.buildProcessEnvironment(
            homeDirectoryPath: sandbox.homeDirectory.path, inheritedEnvironment: params.environment
        )
        let invocation = CLIInvocation(
            executableURL: URL(fileURLWithPath: params.binaryPath),
            arguments: Self.buildArguments(
                prompt: params.prompt,
                model: params.model,
                effort: params.effort,
                isolationArguments: params.isolationArguments,
                logDirectoryPath: sandbox.logDirectory.path
            ),
            environment: processEnvironment,
            workingDirectoryURL: sandbox.workingDirectory
        )

        let state = LineState()
        let result = try await processRunner.run(invocation, logger: logger) { line in
            switch state.stream.consume(line: line, decoder: state.decoder) {
            case let .delta(delta):
                onDelta(delta)
                return .continueReading
            case .unexpectedToolUse:
                return .abort(GitHubCopilotError.unexpectedToolUse)
            case .none:
                return .continueReading
            }
        }

        let usage = state.stream.usage
        tokenUsage = usage

        if let abortError = result.abortError {
            throw abortError
        }
        if result.wasCancelled {
            throw CancellationError()
        }
        if let readError = result.readError {
            throw readError
        }
        if result.exitCode != 0 {
            throw state.stream.resolveError(stderr: result.stderr)
        }

        if !state.stream.didYieldText, let fallback = state.stream.fallbackMessage {
            // Some CLI versions only emit a complete message instead of incremental deltas.
            onDelta(fallback)
        }
        return usage
    }
}
