//
//  CLIStreamSupport.swift
//  Easydict
//
//  Copyright © 2026 izual. All rights reserved.
//

import Combine
import Defaults
import Foundation

// MARK: - CLIDebugFileLogger

#if AGENT_CLI_DEBUG
/// Lightweight file-only CLI request logger enabled in `AGENT_CLI_DEBUG` builds.
final class CLIDebugFileLogger: @unchecked Sendable {
    // MARK: Lifecycle

    init(logDirectory: @escaping @Sendable () -> URL, command: String, prompt: String) {
        self.logDirectory = logDirectory
        self.command = command
        self.prompt = prompt
    }

    // MARK: Internal

    func writeCompletion(
        stderr: String,
        exitCode: Int,
        duration: TimeInterval,
        usage: String = ""
    ) {
        let timestamp = ISO8601DateFormatter().string(from: Date())
        let fileName = "\(timestamp.replacingOccurrences(of: ":", with: "-"))_\(UUID().uuidString.lowercased()).log"
        let usageLine = usage.isEmpty ? "" : "\n[USAGE] \(usage)"
        let body = """
        [REQUEST] \(timestamp)
        Command: \(command)
        Prompt: \(prompt)
        ---
        [STDERR] \(stderr.isEmpty ? "(none)" : stderr)\(usageLine)
        [EXIT] code=\(exitCode)  duration=\(String(format: "%.1f", duration))s

        """
        queue.async { [logDirectory] in
            let dir = logDirectory()
            try? AppPathManager.current.ensureDirectoryExists(at: dir)
            try? Data(body.utf8).write(to: dir.appendingPathComponent(fileName), options: .atomic)
        }
    }

    // MARK: Private

    private let logDirectory: @Sendable () -> URL
    private let command: String
    private let prompt: String
    private let queue = DispatchQueue(label: "com.easydict.cli-debug-logger", qos: .utility)
}
#endif

// MARK: - CLIStreamBridge

/// Bridges async CLI execution into `AsyncThrowingStream<String, Error>` with generation-safe cancellation.
final class CLIStreamBridge: @unchecked Sendable {
    // MARK: Lifecycle

    init() {}

    // MARK: Internal

    func makeStream<Usage>(
        prepareNewRequest: () -> () = {},
        run: @escaping @Sendable (_ yield: @escaping @Sendable (String) -> ()) async throws -> Usage?,
        onCancel: @escaping @Sendable () -> (),
        onUsage: @escaping @Sendable (Usage?) -> ()
    )
        -> AsyncThrowingStream<String, Error> {
        let (requestID, previousCancel) = lock.withLock { () -> (UUID, (@Sendable () -> ())?) in
            let nextID = UUID()
            activeTask?.cancel()
            activeTask = nil
            let oldCancel = activeCancel
            activeCancel = onCancel
            activeRequestID = nextID
            prepareNewRequest()
            return (nextID, oldCancel)
        }
        previousCancel?()

        return AsyncThrowingStream { [weak self] continuation in
            let task = Task.detached(priority: .userInitiated) { [weak self] in
                var completedNormally = false
                defer {
                    self?.clearIfCurrent(requestID, clearCancel: completedNormally)
                }
                do {
                    try Task.checkCancellation()
                    let usage = try await run { chunk in
                        continuation.yield(chunk)
                    }
                    try Task.checkCancellation()
                    completedNormally = true
                    self?.commitUsageIfCurrent(requestID) { onUsage(usage) }
                    continuation.finish()
                } catch is CancellationError {
                    continuation.finish(throwing: CancellationError())
                } catch {
                    let queryError = (error as? QueryError)
                        ?? QueryError(type: .api, message: error.localizedDescription)
                    continuation.finish(throwing: queryError)
                }
            }

            self?.storeTaskIfCurrent(task, for: requestID, fallbackCancel: onCancel)

            continuation.onTermination = { [weak self] _ in
                task.cancel()
                self?.cancelIfCurrent(requestID, fallbackCancel: onCancel)
            }
        }
    }

    func invalidate() {
        let (taskToCancel, cancelHook) = lock.withLock { () -> (Task<(), Never>?, (@Sendable () -> ())?) in
            activeRequestID = nil
            let task = activeTask
            let hook = activeCancel
            activeTask = nil
            activeCancel = nil
            return (task, hook)
        }
        taskToCancel?.cancel()
        cancelHook?()
    }

    // MARK: Private

    private let lock = NSLock()
    private var activeRequestID: UUID?
    private var activeTask: Task<(), Never>?
    private var activeCancel: (@Sendable () -> ())?

    private func commitUsageIfCurrent(_ requestID: UUID, commit: () -> ()) {
        lock.withLock {
            guard activeRequestID == requestID else { return }
            commit()
        }
    }

    private func storeTaskIfCurrent(_ task: Task<(), Never>, for requestID: UUID, fallbackCancel: () -> ()) {
        let shouldCancel = lock.withLock { () -> Bool in
            guard activeRequestID == requestID else { return true }
            activeTask = task
            return false
        }
        if shouldCancel {
            task.cancel()
            fallbackCancel()
        }
    }

    private func cancelIfCurrent(_ requestID: UUID, fallbackCancel: () -> ()) {
        let hook = lock.withLock { () -> (@Sendable () -> ())? in
            guard activeRequestID == requestID else { return nil }
            let captured = activeCancel
            activeCancel = nil
            return captured
        }
        if let hook {
            hook()
        } else {
            fallbackCancel()
        }
    }

    private func clearIfCurrent(_ requestID: UUID, clearCancel: Bool) {
        lock.withLock {
            guard activeRequestID == requestID else { return }
            activeTask = nil
            if clearCancel { activeCancel = nil }
        }
    }
}

// MARK: - CLIStreamPrompt

/// Formats `ChatMessage` arrays into prompt strings expected by local LLM CLIs.
enum CLIStreamPrompt {
    static func splitSystemAndConversation(
        from messages: [ChatMessage]
    )
        -> (systemPrompt: String?, conversationPrompt: String) {
        let systemPrompt = messages
            .filter { $0.role == .system }
            .map(\.content)
            .joined(separator: "\n\n")
        let conversationPrompt = messages
            .filter { $0.role != .system }
            .map { "\($0.role.rawValue): \($0.content)" }
            .joined(separator: "\n\n")
        return (systemPrompt.isEmpty ? nil : systemPrompt, conversationPrompt)
    }

    static func combinedRolePrefixed(from messages: [ChatMessage]) -> String {
        messages
            .map { "\($0.role.rawValue): \($0.content)" }
            .joined(separator: "\n\n")
    }
}

// MARK: - CLIResponseSpeed

enum CLIResponseSpeed: String, Defaults.Serializable {
    case automatic
    case standard
    case fast
}

// MARK: - CLIIdleLifetime

enum CLIIdleLifetime: Int, Defaults.Serializable {
    case tenMinutes = 600
    case oneHour = 3600
    case sixHours = 21600
    case forever = 0

    // MARK: Internal

    static let defaultLifetime = Self.sixHours
}

extension Defaults.Keys {
    static let copilotIdleLifetime = Key<CLIIdleLifetime>("copilotIdleLifetime", default: .defaultLifetime)
    static let agyIdleLifetime = Key<CLIIdleLifetime>("agyIdleLifetime", default: .defaultLifetime)
    static let claudeIdleLifetime = Key<CLIIdleLifetime>("claudeIdleLifetime", default: .defaultLifetime)
    static let codexIdleLifetime = Key<CLIIdleLifetime>("codexIdleLifetime", default: .defaultLifetime)
}

// MARK: - CLIService

/// Shared base class for all local LLM CLI translation services.
class CLIService: StreamService {
    // MARK: Public

    public override var observeKeys: [Defaults.Key<String>] { [] }

    public override func apiKeyRequirement() -> ServiceAPIKeyRequirement {
        .agentCLI
    }

    public override func configurationListItems() -> Any? {
        CLIServiceConfigurationView(service: self)
    }

    // MARK: Internal

    override var streamUpdateInterval: TimeInterval { 0.08 }

    override var defaultModels: [String] { [""] }

    override var synchronizesModelWithSupportedModels: Bool { false }

    override var model: String {
        get { Defaults[modelKey].trimmingCharacters(in: .whitespacesAndNewlines) }
        set { Defaults[modelKey] = newValue.trimmingCharacters(in: .whitespacesAndNewlines) }
    }

    override var ocrTranslationConfiguration: [String] {
        [
            String(reflecting: type(of: self)),
            serviceTypeWithUniqueIdentifier(),
            uuid,
            model,
            Defaults[cliEffortDefaultsKey],
            Defaults[cliSpeedDefaultsKey].rawValue,
            String(enableCustomPrompt),
            String(enableStreaming),
        ]
    }

    @MainActor override var modelDisplayName: String {
        guard model.isEmpty else { return cliCatalogStore.displayName(for: model) }
        guard cliCatalogStore.lastUpdated != nil, let identifier = cliCatalogStore.resolvedDefaultModelID else {
            return I18nHelper.localizedString("service.cli.model.default")
        }
        return cliCatalogStore.displayName(for: identifier)
    }

    @MainActor override var selectableModels: [String] {
        var ids = [""] + cliCatalogStore.models.map(\.id)
        let current = model
        if !current.isEmpty, !ids.contains(current) {
            ids.append(current)
        }
        return ids
    }

    var idleLifetimeKey: Defaults.Key<CLIIdleLifetime> { fatalError(mustOverride) }

    /// Rounded physical footprint of an idle CLI subprocess, in MB.
    var idleMemoryEstimateMB: String { fatalError(mustOverride) }

    var cliCatalogStore: CLIModelCatalogStore { fatalError(mustOverride) }

    var cliEffortDefaultsKey: Defaults.Key<String> {
        serviceDefaultsKey(Self.effortConfigurationKey(for: serviceType()), defaultValue: "")
    }

    var cliNotInstalledKey: LocalizedStringResource { fatalError(mustOverride) }

    var cliSpeedDefaultsKey: Defaults.Key<CLIResponseSpeed> {
        serviceDefaultsKey(.responseSpeed, defaultValue: .automatic)
    }

    @MainActor
    override func modelSelectionTitle(for identifier: String) -> String {
        let trimmed = identifier.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? cliCatalogStore.defaultModelTitle : cliCatalogStore.displayName(for: trimmed)
    }

    @MainActor
    override func selectModel(_ identifier: String) {
        let trimmed = identifier.trimmingCharacters(in: .whitespacesAndNewlines)
        if Defaults[modelKey] != trimmed {
            Defaults[modelKey] = trimmed
        }
        let savedEffort = Defaults[cliEffortDefaultsKey].trimmingCharacters(in: .whitespacesAndNewlines)
        if !savedEffort.isEmpty {
            let supported = cliCatalogStore.model(for: trimmed)?.supportedReasoningEfforts ?? []
            if !supported.contains(savedEffort) {
                Defaults[cliEffortDefaultsKey] = ""
            }
        }
    }

    static func effortConfigurationKey(for type: ServiceType) -> ServiceConfigurationKey {
        // Codex predates the shared CLI picker. Keep existing preferences readable.
        type == .codexCLI ? .reasoningEffort : .cliEffort
    }

    static func enabledServiceTypes() -> Set<ServiceType> {
        Set([QueryWindowType.fixed, .mini, .main].flatMap { window in
            LocalStorage.shared().enabledServiceTypeIDs(window).map { ServiceIdentifier($0).serviceType }
        })
    }

    @MainActor
    static func updateRuntimes() {
        let enabled = enabledServiceTypes()
        ClaudeCodeRunner.configure(enabled: enabled.contains(.claudeCode))
        runtimeRevision += 1
        let revision = runtimeRevision
        CodexService.updateRuntime(enabled: enabled.contains(.codexCLI), revision: revision)
        Task {
            await GitHubCopilotACPClient.shared.configure(enabled: enabled.contains(.gitHubCopilot), revision: revision)
        }
        Task {
            await AntigravityCLI.configure(enabled: enabled.contains(.antigravityCLI), revision: revision)
        }
    }

    func resolvedCLIResponseSpeed(for modelID: String) -> CLIResponseSpeed {
        guard cliCatalogStore.model(for: modelID)?.supportsFastMode == true else { return .automatic }
        return Defaults[cliSpeedDefaultsKey]
    }

    func resolvedCLIReasoningEffort(for modelID: String) -> String? {
        let supported = cliCatalogStore.model(for: modelID)?.supportedReasoningEfforts ?? []
        return CLIReasoningEffort.resolvedEffort(saved: Defaults[cliEffortDefaultsKey], supported: supported)
    }

    func detectCLIBinaryPath() -> String? { nil }

    func setupCLISubscribers() {
        Defaults.publisher(nameKey, options: [])
            .removeDuplicates()
            .throttle(for: 0.1, scheduler: DispatchQueue.main, latest: true)
            .sink { [weak self] _ in
                self?.notifyServiceConfigurationChanged()
            }
            .store(in: &cancellables)

        Publishers.Merge3(
            Defaults.publisher(modelKey, options: []).removeDuplicates().map { _ in () },
            Defaults.publisher(cliEffortDefaultsKey, options: []).removeDuplicates().map { _ in () },
            Defaults.publisher(cliSpeedDefaultsKey, options: []).removeDuplicates().map { _ in () }
        )
        .throttle(for: 0.1, scheduler: DispatchQueue.main, latest: true)
        .sink { [weak self] _ in
            self?.notifyServiceConfigurationChanged(autoQuery: true)
        }
        .store(in: &cancellables)
    }

    // MARK: Private

    // Actor messages from successive settings changes can arrive out of order.
    @MainActor private static var runtimeRevision = 0
}
