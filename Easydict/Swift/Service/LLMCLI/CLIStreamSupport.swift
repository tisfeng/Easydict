//
//  CLIStreamSupport.swift
//  Easydict
//

import Combine
import Defaults
import Foundation

// MARK: - CLIStreamBridge

/// Bridges one-shot CLI runner execution into `AsyncThrowingStream<String, Error>`.
///
/// Tracks the latest active request ID and task so a superseded or cancelled request
/// stops pre-launch work immediately and cannot overwrite newer `tokenUsage` state.
final class CLIStreamBridge: @unchecked Sendable {
    // MARK: Lifecycle

    init() {}

    // MARK: Internal

    /// Starts a new stream, cancelling any prior in-flight request tracked by this bridge.
    ///
    /// `prepareNewRequest` runs under `lock` atomically with switching `activeRequestID`
    /// (and should only reset lightweight state such as `tokenUsage = nil`, without acquiring
    /// external runner locks).
    func makeStream<Usage>(
        cancelPrevious: () -> (),
        prepareNewRequest: () -> () = {},
        run: @escaping @Sendable (_ yield: @escaping @Sendable (String) -> ()) async throws -> Usage?,
        onCancel: @escaping @Sendable () -> (),
        onUsage: @escaping @Sendable (Usage?) -> ()
    )
        -> AsyncThrowingStream<String, Error> {
        cancelPrevious()
        let requestID = UUID()
        lock.withLock {
            activeTask?.cancel()
            activeTask = nil
            activeRequestID = requestID
            prepareNewRequest()
        }

        return AsyncThrowingStream { [weak self] continuation in
            let task = Task.detached(priority: .userInitiated) { [weak self] in
                defer {
                    self?.clearTaskIfCurrent(requestID)
                }
                do {
                    try Task.checkCancellation()
                    let usage = try await run { chunk in
                        continuation.yield(chunk)
                    }
                    try Task.checkCancellation()
                    self?.commitUsageIfCurrent(requestID) {
                        onUsage(usage)
                    }
                    continuation.finish()
                } catch is CancellationError {
                    continuation.finish(throwing: CancellationError())
                } catch {
                    // Preserve LocalizedError.errorDescription for CLI error enums.
                    // QueryError.queryError(from:) uses String(describing:) as a fallback,
                    // which would expose raw enum text instead of a localized message.
                    let queryError = (error as? QueryError)
                        ?? QueryError(type: .api, message: error.localizedDescription)
                    continuation.finish(throwing: queryError)
                }
            }

            self?.storeTaskIfCurrent(task, for: requestID)

            continuation.onTermination = { _ in
                task.cancel()
                onCancel()
            }
        }
    }

    /// Invalidates the currently tracked request and cancels any pre-launch task.
    func invalidate() {
        let taskToCancel = lock.withLock { () -> Task<(), Never>? in
            activeRequestID = nil
            let current = activeTask
            activeTask = nil
            return current
        }
        taskToCancel?.cancel()
    }

    // MARK: Private

    private let lock = NSLock()
    private var activeRequestID: UUID?
    private var activeTask: Task<(), Never>?

    private func commitUsageIfCurrent(_ requestID: UUID, commit: () -> ()) {
        lock.withLock {
            guard activeRequestID == requestID else { return }
            commit()
        }
    }

    private func storeTaskIfCurrent(_ task: Task<(), Never>, for requestID: UUID) {
        let shouldCancel = lock.withLock { () -> Bool in
            guard activeRequestID == requestID else { return true }
            activeTask = task
            return false
        }
        if shouldCancel {
            task.cancel()
        }
    }

    private func clearTaskIfCurrent(_ requestID: UUID) {
        lock.withLock {
            if activeRequestID == requestID {
                activeTask = nil
            }
        }
    }
}

// MARK: - CLIStreamPrompt

/// Formats `ChatMessage` arrays into prompt strings expected by local LLM CLIs.
enum CLIStreamPrompt {
    /// Splits system instructions from user/assistant messages for CLIs with a dedicated system flag.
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

    /// Concatenates all messages with role prefixes for CLIs without a separate system-prompt flag.
    static func combinedRolePrefixed(from messages: [ChatMessage]) -> String {
        messages
            .map { "\($0.role.rawValue): \($0.content)" }
            .joined(separator: "\n\n")
    }
}

// MARK: - CLIService

/// Shared base class for all local LLM CLI translation services.
///
/// Unifies catalog-backed model selection, reasoning effort persistence (always
/// controlled by Easydict, defaulting to the lowest supported tier), settings UI,
/// quick-model menu notifications, and subscription management.
@objc(EZCLIService)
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

    override var defaultModels: [String] {
        [""]
    }

    override var synchronizesModelWithSupportedModels: Bool { false }

    override var model: String {
        get {
            Defaults[modelKey].trimmingCharacters(in: .whitespacesAndNewlines)
        }
        set {
            Defaults[modelKey] = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }

    override var ocrTranslationConfiguration: [String] {
        [
            String(reflecting: type(of: self)),
            serviceTypeWithUniqueIdentifier(),
            uuid,
            model,
            Defaults[cliEffortDefaultsKey],
            String(enableCustomPrompt),
            String(enableStreaming),
        ]
    }

    @MainActor override var modelDisplayName: String {
        model.isEmpty ? String(localized: "service.cli.model.default") : cliCatalogStore.title(for: model)
    }

    @MainActor override var selectableModels: [String] {
        var ids = [""] + cliCatalogStore.models.map(\.id)
        let current = model
        if !current.isEmpty, !ids.contains(current) {
            ids.append(current)
        }
        return ids
    }

    /// Catalog store supplying cached and refreshed models for this CLI service.
    var cliCatalogStore: CLIModelCatalogStore {
        fatalError(mustOverride)
    }

    /// UserDefaults key storing the raw reasoning effort string (never `minimal` / `default`).
    var cliEffortDefaultsKey: Defaults.Key<String> {
        serviceDefaultsKey(.cliEffort, defaultValue: "")
    }

    /// Localization key shown when the CLI binary is not installed.
    var cliNotInstalledKey: String {
        fatalError(mustOverride)
    }

    /// Optional debug log channel shown in `AGENT_CLI_DEBUG` builds.
    var cliDebugChannel: CLIDebugChannel? { nil }

    /// Optional debug button title localization key for `AGENT_CLI_DEBUG` builds.
    var cliDebugButtonTitleKey: String? { nil }

    /// Resolves the model metadata matching the currently selected model ID.
    @MainActor var selectedCLIModel: CLIModel? {
        cliCatalogStore.model(for: model)
    }

    /// Supported reasoning effort tiers for the currently selected model (no `minimal`).
    @MainActor var supportedCLIReasoningEfforts: [String] {
        selectedCLIModel?.supportedReasoningEfforts ?? []
    }

    /// Effective reasoning effort sent to the CLI: user's valid choice or the lowest supported tier.
    var resolvedCLIReasoningEffort: String? {
        resolvedCLIReasoningEffort(for: model)
    }

    @MainActor
    override func modelSelectionTitle(for identifier: String) -> String {
        cliCatalogStore.title(for: identifier)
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

    /// Resolves the reasoning effort for a specific effective `modelID` against cached capabilities.
    func resolvedCLIReasoningEffort(for modelID: String) -> String? {
        let supported = cliCatalogStore.model(for: modelID)?.supportedReasoningEfforts ?? []
        return CLIReasoningEffort.resolvedEffort(
            saved: Defaults[cliEffortDefaultsKey],
            supported: supported
        )
    }

    /// Detects the installed CLI executable path without throwing.
    func detectCLIBinaryPath() -> String? { nil }

    /// Subscribes to name, model, and effort changes so live query windows refresh cleanly.
    func setupCLISubscribers() {
        Defaults.publisher(nameKey, options: [])
            .removeDuplicates()
            .throttle(for: 0.1, scheduler: DispatchQueue.main, latest: true)
            .sink { [weak self] _ in
                self?.notifyServiceConfigurationChanged()
            }
            .store(in: &cancellables)

        Defaults.publisher(modelKey, options: [])
            .removeDuplicates()
            .throttle(for: 0.1, scheduler: DispatchQueue.main, latest: true)
            .sink { [weak self] _ in
                self?.notifyServiceConfigurationChanged(autoQuery: true)
            }
            .store(in: &cancellables)

        Defaults.publisher(cliEffortDefaultsKey, options: [])
            .removeDuplicates()
            .throttle(for: 0.1, scheduler: DispatchQueue.main, latest: true)
            .sink { [weak self] _ in
                self?.notifyServiceConfigurationChanged(autoQuery: true)
            }
            .store(in: &cancellables)
    }
}
