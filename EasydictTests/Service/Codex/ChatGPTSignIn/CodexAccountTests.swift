//
//  CodexAccountTests.swift
//  EasydictTests
//
//  Created by Alfred on 2026/09/07.
//

import Defaults
@testable import Easydict
import Foundation
import os
import Testing

/// Exercises the shared-account state machine against a private, temporary CLI.
@MainActor
@Suite("Codex account", .serialized)
struct CodexAccountTests {
    // MARK: Internal

    @Test("duplicate login starts one authorization across releases", arguments: [CodexRuntimeRelease.legacy, .modern])
    func duplicateLoginAndRuntimeIsolation(release: CodexRuntimeRelease) async throws {
        let fixture = try AccountFixture(release: release, installUserSkill: true)
        let runtime = fixture.runtime()
        #expect(throws: CodexServiceError.invalidModel) { try runtime.translationArguments(
            model: "gpt-5.4-mini-preview",
            effort: nil
        ) }
        let appArgs = runtime.appServerArguments()
        #expect(appArgs.contains("app-server") && appArgs.contains("skills.include_instructions=false"))
        #expect(appArgs.contains("permissions.easydict-translation.network.enabled=false"))

        let account = fixture.account()
        account.login(origin: release.rawValue); account.login(origin: release.rawValue)
        try await waitUntil { !account.isBusy && account.isSignedIn }
        #expect(fixture.invocationCount("login") == 1 && fixture.invocationCount("exec") == 1 && fixture
            .invocationCount("logout") == 0)
        #expect(flagValue("-m", in: fixture.execArguments) == release.defaultModel && fixture.execArguments
            .contains("skills.include_instructions=false"))
    }

    @Test("already signed-in login, reset, logout, and Keychain failure")
    func signedInResetLogoutAndKeychain() async throws {
        let fixture = try AccountFixture(initiallySignedIn: true)
        let account = fixture.account()
        account.login(origin: "window"); try await waitUntil { !account.isBusy && account.isSignedIn }
        account.reset(); try await waitUntil { !account.isBusy && account.isSignedIn }
        #expect(fixture.invocationCount("login") == 0 && fixture.invocationCount("logout") == 0)
        #expect(fixture.invocationCount("exec") == 0 && fixture.invocationCount("status") == 2)

        account.logout(); try await waitUntil { !account.isBusy && accountIsSignedOut(account) }
        #expect(fixture.invocationCount("logout") == 1 && !account.isSignedIn)

        let keychainFixture = try AccountFixture(keychainFailure: true)
        let keychainAccount = keychainFixture.account()
        keychainAccount.refresh(); try await waitUntil { !keychainAccount.isBusy }
        #expect(!accountIsSignedOut(keychainAccount) && !keychainAccount.isSignedIn && keychainAccount
            .errorMessage != nil)
    }

    @Test("reset cancels login, refreshes status without logout, and retains admission gate")
    func resetCancelsLoginAndKeepsAdmissionGate() async throws {
        let fixture = try AccountFixture(blockCommand: "login")
        try await withManagedConfiguration { _, configuration in
            let coordinator = CodexRequestCoordinator()
            let account = fixture.account(coordinator: coordinator)
            let token = UUID()
            defer { coordinator.remove(token); coordinator.setAccountOperation(nil) }

            account.login(origin: "window")
            try await waitUntil { fixture.invocationCount("login") == 1 }
            #expect(try coordinator
                .register(token: token, configuration: configuration, cancel: {}) == .blocked(.login))

            account.reset()
            #expect(try coordinator
                .register(token: token, configuration: configuration, cancel: {}) == .blocked(.resetSettings))
            try await waitUntil { !account.isBusy && accountIsSignedOut(account) }
            #expect(!account.isSignedIn && fixture.invocationCount("logout") == 0)
            #expect(try coordinator.register(token: token, configuration: configuration, cancel: {}) == .allowed)
        }
    }

    @Test("failed automatic login validation returns to signed-out state", arguments: LoginValidationFailure.allCases)
    func automaticLoginValidationFailureReturnsSignedOut(failure: LoginValidationFailure) async throws {
        let fixture = try AccountFixture(loginValidationFailure: failure)
        let account = fixture.account()
        account.login(origin: "window"); try await waitUntil { !account.isBusy }
        #expect(!account.isSignedIn && accountIsSignedOut(account))
        #expect(account.errorMessage == CodexServiceError.loginRequired.localizedDescription)
    }

    @Test("manual validation records exact configuration, survives refresh, and invalidates independently")
    func validationLifecycleAndInvalidation() async throws {
        let fixture = try AccountFixture(initiallySignedIn: true, release: .current)
        try await withManagedConfiguration { uuid, configuration in
            let otherUUID = UUID().uuidString
            let otherMode = CodexAccessMode.key(uuid: otherUUID), otherModel = CodexServiceConfig.modelKey(
                uuid: otherUUID,
                mode: .managed
            )
            Defaults[otherMode] = .managed; Defaults[otherModel] = "gpt-5.5"
            defer { Defaults.reset(otherMode, otherModel) }

            let account = fixture.account()
            account.validate(configuration: configuration)
            try await waitUntil { !account.isBusy && account.isValidated(configuration: configuration) }
            #expect(flagValue("-m", in: fixture.execArguments) == "gpt-5.5" && fixture.execArguments
                .contains("model_reasoning_effort=\"high\""))
            #expect(!account.isValidated(configuration: CodexServiceConfig(uuid: otherUUID)))

            account.refresh(); try await waitUntil { !account.isBusy && account.isSignedIn }
            #expect(account.isValidated(configuration: configuration) && account
                .verificationError(for: configuration) == nil)

            let modelKey = CodexServiceConfig.modelKey(uuid: uuid, mode: .managed)
            let effortKey = CodexServiceConfig.effortKey(uuid: uuid, mode: .managed)
            Defaults[modelKey] = "gpt-5.6-luna"; #expect(!account
                .isValidated(configuration: CodexServiceConfig(uuid: uuid)))
            Defaults[modelKey] = "gpt-5.5"; #expect(account.isValidated(configuration: CodexServiceConfig(uuid: uuid)))
            Defaults[effortKey] = .medium; #expect(!account.isValidated(configuration: CodexServiceConfig(uuid: uuid)))
            Defaults[effortKey] = .high; #expect(account.isValidated(configuration: CodexServiceConfig(uuid: uuid)))
            Defaults[CodexAccessMode.key(uuid: uuid)] = .localCLI
            #expect(!account.isValidated(configuration: CodexServiceConfig(uuid: uuid)))
            account.configurationChanged(origin: uuid)
            Defaults[CodexAccessMode.key(uuid: uuid)] = .managed
            #expect(!account.isValidated(configuration: configuration))
        }
    }

    @Test("manual validation failures classify login loss vs invalid model")
    func manualValidationFailureClassification() async throws {
        let loginLoss = try AccountFixture(
            initiallySignedIn: true,
            loginValidationFailure: .execSignedOut,
            release: .current
        )
        try await withManagedConfiguration { _, configuration in
            let account = loginLoss.account()
            account.validate(configuration: configuration); try await waitUntil { !account.isBusy }
            #expect(accountIsSignedOut(account) && account.verificationError(for: configuration) == nil)
            #expect(account.errorMessage == CodexServiceError.loginRequired.localizedDescription)
        }

        let invalid = try AccountFixture(initiallySignedIn: true, release: .current)
        try await withManagedConfiguration(model: "gpt-5.4-mini") { uuid, configuration in
            let account = invalid.account()
            account.validate(configuration: configuration); try await waitUntil { !account.isBusy }
            #expect(account.errorMessage == nil && account
                .verificationError(for: configuration) as? CodexServiceError == .invalidModel)

            Defaults[CodexServiceConfig.modelKey(uuid: uuid, mode: .managed)] = "gpt-5.5"
            account.configurationChanged(origin: uuid)
            Defaults[CodexServiceConfig.modelKey(uuid: uuid, mode: .managed)] = "gpt-5.4-mini"
            #expect(account.errorMessage(for: configuration) == nil && account
                .verificationError(for: configuration) == nil)
        }
    }

    @Test("cancelling manual validation keeps active managed coordinator registrations intact")
    func cancellingValidationPreservesManagedRegistrations() async throws {
        let fixture = try AccountFixture(initiallySignedIn: true, blockCommand: "exec", release: .current)
        try await withManagedConfiguration { _, configuration in
            let coordinator = CodexRequestCoordinator()
            let account = fixture.account(coordinator: coordinator)
            let activeReg = UUID(), cancelCount = OSAllocatedUnfairLock(initialState: 0)
            try coordinator
                .register(token: activeReg, configuration: configuration) { cancelCount.withLock { $0 += 1 } }
            defer { coordinator.remove(activeReg); coordinator.setAccountOperation(nil) }

            account.refresh(); try await waitUntil { !account.isBusy && account.isSignedIn }
            account.validate(configuration: configuration); try await waitUntil { fixture.invocationCount("exec") == 1 }

            let statusBefore = fixture.invocationCount("status")
            account.cancelCurrentOperation(); try await waitUntil { !account.isBusy && account.isSignedIn }
            #expect(cancelCount.withLock { $0 == 0 } && coordinator.isCurrent(activeReg) && fixture
                .invocationCount("status") == statusBefore)
        }
    }

    @Test("invalid selections short-circuit before resolving runtime or starting processes")
    func invalidSelectionsShortCircuitBeforeProcessStart() async throws {
        let fixture = try AccountFixture(initiallySignedIn: true, release: .modern)
        let calls = OSAllocatedUnfairLock(initialState: 0)
        let account = CodexAccount(
            runtimeFactory: { calls.withLock { $0 += 1 }; return fixture.runtime() },
            coordinator: CodexRequestCoordinator()
        )
        for (model, effort) in [("gpt-5.4-mini", CodexReasoningEffort.high), ("gpt-5.5", .ultra)] {
            try await withManagedConfiguration(model: model, effort: effort) { _, configuration in
                account.validate(configuration: configuration); try await waitUntil { !account.isBusy }
                #expect(calls.withLock { $0 == 0 } && !account.isValidated(configuration: configuration))
            }
        }
        await #expect(throws: CodexServiceError.invalidModel) {
            try await CodexConnectionCheck().run(
                prompt: "Hello",
                model: CodexRuntimeRelease.modern.defaultModel,
                effort: "ultra",
                runtime: fixture.runtime()
            )
        }
        #expect(fixture.invocationCount("status") == 0 && fixture.invocationCount("exec") == 0)
    }

    // MARK: Private

    private func flagValue(_ flag: String, in arguments: [String]) -> String? {
        guard let index = arguments.firstIndex(of: flag), arguments.indices.contains(index + 1) else { return nil }
        return arguments[index + 1]
    }
}
