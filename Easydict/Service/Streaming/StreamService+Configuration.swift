//
//  StreamService+Configuation.swift
//  Easydict
//
//  Created by tisfeng on 2024/6/28.
//  Copyright © 2024 izual. All rights reserved.
//

import Defaults
import Foundation

extension StreamService {
    /// Resolve the selection without rewriting preferences while building the OCR menu.
    func resolvedModel(_ selected: String) -> String {
        let models = validModels
        return !selected.isEmpty && models.contains(selected) ? selected : models.first ?? ""
    }

    func setupSubscribers() {
        if let cli = self as? CLIService {
            cli.setupCLISubscribers()
            return
        }
        logInfo("setup subscribers: \(self), windowType: \(windowType.rawValue)")

        Defaults.publisher(nameKey, options: [])
            .removeDuplicates()
            .throttle(for: 0.1, scheduler: DispatchQueue.main, latest: true)
            .sink { [weak self] _ in
                guard let self else { return }
                if serviceType() == .customOpenAI {
                    LocalStorage.shared().refreshCustomOpenAINames()
                }
                notifyServiceConfigurationChanged()
            }
            .store(in: &cancellables)

        Defaults.publisher(modelKey, options: [])
            .removeDuplicates()
            .throttle(for: 0.1, scheduler: DispatchQueue.main, latest: true)
            .sink { [weak self] in
                self?.modelDidChanged($0.newValue)
            }
            .store(in: &cancellables)

        Defaults.publisher(supportedModelsKey, options: [])
            .removeDuplicates()
            .throttle(for: 0.1, scheduler: DispatchQueue.main, latest: true)
            .sink { [weak self] in
                self?.supportedModelsTextDidChanged($0.newValue)
            }
            .store(in: &cancellables)
    }

    func cancelSubscribers() {
        logInfo("cancel subscribers: \(self), windowType: \(windowType.rawValue)")
        cancellables.forEach { $0.cancel() }
        cancellables.removeAll()
    }

    func modelDidChanged(_ newModel: String) {
        if synchronizesModelWithSupportedModels {
            model = newModel

            // Handle some special cases
            if !validModels.contains(newModel) {
                if newModel.isEmpty {
                    supportedModels = ""
                } else {
                    if supportedModels.isEmpty {
                        supportedModels = newModel
                    } else {
                        supportedModels = "\(newModel), " + supportedModels
                    }
                }
            }
        }
        notifyServiceConfigurationChanged(autoQuery: true)
    }

    func supportedModelsTextDidChanged(_ newSupportedModels: String) {
        guard synchronizesModelWithSupportedModels else { return }

        supportedModels = newSupportedModels

        if validModels.isEmpty {
            model = ""
        } else if !validModels.contains(model) {
            model = validModels[0]
        }
    }

    func notifyServiceConfigurationChanged(autoQuery: Bool = false) {
        logInfo("service config changed: \(serviceType().rawValue), windowType: \(windowType.rawValue)")
        if !uuid.isEmpty {
            logInfo("service name: \(name()), id: \(serviceTypeWithUniqueIdentifier())")
        }

        NotificationCenter.default.postServiceUpdateNotification(
            serviceType: serviceTypeWithUniqueIdentifier(),
            windowType: windowType,
            autoQuery: autoQuery
        )
    }
}

extension QueryService {
    func stringDefaultsKey(_ key: ServiceConfigurationKey) -> Defaults.Key<String> {
        stringDefaultsKey(key, defaultValue: "")
    }

    func stringDefaultsKey(_ key: ServiceConfigurationKey, defaultValue: String) -> Defaults.Key<String> {
        serivceConfigurationKey(key, serviceType: serviceType(), id: uuid, defaultValue: defaultValue)
    }

    func boolDefaultsKey(_ key: ServiceConfigurationKey, defaultValue: Bool) -> Defaults.Key<Bool> {
        serivceConfigurationKey(key, serviceType: serviceType(), id: uuid, defaultValue: defaultValue)
    }

    func serviceDefaultsKey<T>(_ key: ServiceConfigurationKey, defaultValue: T) -> Defaults.Key<T> {
        serivceConfigurationKey(key, serviceType: serviceType(), id: uuid, defaultValue: defaultValue)
    }
}
