//
//  CodexCLIRunnerEnvironmentTests.swift
//  EasydictTests
//
//  Created by long2ice on 2026/09/13.
//  Copyright © 2026 izual. All rights reserved.
//

@testable import Easydict
import Foundation
import Testing

// MARK: - CodexCLIRunnerEnvironmentTests

@Suite("CodexCLIRunner environment")
struct CodexCLIRunnerEnvironmentTests {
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

    @Test("loginShellEnvironmentCommand and resolveLoginShellPath handle shell variants")
    func loginShellCommandsAndPathResolution() throws {
        let zsh = CodexCLIInstallation.loginShellEnvironmentCommand(shellPath: "/bin/zsh")
        #expect(zsh.contains(#". "$HOME/.zshrc""#) && zsh.contains("CODEX_API_KEY"))
        #expect(try #require(zsh.range(of: ".zshrc")?.lowerBound) <
            #require(zsh.range(of: "__EZ_CODEX_ENV_BEGIN__")?.lowerBound))

        let bash = CodexCLIInstallation.loginShellEnvironmentCommand(shellPath: "/bin/bash")
        #expect(bash.contains(#". "$HOME/.bashrc""#) && !bash.contains(".zshrc"))
        #expect(try #require(bash.range(of: ".bashrc")?.lowerBound) <
            #require(bash.range(of: "__EZ_CODEX_ENV_BEGIN__")?.lowerBound))

        let fish = CodexCLIInstallation.loginShellEnvironmentCommand(shellPath: "/usr/local/bin/fish")
        #expect(!fish.contains(".zshrc") && !fish.contains(".bashrc") && fish.contains("__EZ_CODEX_ENV_BEGIN__"))

        #expect(CodexCLIInstallation.resolveLoginShellPath(environmentShell: "/bin/sh") == "/bin/sh")
        #expect(CodexCLIInstallation.resolveLoginShellPath(environmentShell: "/tmp/not-a-shell") == "/bin/zsh")
    }

    @Test("extractLoginShellEnvironment handles banners, sentinels, allowlist, and spaces")
    func extractLoginShellEnvironmentCases() {
        let framed = framedLoginShellEnvironment(
            [
                "PATH=/Applications/Some Tool.app/Contents/MacOS:/usr/bin",
                "OPENAI_API_KEY=sk-test=value",
                "CODEX_HOME=/Users/test/Codex Home",
                "SHELL=/bin/zsh",
            ],
            banner: "Welcome to zsh"
        )
        let parsed = CodexCLIInstallation.extractLoginShellEnvironment(from: framed)
        #expect(parsed?["PATH"] == "/Applications/Some Tool.app/Contents/MacOS:/usr/bin")
        #expect(parsed?["OPENAI_API_KEY"] == "sk-test=value")
        #expect(parsed?["CODEX_HOME"] == "/Users/test/Codex Home" && parsed?["SHELL"] == nil)

        #expect(CodexCLIInstallation.extractLoginShellEnvironment(from: "PATH=/usr/bin:/bin") == nil)
        #expect(CodexCLIInstallation
            .extractLoginShellEnvironment(from: framedLoginShellEnvironment(["SHELL=/bin/zsh"]))?.isEmpty == true)
    }
}

private func framedLoginShellEnvironment(_ entries: [String], banner: String = "") -> String {
    [banner, "__EZ_CODEX_ENV_BEGIN__", entries.joined(separator: "\0") + "\0", "__EZ_CODEX_ENV_END__"]
        .filter { !$0.isEmpty }
        .joined(separator: "\n")
}
