//
//  CodexAccountTestSupport.swift
//  EasydictTests
//
//  Created by Alfred on 2026/09/13.
//

import Defaults
@testable import Easydict
import Foundation

// MARK: - AccountStatusFailure

enum AccountStatusFailure {
    case none
    case keychain
}

// MARK: - LoginValidationFailure

enum LoginValidationFailure: CaseIterable {
    case statusSignedOut
    case execSignedOut
}

// MARK: - AccountFixture

/// Creates an empty private runtime root and a shell implementation of its CLI.
final class AccountFixture {
    // MARK: Lifecycle

    init(
        initiallySignedIn: Bool,
        loginDelay: Int,
        validationDelay: Int,
        firstStatusDelayedAndSignedIn: Bool,
        secondStatusDelay: Int,
        statusFailure: AccountStatusFailure,
        loginValidationFailure: LoginValidationFailure?,
        release: CodexRuntimeRelease
    ) throws {
        self.release = release
        self.directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("Easydict-CodexAccountTests-\(UUID().uuidString)", isDirectory: true)
        let bin = directory.appendingPathComponent("runtime/bin", isDirectory: true)
        self.executable = bin.appendingPathComponent("codex")
        self.stateFile = directory.appendingPathComponent("signed-in")
        self.logFile = directory.appendingPathComponent("invocations")
        self.execArgumentsFile = directory.appendingPathComponent("exec-arguments")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        for subdir in ["home", "codex-home", "work"] {
            try FileManager.default.createDirectory(
                at: directory.appendingPathComponent(subdir),
                withIntermediateDirectories: true
            )
        }
        let catalog = try CodexRuntimeDescriptor.load(release: release).catalogURL
        try FileManager.default.copyItem(at: catalog, to: directory.appendingPathComponent("translation-models.json"))
        if initiallySignedIn { FileManager.default.createFile(atPath: stateFile.path, contents: Data()) }
        let scriptOptions = ScriptOptions(
            statusCountPath: directory.appendingPathComponent("status-count").path,
            loginDelay: loginDelay, validationDelay: validationDelay,
            firstStatusDelayedAndSignedIn: firstStatusDelayedAndSignedIn,
            secondStatusDelay: secondStatusDelay,
            statusFailure: statusFailure, loginValidationFailure: loginValidationFailure
        )
        try buildScript(options: scriptOptions).write(to: executable, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path)
    }

    deinit { try? FileManager.default.removeItem(at: directory) }

    // MARK: Internal

    let directory: URL

    var execArguments: [String] {
        (try? String(contentsOf: execArgumentsFile, encoding: .utf8))?.split(separator: "\n").map(String.init) ?? []
    }

    var execModel: String? {
        guard let marker = execArguments.firstIndex(of: "-m"),
              execArguments.indices.contains(marker + 1) else { return nil }
        return execArguments[marker + 1]
    }

    @MainActor
    func account(coordinator: CodexRequestCoordinator = CodexRequestCoordinator()) -> CodexAccount {
        let runtime = runtime()
        return CodexAccount(runtimeFactory: { runtime }, coordinator: coordinator)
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
        guard let log = try? String(contentsOf: logFile, encoding: .utf8) else { return 0 }
        return log.split(separator: "\n").filter { $0 == Substring(name) }.count
    }

    func setSignedIn(_ signedIn: Bool) throws {
        if signedIn {
            FileManager.default.createFile(atPath: stateFile.path, contents: Data())
        } else if FileManager.default.fileExists(atPath: stateFile.path) {
            try FileManager.default.removeItem(at: stateFile)
        }
    }

    // MARK: Private

    private struct ScriptOptions {
        let statusCountPath: String
        let loginDelay: Int
        let validationDelay: Int
        let firstStatusDelayedAndSignedIn: Bool
        let secondStatusDelay: Int
        let statusFailure: AccountStatusFailure
        let loginValidationFailure: LoginValidationFailure?
    }

    private let executable: URL
    private let release: CodexRuntimeRelease
    private let stateFile: URL
    private let logFile: URL
    private let execArgumentsFile: URL

    private func buildScript(options: ScriptOptions) -> String {
        """
        #!/bin/sh
        log=\(shellQuoted(logFile.path)); state=\(shellQuoted(stateFile.path)); status_count=\(shellQuoted(options.statusCountPath))
        if [ "$1" = "login" ] && [ "$2" = "status" ]; then
          printf 'status\\n' >> "$log"
          count=0; if [ -f "$status_count" ]; then count=$(cat "$status_count"); fi
          count=$((count + 1)); printf '%s' "$count" > "$status_count"
          if [ \(options.statusFailure == .keychain ? "yes" : "no") = yes ]; then printf 'Keychain access denied\\n'; exit 1; fi
          if [ \(options.firstStatusDelayedAndSignedIn ? "yes" : "no") = yes ] && [ "$count" = 1 ]; then
            trap '' TERM; sleep 0.4; printf 'Logged in using ChatGPT\\n'; exit 0
          fi
          if [ "$count" = 2 ]; then sleep \(options.secondStatusDelay); fi
          if [ \(options.loginValidationFailure == .statusSignedOut ? "yes" : "no") = yes ] && [ "$count" = 3 ]; then
            printf 'Not logged in\\n'; exit 1
          fi
          if [ -f "$state" ]; then printf 'Logged in using ChatGPT\\n'; exit 0; fi
          printf 'Not logged in\\n'; exit 1
        fi
        if [ "$1" = "login" ]; then printf 'login\\n' >> "$log"; sleep \(options.loginDelay); : > "$state"; exit 0; fi
        if [ "$1" = "exec" ]; then
          printf 'exec\\n' >> "$log"; shift; printf '%s\\n' "$@" > \(shellQuoted(execArgumentsFile.path))
          sleep \(options.validationDelay)
          if [ \(options.loginValidationFailure == .execSignedOut ? "yes" : "no") = yes ]; then
            printf '%s\\n' '{"type":"turn.failed","error":"Not logged in. Please run codex login."}'; exit 1
          fi
          printf '%s\\n' '{"type":"thread.started"}' '{"type":"turn.started"}'
          printf '%s\\n' '{"type":"item.completed","item":{"type":"agent_message","text":"你好"}}' '{"type":"turn.completed"}'
          exit 0
        fi
        if [ "$1" = "logout" ]; then printf 'logout\\n' >> "$log"; rm -f "$state"; exit 0; fi
        printf 'unexpected\\n' >&2; exit 2
        """
    }
}

@MainActor
func withAccountFixture<T>(
    initiallySignedIn: Bool = false,
    loginDelay: Int = 0,
    validationDelay: Int = 0,
    firstStatusDelayedAndSignedIn: Bool = false,
    secondStatusDelay: Int = 0,
    statusFailure: AccountStatusFailure = .none,
    loginValidationFailure: LoginValidationFailure? = nil,
    release: CodexRuntimeRelease = .legacy,
    _ body: (AccountFixture) async throws -> T
) async throws
    -> T {
    let fixture = try AccountFixture(
        initiallySignedIn: initiallySignedIn, loginDelay: loginDelay, validationDelay: validationDelay,
        firstStatusDelayedAndSignedIn: firstStatusDelayedAndSignedIn, secondStatusDelay: secondStatusDelay,
        statusFailure: statusFailure, loginValidationFailure: loginValidationFailure, release: release
    )
    return try await body(fixture)
}

@MainActor
func waitUntil(
    timeout: TimeInterval = 4,
    pollMilliseconds: UInt64 = 20,
    _ condition: @escaping @MainActor () -> Bool
) async throws {
    let deadline = Date().addingTimeInterval(timeout)
    while !condition() {
        guard Date() < deadline else { throw CodexTestTimeout() }
        try await Task.sleep(for: .milliseconds(pollMilliseconds))
    }
}

@MainActor
func waitForAccount(
    timeout: TimeInterval = 4,
    _ condition: @escaping @MainActor () -> Bool
) async throws {
    try await waitUntil(timeout: timeout, condition)
}

func waitUntilAsync(
    timeout: TimeInterval = 4,
    pollMilliseconds: UInt64 = 20,
    _ condition: @escaping () async -> Bool
) async throws {
    let deadline = Date().addingTimeInterval(timeout)
    while !(await condition()) {
        guard Date() < deadline else { throw CodexTestTimeout() }
        try await Task.sleep(for: .milliseconds(pollMilliseconds))
    }
}

@MainActor
func accountIsSignedOut(_ account: CodexAccount) -> Bool {
    if case .signedOut = account.state { return true }
    return false
}

func installManagedConfiguration(uuid: String, model: String, effort: CodexReasoningEffort) {
    Defaults[CodexAccessMode.key(uuid: uuid)] = .managed
    Defaults[CodexServiceConfig.modelKey(uuid: uuid, mode: .managed)] = model
    Defaults[CodexServiceConfig.effortKey(uuid: uuid, mode: .managed)] = effort
}

func resetManagedConfiguration(uuid: String) {
    Defaults.reset(
        CodexAccessMode.key(uuid: uuid),
        CodexServiceConfig.modelKey(uuid: uuid, mode: .managed),
        CodexServiceConfig.effortKey(uuid: uuid, mode: .managed)
    )
}

func withManagedConfiguration<T>(
    model: String = "gpt-5.5",
    effort: CodexReasoningEffort = .high,
    _ body: (String, CodexServiceConfig) async throws -> T
) async throws
    -> T {
    let uuid = UUID().uuidString
    installManagedConfiguration(uuid: uuid, model: model, effort: effort)
    defer { resetManagedConfiguration(uuid: uuid) }
    return try await body(uuid, CodexServiceConfig(uuid: uuid))
}

// MARK: - CodexTestTimeout

private struct CodexTestTimeout: Error {}

// MARK: - DelayedRuntimeFailure

struct DelayedRuntimeFailure: Error {}

// MARK: - AtomicCounter

final class AtomicCounter: @unchecked Sendable {
    // MARK: Internal

    var count: Int { lock.withLock { value } }
    var isEmpty: Bool { count == 0 }

    func increment() { lock.withLock { value += 1 } }

    // MARK: Private

    private let lock = NSLock()
    private var value = 0
}

// MARK: - AsyncCallCounter

actor AsyncCallCounter {
    // MARK: Internal

    var count: Int { value }
    var isEmpty: Bool { value == 0 }

    func record() { value += 1 }

    // MARK: Private

    private var value = 0
}

// MARK: - AsyncTestGate

actor AsyncTestGate {
    // MARK: Internal

    var isWaiting: Bool { continuation != nil }

    func wait() async {
        await withCheckedContinuation { continuation in
            self.continuation = continuation
        }
    }

    func waitUntilWaiting(timeout: TimeInterval = 4) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !isWaiting {
            guard Date() < deadline else { throw CodexTestTimeout() }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    func release() {
        continuation?.resume()
        continuation = nil
    }

    // MARK: Private

    private var continuation: CheckedContinuation<(), Never>?
}

private func shellQuoted(_ value: String) -> String {
    "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
}
