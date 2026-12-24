//
//  StreamService+Configuration.swift
//  Easydict
//
//  Created by tisfeng on 2024/6/28.
//  Copyright © 2024 izual. All rights reserved.
//

import Alamofire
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
                    ServiceStore.shared().refreshCustomOpenAINames()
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
        serviceConfigurationKey(key, serviceType: serviceType(), id: uuid, defaultValue: defaultValue)
    }

    func boolDefaultsKey(_ key: ServiceConfigurationKey, defaultValue: Bool) -> Defaults.Key<Bool> {
        serviceConfigurationKey(key, serviceType: serviceType(), id: uuid, defaultValue: defaultValue)
    }

    func serviceDefaultsKey<T>(_ key: ServiceConfigurationKey, defaultValue: T) -> Defaults.Key<T> {
        serviceConfigurationKey(key, serviceType: serviceType(), id: uuid, defaultValue: defaultValue)
    }
}

// MARK: - Model Configuration

extension StreamService {
    func validModels(from supportedModels: String) -> [String] {
        supportedModels.components(separatedBy: ",")
            .map { $0.trim() }.filter { !$0.isEmpty }
    }

    func supportedModels(from validModels: [String]) -> String {
        validModels.joined(separator: ", ")
    }

    func fetchRemoteModelData(url: URL, headers: HTTPHeaders = []) async throws -> Data {
        let response = await AF.request(
            url,
            method: .get,
            headers: headers,
            requestModifier: { $0.timeoutInterval = AppConstants.networkTimeoutInterval }
        )
        .serializingData(automaticallyCancelling: true)
        .response

        if let statusCode = response.response?.statusCode,
           !(200 ... 299).contains(statusCode) {
            throw remoteModelError(statusCode: statusCode, data: response.data)
        }
        return try response.result.get()
    }

    // MARK: Private

    private func remoteModelError(statusCode: Int, data: Data?) -> QueryError {
        let message = data.flatMap(remoteModelErrorMessage)?.trim()
        if let message, !message.isEmpty {
            return QueryError(type: .api, message: message)
        }
        return QueryError(type: .api, message: "HTTP \(statusCode)")
    }

    private func remoteModelErrorMessage(from data: Data) -> String? {
        if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            if let error = json["error"] as? String {
                return error
            }
            if let error = json["error"] as? [String: Any],
               let message = error["message"] as? String {
                return message
            }
            if let message = json["message"] as? String {
                return message
            }
        }

        guard let text = String(data: data, encoding: .utf8)?.trim(), !text.isEmpty else {
            return nil
        }
        return String(text.prefix(300))
    }
}
