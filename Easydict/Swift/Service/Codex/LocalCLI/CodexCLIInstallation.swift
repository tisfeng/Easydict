//
//  CodexCLIInstallation.swift
//  Easydict
//
//  Created by long2ice on 2026/05/07.
//  Copyright © 2026 izual. All rights reserved.
//

import Foundation

/// Resolves the executable and environment of a user-installed Codex.
enum CodexCLIInstallation {
    // MARK: Internal

    /// Codex feature flags disabled for translation-only subprocess runs.
    ///
    /// Official references:
    /// - CLI `--disable`: https://developers.openai.com/codex/cli/reference
    /// - Feature flags: https://developers.openai.com/codex/config-basic#feature-flags
    /// - Feature list: https://developers.openai.com/codex/cli/reference#codex-features
    static let disabledToolFeatures = [
        "shell_tool",
        "shell_snapshot",
        "browser_use",
        "browser_use_external",
        "in_app_browser",
        "computer_use",
        "image_generation",
        "apps",
        "plugins",
        "hooks",
        "multi_agent",
        "skill_mcp_dependency_install",
        "tool_call_mcp_elicitation",
        "tool_suggest",
        "workspace_dependencies",
    ]

    /// Runs `which <name>` directly (without a login shell).
    ///
    /// Used by unit tests, which run in an environment where PATH is already set correctly.
    static func runWhich(_ name: String) -> String? {
        CLIEnvironment.runWhich(name)
    }

    /// Resolves which shell executable should run login-shell detection.
    ///
    /// Accepts the user's configured shell when it is an absolute executable path,
    /// and otherwise falls back to `/bin/zsh`.
    static func resolveLoginShellPath(environmentShell: String?) -> String {
        CLIEnvironment.resolveLoginShellPath(environmentShell: environmentShell)
    }

    /// Builds the subprocess environment for the Codex CLI invocation.
    ///
    /// Parent values win, but Finder / Dock launches often miss shell-profile values.
    /// The login-shell environment only fills allowlisted auth, Codex home, and proxy
    /// variables that are absent from the parent. `PATH` is merged separately so npm
    /// shebang shims (`#!/usr/bin/env node`) can resolve `node`.
    static func buildProcessEnvironment(
        inheritedEnvironment: [String: String] = ProcessInfo.processInfo.environment,
        loginShellEnvironment: [String: String]? = CodexCLIInstallation.loginShellEnvironment()
    )
        -> [String: String] {
        shellEnvironment.merge(inherited: inheritedEnvironment, loginShell: loginShellEnvironment)
    }

    /// Returns allowlisted variables from the user's login-shell environment.
    ///
    /// The result is cached after the first successful lookup so the login-shell
    /// invocation only happens once per app session.
    static func loginShellEnvironment() -> [String: String]? {
        shellEnvironment.load()
    }

    /// Extracts allowlisted `KEY=value` pairs framed by environment sentinels.
    /// Returns `nil` when either sentinel is missing.
    static func extractLoginShellEnvironment(from output: String) -> [String: String]? {
        shellEnvironment.extract(from: output)
    }

    /// Builds the shell script used to print allowlisted environment values.
    ///
    /// zsh and bash runtime rc files are sourced silently because macOS GUI apps
    /// often miss variables exported from `~/.zshrc` or `~/.bashrc`.
    static func loginShellEnvironmentCommand(shellPath: String) -> String {
        shellEnvironment.command(shellPath: shellPath)
    }

    /// Returns the path to the first `codex` binary found on this machine.
    ///
    /// - Throws: `CodexCLIError.notInstalled` if no binary is found.
    static func detectCodexBinary() throws -> String {
        guard let path = locator.detectPath() else {
            throw CodexCLIError.notInstalled
        }
        return path
    }

    /// Returns the detected `codex` binary path, or `nil` if not found.
    ///
    /// Used by the configuration view status row.
    static func detectBinaryPath() -> String? {
        locator.detectPath()
    }

    /// Reads configured MCP server names from `config.toml` so local App Server
    /// cold starts can disable them on the first launch without a restart.
    static func configuredMCPServerNames(
        environment: [String: String] = buildProcessEnvironment(),
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
    )
        -> [String] {
        let codexHomeURL: URL
        if let codexHomePath = environment["CODEX_HOME"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !codexHomePath.isEmpty {
            codexHomeURL = URL(fileURLWithPath: codexHomePath, isDirectory: true)
        } else {
            codexHomeURL = homeDirectory.appendingPathComponent(".codex", isDirectory: true)
        }
        let configURL = codexHomeURL.appendingPathComponent("config.toml", isDirectory: false)
        guard let contents = try? String(contentsOf: configURL, encoding: .utf8) else { return [] }
        return CodexMCPIsolation().configuredServerNames(in: contents)
    }

    /// Reuse the installed CLI's account, provider and environment.
    static func configureAppServer(_ process: Process, disablingMCPServers serverNames: [String] = []) throws {
        let executable = try detectCodexBinary()
        var environment = buildProcessEnvironment()
        environment["RUST_LOG"] = "off"
        process.executableURL = URL(fileURLWithPath: executable)
        process.environment = environment
        process.currentDirectoryURL = FileManager.default.temporaryDirectory
        process.arguments = [
            "app-server", "--listen", "stdio://",
            "-c", #"history.persistence="none""#,
            "-c", #"web_search="disabled""#,
            "-c", "project_doc_max_bytes=0",
            "-c", "analytics.enabled=false",
            "-c", "feedback.enabled=false",
            "-c", "skills.bundled.enabled=false",
            "-c", "skills.include_instructions=false",
            "-c", "check_for_update_on_startup=false",
            "-c", "features.memories=false",
            "-c", "features.goals=false",
            "-c", "features.skill_search=false",
            "-c", "features.remote_plugin=false",
        ] + (try CodexMCPIsolation().disablingArguments(for: serverNames))
            + disabledToolFeatures.flatMap { ["--disable", $0] }
    }

    // MARK: Private

    /// Login-shell variables that are safe and useful for translation subprocesses.
    private static let loginShellEnvironmentKeys = [
        "PATH", "OPENAI_API_KEY", "CODEX_API_KEY", "CODEX_ACCESS_TOKEN",
        "CODEX_HOME", "CODEX_CA_CERTIFICATE", "SSL_CERT_FILE",
        "HTTPS_PROXY", "HTTP_PROXY", "ALL_PROXY", "NO_PROXY",
        "https_proxy", "http_proxy", "all_proxy", "no_proxy",
    ]

    private static let locator = CLIExecutableLocator(
        binaryName: "codex",
        fallbackPaths: [
            "\(NSHomeDirectory())/.local/bin/codex",
            "\(NSHomeDirectory())/.codex/bin/codex",
            "/usr/local/bin/codex",
            "/opt/homebrew/bin/codex",
        ]
    )

    private static let shellEnvironment = CLIShellEnvironment(
        allowedKeys: loginShellEnvironmentKeys,
        beginSentinel: "__EZ_CODEX_ENV_BEGIN__",
        endSentinel: "__EZ_CODEX_ENV_END__"
    )
}
