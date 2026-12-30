//
//  ServiceTabAdditionTests.swift
//  EasydictTests
//
//  Created by tisfeng on 2026/12/8.
//  Copyright © 2026 izual. All rights reserved.
//

import Defaults
@testable import Easydict
import Foundation
import Testing

// MARK: - ServiceTabAdditionTests

@Suite("Service Tab Addition", .serialized)
@MainActor
struct ServiceTabAdditionTests {
    // MARK: Internal

    @Test("Number unnamed OpenAI instances across windows and preserve surviving numbers")
    func customOpenAINames() throws {
        let env = try IsolatedServiceEnvironment()
        let uuid = UUID().uuidString
        let manual = serviceConfigurationKey(.name, serviceType: .customOpenAI, id: uuid, defaultValue: "")
        defer {
            Defaults.reset(manual)
            env.cleanup()
        }

        let storage = env.storage
        let base = I18nHelper.localizedString("service.custom_openai.name")
        let first = "CustomOpenAI#\(UUID().uuidString)"
        let second = "CustomOpenAI#\(UUID().uuidString)"
        let third = "CustomOpenAI#\(UUID().uuidString)"
        let named = "CustomOpenAI#\(uuid)"
        Defaults[manual] = "\(base) 3"
        storage.setAllServiceTypes([first, second, named], windowType: .fixed)
        let factory = QueryServiceFactory.shared
        #expect(factory.metadata(withTypeId: first)?.title == base)
        #expect(factory.metadata(withTypeId: second)?.title == "\(base) 2")
        let reused = storage.addServiceType(second, windowType: .main)
        #expect(reused)
        storage.setAllServiceTypes([second, named], windowType: .fixed)
        let added = storage.addServiceType(third, windowType: .fixed)
        #expect(added)
        #expect(factory.service(withTypeId: second)?.name() == "\(base) 2")
        #expect(factory.service(withTypeId: named)?.name() == "\(base) 3")
        #expect(factory.metadata(withTypeId: third)?.title == "\(base) 4")
    }

    @Test("A manual OpenAI name takes priority across windows without renumbering unrelated services")
    func manualOpenAINameCollision() throws {
        let env = try IsolatedServiceEnvironment()
        let uuid = UUID().uuidString
        let manual = serviceConfigurationKey(.name, serviceType: .customOpenAI, id: uuid, defaultValue: "")
        defer {
            Defaults.reset(manual)
            env.cleanup()
        }

        let storage = env.storage
        let base = I18nHelper.localizedString("service.custom_openai.name")
        let first = "CustomOpenAI#\(uuid)"
        let second = "CustomOpenAI#\(UUID().uuidString)"
        let third = "CustomOpenAI#\(UUID().uuidString)"
        storage.setAllServiceTypes([first, second, third], windowType: .fixed)
        let main = env.makeViewModel(windowType: .main)
        let create = try #require(main.availableServiceItems.first { $0.createsNewInstance })
        let reuse = try #require(main.availableServiceItems.first { $0.id == first })
        #expect(!reuse.createsNewInstance)
        #expect(create.name != reuse.name)
        storage.setAllServiceTypes([second], windowType: .main)

        Defaults[manual] = "\(base) 2"
        storage.refreshCustomOpenAINames()
        let fixed = env.makeViewModel(windowType: .fixed)
        #expect(fixed.serviceItems.map(\.name) == ["\(base) 2", "\(base) 4", "\(base) 3"])
        main.refreshServiceNames()
        #expect(main.serviceItems.first?.name == "\(base) 4")

        Defaults.reset(manual)
        storage.refreshCustomOpenAINames()
        fixed.refreshServiceNames()
        #expect(fixed.serviceItems.map(\.name) == [base, "\(base) 4", "\(base) 3"])
    }

    @Test("Adding non-CLI services enables them by default")
    func addingNonCLIServicesEnablesByDefault() throws {
        let env = try IsolatedServiceEnvironment()
        defer { env.cleanup() }

        let storage = env.storage
        let windowType = QueryWindowType.fixed
        storage.setAllServiceTypes([ServiceType.youdao.rawValue], windowType: windowType)

        for serviceType in [ServiceType.bing, .niuTrans, .baidu] {
            let added = storage.addServiceType(serviceType.rawValue, windowType: windowType)
            #expect(added)

            let info = storage.serviceInfo(
                withType: serviceType,
                serviceId: "",
                windowType: windowType
            )
            #expect(info?.enabled == true)
            #expect(info?.enabledQuery == true)
        }
    }

    @Test("Re-adding a previously disabled non-CLI service enables it while keeping enabledQuery")
    func readdingPreviouslyDisabledNonCLIServiceEnablesItAndKeepsEnabledQuery() throws {
        let env = try IsolatedServiceEnvironment()
        defer { env.cleanup() }

        let storage = env.storage
        let windowType = QueryWindowType.fixed
        storage.setAllServiceTypes([ServiceType.youdao.rawValue], windowType: windowType)
        let priorConfig = QueryServiceConfiguration(
            uuid: "",
            type: .bing,
            enabled: false,
            enabledQuery: false,
            windowType: windowType
        )
        storage.setServiceInfo(priorConfig, windowType: windowType)

        let added = storage.addServiceType(ServiceType.bing.rawValue, windowType: windowType)
        #expect(added)

        let updatedInfo = storage.serviceInfo(
            withType: .bing,
            serviceId: "",
            windowType: windowType
        )
        #expect(updatedInfo?.enabled == true)
        #expect(updatedInfo?.enabledQuery == false)
    }

    @Test("Adding CLI services keeps them disabled by default")
    func addingCLIServiceKeepsDisabled() throws {
        let env = try IsolatedServiceEnvironment()
        defer { env.cleanup() }

        let storage = env.storage
        let windowType = QueryWindowType.fixed
        storage.setAllServiceTypes([ServiceType.youdao.rawValue], windowType: windowType)

        for serviceType in [ServiceType.claudeCode, .gitHubCopilot, .antigravityCLI] {
            let added = storage.addServiceType(serviceType.rawValue, windowType: windowType)
            #expect(added)

            let info = storage.serviceInfo(
                withType: serviceType,
                serviceId: "",
                windowType: windowType
            )
            #expect(info?.enabled == false)
            #expect(info?.enabledQuery == true)
        }
    }

    @Test("HTTP CLI subscriptions follow window membership and active grants without duplication")
    func httpCLISubscriptions() throws {
        let env = try IsolatedServiceEnvironment()
        defer { env.cleanup() }

        let subscriptions = env.subscriptions
        subscriptions.reload()
        let types: Set<ServiceType> = [.codexCLI, .claudeCode, .gitHubCopilot, .antigravityCLI]
        subscriptions.httpCLIServiceTypes = types
        #expect(Set(subscriptions.httpOnlyServices.keys) == types)
        let codex = try #require(subscriptions.httpOnlyServices[.codexCLI])
        let claude = try #require(subscriptions.httpOnlyServices[.claudeCode])

        // Even a disabled window entry takes over the model subscription.
        let storage = env.storage
        #expect(storage.addServiceType(ServiceType.codexCLI.rawValue, windowType: .mini))
        subscriptions.reload()
        #expect(subscriptions.httpOnlyServices[.codexCLI] == nil)
        #expect(codex.cancellables.isEmpty)
        #expect(subscriptions.httpOnlyServices[.claudeCode] === claude)

        storage.setAllServiceTypes([], windowType: .mini)
        subscriptions.reload()
        let replacement = try #require(subscriptions.httpOnlyServices[.codexCLI])
        #expect(replacement !== codex)
        subscriptions.httpCLIServiceTypes = []
        #expect(subscriptions.httpOnlyServices.isEmpty)
        #expect(replacement.cancellables.isEmpty)
    }

    @Test("ServiceTabViewModel suppresses serviceHasUpdated when adding disabled CLI service")
    func addDisabledServiceDoesNotPostUpdateNotification() throws {
        let env = try IsolatedServiceEnvironment()
        defer { env.cleanup() }

        let storage = env.storage
        let windowType = QueryWindowType.fixed
        storage.setAllServiceTypes([ServiceType.youdao.rawValue], windowType: windowType)
        storage.setServiceEnabled(true, serviceTypeId: ServiceType.youdao.rawValue, windowType: windowType)

        let viewModel = env.makeViewModel(windowType: windowType)
        let claudeItem = makeServiceListItem(type: .claudeCode, requirement: .agentCLI, isStream: true)

        let recorder = NotificationRecorder()
        let observer = recorder.startObserving()
        defer { NotificationCenter.default.removeObserver(observer) }

        viewModel.addServices([claudeItem])

        #expect(recorder.windowTypes.isEmpty)
        #expect(viewModel.serviceItems.contains { $0.id == ServiceType.claudeCode.rawValue && !$0.enabled })
    }

    @Test("ServiceTabViewModel posts serviceHasUpdated when adding default-enabled non-CLI service")
    func addEnabledServicePostsUpdateNotification() throws {
        let env = try IsolatedServiceEnvironment()
        defer { env.cleanup() }

        let storage = env.storage
        let windowType = QueryWindowType.fixed
        storage.setAllServiceTypes([ServiceType.youdao.rawValue], windowType: windowType)
        storage.setServiceEnabled(true, serviceTypeId: ServiceType.youdao.rawValue, windowType: windowType)

        let viewModel = env.makeViewModel(windowType: windowType)
        let bingItem = makeServiceListItem(type: .bing, requirement: .none, isStream: false)

        let recorder = NotificationRecorder()
        let observer = recorder.startObserving()
        defer { NotificationCenter.default.removeObserver(observer) }

        viewModel.addServices([bingItem])

        #expect(recorder.windowTypes == [windowType.rawValue])
        #expect(viewModel.serviceItems.contains { $0.id == ServiceType.bing.rawValue && $0.enabled })
    }

    @Test("ServiceTabViewModel suppresses serviceHasUpdated when removing or moving disabled services")
    func removeAndMoveDisabledServicesDoNotPostUpdateNotification() throws {
        let env = try IsolatedServiceEnvironment()
        defer { env.cleanup() }

        let storage = env.storage
        let windowType = QueryWindowType.fixed
        storage.setAllServiceTypes(
            [ServiceType.youdao.rawValue, ServiceType.bing.rawValue, ServiceType.deepL.rawValue],
            windowType: windowType
        )
        storage.setServiceEnabled(true, serviceTypeId: ServiceType.youdao.rawValue, windowType: windowType)
        storage.setServiceEnabled(false, serviceTypeId: ServiceType.bing.rawValue, windowType: windowType)
        storage.setServiceEnabled(true, serviceTypeId: ServiceType.deepL.rawValue, windowType: windowType)

        let viewModel = env.makeViewModel(windowType: windowType)

        let recorder = NotificationRecorder()
        let observer = recorder.startObserving()
        defer { NotificationCenter.default.removeObserver(observer) }

        // Move disabled Bing from index 1 to index 0; enabled order [youdao, deepL] stays unchanged.
        viewModel.moveServices(fromOffsets: IndexSet(integer: 1), toOffset: 0)
        #expect(recorder.windowTypes.isEmpty)

        // Remove disabled Bing; enabled order [youdao, deepL] stays unchanged.
        viewModel.selectItems([.service(ServiceType.bing.rawValue)])
        viewModel.removeSelectedServices()
        #expect(recorder.windowTypes.isEmpty)
        #expect(viewModel.serviceItems.map(\.id) == [ServiceType.youdao.rawValue, ServiceType.deepL.rawValue])
    }

    @Test("Unavailable plugin service stays visible as placeholder and survives reordering")
    func unavailablePluginPlaceholderSurvivesReordering() throws {
        let env = try IsolatedServiceEnvironment()
        defer { env.cleanup() }

        let storage = env.storage
        let windowType = QueryWindowType.fixed
        let missingPluginID = "plugin.com.example.missing-translator"
        storage.setAllServiceTypes(
            [ServiceType.youdao.rawValue, missingPluginID, ServiceType.deepL.rawValue],
            windowType: windowType
        )

        let viewModel = env.makeViewModel(windowType: windowType)
        #expect(viewModel.serviceItems.map(\.id) == [
            ServiceType.youdao.rawValue,
            missingPluginID,
            ServiceType.deepL.rawValue,
        ])
        let placeholder = viewModel.serviceItems[1]
        #expect(placeholder.isPlugin)
        #expect(placeholder.isPluginUnavailable)
        #expect(placeholder.name == "com.example.missing-translator")

        // Moving DeepL above Youdao must preserve the unavailable plugin in persisted order.
        viewModel.moveServices(fromOffsets: IndexSet(integer: 2), toOffset: 0)
        #expect(storage.allServiceTypes(windowType) == [
            ServiceType.deepL.rawValue,
            ServiceType.youdao.rawValue,
            missingPluginID,
        ])

        // Selecting the unavailable plugin exposes selectedUnavailablePluginItem instead of nil fallback.
        viewModel.selectItems([.service(missingPluginID)])
        #expect(viewModel.selectedService == nil)
        #expect(viewModel.selectedUnavailablePluginItem?.id == missingPluginID)
    }

    // MARK: Private

    private final class NotificationRecorder: @unchecked Sendable {
        // MARK: Internal

        var windowTypes: [Int?] {
            lock.withLock { recordedWindowTypes }
        }

        func startObserving() -> NSObjectProtocol {
            NotificationCenter.default.addObserver(
                forName: .serviceHasUpdated,
                object: nil,
                queue: nil
            ) { [self] notification in
                let windowType = notification.userInfo?[UserInfoKey.windowType] as? Int
                lock.withLock {
                    recordedWindowTypes.append(windowType)
                }
            }
        }

        // MARK: Private

        private let lock = NSLock()
        private var recordedWindowTypes: [Int?] = []
    }

    private struct IsolatedServiceEnvironment {
        // MARK: Lifecycle

        @MainActor
        init() throws {
            let suiteName = "com.izual.Easydict.tests.ServiceTabAddition.\(UUID().uuidString)"
            let defaults = try #require(UserDefaults(suiteName: suiteName))
            defaults.removePersistentDomain(forName: suiteName)
            self.suiteName = suiteName
            self.defaults = defaults
            self.savedCustomOpenAINameNumbers = Defaults[.customOpenAINameNumbers]
            self.storage = ServiceStore(userDefaults: defaults)
            self.subscriptions = StreamSubscriptions(serviceStore: storage)
        }

        // MARK: Internal

        let storage: ServiceStore
        let subscriptions: StreamSubscriptions

        @MainActor
        func makeViewModel(windowType: QueryWindowType) -> ServiceTabViewModel {
            ServiceTabViewModel(
                windowType: windowType,
                serviceStore: storage,
                streamSubscriptions: subscriptions
            )
        }

        @MainActor
        func cleanup() {
            subscriptions.httpCLIServiceTypes = []
            defaults.removePersistentDomain(forName: suiteName)
            Defaults[.customOpenAINameNumbers] = savedCustomOpenAINameNumbers
        }

        // MARK: Private

        private let suiteName: String
        private let defaults: UserDefaults
        private let savedCustomOpenAINameNumbers: [String: Int]
    }

    private func makeServiceListItem(
        type: ServiceType,
        requirement: ServiceAPIKeyRequirement,
        isStream: Bool
    )
        -> ServiceListItem {
        ServiceListItem(
            id: type.rawValue,
            type: type,
            name: type.rawValue,
            enabled: false,
            requirement: requirement,
            isStream: isStream,
            createsNewInstance: false
        )
    }
}
