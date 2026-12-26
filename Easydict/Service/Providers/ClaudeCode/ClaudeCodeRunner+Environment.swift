//
//  ClaudeCodeRunner+Environment.swift
//  Easydict
//
//  Created by tisfeng on 2026/12/24.
//  Copyright © 2026 izual. All rights reserved.
//

import Foundation

extension ClaudeCodeRunner {
    // MARK: Internal

    struct ExecutionEnvironment: Equatable {
        let environment: [String: String]
        let defaultModel: String?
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

    private struct ClaudeUserSettings: Decodable {
        let env: [String: String]?
        let model: String?
    }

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
