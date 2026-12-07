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
                ["PATH": "/usr/bin:/bin", "FOO": "bar"],
                ["PATH": "/opt/homebrew/bin:/usr/local/bin"],
                "/usr/bin:/bin:/opt/homebrew/bin:/usr/local/bin"
            ),
            (
                ["PATH": "/usr/bin:/opt/homebrew/bin"],
                ["PATH": "/opt/homebrew/bin:/usr/local/bin"],
                "/usr/bin:/opt/homebrew/bin:/usr/local/bin"
            ),
            (["PATH": "/usr/bin:/bin"], nil, "/usr/bin:/bin"),
            (["FOO": "bar"], ["PATH": "/opt/homebrew/bin"], "/opt/homebrew/bin"),
            (["FOO": "bar"], nil, nil),
            (["PATH": "/usr/bin::/bin"], ["PATH": ":/opt/homebrew/bin:"], "/usr/bin:/bin:/opt/homebrew/bin"),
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

    @Test(
        "buildProcessEnvironment fills allowlisted variables while preserving inherited values including empty strings"
    )
    func buildProcessEnvironmentAllowlistAndPrecedence() {
        let loginShell: [String: String] = [
            "PATH": "/opt/homebrew/bin", "OPENAI_API_KEY": "login-key", "CODEX_API_KEY": "login-codex-key",
            "CODEX_ACCESS_TOKEN": "login-access-token", "CODEX_HOME": "/Users/test/.codex-custom",
            "CODEX_CA_CERTIFICATE": "/Users/test/codex-ca.pem", "SSL_CERT_FILE": "/Users/test/ssl-ca.pem",
            "HTTPS_PROXY": "http://127.0.0.1:7890", "HTTP_PROXY": "http://127.0.0.1:7891",
            "ALL_PROXY": "socks5://127.0.0.1:7892", "NO_PROXY": "localhost,127.0.0.1",
            "https_proxy": "http://127.0.0.1:8890", "http_proxy": "http://127.0.0.1:8891",
            "all_proxy": "socks5://127.0.0.1:8892", "no_proxy": "localhost", "SHELL": "/bin/zsh",
        ]
        let filled = CodexCLIInstallation.buildProcessEnvironment(
            inheritedEnvironment: ["PATH": "/usr/bin", "FOO": "bar"],
            loginShellEnvironment: loginShell
        )
        for (key, value) in loginShell where key != "SHELL" && key != "PATH" {
            #expect(filled[key] == value)
        }
        #expect(filled["PATH"] == "/usr/bin:/opt/homebrew/bin")
        #expect(filled["SHELL"] == nil)
        #expect(filled["FOO"] == "bar")

        let inherited = CodexCLIInstallation.buildProcessEnvironment(
            inheritedEnvironment: [
                "OPENAI_API_KEY": "parent-key", "CODEX_API_KEY": "parent-codex-key",
                "CODEX_ACCESS_TOKEN": "", "CODEX_HOME": "",
                "CODEX_CA_CERTIFICATE": "parent-ca.pem", "https_proxy": "http://parent.proxy",
            ],
            loginShellEnvironment: loginShell
        )
        let expectedInherited = [
            "OPENAI_API_KEY": "parent-key", "CODEX_API_KEY": "parent-codex-key",
            "CODEX_ACCESS_TOKEN": "", "CODEX_HOME": "", "CODEX_CA_CERTIFICATE": "parent-ca.pem",
            "SSL_CERT_FILE": "/Users/test/ssl-ca.pem", "https_proxy": "http://parent.proxy",
            "http_proxy": "http://127.0.0.1:8891",
        ]
        for (key, value) in expectedInherited {
            #expect(inherited[key] == value)
        }
    }

    @Test("loginShellEnvironmentCommand sources rc files per shell before sentinels")
    func loginShellEnvironmentCommands() {
        let zsh = CodexCLIInstallation.loginShellEnvironmentCommand(shellPath: "/bin/zsh")
        #expect(zsh.contains(#". "$HOME/.zshrc" >/dev/null 2>/dev/null"#))
        for key in ["CODEX_API_KEY", "CODEX_ACCESS_TOKEN", "CODEX_CA_CERTIFICATE", "SSL_CERT_FILE"] {
            #expect(zsh.contains(key))
        }
        if let src = zsh.range(of: ".zshrc")?.lowerBound,
           let sentinel = zsh.range(of: "__EZ_CODEX_ENV_BEGIN__")?.lowerBound {
            #expect(src < sentinel)
        }

        let bash = CodexCLIInstallation.loginShellEnvironmentCommand(shellPath: "/bin/bash")
        #expect(bash.contains(#". "$HOME/.bashrc" >/dev/null 2>/dev/null"#))
        #expect(!bash.contains(".zshrc"))
        if let src = bash.range(of: ".bashrc")?.lowerBound,
           let sentinel = bash.range(of: "__EZ_CODEX_ENV_BEGIN__")?.lowerBound {
            #expect(src < sentinel)
        }

        let fish = CodexCLIInstallation.loginShellEnvironmentCommand(shellPath: "/usr/local/bin/fish")
        #expect(!fish.contains(".zshrc") && !fish.contains(".bashrc"))
        #expect(fish.contains("__EZ_CODEX_ENV_BEGIN__"))
    }

    @Test("extractLoginShellEnvironment handles banners, sentinels, allowlist, and spaces")
    func extractLoginShellEnvironmentCases() {
        let framed = framedLoginShellEnvironment(
            [
                "PATH=/Applications/Some Tool.app/Contents/MacOS:/usr/bin",
                "OPENAI_API_KEY=sk-test=value",
                "CODEX_API_KEY=codex-test-key",
                "CODEX_HOME=/Users/test/Codex Home",
                "SHELL=/bin/zsh",
            ],
            banner: "Welcome to my zsh init\nSourcing oh-my-zsh plugins..."
        )
        let parsed = CodexCLIInstallation.extractLoginShellEnvironment(from: framed)
        #expect(parsed?["PATH"] == "/Applications/Some Tool.app/Contents/MacOS:/usr/bin")
        #expect(parsed?["OPENAI_API_KEY"] == "sk-test=value")
        #expect(parsed?["CODEX_API_KEY"] == "codex-test-key")
        #expect(parsed?["CODEX_HOME"] == "/Users/test/Codex Home")
        #expect(parsed?["SHELL"] == nil)

        #expect(CodexCLIInstallation.extractLoginShellEnvironment(from: "PATH=/usr/bin:/bin") == nil)
        #expect(CodexCLIInstallation
            .extractLoginShellEnvironment(from: "noise __EZ_CODEX_ENV_BEGIN__ PATH=/usr/bin") == nil)
        #expect(CodexCLIInstallation.extractLoginShellEnvironment(from: framedLoginShellEnvironment([
            "SHELL=/bin/zsh",
            "HOME=/Users/test",
        ]))?.isEmpty == true)
    }
}

private func framedLoginShellEnvironment(_ entries: [String], banner: String = "") -> String {
    [banner, "__EZ_CODEX_ENV_BEGIN__", entries.joined(separator: "\0") + "\0", "__EZ_CODEX_ENV_END__"]
        .filter { !$0.isEmpty }
        .joined(separator: "\n")
}
