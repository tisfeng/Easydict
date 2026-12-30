//
//  PluginActionDispatcher.swift
//  Easydict
//
//  Created by tisfeng on 2026/12/28.
//  Copyright © 2026 izual. All rights reserved.
//

import Foundation

// MARK: - PluginMatchedAction

/// An enabled plugin action that matched a given `PluginActionContext`.
struct PluginMatchedAction: Equatable, Sendable, Identifiable {
    let pluginID: String
    let pluginName: String
    let action: PluginActionDefinition

    var id: String { "\(pluginID)::\(action.id)" }
}

// MARK: - PluginActionDispatcher

/// Evaluates declarative `when` activation conditions purely in Swift (never invoking JS)
/// and dispatches action plugin handlers into `PluginRunner.xpc` with permission checks.
final class PluginActionDispatcher: @unchecked Sendable {
    // MARK: Lifecycle

    init(pluginManager: PluginManager = .shared) {
        self.pluginManager = pluginManager
    }

    // MARK: Internal

    static let shared = PluginActionDispatcher()

    /// Pure-Swift evaluation of an action's `contexts` and `when` predicates.
    static func matches(_ action: PluginActionDefinition, context: PluginActionContext) -> Bool {
        if let contexts = action.contexts, !contexts.isEmpty {
            guard contexts.contains(.result) || contexts.contains(.queryResult) else { return false }
        }

        guard let when = action.when else {
            return true
        }

        if let expectedHasResult = when.hasResult, context.hasResult != expectedHasResult {
            return false
        }

        if let expectedQueryTypes = when.queryType, !expectedQueryTypes.isEmpty {
            let normalizedExpected = Set(expectedQueryTypes.map { $0.lowercased() })
            let hasNonEmptyQuery = !context.query.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            let actualQueryType = (context.queryType ?? Self.inferredQueryType(for: context.query.text)).lowercased()
            let matchesTextWildcard = normalizedExpected.contains("text") && hasNonEmptyQuery
            guard matchesTextWildcard || (actualQueryType != "text" && normalizedExpected.contains(actualQueryType))
            else {
                return false
            }
        }

        return true
    }

    /// Returns all matching actions across enabled installed plugins without spawning or invoking JS.
    func availableActions(for context: PluginActionContext) -> [PluginMatchedAction] {
        guard !pluginManager.disableAllPlugins else { return [] }

        var matched: [PluginMatchedAction] = []
        for record in pluginManager.installedPlugins
            where record.enabled && PluginCompatibility.isCompatible(record.manifest) {
            guard let actions = record.manifest.actions, !actions.isEmpty else { continue }
            for action in actions where Self.matches(action, context: context) {
                matched.append(
                    PluginMatchedAction(
                        pluginID: record.id,
                        pluginName: record.manifest.name,
                        action: action
                    )
                )
            }
        }
        return matched
    }

    /// Executes a declared action handler in `PluginRunner.xpc` with full permission enforcement.
    @discardableResult
    func execute(
        pluginID: String,
        actionID: String,
        context: PluginActionContext,
        timeoutSeconds: TimeInterval = PluginXPCConstants.defaultTimeoutSeconds
    ) async throws
        -> PluginActionExecutionResult {
        try Task.checkCancellation()

        let record: PluginRecord
        switch pluginManager.canExecute(pluginID: pluginID, source: .manualQuery) {
        case let .success(authorizedRecord):
            record = authorizedRecord
        case let .failure(authError):
            throw PluginError(code: .unauthorized, message: authError.localizedDescription)
        }

        guard let action = (record.manifest.actions ?? []).first(where: { $0.id == actionID }) else {
            throw PluginError(
                code: .invalidRequest,
                message: "Action '\(actionID)' is not declared by plugin '\(pluginID)'."
            )
        }

        let script: String
        do {
            script = try pluginManager.script(for: pluginID)
        } catch {
            throw PluginError(code: .scriptError, message: error.localizedDescription)
        }

        let appVersion = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0.0.0"
        let locale = Locale.current.identifier
        let env = PluginRuntimeEnv(
            appVersion: appVersion,
            pluginId: pluginID,
            pluginVersion: record.manifest.version,
            apiVersion: record.manifest.apiVersion,
            locale: locale,
            platform: "macos"
        )

        let resolvedContext = PluginActionContext(
            actionId: context.actionId ?? action.id,
            surface: context.surface,
            query: context.query,
            result: context.result,
            queryType: context.queryType ?? Self.inferredQueryType(for: context.query.text),
            appLocale: context.appLocale ?? locale
        )

        let request = PluginExecutionRequest(
            requestID: UUID().uuidString,
            pluginID: pluginID,
            script: script,
            functionName: action.resolvedHandlerName,
            executionKind: .action,
            query: resolvedContext.query,
            actionContext: resolvedContext,
            timeoutSeconds: timeoutSeconds,
            env: env,
            options: pluginManager.options(for: pluginID),
            allowDirectSecretRead: record.manifest.requiresDirectSecretRead && record.approvedDirectSecretRead,
            allowedSigningAlgorithms: (record.manifest.permissions?.secrets?.signing ?? []).map(\.rawValue)
        )

        let networkPolicy = record.manifest.makeNetworkPolicy()
        let permissions = pluginManager.effectivePermissions(for: record)

        return try await pluginManager.runtime.executeAction(
            request,
            networkPolicy: networkPolicy,
            permissions: permissions
        )
    }

    // MARK: Private

    private let pluginManager: PluginManager

    private static func inferredQueryType(for text: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "text" }
        return trimmed.contains(" ") ? "sentence" : "word"
    }
}
