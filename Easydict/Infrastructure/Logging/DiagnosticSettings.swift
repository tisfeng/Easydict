//
//  DiagnosticSettings.swift
//  Easydict
//
//  Created by tisfeng on 2026/12/20.
//  Copyright © 2026 izual. All rights reserved.
//

import AppKit
import Defaults
import LaunchAtLogin
import Magnet
import Security

// MARK: - DiagnosticSettings

/// Snapshot for public reports. Never encode an entire preferences domain or service object.
struct DiagnosticSettings: Encodable {
    // MARK: Lifecycle

    @MainActor
    init() {
        self.screens = NSScreen.screens.map {
            Screen(frame: $0.frame, visibleFrame: $0.visibleFrame, scale: $0.backingScaleFactor)
        }
        self.shortcuts = [
            "global": Self.bindings(ShortcutAction.globalActions),
            "application": Self.bindings(ShortcutAction.appActions),
        ]
        var names: [String: String] = [:]
        self.services = Services(names: &names)
        let selected = Defaults[.ocrServiceID]
        self.ocr = OCR(service: names[selected] ?? (selected == ServiceType.apple.rawValue ? selected : "unavailable"))
    }

    // MARK: Internal

    struct Environment: Encodable {
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String
        let system = ProcessInfo.processInfo.operatingSystemVersionString
        let memoryBytes = ProcessInfo.processInfo.physicalMemory
        let architecture = DeviceSystemInfo.machineIdentifier()
        let device = DeviceSystemInfo.deviceModel()
        let preferredLanguages = Locale.preferredLanguages
        #if DEBUG
        let debug = true
        #else
        let debug = false
        #endif
    }

    struct Screen: Encodable {
        let frame: CGRect
        let visibleFrame: CGRect
        let scale: CGFloat
    }

    struct Permissions: Encodable {
        let accessibility = AXIsProcessTrusted()
        let screenRecording = CGPreflightScreenCaptureAccess()
    }

    struct General: Encodable {
        let appearanceType = String(describing: Defaults[.appearanceType])
        let fontSizeOptionIndex = Defaults[.fontSizeOptionIndex]
        let selectedMenuBarIcon = Defaults[.selectedMenuBarIcon].rawValue
        let hideMenuBarIcon = Defaults[.hideMenuBarIcon]
        let hideMainWindow = Defaults[.hideMainWindow]
        let enableQueryRecords = Defaults[.enableQueryRecords]
        let allowCrashLog = Defaults[.allowCrashLog]
        let allowAnalytics = Defaults[.allowAnalytics]
        let includeBetaUpdates = Defaults[.includeBetaUpdates]
        let enableBetaFeature = Defaults[.enableBetaFeature]
        let interfaceLanguage = AppLanguage.current.rawValue
        let launchAtLogin = LaunchAtLogin.isEnabled
        let automaticallyChecksForUpdates = AppUpdater.shared.updater.automaticallyChecksForUpdates
    }

    struct Windows: Encodable {
        // MARK: Internal

        let fixedWindowPosition = Self.positions[Defaults[.fixedWindowPosition]]
        let miniWindowPosition = Self.positions[Defaults[.miniWindowPosition]]
        let mouseSelectTranslateWindowType = Self.types[Defaults[.mouseSelectTranslateWindowType]]
        let shortcutSelectTranslateWindowType = Self.types[Defaults[.shortcutSelectTranslateWindowType]]
        let pinWindowWhenDisplayed = Defaults[.pinWindowWhenDisplayed]
        let maxWindowHeightPercentage = Defaults[.maxWindowHeightPercentage]
        let formerFixedScreenVisibleFrame = Defaults[.formerFixedScreenVisibleFrame]
        let formerMiniScreenVisibleFrame = Defaults[.formerMiniScreenVisibleFrame]
        let main = Defaults[.windowFrame(for: .main)]
        let fixed = Defaults[.windowFrame(for: .fixed)]
        let mini = Defaults[.windowFrame(for: .mini)]

        // MARK: Private

        private static let positions: [WindowPosition: String] = [
            .right: "right", .mouse: "mouse", .former: "former", .center: "center",
        ]
        private static let types: [QueryWindowType: String] = [
            .fixed: "fixed", .mini: "mini", .main: "main", .none: "none",
        ]
    }

    struct Translation: Encodable {
        let firstLanguage = languageCode(Defaults[.firstLanguage])
        let secondLanguage = languageCode(Defaults[.secondLanguage])
        let queryFromLanguage = languageCode(Defaults[.queryFromLanguage])
        let queryToLanguage = languageCode(Defaults[.queryToLanguage])
        let languageDetectOptimize = String(describing: Defaults[.languageDetectOptimize])
        let autoQueryPastedText = Defaults[.autoQueryPastedText]
        let autoQueryWhenTextChanged = Defaults[.autoQueryWhenTextChanged]
        let autoCopyFirstTranslatedText = Defaults[.autoCopyFirstTranslatedText]
        let clearQueryWhenInputTranslate = Defaults[.clearQueryWhenInputTranslate]
        let keepPrevResultWhenSelectTranslateTextIsEmpty = Defaults[.keepPrevResultWhenSelectTranslateTextIsEmpty]
        let selectQueryTextWhenWindowActivate = Defaults[.selectQueryTextWhenWindowActivate]
        let automaticWordSegmentation = Defaults[.automaticWordSegmentation]
        let automaticallyRemoveCodeCommentSymbols = Defaults[.automaticallyRemoveCodeCommentSymbols]
        let replaceNewlineWithSpace = Defaults[.replaceNewlineWithSpace]
        let enableAppleOfflineTranslation = Defaults[.enableAppleOfflineTranslation]
        let enableMarkdownRendering = Defaults[.enableMarkdownRendering]
        let autoSelectAllTextFieldText = Defaults[.autoSelectAllTextFieldText]
        let showGoogleQuickLink = Defaults[.showGoogleQuickLink]
        let showEudicQuickLink = Defaults[.showEudicQuickLink]
        let showAppleDictionaryQuickLink = Defaults[.showAppleDictionaryQuickLink]
        let showQuickActionButton = Defaults[.showQuickActionButton]
        let minClassicalChineseTextDetectLength = Int(Defaults[.minClassicalChineseTextDetectLength])
    }

    struct Selection: Encodable {
        let autoShowQueryIcon = Defaults[.autoShowQueryIcon]
        let autoShowQueryIconMinTextLength = Defaults[.autoShowQueryIconMinTextLength]
        let clickQuery = Defaults[.clickQuery]
        let autoQuerySelectedText = Defaults[.autoQuerySelectedText]
        let autoCopySelectedText = Defaults[.autoCopySelectedText]
        let enableForceGetSelectedText = Defaults[.enableForceGetSelectedText]
        let forceGetSelectedTextType = String(describing: Defaults[.forceGetSelectedTextType])
        let enableRemoveBooksExcerptInfo = Defaults[.enableRemoveBooksExcerptInfo]
        let preferAppleScriptAPI = Defaults[.preferAppleScriptAPI]
        let enableCompatibilityReplace = Defaults[.enableCompatibilityReplace]
        let excludedLanguages = Defaults[.autoShowQueryIconExcludedLanguages].compactMap(languageCode).sorted()
        let appRules = AppTriggerStore.rules.map(AppRule.init)
    }

    struct AppRule: Encodable {
        // MARK: Lifecycle

        init(_ rule: AppTriggerConfig) {
            self.bundleID = rule.appBundleID
            self.appName = NSWorkspace.shared.urlForApplication(withBundleIdentifier: rule.appBundleID)
                .flatMap { Bundle(url: $0)?.applicationName }
            self.triggerMask = rule.triggerType.rawValue
            let options: [(SelectionTrigger, String)] = [
                (.doubleClick, "doubleClick"), (.tripleClick, "tripleClick"), (.dragged, "dragged"),
                (.shift, "shift"), (.selectAllShortcut, "selectAllShortcut"),
            ]
            self.triggers = options.compactMap { rule.triggerType.contains($0.0) ? $0.1 : nil }
        }

        // MARK: Internal

        let bundleID: String
        let appName: String?
        let triggerMask: UInt
        let triggers: [String]
    }

    struct OCR: Encodable {
        let showOCRMenuItems = Defaults[.showOCRMenuItems]
        let autoQueryOCRText = Defaults[.autoQueryOCRText]
        let autoCopyOCRText = Defaults[.autoCopyOCRText]
        let isScreenshotTipLayerHidden = Defaults[.isScreenshotTipLayerHidden]
        let service: String
    }

    struct Audio: Encodable {
        let autoPlayAudio = Defaults[.autoPlayAudio]
        let pronunciation = String(describing: Defaults[.pronunciation])
        let defaultTTSServiceType = Defaults[.defaultTTSServiceType].rawValue
        let fallbackTTSService = Defaults[.fallbackTTSService].rawValue
        let englishWordTTSService = Defaults[.englishWordTTSService]?.rawValue
    }

    struct Integrations: Encodable {
        let enableHTTPServer = Defaults[.enableHTTPServer]
        let enableAnkiConnect = Defaults[.enableAnkiConnect]
        let enableVocabularyNotebook = Defaults[.enableVocabularyNotebook]
        let httpPort = UInt16(Defaults[.httpPort])
        let ankiEndpointConfigured = !Defaults[.ankiConnectEndpoint].isEmpty
        let ankiDeckConfigured = !Defaults[.ankiConnectDeck].isEmpty
        let ankiFrontFieldConfigured = !Defaults[.ankiConnectFrontField].isEmpty
        let ankiBackFieldConfigured = !Defaults[.ankiConnectBackField].isEmpty
        let ankiModelConfigured = !Defaults[.ankiConnectModel].isEmpty
        let ankiModelFieldCount = Defaults[.ankiConnectModelFields].count
        let ankiMappingCount = Defaults[.ankiConnectFieldMappings].count
        let vocabularyDirectoryConfigured = !Defaults[.vocabularyNotebookDirectory].isEmpty
        let mdictCount = Defaults[.mdictDictionaries].count
    }

    struct Providers: Encodable {
        let deepLTranslation = Defaults[.deepLTranslation].rawValue
        let aliServiceApiTypeKey = Defaults[.aliServiceApiTypeKey].rawValue
        let baiduServiceApiTypeKey = Defaults[.baiduServiceApiTypeKey].rawValue
        let deepLEndpointConfigured = !Defaults[.deepLTranslateEndPointKey].isEmpty
        let doubaoModel = Defaults[.doubaoModel]
        let credentialsConfigured = [
            "deepL": !Defaults[.deepLAuth].isEmpty,
            "bing": !Defaults[.bingCookieKey].isEmpty,
            "niuTrans": !Defaults[.niuTransAPIKey].isEmpty,
            "caiyun": !Defaults[.caiyunToken].isEmpty,
            "ali": !Defaults[.aliAccessKeyId].isEmpty && !Defaults[.aliAccessKeySecret].isEmpty,
            "baidu": !Defaults[.baiduAppId].isEmpty && !Defaults[.baiduSecretKey].isEmpty,
            "volcano": !Defaults[.volcanoAccessKeyID].isEmpty && !Defaults[.volcanoSecretAccessKey].isEmpty,
            "doubao": !Defaults[.doubaoAPIKey].isEmpty,
        ]
        let cliIdleSeconds = [
            "copilot": Defaults[.copilotIdleLifetime].rawValue,
            "agy": Defaults[.agyIdleLifetime].rawValue,
            "claude": Defaults[.claudeIdleLifetime].rawValue,
            "codex": Defaults[.codexIdleLifetime].rawValue,
        ]
    }

    let environment = Environment()
    let screens: [Screen]
    let permissions = Permissions()
    let shortcuts: [String: [String: String?]]
    let services: Services
    let general = General()
    let windows = Windows()
    let translation = Translation()
    let selection = Selection()
    let ocr: OCR
    let audio = Audio()
    let integrations = Integrations()
    let providers = Providers()

    // MARK: Private

    private struct EncryptedUsage: Encodable {
        // MARK: Lifecycle

        init?(_ snapshot: QueryUsageStore.Snapshot) {
            // P-256 public key for the matching version in .agents/scripts/decrypt-usage.swift.
            let publicKey = "BBluZ2gtDk65toF1Jff803ZvoDzoc2Bfv77uSSNj/YQ5WIG/DAW9edovLxrm528nxLYv06DCdZOQANP1JVArai0="
            let attributes: [CFString: Any] = [
                kSecAttrKeyType: kSecAttrKeyTypeECSECPrimeRandom,
                kSecAttrKeyClass: kSecAttrKeyClassPublic,
            ]
            guard let bytes = Data(base64Encoded: publicKey),
                  let key = SecKeyCreateWithData(bytes as CFData, attributes as CFDictionary, nil),
                  let data = try? JSONEncoder().encode(snapshot),
                  let ciphertext = SecKeyCreateEncryptedData(
                      key, .eciesEncryptionStandardVariableIVX963SHA256AESGCM, data as CFData, nil
                  ) else { return nil }
            self.encrypted = ciphertext as Data
        }

        // MARK: Internal

        let version = 1
        let encrypted: Data
    }

    // Keep plaintext out of the encoded settings even when encryption fails.
    private let usage = EncryptedUsage(QueryUsageStore.shared.snapshot())

    /// Keep unassigned actions as JSON null, including actions added in future releases.
    private static func bindings(_ actions: [ShortcutAction]) -> [String: String?] {
        Dictionary(uniqueKeysWithValues: actions.map { action in
            let combo = action.defaultsKey.flatMap { Defaults[$0] }
            return (action.rawValue, combo.map { key in
                let modifiers = key.keyEquivalentModifierMaskString
                if key.doubledModifiers { return modifiers + modifiers }
                let name = key.key.rawValue
                return modifiers + (name.count == 1 ? name.uppercased() : name)
            })
        })
    }

    private static func languageCode(_ language: TranslationLanguage) -> String? {
        TranslationLanguage.allCases.contains(language) ? language.rawValue : nil
    }
}

// MARK: DiagnosticSettings.Services

extension DiagnosticSettings {
    struct Services: Encodable {
        // MARK: Lifecycle

        init(names: inout [String: String]) {
            let storage = ServiceStore.shared
            var instances: [String: Int] = [:]
            func entries(_ window: QueryWindowType) -> [Entry] {
                storage.allServiceTypes(window).compactMap { id in
                    guard let metadata = QueryServiceFactory.shared.metadata(withTypeId: id) else { return nil }
                    let type = metadata.serviceType
                    let key: String
                    if let existing = names[id] {
                        key = existing
                    } else {
                        let name = type.rawValue
                        instances[name, default: 0] += 1
                        let index = instances[name, default: 1]
                        key = index == 1 ? name : "\(name)#\(index)"
                        names[id] = key
                        configuration[key] = Options(metadata)
                    }
                    let info = storage.serviceInfo(withType: type, serviceId: metadata.uuid, windowType: window)
                    return Entry(service: key, enabled: info?.enabled == true, enabledQuery: info?.enabledQuery == true)
                }
            }
            self.main = entries(.main)
            self.fixed = entries(.fixed)
            self.mini = entries(.mini)
        }

        // MARK: Internal

        struct Entry: Encodable {
            let service: String
            let enabled: Bool
            let enabledQuery: Bool
        }

        struct Options: Encodable {
            // MARK: Lifecycle

            init(_ metadata: QueryServiceMetadata) {
                let type = metadata.serviceType
                self.queryTextType = Defaults[.queryTextType(for: type)].rawValue
                self.intelligentQueryTextType = Defaults[.intelligentQueryTextType(for: type)].rawValue
                self.authentication = String(describing: metadata.apiKeyRequirement)
                guard metadata.isStream else { return }

                // Read stored overrides without creating a service or triggering model selection.
                func read<T: Defaults.Serializable>(_ key: ServiceConfigurationKey, _ fallback: T) -> T {
                    Defaults[serviceConfigurationKey(key, serviceType: type, id: metadata.uuid, defaultValue: fallback)]
                }
                self.model = read(.model, "")
                if metadata.apiKeyRequirement == .agentCLI {
                    self.responseSpeed = read(.responseSpeed, CLIResponseSpeed.automatic).rawValue
                    let tier = read(CLIService.effortConfigurationKey(for: type), "")
                    self.effort = CLIReasoningEffort.orderedTiers.first { $0 == tier }
                } else {
                    self.apiKeyConfigured = !read(.apiKey, "").isEmpty
                    self.endpointConfigured = !read(.endpoint, "").isEmpty
                    if type == .customOpenAI {
                        self.effort = read(.openAIReasoningEffort, OpenAIReasoningEffort.default).rawValue
                    } else {
                        self.effort = read(.reasoningEffort, ReasoningEffort.off).rawValue
                    }
                }
                self.streaming = read(.enableStreaming, true)
                self.customPrompt = read(.enableCustomPrompt, false)
                self.thinkTag = read(.thinkTag, true)
                self.usage = String(describing: read(.serviceUsageStatus, ServiceUsageStatus.default))
            }

            // MARK: Internal

            let queryTextType: UInt
            let intelligentQueryTextType: UInt
            let authentication: String
            var model: String?
            var responseSpeed: String?
            var effort: String?
            var apiKeyConfigured: Bool?
            var endpointConfigured: Bool?
            var streaming: Bool?
            var customPrompt: Bool?
            var thinkTag: Bool?
            var usage: String?
        }

        var main: [Entry] = []
        var fixed: [Entry] = []
        var mini: [Entry] = []
        var configuration: [String: Options] = [:]
    }
}
