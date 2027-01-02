//
//  ServiceType.swift
//  Easydict
//
//  Created by Lava on 2024/01/14.
//  Copyright © 2026 izual. All rights reserved.
//

/// Keep unrecognized identifiers intact when loading settings written by another version.
public struct ServiceType: RawRepresentable, Hashable, Sendable {
    // MARK: Lifecycle

    public init(rawValue: String) { self.rawValue = rawValue }

    // MARK: Public

    public static let google = Self(rawValue: "Google")
    public static let baidu = Self(rawValue: "Baidu")
    public static let youdao = Self(rawValue: "Youdao")
    public static let apple = Self(rawValue: "Apple")
    public static let deepL = Self(rawValue: "DeepL")
    public static let volcano = Self(rawValue: "Volcano")
    public static let openAI = Self(rawValue: "OpenAI")
    public static let customOpenAI = Self(rawValue: "CustomOpenAI")
    public static let builtInAI = Self(rawValue: "BuiltInAI")
    public static let bing = Self(rawValue: "Bing")
    public static let niuTrans = Self(rawValue: "NiuTrans")
    public static let caiyun = Self(rawValue: "Caiyun")
    public static let tokenHub = Self(rawValue: "TokenHub")
    public static let alibaba = Self(rawValue: "Alibaba")
    public static let gemini = Self(rawValue: "Gemini")
    public static let ollama = Self(rawValue: "Ollama")
    public static let polishing = Self(rawValue: "Polishing")
    public static let summary = Self(rawValue: "Summary")
    public static let explain = Self(rawValue: "Explain")
    public static let deepSeek = Self(rawValue: "DeepSeek")
    public static let qianfan = Self(rawValue: "Qianfan")
    public static let appleDictionary = Self(rawValue: "AppleDictionary")
    public static let groq = Self(rawValue: "Groq")
    public static let zhipu = Self(rawValue: "Zhipu")
    public static let miniMax = Self(rawValue: "MiniMax")
    public static let doubao = Self(rawValue: "Doubao")
    public static let claudeCode = Self(rawValue: "ClaudeCode")
    public static let claude = Self(rawValue: "Claude")
    public static let codexCLI = Self(rawValue: "CodexCLI")
    public static let mDict = Self(rawValue: "MDict")
    public static let gitHubCopilot = Self(rawValue: "GitHubCopilot")
    public static let antigravityCLI = Self(rawValue: "AntigravityCLI")

    public let rawValue: String

    /// Whether this service type identifies a dynamically loaded JavaScript plugin.
    public var isPlugin: Bool {
        rawValue.hasPrefix("plugin.")
    }

    /// Extracts the plugin identifier from a `plugin.<id>` service type.
    public var pluginID: String? {
        guard isPlugin else { return nil }
        return String(rawValue.dropFirst("plugin.".count))
    }
}
