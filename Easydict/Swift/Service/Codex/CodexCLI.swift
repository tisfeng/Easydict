//
//  CodexCLI.swift
//  Easydict
//

import Foundation

// MARK: - CodexCLIInstallation

/// Resolves the executable, environment, and App Server launch flags for local Codex CLI.
enum CodexCLIInstallation {
    // MARK: Internal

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

    static func buildProcessEnvironment(
        inheritedEnvironment: [String: String] = ProcessInfo.processInfo.environment,
        loginShellEnvironment: [String: String]? = CodexCLIInstallation.loginShellEnvironment()
    )
        -> [String: String] {
        shellEnvironment.merge(inherited: inheritedEnvironment, loginShell: loginShellEnvironment)
    }

    static func loginShellEnvironment() -> [String: String]? {
        shellEnvironment.load()
    }

    static func extractLoginShellEnvironment(from output: String) -> [String: String]? {
        shellEnvironment.extract(from: output)
    }

    static func loginShellEnvironmentCommand(shellPath: String) -> String {
        shellEnvironment.command(shellPath: shellPath)
    }

    static func detectCodexBinary() throws -> String {
        guard let path = locator.detectPath() else {
            throw CodexError.notInstalled
        }
        return path
    }

    static func detectBinaryPath() -> String? {
        locator.detectPath()
    }

    /// Reads configured MCP server names from `config.toml` so cold starts disable them up front.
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
        for rawLine in configTOML.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline) {
            if let name = Self.parseMCPServerHeaderName(from: rawLine) {
                names.insert(name)
            }
        }
        return names.sorted()
    }

    // MARK: Private

    private static func parseMCPServerHeaderName(from rawLine: Substring) -> String? {
        let line = rawLine.trimmingCharacters(in: .whitespaces)
        guard line.hasPrefix("["), !line.hasPrefix("[[") else { return nil }
        var index = line.index(after: line.startIndex)
        guard parseKeySegment(in: line, index: &index) == "mcp_servers" else { return nil }
        skipHorizontalWhitespace(in: line, index: &index)
        guard index < line.endIndex, line[index] == "." else { return nil }
        index = line.index(after: index)
        guard let serverName = parseKeySegment(in: line, index: &index), !serverName.isEmpty else { return nil }
        skipHorizontalWhitespace(in: line, index: &index)
        guard index < line.endIndex else { return nil }
        if line[index] == "." {
            guard advanceToClosingBracket(in: line, index: &index) else { return nil }
        }
        guard index < line.endIndex, line[index] == "]" else { return nil }
        let trailing = line[line.index(after: index)...].trimmingCharacters(in: .whitespaces)
        guard trailing.isEmpty || trailing.hasPrefix("#") else { return nil }
        return serverName
    }

    private static func skipHorizontalWhitespace(in line: String, index: inout String.Index) {
        while index < line.endIndex, line[index] == " " || line[index] == "\t" {
            index = line.index(after: index)
        }
    }

    private static func parseKeySegment(in line: String, index: inout String.Index) -> String? {
        skipHorizontalWhitespace(in: line, index: &index)
        guard index < line.endIndex else { return nil }
        switch line[index] {
        case "\"":
            return parseBasicString(in: line, index: &index)
        case "'":
            return parseLiteralString(in: line, index: &index)
        default:
            let start = index
            while index < line.endIndex, isBareKeyCharacter(line[index]) {
                index = line.index(after: index)
            }
            return start == index ? nil : String(line[start ..< index])
        }
    }

    private static func isBareKeyCharacter(_ character: Character) -> Bool {
        character.isASCII && (character.isLetter || character.isNumber || character == "_" || character == "-")
    }

    private static func parseLiteralString(in line: String, index: inout String.Index) -> String? {
        index = line.index(after: index)
        let start = index
        while index < line.endIndex {
            if line[index] == "'" {
                let value = String(line[start ..< index])
                index = line.index(after: index)
                return value
            }
            index = line.index(after: index)
        }
        return nil
    }

    private static func parseBasicString(in line: String, index: inout String.Index) -> String? {
        index = line.index(after: index)
        var result = ""
        while index < line.endIndex {
            let character = line[index]
            if character == "\"" {
                index = line.index(after: index)
                return result
            }
            if character == "\\" {
                index = line.index(after: index)
                guard let escaped = decodeTOMLEscape(in: line, index: &index) else { return nil }
                result.append(escaped)
            } else {
                result.append(character)
                index = line.index(after: index)
            }
        }
        return nil
    }

    private static func decodeTOMLEscape(in line: String, index: inout String.Index) -> Character? {
        guard index < line.endIndex else { return nil }
        let code = line[index]
        index = line.index(after: index)
        switch code {
        case "\"": return "\""
        case "\\": return "\\"
        case "b": return "\u{08}"
        case "f": return "\u{0C}"
        case "n": return "\n"
        case "r": return "\r"
        case "t": return "\t"
        case "u": return decodeUnicodeScalar(in: line, index: &index, length: 4)
        case "U": return decodeUnicodeScalar(in: line, index: &index, length: 8)
        default: return nil
        }
    }

    private static func decodeUnicodeScalar(in line: String, index: inout String.Index, length: Int) -> Character? {
        guard let end = line.index(index, offsetBy: length, limitedBy: line.endIndex),
              let value = UInt32(line[index ..< end], radix: 16),
              let scalar = UnicodeScalar(value)
        else { return nil }
        index = end
        return Character(scalar)
    }

    private static func advanceToClosingBracket(in line: String, index: inout String.Index) -> Bool {
        while index < line.endIndex {
            switch line[index] {
            case "]":
                return true
            case "\"":
                guard parseBasicString(in: line, index: &index) != nil else { return false }
            case "'":
                guard parseLiteralString(in: line, index: &index) != nil else { return false }
            default:
                index = line.index(after: index)
            }
        }
        return false
    }
}
