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

    /// Runs `which <name>` directly, without a login shell.
    static func runWhich(_ name: String) -> String? {
        CLIEnvironment.runWhich(name)
    }

    /// Resolves which shell executable should run login-shell detection.
    static func resolveLoginShellPath(environmentShell: String?) -> String {
        CLIEnvironment.resolveLoginShellPath(environmentShell: environmentShell)
    }

    /// Runs a command via the user's login shell, returning trimmed stdout or nil on failure.
    static func runViaLoginShell(_ command: String) -> String? {
        CLIEnvironment.runViaLoginShell(command)
    }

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

    /// Runs `copilot -p` with isolation flags and forwards text deltas as they arrive.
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
        try Task.checkCancellation()

        let environment = GitHubCopilotEnvironment.resolve()
        try Task.checkCancellation()

        let sandbox = try Self.makeSandboxDirectory()
        defer { Self.removeSandbox(sandbox) }
        let resolvedModel = model.isEmpty
            ? try GitHubCopilotEnvironment.defaultModel(environment: environment) : model
        // Resolve CLI defaults from local settings before checking saved capabilities.
        // Unknown models omit the override; translation never refreshes the catalog.
        let supportedEfforts = models.first { $0.id == resolvedModel && $0.isAvailable }?
            .reasoningEfforts ?? []
        let resolvedEffort = effort.flatMap { supportedEfforts.contains($0) ? $0 : nil }
        try GitHubCopilotEnvironment.prepareAuthentication(
            in: sandbox.homeDirectory, environment: environment
        )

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

        let processEnvironment = Self.buildProcessEnvironment(
            homeDirectoryPath: sandbox.homeDirectory.path, inheritedEnvironment: environment
        )
        let isolation = try GitHubCopilotEnvironment.isolationArguments(
            binary: binaryPath, workingDirectory: sandbox.workingDirectory, environment: processEnvironment
        )
        let invocation = CLIInvocation(
            executableURL: URL(fileURLWithPath: binaryPath),
            arguments: Self.buildArguments(
                prompt: prompt,
                model: resolvedModel,
                effort: resolvedEffort,
                isolationArguments: isolation,
                logDirectoryPath: sandbox.logDirectory.path
            ),
            environment: processEnvironment,
            workingDirectoryURL: sandbox.workingDirectory
        )

        let state = LineState()
        let result = try await processRunner.run(invocation, logger: logger) { line in
            if toolRequestCount(from: line) > 0 {
                state.controlLines.append(line)
                return .abort(GitHubCopilotError.unexpectedToolUse)
            }
            if let delta = extractMessageDelta(from: line, decoder: state.decoder) {
                state.didYieldText = true
                onDelta(delta)
            } else {
                state.controlLines.append(line)
            }
            return .continueReading
        }

        let controlBuffer = state.controlLines.joined(separator: "\n")
        let usage = parseGitHubCopilotUsage(from: controlBuffer)
        tokenUsage = usage

        #if AGENT_CLI_DEBUG
        CLIDebugLogCenter.shared.post(
            "[EXIT] code=\(result.exitCode)  duration=\(String(format: "%.1f", result.duration))s",
            channelID: Self.debugChannel.id
        )
        #endif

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
            throw parseGitHubCopilotError(fromStdout: controlBuffer, stderr: result.stderr)
        }

        if !state.didYieldText {
            // Some CLI versions only emit a complete message instead of incremental deltas.
            let fallback = state.controlLines
                .lazy
                .compactMap { extractMessageContent(from: $0, decoder: state.decoder) }
                .first { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            if let fallback {
                onDelta(fallback)
            }
        }
        return usage
    }

    /// Terminates the subprocess if it is running.
    func cancel() {
        processRunner.cancel()
    }

    // MARK: Private

    /// Mutable parsing state accessed only on `CLIProcessRunner`'s serial output queue
    /// and after `processRunner.run` completes.
    private final class LineState: @unchecked Sendable {
        let decoder = JSONDecoder()
        var controlLines: [String] = []
        var didYieldText = false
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
}
