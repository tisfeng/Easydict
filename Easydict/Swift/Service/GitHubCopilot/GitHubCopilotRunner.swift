//
//  GitHubCopilotRunner.swift
//  Easydict
//

import Darwin
import Foundation

// MARK: - GitHubCopilotUsage

/// Usage reported by the Copilot CLI across both one-shot (`-p`) and ACP runs.
struct GitHubCopilotUsage {
    // MARK: Lifecycle

    init(
        premiumRequests: Double? = nil,
        sessionDurationMs: Int,
        apiDurationMs: Int? = nil,
        inputTokens: Int? = nil,
        outputTokens: Int? = nil
    ) {
        self.premiumRequests = premiumRequests
        self.sessionDurationMs = sessionDurationMs
        self.apiDurationMs = apiDurationMs
        self.inputTokens = inputTokens
        self.outputTokens = outputTokens
    }

    // MARK: Internal

    let premiumRequests: Double?
    let sessionDurationMs: Int
    let apiDurationMs: Int?
    let inputTokens: Int?
    let outputTokens: Int?
}

// MARK: - GitHubCopilotRunner

/// Executes GitHub Copilot translations via persistent ACP (with `-p` fallback),
/// sandboxed authentication forwarding, and single-pass JSON event parsing.
final class GitHubCopilotRunner: @unchecked Sendable {
    // MARK: Lifecycle

    init() {}

    // MARK: Internal

    struct Sandbox {
        let root: URL
        let homeDirectory: URL
        let workingDirectory: URL
        let logDirectory: URL
    }

    struct CLICapabilities: Equatable, Sendable {
        let isolationArguments: [String]
        let supportsACP: Bool
    }

    static let disabledToolsSentinel = "__easydict_tools_disabled__"

    static let debugChannel = CLIDebugChannel(
        id: "github-copilot",
        logDirectory: { AppPathManager.current.githubCopilotLogDirectory },
        windowTitle: { String(localized: "service.github_copilot.debug_log.window_title") },
        clearTitle: { String(localized: "service.github_copilot.debug_log.clear") },
        showInFinderTitle: { String(localized: "service.github_copilot.debug_log.show_in_finder") }
    )

    private(set) var tokenUsage: GitHubCopilotUsage?

    static func detectBinaryPath() -> String? {
        locator.detectPath()
    }

    /// Parent values win; login shell fills auth and proxy keys, never `COPILOT_ALLOW_ALL`.
    static func resolveEnvironment() -> [String: String] {
        var environment = shellEnvironment.merge(
            inherited: ProcessInfo.processInfo.environment,
            loginShell: shellEnvironment.load()
        )
        environment.removeValue(forKey: "COPILOT_ALLOW_ALL")
        return environment
    }

    static func fingerprintEnvironment(_ environment: [String: String]) -> [String: String] {
        var result: [String: String] = [:]
        for key in shellKeys {
            if let value = environment[key] {
                result[key] = value
            }
        }
        return result
    }

    /// Probes and caches isolation flags and ACP support for the given binary.
    static func capabilities(
        binary: String,
        workingDirectory: URL,
        environment: [String: String]
    ) throws
        -> CLICapabilities {
        let executable = URL(fileURLWithPath: binary).resolvingSymlinksInPath()
        let metadata = try? executable.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
        if let modified = metadata?.contentModificationDate, let size = metadata?.fileSize,
           let cached = capabilitiesLock.withLock({ cachedCapabilities }),
           cached.executable == executable, cached.modified == modified, cached.size == size {
            return cached.capabilities
        }

        let help = try readHelp(binary: binary, workingDirectory: workingDirectory, environment: environment)
        let parsed = capabilities(help: help)
        if let modified = metadata?.contentModificationDate, let size = metadata?.fileSize {
            capabilitiesLock.withLock { cachedCapabilities = (executable, modified, size, parsed) }
        }
        return parsed
    }

    /// Parses isolation arguments and ACP support from `copilot --help` output.
    static func capabilities(help: String) -> CLICapabilities {
        let options = help.split(whereSeparator: \.isNewline).compactMap {
            $0.split(whereSeparator: { $0.isWhitespace || $0 == "[" || $0 == "=" }).first
        }
        var arguments = ["--no-auto-update", "--no-custom-instructions", "--disable-builtin-mcps"]
        if options.contains("--no-remote") {
            arguments.append("--no-remote")
        }
        arguments.append(options.contains("--sync-session") ? "--sync-session=off" : "--no-remote-export")
        return CLICapabilities(isolationArguments: arguments, supportsACP: options.contains("--acp"))
    }

    /// Builds the argument list for one `copilot -p` invocation.
    static func buildArguments(
        prompt: String,
        model: String,
        effort: String?,
        isolationArguments: [String],
        logDirectoryPath: String
    )
        -> [String] {
        var arguments = [
            "-p", prompt,
            "--output-format", "json",
            "--no-color",
            "--log-dir", logDirectoryPath,
        ] + isolationArguments
        let trimmedModel = model.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedModel.isEmpty {
            arguments += ["--model", trimmedModel]
        }
        if let effort = effort?.trimmingCharacters(in: .whitespacesAndNewlines), !effort.isEmpty {
            arguments += ["--reasoning-effort", effort]
        }
        arguments += ["--available-tools", disabledToolsSentinel]
        return arguments
    }

    static func buildProcessEnvironment(
        homeDirectoryPath: String,
        inheritedEnvironment: [String: String] = ProcessInfo.processInfo.environment
    )
        -> [String: String] {
        var environment = inheritedEnvironment
        environment["COPILOT_HOME"] = homeDirectoryPath
        environment.removeValue(forKey: "COPILOT_ALLOW_ALL")
        return environment
    }

    static func makeSandboxDirectory() throws -> Sandbox {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("easydict-copilot-\(UUID().uuidString)", isDirectory: true)
        let home = root.appendingPathComponent("home", isDirectory: true)
        let working = root.appendingPathComponent("work", isDirectory: true)
        let logs = root.appendingPathComponent("logs", isDirectory: true)
        do {
            for directory in [root, home, working, logs] {
                try FileManager.default.createDirectory(
                    at: directory,
                    withIntermediateDirectories: true,
                    attributes: [.posixPermissions: 0o700]
                )
            }
        } catch {
            try? FileManager.default.removeItem(at: root)
            throw error
        }
        return Sandbox(root: root, homeDirectory: home, workingDirectory: working, logDirectory: logs)
    }

    static func removeSandbox(_ sandbox: Sandbox) {
        do {
            try FileManager.default.removeItem(at: sandbox.root)
        } catch let error as NSError where error.code == NSFileNoSuchFileError {
            return
        } catch {
            logError("Failed to remove GitHub Copilot sandbox at \(sandbox.root.path): \(error)")
        }
    }

    /// Reads only typed account state from the user's Copilot config file for sandbox forwarding.
    static func encodedAuthenticationData(environment: [String: String]) throws -> Data? {
        let userHome = environment["HOME"] ?? NSHomeDirectory()
        let configuredHome = environment["COPILOT_HOME"].flatMap { $0.isEmpty ? nil : $0 }
            ?? (userHome as NSString).appendingPathComponent(".copilot")
        let source = URL(fileURLWithPath: (configuredHome as NSString).expandingTildeInPath)
            .appendingPathComponent("config.json")
        guard FileManager.default.fileExists(atPath: source.path) else { return nil }

        let decoder = JSONDecoder()
        decoder.allowsJSON5 = true
        let state = try decoder.decode(AccountState.self, from: Data(contentsOf: source))
        guard state.lastLoggedInUser != nil || state.loggedInUsers?.isEmpty == false else { return nil }
        return try JSONEncoder().encode(state)
    }

    /// Reads only the user's saved Copilot CLI `model` preference from `$COPILOT_HOME/settings.json`.
    static func configuredDefaultModel(environment: [String: String]) -> String? {
        let userHome = environment["HOME"] ?? NSHomeDirectory()
        let configuredHome = environment["COPILOT_HOME"].flatMap { $0.isEmpty ? nil : $0 }
            ?? (userHome as NSString).appendingPathComponent(".copilot")
        let source = URL(fileURLWithPath: (configuredHome as NSString).expandingTildeInPath)
            .appendingPathComponent("settings.json")
        guard FileManager.default.fileExists(atPath: source.path),
              let data = try? Data(contentsOf: source)
        else { return nil }

        let decoder = JSONDecoder()
        decoder.allowsJSON5 = true
        let trimmed = (try? decoder.decode(ModelPreference.self, from: data))?.model?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty ? nil : trimmed
    }

    static func prepareAuthentication(in directory: URL, environment: [String: String]) throws {
        guard let data = try encodedAuthenticationData(environment: environment) else { return }
        let destination = directory.appendingPathComponent("config.json")
        try data.write(to: destination, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: destination.path)
    }

    /// Runs `copilot` via persistent ACP session when supported, falling back to `-p` before streaming.
    func run(
        prompt: String,
        model: String,
        effort: String?,
        onDelta: @escaping @Sendable (String) -> ()
    ) async throws
        -> GitHubCopilotUsage? {
        guard let binaryPath = Self.locator.detectPath() else {
            throw GitHubCopilotError.notInstalled
        }
        try checkNotCancelled()

        let environment = Self.resolveEnvironment()
        try checkNotCancelled()

        let capabilities = try Self.capabilities(
            binary: binaryPath,
            workingDirectory: FileManager.default.temporaryDirectory,
            environment: environment
        )
        try checkNotCancelled()

        let trimmedModel = model.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveModel = trimmedModel.isEmpty
            ? (Self.configuredDefaultModel(environment: environment) ?? "")
            : trimmedModel

        let params = GitHubCopilotRequestParameters(
            prompt: prompt,
            model: effectiveModel,
            effort: effort,
            binaryPath: binaryPath,
            environment: environment,
            isolationArguments: capabilities.isolationArguments
        )

        if capabilities.supportsACP {
            let yieldTracker = YieldTracker()
            do {
                let usage = try await runViaACP(params) { delta in
                    yieldTracker.markYielded()
                    onDelta(delta)
                }
                tokenUsage = usage
                return usage
            } catch let fallbackError as GitHubCopilotACPFallbackError where !yieldTracker.didYield() {
                try checkNotCancelled()
                logWarn(
                    "GitHub Copilot ACP failed before streaming, falling back to -p: "
                        + "\(fallbackError.underlying.localizedDescription)"
                )
            }
        }

        return try await runOneShot(params, onDelta: onDelta)
    }

    func cancel() {
        let cancelACP = cancelStateLock.withLock { () -> (@Sendable () -> ())? in
            isCancelled = true
            let hook = cancelHook
            cancelHook = nil
            return hook
        }
        cancelACP?()
        processRunner.cancel()
    }

    // MARK: Private

    private struct Account: Codable {
        let host: String
        let login: String
    }

    private struct AccountState: Codable {
        let lastLoggedInUser: Account?
        let loggedInUsers: [Account]?
    }

    private struct ModelPreference: Decodable {
        let model: String?
    }

    private final class LineState: @unchecked Sendable {
        let decoder = JSONDecoder()
        var stream = GitHubCopilotStreamState()
    }

    private final class YieldTracker: @unchecked Sendable {
        // MARK: Internal

        func markYielded() { lock.withLock { yielded = true } }
        func didYield() -> Bool { lock.withLock { yielded } }

        // MARK: Private

        private let lock = NSLock()
        private var yielded = false
    }

    private static let shellKeys = [
        "PATH", "COPILOT_HOME", "COPILOT_GITHUB_TOKEN", "GH_TOKEN", "GITHUB_TOKEN",
        "COPILOT_GH_HOST", "GH_HOST", "GH_CONFIG_DIR", "SSL_CERT_FILE", "NODE_EXTRA_CA_CERTS",
        "HTTPS_PROXY", "HTTP_PROXY", "ALL_PROXY", "NO_PROXY",
        "https_proxy", "http_proxy", "all_proxy", "no_proxy",
    ]
    private static let shellEnvironment = CLIShellEnvironment(
        allowedKeys: shellKeys,
        beginSentinel: "__EZ_COPILOT_ENV_BEGIN__",
        endSentinel: "__EZ_COPILOT_ENV_END__"
    )
    private static let locator = CLIExecutableLocator(
        binaryName: "copilot",
        fallbackPaths: [
            "/opt/homebrew/bin/copilot",
            "/usr/local/bin/copilot",
            "\(NSHomeDirectory())/.local/bin/copilot",
        ]
    )
    private static let capabilitiesLock = NSLock()
    private static var cachedCapabilities: (
        executable: URL, modified: Date, size: Int, capabilities: CLICapabilities
    )?

    private let processRunner = CLIProcessRunner()
    private let cancelStateLock = NSLock()
    private var isCancelled = false
    private var cancelHook: (@Sendable () -> ())?

    private static func readHelp(
        binary: String,
        workingDirectory: URL,
        environment: [String: String]
    ) throws
        -> String {
        let capture = FileManager.default.temporaryDirectory
            .appendingPathComponent("easydict-copilot-help-\(UUID().uuidString).txt")
        try Data().write(to: capture, options: .withoutOverwriting)
        defer { try? FileManager.default.removeItem(at: capture) }
        let output = try FileHandle(forWritingTo: capture)
        defer { try? output.close() }

        let probe = Process()
        probe.executableURL = URL(fileURLWithPath: binary)
        probe.arguments = ["--no-auto-update", "--help"]
        probe.currentDirectoryURL = workingDirectory
        probe.environment = environment
        probe.standardInput = FileHandle.nullDevice
        probe.standardOutput = output
        probe.standardError = output
        let exited = DispatchSemaphore(value: 0)
        probe.terminationHandler = { _ in exited.signal() }
        try probe.run()
        guard exited.wait(timeout: .now() + 10) == .success else {
            if probe.isRunning { kill(probe.processIdentifier, SIGKILL) }
            throw URLError(.timedOut)
        }
        let help = try String(contentsOf: capture, encoding: .utf8)
        guard probe.terminationStatus == 0 else {
            throw parseGitHubCopilotError(fromStdout: "", stderr: help)
        }
        return help
    }

    private func checkNotCancelled() throws {
        try Task.checkCancellation()
        if cancelStateLock.withLock({ isCancelled }) {
            throw CancellationError()
        }
    }

    private func makeDebugLogger(command: String, prompt: String) -> CLIRunLogger? {
        #if AGENT_CLI_DEBUG
        CLIRunLogger(channel: Self.debugChannel, command: command, prompt: prompt)
        #else
        nil
        #endif
    }

    private func runViaACP(
        _ params: GitHubCopilotRequestParameters,
        onDelta: @escaping @Sendable (String) -> ()
    ) async throws
        -> GitHubCopilotUsage? {
        let logger = makeDebugLogger(command: "\(params.binaryPath) --acp --stdio", prompt: params.prompt)
        let task = Task {
            try await GitHubCopilotACPClient.shared.run(params, logger: logger, onDelta: onDelta)
        }
        let cancelledBeforeRegister = cancelStateLock.withLock { () -> Bool in
            if isCancelled { return true }
            cancelHook = { task.cancel() }
            return false
        }
        if cancelledBeforeRegister {
            task.cancel()
        }
        defer {
            cancelStateLock.withLock { cancelHook = nil }
        }
        return try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
    }

    private func runOneShot(
        _ params: GitHubCopilotRequestParameters,
        onDelta: @escaping @Sendable (String) -> ()
    ) async throws
        -> GitHubCopilotUsage? {
        let sandbox = try Self.makeSandboxDirectory()
        defer { Self.removeSandbox(sandbox) }
        try Self.prepareAuthentication(in: sandbox.homeDirectory, environment: params.environment)

        let logger = makeDebugLogger(command: "\(params.binaryPath) -p <prompt>", prompt: params.prompt)
        let processEnvironment = Self.buildProcessEnvironment(
            homeDirectoryPath: sandbox.homeDirectory.path,
            inheritedEnvironment: params.environment
        )
        let invocation = CLIInvocation(
            executableURL: URL(fileURLWithPath: params.binaryPath),
            arguments: Self.buildArguments(
                prompt: params.prompt,
                model: params.model,
                effort: params.effort,
                isolationArguments: params.isolationArguments,
                logDirectoryPath: sandbox.logDirectory.path
            ),
            environment: processEnvironment,
            workingDirectoryURL: sandbox.workingDirectory
        )

        let state = LineState()
        let result = try await processRunner.run(invocation, logger: logger) { line in
            switch state.stream.consume(line: line, decoder: state.decoder) {
            case let .delta(delta):
                onDelta(delta)
                return .continueReading
            case .unexpectedToolUse:
                return .abort(GitHubCopilotError.unexpectedToolUse)
            case .none:
                return .continueReading
            }
        }

        let usage = state.stream.usage
        tokenUsage = usage

        if let abortError = result.abortError {
            throw abortError
        }
        if result.wasCancelled {
            throw CancellationError()
        }
        if let readError = result.readError {
            throw readError
        }
        if result.exitCode != 0 {
            throw state.stream.resolveError(stderr: result.stderr)
        }

        if !state.stream.didYieldText, let fallback = state.stream.fallbackMessage {
            onDelta(fallback)
        }
        return usage
    }
}

// MARK: - Event Parsing & Error Classification

func classifyGitHubCopilotError(message: String) -> GitHubCopilotError {
    let lowercased = message.lowercased()
    if lowercased.contains("not logged in")
        || lowercased.contains("not authenticated")
        || lowercased.contains("no authentication")
        || lowercased.contains("please login")
        || lowercased.contains("please log in")
        || lowercased.contains("please sign-in")
        || lowercased.contains("please sign in")
        || lowercased.contains("please run /login")
        || lowercased.contains("unauthorized")
        || lowercased.contains("not licensed") {
        return .notLoggedIn
    }
    if lowercased.contains("rate limit")
        || lowercased.contains("quota")
        || lowercased.contains("usage limit")
        || lowercased.contains("out of requests") {
        return .quotaExceeded(message: message)
    }
    let invalidOption = lowercased.contains("invalid value") &&
        (lowercased.contains("for '--model ") || lowercased.contains("for '--reasoning-effort "))
    let invalidACPSelection = lowercased.contains("invalid modelid")
        || lowercased.contains("does not support reasoning_effort")
    if invalidOption || invalidACPSelection || lowercased.contains("unknown model:")
        || lowercased.contains("unsupported reasoning effort")
        || lowercased
        .range(of: #"model "[^"]+" (?:from --model flag )?is not available"#, options: .regularExpression) != nil {
        return .modelUnavailable(message: message)
    }
    return .cliError(message: message)
}

func parseGitHubCopilotError(fromStdout stdout: String, stderr: String) -> GitHubCopilotError {
    var state = GitHubCopilotStreamState()
    let decoder = JSONDecoder()
    for line in stdout.components(separatedBy: "\n") where !line.isEmpty {
        _ = state.consume(line: line, decoder: decoder)
    }
    return state.resolveError(stderr: stderr)
}

func toolRequestCount(from line: String) -> Int {
    guard let data = line.data(using: .utf8),
          let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          root["type"] as? String == "assistant.message",
          let payload = root["data"] as? [String: Any],
          let requests = payload["toolRequests"]
    else { return 0 }

    if requests is NSNull { return 0 }
    guard let list = requests as? [Any] else { return 1 }
    return list.count
}

// MARK: - GitHubCopilotStreamState

struct GitHubCopilotStreamState {
    enum EventAction: Equatable {
        case none
        case delta(String)
        case unexpectedToolUse
    }

    private(set) var didYieldText = false
    private(set) var fallbackMessage: String?
    private(set) var stdoutErrorMessage: String?
    private(set) var usage: GitHubCopilotUsage?

    mutating func consume(line: String, decoder: JSONDecoder = JSONDecoder()) -> EventAction {
        if line.contains("assistant.message"), toolRequestCount(from: line) > 0 {
            return .unexpectedToolUse
        }

        guard let data = line.data(using: .utf8),
              let event = try? decoder.decode(GitHubCopilotJSONLine.self, from: data)
        else {
            return .none
        }

        switch event.type {
        case "assistant.message_delta":
            if let delta = event.data?.deltaContent {
                didYieldText = true
                return .delta(delta)
            }
        case "assistant.message":
            if fallbackMessage == nil,
               let content = event.data?.content,
               !content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                fallbackMessage = content
            }
        case "session.error":
            if stdoutErrorMessage == nil {
                for candidate in [event.data?.error, event.data?.message] {
                    guard let candidate else { continue }
                    let trimmed = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !trimmed.isEmpty else { continue }
                    stdoutErrorMessage = trimmed
                    break
                }
            }
        case "result":
            if usage == nil,
               let rawUsage = event.usage,
               let premiumRequests = rawUsage.premiumRequests {
                usage = GitHubCopilotUsage(
                    premiumRequests: premiumRequests,
                    sessionDurationMs: rawUsage.sessionDurationMs ?? 0,
                    apiDurationMs: rawUsage.totalApiDurationMs ?? 0
                )
            }
        default:
            break
        }

        return .none
    }

    func resolveError(stderr: String) -> GitHubCopilotError {
        if let stdoutErrorMessage {
            return classifyGitHubCopilotError(message: stdoutErrorMessage)
        }
        let stderrText = CLIErrorMatching.cleanedStderr(stderr)
        if !stderrText.isEmpty {
            return classifyGitHubCopilotError(message: stderrText)
        }
        return .cliError(message: String(localized: "service.github_copilot.cli_error.unknown"))
    }
}

// MARK: - GitHubCopilotJSONLine

private struct GitHubCopilotJSONLine: Decodable {
    let type: String
    let data: GitHubCopilotEventData?
    let exitCode: Int?
    let usage: GitHubCopilotRawUsage?
}

// MARK: - GitHubCopilotEventData

private struct GitHubCopilotEventData: Decodable {
    let deltaContent: String?
    let content: String?
    let message: String?
    let error: String?
}

// MARK: - GitHubCopilotRawUsage

private struct GitHubCopilotRawUsage: Decodable {
    let premiumRequests: Double?
    let totalApiDurationMs: Int?
    let sessionDurationMs: Int?
}
