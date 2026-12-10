//
//  CodexCLIInstallationTests.swift
//  EasydictTests
//
//  Created by long2ice on 2026/09/13.
//  Copyright © 2026 izual. All rights reserved.
//

@testable import Easydict
import Foundation
import Testing

// MARK: - CodexCLIInstallationTests

@Suite("CodexCLIInstallation")
struct CodexCLIInstallationTests {
    @Test("buildProcessEnvironment merges, deduplicates, and trims PATH")
    func buildProcessEnvironmentPathHandling() {
        let cases: [([String: String], [String: String]?, String?)] = [
            (
                ["PATH": "/usr/bin:/opt/homebrew/bin::/bin", "FOO": "bar"],
                ["PATH": ":/opt/homebrew/bin:/usr/local/bin:"],
                "/usr/bin:/opt/homebrew/bin:/bin:/usr/local/bin"
            ),
            (["PATH": "/usr/bin:/bin"], nil, "/usr/bin:/bin"),
            (["FOO": "bar"], ["PATH": "/opt/homebrew/bin"], "/opt/homebrew/bin"),
            (["FOO": "bar"], nil, nil),
        ]
        for (inherited, loginShell, expectedPath) in cases {
            let env = CodexCLIInstallation.buildProcessEnvironment(
                inheritedEnvironment: inherited,
                loginShellEnvironment: loginShell
            )
            #expect(env["PATH"] == expectedPath)
            if inherited["FOO"] != nil { #expect(env["FOO"] == "bar") }
        }
    }

    @Test("buildProcessEnvironment fills allowlisted variables while preserving inherited values")
    func buildProcessEnvironmentAllowlistAndPrecedence() {
        let loginShell = [
            "PATH": "/opt/homebrew/bin", "OPENAI_API_KEY": "login-key", "CODEX_API_KEY": "login-codex",
            "CODEX_HOME": "/Users/test/.codex-custom", "SSL_CERT_FILE": "/Users/test/ssl.pem",
            "HTTPS_PROXY": "http://127.0.0.1:7890", "https_proxy": "http://127.0.0.1:8890",
            "SHELL": "/bin/zsh",
        ]
        let env = CodexCLIInstallation.buildProcessEnvironment(
            inheritedEnvironment: ["OPENAI_API_KEY": "parent-key", "CODEX_HOME": "", "FOO": "bar"],
            loginShellEnvironment: loginShell
        )
        #expect(env["OPENAI_API_KEY"] == "parent-key" && env["CODEX_HOME"] == "" && env["FOO"] == "bar")
        #expect(env["CODEX_API_KEY"] == "login-codex" && env["SSL_CERT_FILE"] == "/Users/test/ssl.pem")
        #expect(env["HTTPS_PROXY"] == "http://127.0.0.1:7890" && env["https_proxy"] == "http://127.0.0.1:8890")
        #expect(env["PATH"] == "/opt/homebrew/bin" && env["SHELL"] == nil)
    }

    @Test("CodexMCPIsolation parses TOML headers and disables servers via CLI flags")
    func mcpIsolationArguments() throws {
        let toml = """
        [mcp_servers.alpha]
        command = "alpha"
        [mcp_servers."beta.srv".env]
        KEY = "1"
        """
        let isolation = CodexMCPIsolation()
        let names = isolation.configuredServerNames(in: toml)
        #expect(names == ["alpha", "beta.srv"])
        let args = try isolation.disablingArguments(for: names)
        #expect(args == ["-c", #"mcp_servers={"alpha"={enabled=false},"beta.srv"={enabled=false}}"#])
    }
}
