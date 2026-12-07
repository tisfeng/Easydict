//
//  CodexAccountTests.swift
//  EasydictTests
//
//  Created by Alfred on 2026/09/07.
//

import Defaults
@testable import Easydict
import Foundation
import Testing

// MARK: - CodexAccountTests

/// Exercises the shared-account state machine against a private, temporary CLI.
@MainActor
@Suite("Codex account", .serialized)
struct CodexAccountTests {
    @Test("a second login tap does not create another browser authorization")
    func duplicateLoginStartsOneAuthorization() async throws {
        try await withAccountFixture { fixture in
            let account = fixture.account()
            account.login(origin: "first-window")
            account.login(origin: "first-window")
            try await waitUntil { !account.isBusy && account.isSignedIn }
            #expect(fixture.invocationCount("login") == 1)
            #expect(fixture.invocationCount("exec") == 1)
            #expect(fixture.invocationCount("logout") == 0)
        }
    }

    @Test("already signed-in account handles login and reset without re-auth or logout")
    func alreadySignedInLoginAndReset() async throws {
        try await withAccountFixture(initiallySignedIn: true) { fixture in
            let account = fixture.account()
            account.reset()
            try await waitUntil { !account.isBusy && account.isSignedIn }
            #expect((
                fixture.invocationCount("login"),
                fixture.invocationCount("logout"),
                fixture.invocationCount("exec"),
                fixture.invocationCount("status")
            ) == (0, 0, 0, 1))
        }

        try await withAccountFixture(initiallySignedIn: true) { fixture in
            let account = fixture.account()
            account.login(origin: "second-window")
            try await waitUntil { !account.isBusy && account.isSignedIn }
            #expect((
                fixture.invocationCount("login"),
                fixture.invocationCount("exec"),
                fixture.invocationCount("status")
            ) == (0, 0, 1))

            account.reset()
            try await waitUntil { !account.isBusy && account.isSignedIn }
            #expect((
                fixture.invocationCount("login"),
                fixture.invocationCount("logout"),
                fixture.invocationCount("exec"),
                fixture.invocationCount("status")
            ) == (0, 0, 0, 2))
        }
    }

    @Test("reset cancels login, refreshes status without logout, and retains admission gate")
    func resetCancelsLoginAndKeepsAdmissionGate() async throws {
        try await withAccountFixture(loginDelay: 2, secondStatusDelay: 2) { fixture in
            try await withManagedConfiguration { _, configuration in
                let coordinator = CodexRequestCoordinator()
                let account = fixture.account(coordinator: coordinator)
                let resetToken = UUID()
                let finalToken = UUID()
                defer {
                    coordinator.remove(resetToken)
                    coordinator.remove(finalToken)
                    coordinator.setAccountOperation(nil)
                }

                account.login(origin: "first-window")
                try await waitUntil { fixture.invocationCount("login") == 1 }
                account.reset()
                try await waitUntil { fixture.invocationCount("status") == 2 }

                #expect(try coordinator
                    .register(token: resetToken, configuration: configuration, cancel: {}) == .blocked(.resetSettings))
                #expect(coordinator.isCurrent(resetToken))

                try await waitUntil { !account.isBusy && accountIsSignedOut(account) }
                #expect(!account.isSignedIn)
                #expect(fixture.invocationCount("logout") == 0)
                #expect(try coordinator
                    .register(token: finalToken, configuration: configuration, cancel: {}) == .allowed)
            }
        }
    }

    @Test("a canceled stale status result cannot revive signed-in UI")
    func resetRejectsLateStatusResult() async throws {
        try await withAccountFixture(firstStatusDelayedAndSignedIn: true) { fixture in
            let account = fixture.account()
            account.refresh()
            try await waitUntil { fixture.invocationCount("status") == 1 }
            account.reset()
            try await waitUntil { !account.isBusy && accountIsSignedOut(account) }
            try await Task.sleep(for: .milliseconds(700))

            #expect(accountIsSignedOut(account) && !account.isSignedIn)
            #expect(fixture.invocationCount("logout") == 0)
        }
    }

    @Test("Keychain failures remain unknown instead of reporting signed out")
    func keychainStatusFailureDoesNotClaimSignedOut() async throws {
        try await withAccountFixture(statusFailure: .keychain) { fixture in
            let account = fixture.account()
            account.refresh()
            try await waitUntil { !account.isBusy }
            #expect(!accountIsSignedOut(account) && !account.isSignedIn)
            #expect(account.errorMessage != nil && fixture.invocationCount("logout") == 0)
        }
    }

    @Test("canceling authentication validation refreshes official status without logging out")
    func cancelingAuthenticationValidationPreservesSignedInStatus() async throws {
        try await withAccountFixture(validationDelay: 2) { fixture in
            let account = fixture.account()
            account.login(origin: "first-window")
            try await waitUntil { fixture.invocationCount("exec") == 1 }
            account.cancelCurrentOperation()
            try await waitUntil { !account.isBusy && account.isSignedIn }
            #expect(fixture.invocationCount("logout") == 0)
            #expect(fixture.invocationCount("status") >= 3)
        }
    }

    @Test("logout uses the official command then reads its resulting status")
    func logoutUsesOfficialStatusAfterSuccessfulCommand() async throws {
        try await withAccountFixture(initiallySignedIn: true) { fixture in
            let account = fixture.account()
            account.logout()
            try await waitUntil { !account.isBusy && accountIsSignedOut(account) }
            #expect(fixture.invocationCount("logout") == 1 && fixture.invocationCount("status") == 1 && !account
                .isSignedIn)
        }
    }

    @Test(
        "a failed automatic login validation returns to the signed-out state",
        arguments: LoginValidationFailure.allCases
    )
    func automaticLoginValidationFailureReturnsSignedOut(failure: LoginValidationFailure) async throws {
        try await withAccountFixture(loginValidationFailure: failure) { fixture in
            let account = fixture.account()
            account.login(origin: "first-window")
            try await waitUntil { !account.isBusy }
            #expect(!account.isSignedIn && accountIsSignedOut(account))
            #expect(account.errorMessage == CodexServiceError.loginRequired.localizedDescription)
        }
    }

    @Test("each runtime release uses its catalog default model and rejects unknown slugs")
    func runtimeCatalogAndValidationModels() async throws {
        for release in [CodexRuntimeRelease.legacy, .modern] {
            try await withAccountFixture(release: release) { fixture in
                let runtime = fixture.runtime()
                #expect(throws: CodexServiceError.invalidModel) { try runtime.translationArguments(
                    model: "gpt-5.4-mini-preview",
                    effort: nil
                ) }
                #expect(throws: CodexServiceError.invalidModel) { try runtime.translationArguments(
                    model: "gpt-5.4-mini:unsafe",
                    effort: nil
                ) }
                let arguments = try runtime.translationArguments(model: runtime.release.defaultModel, effort: nil)
                #expect(arguments.contains("-m") && arguments.contains(release.defaultModel))

                let account = fixture.account()
                account.login(origin: release.rawValue)
                try await waitUntil { !account.isBusy && account.isSignedIn }
                #expect(fixture.invocationCount("exec") == 1 && fixture.execModel == release.defaultModel)
            }
        }
    }

    @Test("manual validation records an exact configuration and invalidates it when settings change")
    func validationTracksConfigurationAndInvalidatesSuccess() async throws {
        try await withAccountFixture(initiallySignedIn: true, release: .current) { fixture in
            try await withManagedConfiguration { uuid, configuration in
                let otherUUID = UUID().uuidString
                installManagedConfiguration(uuid: otherUUID, model: "gpt-5.5", effort: .high)
                defer { resetManagedConfiguration(uuid: otherUUID) }
                let account = fixture.account()

                account.validate(configuration: configuration)
                try await waitUntil { !account.isBusy && account.isValidated(configuration: configuration) }

                #expect(fixture.execArguments.contains("-m") && fixture.execArguments.contains("gpt-5.5"))
                #expect(fixture.execArguments.contains("model_reasoning_effort=\"high\""))
                #expect(!account.isValidated(configuration: CodexServiceConfig(uuid: otherUUID)))

                Defaults[CodexServiceConfig.modelKey(uuid: uuid, mode: .managed)] = "gpt-5.6-luna"
                #expect(!account.isValidated(configuration: CodexServiceConfig(uuid: uuid)))
                Defaults[CodexServiceConfig.effortKey(uuid: uuid, mode: .managed)] = .medium
                #expect(!account.isValidated(configuration: CodexServiceConfig(uuid: uuid)))
                Defaults[CodexAccessMode.key(uuid: uuid)] = .localCLI
                #expect(!account.isValidated(configuration: CodexServiceConfig(uuid: uuid)))

                account.configurationChanged(origin: uuid)
                #expect(!account.isValidated(configuration: configuration))
            }
        }
    }

    @Test("configuration changes reject delayed pending failures and clear earlier completed failures")
    func configurationChangesRejectPendingAndClearCompletedFailures() async throws {
        try await withManagedConfiguration { uuid, configuration in
            let gate = AsyncTestGate()
            let account = CodexAccount(
                runtimeFactory: { await gate.wait(); throw DelayedRuntimeFailure() },
                coordinator: CodexRequestCoordinator()
            )
            account.validate(configuration: configuration)
            try await gate.waitUntilWaiting()
            Defaults[CodexServiceConfig.modelKey(uuid: uuid, mode: .managed)] = "gpt-5.6-luna"
            account.configurationChanged(origin: uuid)
            await gate.release()
            try await waitUntil { !account.isBusy }
            #expect(account.errorMessage == nil && !account.isValidated(configuration: configuration))
            #expect(!account.isValidated(configuration: CodexServiceConfig(uuid: uuid)))
        }

        try await withAccountFixture(initiallySignedIn: true, release: .current) { fixture in
            try await withManagedConfiguration(model: "gpt-5.4-mini") { uuid, _ in
                let account = fixture.account()
                account.validate(configuration: CodexServiceConfig(uuid: uuid))
                try await waitUntil { !account.isBusy }
                #expect(account.errorMessage == nil)
                #expect(account
                    .verificationError(for: CodexServiceConfig(uuid: uuid)) as? CodexServiceError == .invalidModel)

                installManagedConfiguration(uuid: uuid, model: "gpt-5.5", effort: .high)
                account.configurationChanged(origin: uuid)
                #expect(account.errorMessage == nil && account.errorMessage(for: CodexServiceConfig(uuid: uuid)) == nil)
                #expect(account.verificationError(for: CodexServiceConfig(uuid: uuid)) == nil)
            }
        }
    }

    @Test("cancelling manual validation keeps active or newly started managed registrations intact")
    func cancellingValidationPreservesManagedRegistrations() async throws {
        try await withAccountFixture(initiallySignedIn: true, validationDelay: 2, release: .current) { fixture in
            try await withManagedConfiguration { _, configuration in
                let coordinator = CodexRequestCoordinator()
                let account = fixture.account(coordinator: coordinator)
                let activeReg = UUID(), midReg = UUID()
                let activeCancel = AtomicCounter(), midCancel = AtomicCounter()
                let translation = CodexConnectionCheck()
                try coordinator.register(token: activeReg, configuration: configuration) {
                    activeCancel.increment()
                    translation.cancel()
                }
                defer {
                    coordinator.remove(activeReg)
                    coordinator.remove(midReg)
                    coordinator.setAccountOperation(nil)
                }

                account.refresh()
                try await waitUntil { !account.isBusy && account.isSignedIn }
                account.validate(configuration: configuration)
                try await waitUntil { fixture.invocationCount("exec") == 1 }

                let translationTask = Task {
                    try await translation.run(
                        prompt: "Translate Hello into Simplified Chinese.",
                        model: configuration.model, effort: configuration.effort.cliValue, runtime: fixture.runtime()
                    )
                }
                try await waitUntil { fixture.invocationCount("exec") == 2 }
                #expect(try coordinator.register(
                    token: midReg,
                    configuration: configuration,
                    cancel: midCancel.increment
                ) == .allowed)

                let statusBefore = fixture.invocationCount("status")
                account.cancelCurrentOperation()
                try await waitUntil { !account.isBusy && account.isSignedIn }
                let result = try await translationTask.value

                #expect(activeCancel.isEmpty && midCancel.isEmpty)
                #expect(coordinator.isCurrent(activeReg) && coordinator.isCurrent(midReg))
                #expect(fixture.invocationCount("status") == statusBefore)
                #expect(result.text == "你好")
            }
        }
    }

    @Test("cancelling a read-only status check keeps a managed registration current")
    func cancellingRefreshDoesNotCancelManagedRegistration() async throws {
        try await withAccountFixture(firstStatusDelayedAndSignedIn: true, release: .current) { fixture in
            try await withManagedConfiguration { _, configuration in
                let coordinator = CodexRequestCoordinator()
                let account = fixture.account(coordinator: coordinator)
                let registration = UUID()
                let cancellation = AtomicCounter()
                try coordinator.register(
                    token: registration,
                    configuration: configuration,
                    cancel: cancellation.increment
                )
                defer { coordinator.remove(registration); coordinator.setAccountOperation(nil) }

                account.refresh()
                try await waitUntil { fixture.invocationCount("status") == 1 }
                account.cancelCurrentOperation()
                try await waitUntil { !account.isBusy }
                try await Task.sleep(for: .milliseconds(700))

                #expect(cancellation.isEmpty && coordinator.isCurrent(registration) && !account.isSignedIn)
            }
        }
    }

    @Test("cancelling authentication keeps managed admission blocked until its status refresh ends")
    func cancellingAuthenticationKeepsAdmissionBlockedUntilRefreshEnds() async throws {
        try await withAccountFixture(loginDelay: 2) { fixture in
            try await withManagedConfiguration { _, configuration in
                let coordinator = CodexRequestCoordinator()
                let account = fixture.account(coordinator: coordinator)
                let loginToken = UUID(), refreshToken = UUID(), finalToken = UUID()
                defer {
                    coordinator.remove(loginToken); coordinator.remove(refreshToken); coordinator.remove(finalToken)
                    coordinator.setAccountOperation(nil)
                }

                account.login(origin: "first-window")
                try await waitUntil { fixture.invocationCount("login") == 1 }
                #expect(try coordinator
                    .register(token: loginToken, configuration: configuration, cancel: {}) == .blocked(.login))

                account.cancelCurrentOperation()
                #expect(try coordinator
                    .register(token: refreshToken, configuration: configuration, cancel: {}) ==
                    .blocked(.cancelRefresh))
                try await waitUntil { !account.isBusy && accountIsSignedOut(account) }
                #expect(try coordinator
                    .register(token: finalToken, configuration: configuration, cancel: {}) == .allowed)
            }
        }
    }

    @Test("invalid selections fail before resolving runtime or starting processes")
    func invalidSelectionsShortCircuitBeforeProcessStart() async throws {
        try await withAccountFixture(release: .modern) { fixture in
            let factoryCalls = AsyncCallCounter()
            let account = CodexAccount(
                runtimeFactory: { await factoryCalls.record(); return fixture.runtime() },
                coordinator: CodexRequestCoordinator()
            )
            for (model, effort) in [("gpt-5.4-mini", CodexReasoningEffort.high), ("gpt-5.5", .ultra)] {
                try await withManagedConfiguration(model: model, effort: effort) { _, configuration in
                    account.validate(configuration: configuration)
                    try await waitUntil { !account.isBusy }
                    #expect(await factoryCalls.isEmpty && !account.isValidated(configuration: configuration))
                }
            }
        }

        for (release, model, effort) in [
            (CodexRuntimeRelease.legacy, "gpt-5.4-mini", nil as String?),
            (.legacy, CodexRuntimeRelease.legacy.defaultModel, "ultra"),
            (.modern, CodexRuntimeRelease.modern.defaultModel, "ultra"),
        ] {
            try await withAccountFixture(initiallySignedIn: true, release: release) { fixture in
                await #expect(throws: CodexServiceError.invalidModel) {
                    try await CodexConnectionCheck().run(
                        prompt: "Hello",
                        model: model,
                        effort: effort,
                        runtime: fixture.runtime()
                    )
                }
                #expect(fixture.invocationCount("status") == 0 && fixture.invocationCount("exec") == 0)
            }
        }
    }
}
