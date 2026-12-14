//
//  CodexCLI.swift
//  Easydict
//
//  Copyright © 2026 izual. All rights reserved.
//

import Foundation

// MARK: - CodexCLIInstallation

/// Resolves the executable, environment, and App Server launch flags for local Codex CLI.
enum CodexCLIInstallation {
    // MARK: Internal

    static let disabledToolFeatures = [
        "shell_tool", "shell_snapshot", "browser_use", "browser_use_external",
        "in_app_browser", "computer_use", "image_generation", "apps", "plugins",
        "hooks", "multi_agent", "skill_mcp_dependency_install",
        "tool_call_mcp_elicitation", "tool_suggest", "workspace_dependencies",
    ]

    static func buildProcessEnvironment() -> [String: String] {
        CLIEnvironment.merge(
            inherited: ProcessInfo.processInfo.environment,
            allowedKeys: loginShellEnvironmentKeys
        )
    }

    static func detectCodexBinary() throws -> String {
        guard let path = detectBinaryPath() else { throw CodexError.notInstalled }
        return path
    }

    static func detectBinaryPath() -> String? {
        // Check desktop installs before even a cached PATH match.
        desktopPaths.first { FileManager.default.isExecutableFile(atPath: $0) } ?? locator.detectPath()
    }

    /// Reads `[mcp_servers.<name>]` section names from `config.toml` so cold starts disable them up front.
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

    /// Configures `codex app-server` with strict tool, memory, web-search, and MCP isolation.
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
            "-c", #"model_reasoning_effort="low""#,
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

    private static let loginShellEnvironmentKeys = [
        "PATH", "OPENAI_API_KEY", "CODEX_API_KEY", "CODEX_ACCESS_TOKEN",
        "CODEX_HOME", "CODEX_CA_CERTIFICATE", "SSL_CERT_FILE",
        "HTTPS_PROXY", "HTTP_PROXY", "ALL_PROXY", "NO_PROXY",
        "https_proxy", "http_proxy", "all_proxy", "no_proxy",
    ]

    private static let desktopPaths = [
        "/Applications/Codex.app/Contents/Resources/codex",
        "/Applications/ChatGPT.app/Contents/Resources/codex-cli/CodexCLI.app/Contents/MacOS/codex",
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
}

// MARK: - CodexMCPIsolation

/// Enforces zero enabled MCP servers and a read-only ephemeral thread before sending user content.
struct CodexMCPIsolation {
    // MARK: Internal

    func enabledServers(in response: [String: Any]) -> [String]? {
        guard let configuration = response["config"] as? [String: Any],
              let servers = configuration["mcp_servers"] as? [String: Any] else { return nil }
        var enabled: [String] = []
        for (name, value) in servers {
            guard let server = value as? [String: Any] else { return nil }
            if let flag = server["enabled"] {
                guard let flag = flag as? Bool else { return nil }
                if !flag { continue }
            }
            enabled.append(name)
        }
        return enabled.sorted()
    }

    func disablingArguments(for serverNames: [String]) throws -> [String] {
        guard !serverNames.isEmpty else { return [] }
        let encoder = JSONEncoder()
        encoder.outputFormatting = .withoutEscapingSlashes
        let entries = try serverNames.sorted().map { name in
            guard let key = String(data: try encoder.encode(name), encoding: .utf8) else {
                preconditionFailure("JSONEncoder returned non-UTF-8 data")
            }
            return "\(key)={enabled=false}"
        }
        return ["-c", "mcp_servers={\(entries.joined(separator: ","))}"]
    }

    func acceptsThread(_ response: [String: Any]) -> Bool {
        guard let thread = response["thread"] as? [String: Any],
              let identifier = thread["id"] as? String, !identifier.isEmpty,
              thread["ephemeral"] as? Bool == true,
              let sandbox = response["sandbox"] as? [String: Any],
              sandbox["type"] as? String == "readOnly",
              response["approvalPolicy"] as? String == "never" else { return false }
        return sandbox["networkAccess"] as? Bool == false
    }

    func configuredServerNames(in configTOML: String) -> [String] {
        var names = Set<String>()
        for line in configTOML.split(whereSeparator: \.isNewline) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard let match = trimmed.firstMatch(of: Self.headerRegex),
                  let rawName = match.output.1 ?? match.output.2 ?? match.output.3 else { continue }
            let name = String(rawName)
            if !name.isEmpty { names.insert(name) }
        }
        return names.sorted()
    }

    // MARK: Private

    private static let headerRegex = /^\[\s*mcp_servers\s*\.\s*(?:"([^"]+)"|'([^']+)'|([A-Za-z0-9_-]+))\s*(?:\.|])/
}
