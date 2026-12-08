//
//  ClaudeCodeRunner.swift
//  Easydict
//
//  Created by Karl on 2026/04/07.
//  Copyright © 2026 izual. All rights reserved.
//

import Foundation

// MARK: - ClaudeCodeRunner

/// Wraps a `claude -p --print` subprocess and delivers streaming text deltas.
///
/// Uses `--print --verbose --output-format stream-json --include-partial-messages` so the CLI emits
/// one JSON event per line. The runner extracts `content_block_delta` text deltas and forwards them
/// to callers, giving token-by-token granularity identical to the Anthropic API SSE stream.
///
/// Each instance represents exactly one subprocess invocation. Create a new instance per translation request.
final class ClaudeCodeRunner: @unchecked Sendable {
    // MARK: Lifecycle

    init() {}

    // MARK: Internal

    /// Model passed via `--model` when the caller does not override it.
    /// `sonnet` keeps translation on a fast, capable model instead of whatever
    /// the CLI default happens to be.
    static let defaultModel = "sonnet"

    static let debugChannel = CLIDebugChannel(
        id: "claude-code",
        logDirectory: { AppPathManager.current.claudeCodeLogDirectory },
        windowTitle: { String(localized: "service.claude_code.debug_log.window_title") },
        clearTitle: { String(localized: "service.claude_code.debug_log.clear") },
        showInFinderTitle: { String(localized: "service.claude_code.debug_log.show_in_finder") }
    )

    /// Token usage populated when the subprocess terminates normally.
    /// `nil` if the process has not yet finished or the `result` event was absent.
    private(set) var tokenUsage: CLITokenUsage?

    /// Runs `which <name>` directly without a login shell.
    static func runWhich(_ name: String) -> String? {
        CLIEnvironment.runWhich(name)
    }

    /// Resolves which shell executable should run login-shell detection.
    static func resolveLoginShellPath(environmentShell: String?) -> String {
        CLIEnvironment.resolveLoginShellPath(environmentShell: environmentShell)
    }

    /// Returns the detected `claude` binary path, or `nil` if not found.
    static func detectBinaryPath() -> String? {
        locator.detectPath()
    }

    /// Builds the argument list for a `claude -p --print` invocation.
    ///
    /// The current Claude Code CLI requires `--verbose` when `--print` is combined
    /// with `--output-format stream-json`. `model` defaults to `defaultModel` so
    /// translation uses a fast, capable model instead of whatever the CLI default
    /// happens to be; pass an empty string to fall back to the CLI default.
    /// `effort` maps to `--effort`; `nil` or empty keeps the CLI default.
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
            "--tools", "", // disable all built-in tools
            "--strict-mcp-config", // ignore user MCP config; no --mcp-config = no servers
            "--setting-sources", "", // skip all settings files to prevent plugin hooks
        ]
        let trimmedModel = model.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedModel.isEmpty {
            arguments += ["--model", trimmedModel]
        }
        if let effort, !effort.isEmpty {
            arguments += ["--effort", effort]
        }
        if let systemPrompt, !systemPrompt.isEmpty {
            arguments += ["--system-prompt", systemPrompt]
        }
        return arguments
    }

    /// Loads string env vars from the user's Claude settings file.
    ///
    /// Returns an empty dictionary if the file is missing, unreadable, malformed,
    /// has no `env` object, or the `env` object contains non-string values.
    static func loadClaudeSettingsEnvironment(settingsURL: URL? = nil) -> [String: String] {
        let resolvedSettingsURL = settingsURL
            ?? URL(fileURLWithPath: NSHomeDirectory())
            .appendingPathComponent(".claude")
            .appendingPathComponent("settings.json")

        guard let settingsData = try? Data(contentsOf: resolvedSettingsURL),
              let settings = try? JSONDecoder().decode(
                  ClaudeUserSettings.self,
                  from: settingsData
              ),
              let environment = settings.env else {
            return [:]
        }

        return environment
    }

    /// Builds the subprocess environment for the Claude CLI invocation.
    ///
    /// Claude settings sources remain disabled, but the user's configured
    /// `env` block is injected explicitly so auth and proxy settings still
    /// reach the subprocess. An explicit effort selection takes precedence
    /// over inherited and settings-file values.
    static func buildProcessEnvironment(
        settingsURL: URL? = nil,
        inheritedEnvironment: [String: String] = ProcessInfo.processInfo.environment,
        effort: String? = nil
    )
        -> [String: String] {
        var processEnvironment = inheritedEnvironment
        let settingsEnvironment = loadClaudeSettingsEnvironment(settingsURL: settingsURL)

        for (key, value) in settingsEnvironment {
            processEnvironment[key] = value
        }

        if let effort, !effort.isEmpty {
            processEnvironment["CLAUDE_CODE_EFFORT_LEVEL"] = effort
        }

        return processEnvironment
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
            // Use a neutral working directory so claude does not scan user folders.
            workingDirectoryURL: FileManager.default.temporaryDirectory
        )

        let state = LineState()
        let result = try await processRunner.run(invocation, logger: logger) { line in
            if let delta = extractTextDelta(from: line, decoder: state.decoder) {
                onDelta(delta)
            } else {
                state.controlLines.append(line)
            }
            return .continueReading
        }

        let controlBuffer = state.controlLines.joined(separator: "\n")
        let usage = parseTokenUsage(from: controlBuffer)
        tokenUsage = usage

        #if AGENT_CLI_DEBUG
        CLIDebugLogCenter.shared.post(
            "[EXIT] code=\(result.exitCode)  duration=\(String(format: "%.1f", result.duration))s",
            channelID: Self.debugChannel.id
        )
        #endif

        if result.wasCancelled {
            throw CancellationError()
        }
        if let readError = result.readError {
            throw readError
        }
        if result.exitCode != 0 {
            throw parseError(fromStdout: controlBuffer, stderr: result.stderr)
        }
        return usage
    }

    /// Terminates the subprocess if it is running.
    func cancel() {
        processRunner.cancel()
    }

    // MARK: Private

    /// User-scoped Claude settings used only for explicit env injection.
    private struct ClaudeUserSettings: Decodable {
        let env: [String: String]?
    }

    /// Mutable parsing state accessed only on `CLIProcessRunner`'s serial output queue.
    private final class LineState: @unchecked Sendable {
        let decoder = JSONDecoder()
        var controlLines: [String] = []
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
}
