//
//  CodexAccountTestSupport.swift
//  EasydictTests
//
//  Created by Alfred on 2026/09/13.
//

import Defaults
@testable import Easydict
import Foundation

// MARK: - LoginValidationFailure

enum LoginValidationFailure: CaseIterable { case statusSignedOut, execSignedOut }

// MARK: - AccountFixture

/// Creates an empty private runtime root and a shell implementation of its CLI.
final class AccountFixture {
    // MARK: Lifecycle

    init(
        initiallySignedIn: Bool = false,
        blockCommand: String? = nil,
        keychainFailure: Bool = false,
        loginValidationFailure: LoginValidationFailure? = nil,
        release: CodexRuntimeRelease = .legacy,
        installUserSkill: Bool = false
    ) throws {
        self.release = release
        self.directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("Easydict-CodexAccountTests-\(UUID().uuidString)", isDirectory: true)
        self.executable = directory.appendingPathComponent("runtime/bin/codex")
        self.stateFile = directory.appendingPathComponent("signed-in")
        self.logFile = directory.appendingPathComponent("invocations")
        self.execArgumentsFile = directory.appendingPathComponent("exec-arguments")
        for subdir in ["runtime/bin", "home", "codex-home", "work"] {
            try FileManager.default.createDirectory(
                at: directory.appendingPathComponent(subdir),
                withIntermediateDirectories: true
            )
        }
        if installUserSkill {
            let skillDir = directory.appendingPathComponent("home/.agents/skills/example", isDirectory: true)
            try FileManager.default.createDirectory(at: skillDir, withIntermediateDirectories: true)
            try Data("test skill".utf8).write(to: skillDir.appendingPathComponent("SKILL.md"))
        }
        try FileManager.default.copyItem(
            at: try CodexRuntimeDescriptor.load(release: release).catalogURL,
            to: directory.appendingPathComponent("translation-models.json")
        )
        if initiallySignedIn { FileManager.default.createFile(atPath: stateFile.path, contents: Data()) }
        let script = buildScript(
            blockCommand: blockCommand,
            keychainFailure: keychainFailure,
            loginValidationFailure: loginValidationFailure
        )
        try script.write(to: executable, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path)
    }

    deinit { try? FileManager.default.removeItem(at: directory) }

    // MARK: Internal

    let directory: URL

    var execArguments: [String] {
        (try? String(contentsOf: execArgumentsFile, encoding: .utf8))?.split(separator: "\n").map(String.init) ?? []
    }

    @MainActor
    func account(coordinator: CodexRequestCoordinator = CodexRequestCoordinator()) -> CodexAccount {
        let rt = runtime()
        return CodexAccount(runtimeFactory: { rt }, coordinator: coordinator)
    }

    func runtime() -> CodexRuntime {
        CodexRuntime(
            executable: executable,
            home: directory.appendingPathComponent("home"),
            codexHome: directory.appendingPathComponent("codex-home"),
            workingDirectory: directory.appendingPathComponent("work"),
            release: release,
            catalogURL: directory.appendingPathComponent("translation-models.json")
        )
    }

    func invocationCount(_ name: String) -> Int {
        ((try? String(contentsOf: logFile, encoding: .utf8)) ?? "").split(separator: "\n")
            .filter { $0 == Substring(name) }.count
    }

    func setSignedIn(_ signedIn: Bool) throws {
        if signedIn {
            FileManager.default.createFile(atPath: stateFile.path, contents: Data())
        } else {
            try? FileManager.default.removeItem(at: stateFile)
        }
    }

    // MARK: Private

    private let executable: URL, release: CodexRuntimeRelease, stateFile: URL, logFile: URL, execArgumentsFile: URL

    private func buildScript(
        blockCommand: String?,
        keychainFailure: Bool,
        loginValidationFailure: LoginValidationFailure?
    )
        -> String {
        let countPath = directory.appendingPathComponent("status-count").path
        return """
        #!/bin/sh
        log=\(shellQuoted(logFile.path)); state=\(shellQuoted(stateFile.path)); sc=\(shellQuoted(countPath))
        if [ "$1" = "login" ] && [ "$2" = "status" ]; then
          printf 'status\\n' >> "$log"
          c=0; [ -f "$sc" ] && c=$(cat "$sc"); c=$((c + 1)); printf '%s' "$c" > "$sc"
          [ \(keychainFailure ? 1 : 0) = 1 ] && { printf 'Keychain access denied\\n'; exit 1; }
          [ \(loginValidationFailure == .statusSignedOut ? 1 : 0) = 1 ] && [ "$c" = 3 ] && { printf 'Not logged in\\n'; exit 1; }
          [ -f "$state" ] && { printf 'Logged in using ChatGPT\\n'; exit 0; }
          printf 'Not logged in\\n'; exit 1
        fi
        if [ "$1" = "login" ]; then
          printf 'login\\n' >> "$log"; [ \(blockCommand == "login" ? 1 : 0) = 1 ] && sleep 5; : > "$state"; exit 0
        fi
        if [ "$1" = "exec" ]; then
          printf 'exec\\n' >> "$log"; shift; printf '%s\\n' "$@" > \(shellQuoted(execArgumentsFile.path))
          [ \(blockCommand == "exec" ? 1 : 0) = 1 ] && sleep 5
          [ \(loginValidationFailure == .execSignedOut ? 1 : 0) = 1 ] && {
            printf '%s\\n' '{"type":"turn.failed","error":"Not logged in. Please run codex login."}'; exit 1
          }
          printf '%s\\n' '{"type":"thread.started"}' '{"type":"turn.started"}'
          printf '%s\\n' '{"type":"item.completed","item":{"type":"agent_message","text":"你好"}}' '{"type":"turn.completed"}'
          exit 0
        fi
        [ "$1" = "logout" ] && { printf 'logout\\n' >> "$log"; rm -f "$state"; exit 0; }
        exit 2
        """
    }
}

@MainActor
func waitUntil(timeout: TimeInterval = 4, _ condition: @escaping @MainActor () -> Bool) async throws {
    let deadline = Date().addingTimeInterval(timeout)
    while !condition() {
        guard Date() < deadline else { throw CancellationError() }
        try await Task.sleep(for: .milliseconds(20))
    }
}

@MainActor
func accountIsSignedOut(_ account: CodexAccount) -> Bool {
    if case .signedOut = account.state { return true }; return false
}

func withManagedConfiguration<T>(
    model: String = "gpt-5.5",
    effort: CodexReasoningEffort = .high,
    _ body: (String, CodexServiceConfig) async throws -> T
) async throws
    -> T {
    let uuid = UUID().uuidString
    let modeKey = CodexAccessMode.key(uuid: uuid)
    let modelKey = CodexServiceConfig.modelKey(uuid: uuid, mode: .managed)
    let effortKey = CodexServiceConfig.effortKey(uuid: uuid, mode: .managed)
    Defaults[modeKey] = .managed; Defaults[modelKey] = model; Defaults[effortKey] = effort
    defer { Defaults.reset(modeKey, modelKey, effortKey) }
    return try await body(uuid, CodexServiceConfig(uuid: uuid))
}

private func shellQuoted(_ value: String) -> String { "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'" }
