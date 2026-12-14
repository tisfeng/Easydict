//
//  OllamaService.swift
//  Easydict
//
//  Created by tisfeng on 2024/7/5.
//  Copyright © 2024 izual. All rights reserved.
//

import Alamofire
import Defaults
import Foundation

// MARK: - OllamaService

@objc(EZOllamaService)
class OllamaService: BaseOpenAIService {
    // MARK: Lifecycle

    required init() {
        super.init()

        self.localModelsTask = Task { [weak self] in
            await self?.refreshLocalModels()
        }
    }

    // MARK: Public

    public override func name() -> String {
        NSLocalizedString("ollama_translate", comment: "")
    }

    public override func serviceType() -> ServiceType {
        .ollama
    }

    // MARK: Internal

    override var defaultEndpoint: String {
        "http://localhost:11434/v1/chat/completions"
    }

    override var defaultModels: [String] {
        localModelsState().models
    }

    override var model: String {
        get {
            let savedModel = Defaults[modelKey]
            let (_, hasLoaded) = localModelsState()
            let currentValidModels = validModels
            if !hasLoaded, currentValidModels.allSatisfy(\.isEmpty), !savedModel.isEmpty {
                return savedModel
            }
            return super.model
        }
        set {
            super.model = newValue
        }
    }

    override var observeKeys: [Defaults.Key<String>] {
        [supportedModelsKey]
    }

    override func apiKeyRequirement() -> ServiceAPIKeyRequirement {
        .none
    }

    override func configurationListItems() -> Any {
        StreamConfigurationView(
            service: self,
            showAPIKeySection: false
        )
    }

    override func fetchRemoteModelIDs() async throws -> [String] {
        let models = try await localModels()
        return normalizedRemoteModelIDs(models.models.map(\.name))
    }

    func ensureLocalModelsLoaded() async {
        await localModelsTask?.value
    }

    // MARK: Private

    private let localModelsLock = NSLock()
    private var _ollamaModels = [""]
    private var _hasLoadedLocalModels = false
    private var localModelsTask: Task<(), Never>?

    private func localModelsState() -> (models: [String], hasLoaded: Bool) {
        localModelsLock.withLock {
            (_ollamaModels, _hasLoadedLocalModels)
        }
    }

    private func updateLocalModels(_ models: [String]) {
        localModelsLock.withLock {
            _ollamaModels = models
            _hasLoadedLocalModels = true
        }
    }

    private func refreshLocalModels() async {
        do {
            let models = try await localModels()
            let modelNames = models.models.map(\.name)
            updateLocalModels(modelNames)
            logInfo("ollama models: \(modelNames)")
        } catch {
            logError("Fetch Ollama models failed: \(error.localizedDescription)")
        }
    }

    /// Get Ollama modles https://github.com/ollama/ollama/blob/main/docs/api.md#list-local-models
    private func localModels() async throws -> OllamaModels {
        // endpoint is http://localhost:11434/v1/chat/completions, we need url http://localhost:11434/api/tags
        let endpointURL = URL(string: endpoint)
        guard let endpointURL, let trueBaseURL = endpointURL.rootURL else {
            throw QueryError(
                type: .parameter, message: "`\(serviceType().rawValue)` endpoint is invalid"
            )
        }

        let modelsURL = trueBaseURL.appendingPathComponent("api/tags")
        let dataTask = AF.request(modelsURL).serializingDecodable(OllamaModels.self)
        return try await dataTask.value
    }
}
