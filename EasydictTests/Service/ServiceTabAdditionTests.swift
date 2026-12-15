//
//  ServiceTabAdditionTests.swift
//  EasydictTests
//
//  Created by tisfeng on 2026/12/8.
//  Copyright © 2026 izual. All rights reserved.
//

@testable import Easydict
import Foundation
import Testing

// MARK: - ServiceTabAdditionTests

@Suite("Service Tab Addition", .serialized)
@MainActor
struct ServiceTabAdditionTests {
    // MARK: Internal

    @Test("Adding non-CLI services enables them by default")
    func addingNonCLIServicesEnablesByDefault() async {
        let snapshot = StorageSnapshot.captureAndReset()
        defer { snapshot.restore() }

        let storage = LocalStorage.shared()
        let windowType = EZWindowType.fixed
        storage.setAllServiceTypes([ServiceType.youdao.rawValue], windowType: windowType)

        for serviceType in [ServiceType.bing, .niuTrans, .baidu] {
            let added = await storage.addServiceType(serviceType.rawValue, windowType: windowType)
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
    func readdingPreviouslyDisabledNonCLIServiceEnablesItAndKeepsEnabledQuery() async {
        let snapshot = StorageSnapshot.captureAndReset()
        defer { snapshot.restore() }

        let storage = LocalStorage.shared()
        let windowType = EZWindowType.fixed
        storage.setAllServiceTypes([ServiceType.youdao.rawValue], windowType: windowType)
        let priorConfig = QueryServiceConfiguration(
            uuid: "",
            type: .bing,
            enabled: false,
            enabledQuery: false,
            windowType: windowType
        )
        storage.setServiceInfo(priorConfig, windowType: windowType)

        let added = await storage.addServiceType(ServiceType.bing.rawValue, windowType: windowType)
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
    func addingCLIServiceKeepsDisabled() async {
        let snapshot = StorageSnapshot.captureAndReset()
        defer { snapshot.restore() }

        let storage = LocalStorage.shared()
        let windowType = EZWindowType.fixed
        storage.setAllServiceTypes([ServiceType.youdao.rawValue], windowType: windowType)

        for serviceType in [ServiceType.claudeCode, .gitHubCopilot, .antigravityCLI] {
            let added = await storage.addServiceType(serviceType.rawValue, windowType: windowType)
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

    @Test("ServiceTabViewModel suppresses serviceHasUpdated when adding disabled CLI service")
    func addDisabledServiceDoesNotPostUpdateNotification() async {
        let snapshot = StorageSnapshot.captureAndReset()
        defer { snapshot.restore() }

        let storage = LocalStorage.shared()
        let windowType = EZWindowType.fixed
        storage.setAllServiceTypes([ServiceType.youdao.rawValue], windowType: windowType)
        storage.setServiceEnabled(true, serviceTypeId: ServiceType.youdao.rawValue, windowType: windowType)

        let viewModel = ServiceTabViewModel(windowType: windowType)
        let claudeItem = makeServiceListItem(type: .claudeCode, requirement: .agentCLI, isStream: true)

        let recorder = NotificationRecorder()
        let observer = recorder.startObserving()
        defer { NotificationCenter.default.removeObserver(observer) }

        await viewModel.addServices([claudeItem])

        #expect(recorder.windowTypes.isEmpty)
        #expect(viewModel.serviceItems.contains { $0.id == ServiceType.claudeCode.rawValue && !$0.enabled })
    }

    @Test("ServiceTabViewModel posts serviceHasUpdated when adding default-enabled non-CLI service")
    func addEnabledServicePostsUpdateNotification() async {
        let snapshot = StorageSnapshot.captureAndReset()
        defer { snapshot.restore() }

        let storage = LocalStorage.shared()
        let windowType = EZWindowType.fixed
        storage.setAllServiceTypes([ServiceType.youdao.rawValue], windowType: windowType)
        storage.setServiceEnabled(true, serviceTypeId: ServiceType.youdao.rawValue, windowType: windowType)

        let viewModel = ServiceTabViewModel(windowType: windowType)
        let bingItem = makeServiceListItem(type: .bing, requirement: .none, isStream: false)

        let recorder = NotificationRecorder()
        let observer = recorder.startObserving()
        defer { NotificationCenter.default.removeObserver(observer) }

        await viewModel.addServices([bingItem])

        #expect(recorder.windowTypes == [windowType.rawValue])
        #expect(viewModel.serviceItems.contains { $0.id == ServiceType.bing.rawValue && $0.enabled })
    }

    @Test("ServiceTabViewModel suppresses serviceHasUpdated when removing or moving disabled services")
    func removeAndMoveDisabledServicesDoNotPostUpdateNotification() {
        let snapshot = StorageSnapshot.captureAndReset()
        defer { snapshot.restore() }

        let storage = LocalStorage.shared()
        let windowType = EZWindowType.fixed
        storage.setAllServiceTypes(
            [ServiceType.youdao.rawValue, ServiceType.bing.rawValue, ServiceType.deepL.rawValue],
            windowType: windowType
        )
        storage.setServiceEnabled(true, serviceTypeId: ServiceType.youdao.rawValue, windowType: windowType)
        storage.setServiceEnabled(false, serviceTypeId: ServiceType.bing.rawValue, windowType: windowType)
        storage.setServiceEnabled(true, serviceTypeId: ServiceType.deepL.rawValue, windowType: windowType)

        let viewModel = ServiceTabViewModel(windowType: windowType)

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

    @Test("ServiceTabViewModel dynamically filters visible window types")
    func visibleWindowTypesFollowsWindowPreferences() {
        #expect(
            ServiceTabViewModel.visibleWindowTypes(
                hideMainWindow: true,
                mouseWindowType: .fixed,
                shortcutWindowType: .fixed
            ) == [.fixed]
        )
        #expect(
            ServiceTabViewModel.visibleWindowTypes(
                hideMainWindow: false,
                mouseWindowType: .fixed,
                shortcutWindowType: .fixed
            ) == [.fixed, .main]
        )
        #expect(
            ServiceTabViewModel.visibleWindowTypes(
                hideMainWindow: true,
                mouseWindowType: .mini,
                shortcutWindowType: .fixed
            ) == [.fixed, .mini]
        )
        #expect(
            ServiceTabViewModel.visibleWindowTypes(
                hideMainWindow: false,
                mouseWindowType: .fixed,
                shortcutWindowType: .mini
            ) == [.fixed, .mini, .main]
        )
    }

    @Test("ServiceTabViewModel falls back to fixed window when active window becomes hidden")
    func fallsBackToFixedWhenActiveWindowBecomesHidden() {
        let snapshot = StorageSnapshot.captureAndReset()
        defer { snapshot.restore() }

        let viewModel = ServiceTabViewModel(windowType: .main)
        viewModel.selectItems([.service(ServiceType.youdao.rawValue)])

        viewModel.syncVisibleWindowTypes([.fixed])

        #expect(viewModel.windowType == .fixed)
        #expect(viewModel.selectedItems == [.windowConfiguration])
        #expect(viewModel.selectedService == nil)
    }

    @Test("SettingView clamps window size to 960x700 and visible screen bounds")
    func settingsWindowTargetFrameClampsToVisibleScreen() {
        let largeVisible = NSRect(x: 0, y: 25, width: 1920, height: 1055)
        let largeResult = SettingView.targetFrame(
            from: NSRect(x: 200, y: 100, width: 960, height: 848),
            visibleFrame: largeVisible
        )
        #expect(largeResult.size == CGSize(width: 960, height: 700))
        #expect(largeResult.maxY == 948)

        let compactVisible = NSRect(x: 0, y: 25, width: 1280, height: 740)
        let compactResult = SettingView.targetFrame(
            from: NSRect(x: 500, y: 10, width: 960, height: 700),
            visibleFrame: compactVisible
        )
        #expect(compactResult.size == CGSize(width: 960, height: 606))
        #expect(compactResult.minX >= 20)
        #expect(compactResult.maxX <= 1260)
        #expect(compactResult.minY >= 45)
        #expect(compactResult.maxY <= 745)

        let secondaryDisplay = NSRect(x: -1440, y: 0, width: 1440, height: 875)
        let secondaryResult = SettingView.targetFrame(
            from: NSRect(x: -1600, y: 900, width: 960, height: 700),
            visibleFrame: secondaryDisplay
        )
        #expect(secondaryResult.size == CGSize(width: 960, height: 700))
        #expect(secondaryResult.minX == -1420)
        #expect(secondaryResult.maxY <= 855)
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

    private struct StorageSnapshot {
        let entries: [String: Any]

        static func captureAndReset() -> StorageSnapshot {
            let defaults = UserDefaults.standard
            let allEntries = defaults.dictionaryRepresentation().filter { key, _ in
                key.hasPrefix("kAllServiceTypesKey") || key.hasPrefix("kServiceInfoStorageKey")
            }
            for key in allEntries.keys {
                defaults.removeObject(forKey: key)
            }
            LocalStorage.destroySharedInstance()
            return StorageSnapshot(entries: allEntries)
        }

        func restore() {
            let defaults = UserDefaults.standard
            for key in defaults.dictionaryRepresentation().keys
                where key.hasPrefix("kAllServiceTypesKey") || key.hasPrefix("kServiceInfoStorageKey") {
                defaults.removeObject(forKey: key)
            }
            for (key, value) in entries {
                defaults.set(value, forKey: key)
            }
            LocalStorage.destroySharedInstance()
            GlobalContext.shared.reloadLLMServicesSubscribers()
        }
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
