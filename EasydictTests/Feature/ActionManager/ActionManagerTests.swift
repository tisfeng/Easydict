//
//  ActionManagerTests.swift
//  EasydictTests
//
//  Created by tangcent on 2026/12/13.
//

import AppKit
import Defaults
@testable import Easydict
import Foundation
import Testing

@Suite("Translate and Replace Guard", .tags(.unit), .serialized)
struct ActionManagerTests {
    // MARK: Internal

    @Test("Rejects selections that Bing would truncate before replacing")
    func bingTruncationGuard() {
        let actionManager = ActionManager.shared
        let bing = BingService()

        let exactLimit = String(repeating: "a", count: 1000)
        #expect(!bing.truncatesTranslationInput(exactLimit, from: .english))
        #expect(actionManager.canPerformTranslationReplacement(for: exactLimit, from: .english, using: bing))

        let trailingSentence = " This final sentence must never be lost."
        let oversized = String(repeating: "a", count: 1000) + trailingSentence
        #expect(oversized.count > 1000)
        #expect(bing.truncatesTranslationInput(oversized, from: .english))
        #expect(!actionManager.canPerformTranslationReplacement(for: oversized, from: .english, using: bing))
    }

    @Test("Rejects selections exceeding Google, Baidu, Ali, and NiuTrans limits")
    func otherProviderTruncationGuards() {
        let actionManager = ActionManager.shared
        let google = GoogleService()
        let baidu = BaiduService()
        let ali = AliService()
        let niuTrans = NiuTransService()

        let chineseAtLimit = String(repeating: "测", count: 1800)
        let chineseOverLimit = chineseAtLimit + "末句不能丢。"
        #expect(actionManager.canPerformTranslationReplacement(
            for: chineseAtLimit,
            from: .simplifiedChinese,
            using: google
        ))
        #expect(!actionManager.canPerformTranslationReplacement(
            for: chineseOverLimit,
            from: .simplifiedChinese,
            using: google
        ))

        let paddedEnglishAtLimit = "  " + String(repeating: "b", count: 5000) + "\n"
        let englishOverLimit = String(repeating: "b", count: 5000) + " End."
        #expect(actionManager.canPerformTranslationReplacement(
            for: paddedEnglishAtLimit,
            from: .english,
            using: google
        ))
        #expect(!actionManager.canPerformTranslationReplacement(for: englishOverLimit, from: .english, using: google))

        #expect(actionManager.canPerformTranslationReplacement(for: paddedEnglishAtLimit, from: .english, using: baidu))
        #expect(!actionManager.canPerformTranslationReplacement(for: englishOverLimit, from: .english, using: baidu))

        let exact5000 = String(repeating: "c", count: 5000)
        #expect(actionManager.canPerformTranslationReplacement(for: exact5000, from: .english, using: ali))
        #expect(!actionManager.canPerformTranslationReplacement(for: englishOverLimit, from: .english, using: ali))

        #expect(actionManager.canPerformTranslationReplacement(for: exact5000, from: .english, using: niuTrans))
        #expect(!actionManager.canPerformTranslationReplacement(for: englishOverLimit, from: .english, using: niuTrans))
    }

    @Test("Allows non-truncating translation services and rejects AI tool services")
    func serviceEligibilityGuard() {
        let actionManager = ActionManager.shared
        let longText = String(repeating: "d", count: 6000)

        #expect(actionManager.canPerformTranslationReplacement(
            for: longText,
            from: .english,
            using: DeepLService()
        ))
        #expect(!actionManager.canPerformTranslationReplacement(
            for: "hello",
            from: .english,
            using: PolishingService()
        ))
    }

    @Test("Filters think tags split across multiple stream chunks")
    func filtersSplitThinkTags() async throws {
        let splitThink = makeStream(["<thi", "nk>rea", "soning</th", "ink>trans", "lation"])
        #expect(try await collect(ActionManager.filteringThinkTagContent(from: splitThink)) == "translation")

        let spacedThink = makeStream(["\n<think>plan", "</think>\n\n", "  done"])
        #expect(try await collect(ActionManager.filteringThinkTagContent(from: spacedThink)) == "done")

        let unclosedThink = makeStream(["<think>", "only reasoning"])
        #expect(try await collect(ActionManager.filteringThinkTagContent(from: unclosedThink)).isEmpty)

        let normalTag = makeStream(["<a", " href=\"x\">ok</a>"])
        #expect(try await collect(ActionManager.filteringThinkTagContent(from: normalTag)) == "<a href=\"x\">ok</a>")

        let truncatedPrefix = makeStream(["<th"])
        #expect(try await collect(ActionManager.filteringThinkTagContent(from: truncatedPrefix)) == "<th")
    }

    @Test("Reads think-tag preference from the selected custom service instance")
    func readsInstanceThinkTagPreference() throws {
        let domainName = try #require(Bundle.main.bundleIdentifier)
        let baseService = try #require(
            QueryServiceFactory.shared.service(withTypeId: ServiceType.customOpenAI.rawValue) as? StreamService
        )
        let instanceID = "\(ServiceType.customOpenAI.rawValue)#\(UUID().uuidString)"
        let instanceService = try #require(
            QueryServiceFactory.shared.service(withTypeId: instanceID) as? StreamService
        )

        let restoreBaseThinkTag = captureAndRestore(baseService.thinkTagKey, in: domainName)
        defer {
            restoreBaseThinkTag()
            Defaults.reset(instanceService.thinkTagKey)
        }

        Defaults[baseService.thinkTagKey] = true
        Defaults[instanceService.thinkTagKey] = false
        #expect(ActionManager.shouldHideThinkTagContent(for: baseService))
        #expect(!ActionManager.shouldHideThinkTagContent(for: instanceService))

        Defaults[baseService.thinkTagKey] = false
        Defaults[instanceService.thinkTagKey] = true
        #expect(!ActionManager.shouldHideThinkTagContent(for: baseService))
        #expect(ActionManager.shouldHideThinkTagContent(for: instanceService))
    }

    @Test("Preserves saved Ollama model while automatic model discovery is pending")
    func preservesOllamaSavedModelBeforeDiscovery() async throws {
        let domainName = try #require(Bundle.main.bundleIdentifier)
        let instanceID = "\(ServiceType.ollama.rawValue)#\(UUID().uuidString)"
        let ollama = try #require(
            QueryServiceFactory.shared.service(withTypeId: instanceID) as? OllamaService
        )

        let isolatedKeys = [
            ollama.modelKey.name,
            ollama.supportedModelsKey.name,
            ollama.validModelsKey.name,
            ollama.endpointKey.name,
        ]
        let defaultOllamaKeys = [
            serviceConfigurationKey(.model, serviceType: .ollama, id: "", defaultValue: "").name,
            serviceConfigurationKey(.supportedModels, serviceType: .ollama, id: "", defaultValue: "").name,
            serviceConfigurationKey(.validModels, serviceType: .ollama, id: "", defaultValue: [String]()).name,
            serviceConfigurationKey(.endpoint, serviceType: .ollama, id: "", defaultValue: "").name,
        ]
        let defaultSnapshots = Dictionary(
            uniqueKeysWithValues: defaultOllamaKeys.map { ($0, persistedValue(for: $0, in: domainName)) }
        )

        let resetIsolatedKeys = {
            Defaults.reset(ollama.modelKey)
            Defaults.reset(ollama.supportedModelsKey)
            Defaults.reset(ollama.validModelsKey)
            Defaults.reset(ollama.endpointKey)
        }
        defer {
            resetIsolatedKeys()
        }

        await ollama.ensureLocalModelsLoaded()

        Defaults.reset(ollama.supportedModelsKey)
        Defaults.reset(ollama.validModelsKey)
        Defaults[ollama.endpointKey] = "://invalid"
        Defaults[ollama.modelKey] = "qwen2.5:7b"

        let freshOllama = try #require(
            QueryServiceFactory.shared.service(withTypeId: instanceID) as? OllamaService
        )
        #expect(freshOllama.model == "qwen2.5:7b")
        #expect(Defaults[freshOllama.modelKey] == "qwen2.5:7b")
        #expect(Defaults[freshOllama.supportedModelsKey].isEmpty)

        await freshOllama.ensureLocalModelsLoaded()
        resetIsolatedKeys()

        // Allow any throttled preference observers (0.1s window) to drain before checking persistence.
        try await Task.sleep(for: .milliseconds(150))
        await MainActor.run {}

        for key in isolatedKeys {
            #expect(persistedValue(for: key, in: domainName) == nil)
        }
        for (key, originalValue) in defaultSnapshots {
            let currentValue = persistedValue(for: key, in: domainName)
            #expect((currentValue == nil) == (originalValue == nil))
            if let originalString = originalValue as? String {
                #expect(currentValue as? String == originalString)
            } else if let originalArray = originalValue as? [String] {
                #expect(currentValue as? [String] == originalArray)
            }
        }
    }

    @Test("Tears down AppleTranslation hosting views across repeated replacements")
    @MainActor
    func tearsDownAppleTranslationHostingView() {
        guard #available(macOS 15.0, *) else { return }

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 200, height: 200),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        let initialSubviewCount = window.contentView?.subviews.count ?? 0

        for _ in 0 ..< 3 {
            let translation = AppleTranslation(attachedWindow: window)
            #expect((window.contentView?.subviews.count ?? 0) == initialSubviewCount + 1)
            translation.teardown()
            #expect((window.contentView?.subviews.count ?? 0) == initialSubviewCount)
        }
    }

    @Test("Converts Simplified Chinese output to Traditional Chinese for providers requiring auto-conversion")
    func convertsTraditionalChineseForAutoConvertProviders() {
        let ali = AliService()

        let traditionalResult = QueryResult()
        traditionalResult.from = .english
        traditionalResult.to = .traditionalChinese
        #expect(ali.autoConvertTraditionalChinese(for: traditionalResult))
        traditionalResult.translatedResults = ["翻译替换功能"]
        let converted = ActionManager.replacementText(
            from: traditionalResult,
            service: ali,
            targetLanguage: .traditionalChinese
        )
        #expect(converted == "翻譯替換功能")

        let chineseResult = QueryResult()
        chineseResult.from = .simplifiedChinese
        chineseResult.to = .traditionalChinese
        chineseResult.translatedResults = ["翻译替换功能"]
        #expect(!ali.autoConvertTraditionalChinese(for: chineseResult))
        let unchangedForChinesePair = ActionManager.replacementText(
            from: chineseResult,
            service: ali,
            targetLanguage: .traditionalChinese
        )
        #expect(unchangedForChinesePair == "翻译替换功能")

        let simplifiedResult = QueryResult()
        simplifiedResult.from = .english
        simplifiedResult.to = .simplifiedChinese
        simplifiedResult.translatedResults = ["翻译替换功能"]
        let unchangedForSimplified = ActionManager.replacementText(
            from: simplifiedResult,
            service: ali,
            targetLanguage: .simplifiedChinese
        )
        #expect(unchangedForSimplified == "翻译替换功能")

        let google = GoogleService()
        let nonAutoConvertResult = QueryResult()
        nonAutoConvertResult.from = .english
        nonAutoConvertResult.to = .traditionalChinese
        #expect(!google.autoConvertTraditionalChinese(for: nonAutoConvertResult))
        nonAutoConvertResult.translatedResults = ["翻译替换功能"]
        let unchangedForGoogle = ActionManager.replacementText(
            from: nonAutoConvertResult,
            service: google,
            targetLanguage: .traditionalChinese
        )
        #expect(unchangedForGoogle == "翻译替换功能")
    }

    @Test("Detected query model initializes Youdao foreign language and aligns saved non-Auto source")
    @MainActor
    func youdaoQueryModelInitialization() async throws {
        let youdao = YoudaoService()
        // Drain queued initial Defaults observer callbacks before configuring per-model languages.
        await MainActor.run {}
        youdao.queryModel.userSourceLanguage = .auto
        youdao.queryModel.userTargetLanguage = .simplifiedChinese
        #expect(youdao.queryModel.detectedLanguage == .auto)
        #expect(
            youdao.dictionaryLanguage(
                from: youdao.queryModel.queryFromLanguage,
                to: youdao.queryModel.queryTargetLanguage
            ) == nil
        )

        let queryModel = try await LanguageDetector().detectText("Good morning, world.")
        await MainActor.run {}
        queryModel.userSourceLanguage = .auto
        queryModel.userTargetLanguage = .simplifiedChinese
        youdao.queryModel = queryModel
        #expect(queryModel.userSourceLanguage == .auto)
        #expect(queryModel.detectedLanguage == .english)
        #expect(
            youdao.dictionaryLanguage(
                from: youdao.queryModel.queryFromLanguage,
                to: youdao.queryModel.queryTargetLanguage
            ) == "en"
        )

        let savedSourceQueryModel = try await LanguageDetector().detectText("Good morning, world.")
        await MainActor.run {}
        savedSourceQueryModel.userSourceLanguage = .german
        savedSourceQueryModel.userTargetLanguage = .simplifiedChinese
        #expect(savedSourceQueryModel.queryFromLanguage == .german)
        #expect(savedSourceQueryModel.queryTargetLanguage == .simplifiedChinese)
        #expect(
            youdao.dictionaryLanguage(
                from: savedSourceQueryModel.queryFromLanguage,
                to: savedSourceQueryModel.queryTargetLanguage
            ) == nil
        )

        let request = TranslationRequest(
            text: "Good morning, world.",
            sourceLanguage: savedSourceQueryModel.detectedLanguage.code,
            targetLanguage: savedSourceQueryModel.queryTargetLanguage.code,
            serviceType: ServiceType.youdao.rawValue,
            queryType: .translation
        )
        ActionManager.alignQueryModel(savedSourceQueryModel, with: request)
        youdao.queryModel = savedSourceQueryModel
        #expect(savedSourceQueryModel.queryFromLanguage == .english)
        #expect(savedSourceQueryModel.queryTargetLanguage == .simplifiedChinese)
        #expect(
            youdao.dictionaryLanguage(
                from: youdao.queryModel.queryFromLanguage,
                to: youdao.queryModel.queryTargetLanguage
            ) == "en"
        )
    }

    // MARK: Private

    private func persistedValue(for keyName: String, in domainName: String) -> Any? {
        UserDefaults.standard.persistentDomain(forName: domainName)?[keyName]
    }

    private func captureAndRestore<Value: Defaults.Serializable>(
        _ key: Defaults.Key<Value>,
        in domainName: String
    )
        -> () -> () {
        let hadPersistedValue = persistedValue(for: key.name, in: domainName) != nil
        let originalValue = Defaults[key]
        return {
            if hadPersistedValue {
                Defaults[key] = originalValue
            } else {
                Defaults.reset(key)
            }
        }
    }

    private func makeStream(_ chunks: [String]) -> AsyncThrowingStream<String, Error> {
        AsyncThrowingStream { continuation in
            for chunk in chunks {
                continuation.yield(chunk)
            }
            continuation.finish()
        }
    }

    private func collect(_ stream: AsyncThrowingStream<String, Error>) async throws -> String {
        var output = ""
        for try await chunk in stream {
            output += chunk
        }
        return output
    }
}
