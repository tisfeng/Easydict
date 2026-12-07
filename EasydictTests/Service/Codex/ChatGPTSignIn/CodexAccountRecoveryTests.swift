//
//  CodexAccountRecoveryTests.swift
//  EasydictTests
//
//  Created by Alfred on 2026/09/11.
//

import Defaults
@testable import Easydict
import Foundation
import Testing

/// Verifies that a settings refresh preserves current recovery evidence instead
/// of restoring a superseded snapshot or disguising confirmed account loss.
@MainActor
@Suite("Codex account recovery", .serialized)
struct CodexAccountRecoveryTests {
    @Test(
        "a successful read-only refresh retains completed verification and validation failure",
        arguments: ["gpt-5.5", "gpt-5.4-mini"]
    )
    func refreshRetainsCompletedVerificationState(model: String) async throws {
        try await withAccountFixture(initiallySignedIn: true, release: .current) { fixture in
            try await withManagedConfiguration(model: model) { _, configuration in
                let account = fixture.account()
                account.validate(configuration: configuration)
                try await waitUntil { !account.isBusy }
                let priorError = account.verificationError(for: configuration)

                account.refresh()
                try await waitUntil { !account.isBusy && account.isSignedIn }

                if model == "gpt-5.5" {
                    #expect(account.isValidated(configuration: configuration) && priorError == nil)
                    #expect(account.verificationError(for: configuration) == nil)
                } else {
                    #expect(account.verificationError(for: configuration) as? CodexServiceError == .invalidModel)
                    #expect(account.errorMessage(for: configuration) == priorError?.localizedDescription)
                }
            }
        }
    }

    @Test(
        "canceling a repeated read-only refresh keeps its prior check error or signed-out status",
        arguments: [AccountStatusFailure.keychain, .none]
    )
    func cancellingRefreshRetainsPriorStatus(statusFailure: AccountStatusFailure) async throws {
        try await withAccountFixture(statusFailure: statusFailure) { fixture in
            let gate = AsyncTestGate()
            let calls = AsyncCallCounter()
            let account = CodexAccount(
                runtimeFactory: {
                    await calls.record()
                    if await calls.count == 2 { await gate.wait() }
                    return fixture.runtime()
                },
                coordinator: CodexRequestCoordinator()
            )

            account.refresh()
            try await waitUntil { !account.isBusy }
            let firstError = account.errorMessage
            if statusFailure == .keychain {
                #expect(firstError != nil && !accountIsSignedOut(account))
            } else {
                #expect(accountIsSignedOut(account))
            }

            account.refresh()
            try await gate.waitUntilWaiting()
            account.cancelCurrentOperation()
            await gate.release()
            try await waitUntil { !account.isBusy }

            #expect(!account.isSignedIn)
            if statusFailure == .keychain {
                #expect(account.errorMessage == firstError && !accountIsSignedOut(account))
            } else {
                #expect(accountIsSignedOut(account))
            }
        }
    }

    @Test("a cancelled refresh cannot revive a verification invalidated while checking")
    func configurationChangeDuringRefreshCannotRestoreVerification() async throws {
        try await withAccountFixture(initiallySignedIn: true, release: .current) { fixture in
            try await withManagedConfiguration { uuid, configuration in
                let gate = AsyncTestGate()
                let calls = AsyncCallCounter()
                let account = CodexAccount(
                    runtimeFactory: {
                        await calls.record()
                        if await calls.count == 2 { await gate.wait() }
                        return fixture.runtime()
                    },
                    coordinator: CodexRequestCoordinator()
                )

                account.validate(configuration: configuration)
                try await waitUntil { !account.isBusy && account.isValidated(configuration: configuration) }

                account.refresh()
                try await gate.waitUntilWaiting()
                account.configurationChanged(origin: uuid)
                account.cancelCurrentOperation()
                await gate.release()
                try await waitUntil { !account.isBusy }

                #expect(!account.isValidated(configuration: configuration))
                #expect(account.verificationError(for: configuration) == nil)
            }
        }
    }

    @Test("a confirmed login loss from manual validation is an account recovery error")
    func manualValidationLoginLossDoesNotBecomeConfigurationFailure() async throws {
        try await withAccountFixture(
            initiallySignedIn: true,
            loginValidationFailure: .execSignedOut,
            release: .current
        ) { fixture in
            try await withManagedConfiguration { _, configuration in
                let account = fixture.account()
                account.validate(configuration: configuration)
                try await waitUntil { !account.isBusy }

                #expect(accountIsSignedOut(account))
                #expect(account.errorMessage == CodexServiceError.loginRequired.localizedDescription)
                #expect(account.verificationError(for: configuration) == nil)
            }
        }
    }

    @Test("a later cancelled refresh preserves a keychain error over an old verification success")
    func cancelledRefreshKeepsLatestCheckErrorOverVerificationSuccess() async throws {
        try await withAccountFixture(initiallySignedIn: true, release: .current) { fixture in
            try await withManagedConfiguration { _, configuration in
                let gate = AsyncTestGate()
                let calls = AsyncCallCounter()
                let account = CodexAccount(
                    runtimeFactory: {
                        await calls.record()
                        switch await calls.count {
                        case 2: throw CodexServiceError.keychainUnavailable
                        case 3: await gate.wait()
                        default: return fixture.runtime()
                        }
                        return fixture.runtime()
                    },
                    coordinator: CodexRequestCoordinator()
                )

                account.validate(configuration: configuration)
                try await waitUntil { !account.isBusy && account.isValidated(configuration: configuration) }

                account.refresh()
                try await waitUntil { !account.isBusy }
                let keychainError = try #require(account.errorMessage)
                #expect(!account.isValidated(configuration: configuration))

                account.refresh()
                try await gate.waitUntilWaiting()
                account.cancelCurrentOperation()
                await gate.release()
                try await waitUntil { !account.isBusy }

                #expect(account.errorMessage == keychainError)
                #expect(!account.isValidated(configuration: configuration))
                #expect(!accountIsSignedOut(account))
            }
        }
    }
}
