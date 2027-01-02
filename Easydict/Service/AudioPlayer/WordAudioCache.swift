//
//  WordAudioCache.swift
//  Easydict
//
//  Created by tisfeng on 2022/12/13.
//  Copyright © 2022 izual. All rights reserved.
//

import AVFoundation
import Defaults

extension Defaults.Keys {
    static let speechRate = Key<Double>("speechRate", default: 1)
}

// MARK: - Pronunciation

struct Pronunciation {
    // MARK: Lifecycle

    // Snapshot once so a pending download, fallback or later sentence keeps the same settings.
    init(text: String, language: TranslationLanguage, accent: String?, rate: Double? = nil, voice: MiliVoice? = nil) {
        self.text = text
        self.language = language
        self.accent = accent
        self.rate = Float(min(max(rate ?? Defaults[.speechRate], 0.6), 1.6))
        self.voice = voice ?? Defaults[.offlineVoice]
    }

    // MARK: Internal

    let text: String
    let language: TranslationLanguage
    let accent: String?

    let rate: Float
    let voice: MiliVoice

    var rateLabel: String { String(format: "%.1fx", rate) }

    var logDescription: String {
        var description = language.rawValue
        if language == .english, let accent { description += " (\(accent))" }
        return "\(description) | \(rateLabel)" + Self.logSnippet(text)
    }

    static func logSnippet(_ text: String) -> String {
        #if DEBUG
        var snippet = ""
        for character in text {
            if character.isWhitespace, snippet.isEmpty || snippet.last == " " { continue }
            snippet.append(character.isWhitespace ? " " : character)
            if snippet.count > 40 { break }
        }
        return " | \"\(snippet.prefix(40))\(snippet.count > 40 ? "…" : "")\""
        #else
        return ""
        #endif
    }
}

// MARK: - WordAudioCache

/// Shared by the providers that return local files and the player that downloads remote pronunciations.
enum WordAudioCache {
    // MARK: Internal

    struct Audio {
        let asset: AVURLAsset
        let source: String
    }

    static func fileURL(
        _ text: String,
        language: TranslationLanguage,
        accent: String?,
        serviceType: ServiceType
    )
        -> URL {
        let directory = AppPathManager.current.audioCacheDirectory
        let fileManager = FileManager.default
        try? fileManager.createDirectory(at: directory, withIntermediateDirectories: true)

        let pronunciation = accent ?? (language == .english ? "us" : "")
        let suffix = pronunciation.isEmpty ? "" : "-\(pronunciation)"
        let filename = "\(serviceType.rawValue)_\(language.rawValue)\(suffix)_\(text.md5())"
        let base = directory.appendingPathComponent(filename)
        let mp3 = base.appendingPathExtension("mp3")
        if fileManager.fileExists(atPath: mp3.path) { return mp3 }

        // Old downloads can have a corrected WAV extension.
        let wav = base.appendingPathExtension("wav")
        if fileManager.fileExists(atPath: wav.path) { return wav }

        return mp3
    }

    static func asset(
        source: String,
        for pronunciation: Pronunciation,
        serviceType: ServiceType
    ) async throws
        -> Audio {
        let provider = serviceType.rawValue
        let text = pronunciation.text
        let language = pronunciation.language
        let accent = pronunciation.accent
        let isWord = text.isEnglishWord(withLanguage: language)
        if source.hasPrefix("/") {
            let url = URL(fileURLWithPath: source)
            let inCache = url.deletingLastPathComponent().standardizedFileURL ==
                AppPathManager.current.audioCacheDirectory.standardizedFileURL
            let origin = inCache ? "cache file" : "file"
            return try await Audio(asset: localAsset(url), source: "\(provider) | \(origin)")
        }
        let cached = fileURL(text, language: language, accent: accent, serviceType: serviceType)
        if FileManager.default.fileExists(atPath: cached.path) {
            return try await Audio(asset: localAsset(cached), source: "\(provider) | cache")
        }

        guard let url = URL(string: source) else { throw URLError(.badURL) }
        if url.isFileURL { return try await Audio(asset: localAsset(url), source: "\(provider) | file") }
        guard url.scheme != nil, url.host != nil else { throw URLError(.badURL) }
        if !isWord {
            let asset = AVURLAsset(url: url)
            guard try await asset.load(.isPlayable) else { throw URLError(.cannotDecodeContentData) }
            return Audio(asset: asset, source: provider)
        }

        let request = URLRequest(url: url, timeoutInterval: AppConstants.networkTimeoutInterval)
        let (temporary, response) = try await URLSession.shared.download(for: request)
        defer { try? FileManager.default.removeItem(at: temporary) }
        try Task.checkCancellation()
        if let response = response as? HTTPURLResponse, !(200 ..< 300).contains(response.statusCode) {
            throw URLError(.badServerResponse)
        }
        // Another window may already have downloaded the same word.
        do {
            try FileManager.default.moveItem(at: temporary, to: cached)
        } catch CocoaError.fileWriteFileExists {
            return try await Audio(asset: localAsset(cached), source: "\(provider) | cache")
        }
        return try await Audio(asset: localAsset(cached), source: provider)
    }

    /// Never hand a plugin URL to AVFoundation or the shared download session.
    static func pluginAsset(source: String, serviceType: ServiceType, policy: PluginNetworkPolicy) async throws
        -> Audio {
        guard let url = URL(string: source) else { throw URLError(.badURL) }
        try policy.validate(url: url, method: "GET")
        try policy.validateResolvedDestination(for: url)
        let cached = fileURL(source, language: .auto, accent: nil, serviceType: serviceType)
        let cacheHit = FileManager.default.fileExists(atPath: cached.path)
        if !cacheHit {
            let response = try await pluginTransport.send(
                URLRequest(url: url, timeoutInterval: AppConstants.networkTimeoutInterval),
                policy: policy, maxResponseBytes: PluginXPCConstants.maxHTTPResponseBytes
            )
            try Task.checkCancellation()
            guard (200 ..< 300).contains(response.status),
                  let data = Data(base64Encoded: response.bodyBase64),
                  let audio = try? AVAudioPlayer(data: data), audio.prepareToPlay() else {
                throw URLError(.cannotDecodeContentData)
            }
            try data.write(to: cached, options: .atomic)
        }
        let provider = serviceType.rawValue
        return try await Audio(asset: localAsset(cached), source: cacheHit ? "\(provider) | cache" : provider)
    }

    // MARK: Private

    private static let pluginTransport = URLSessionPluginHTTPTransport()

    private static func localAsset(_ url: URL) async throws -> AVURLAsset {
        try Task.checkCancellation()
        guard (try url.resourceValues(forKeys: [.isRegularFileKey])).isRegularFile == true else {
            throw URLError(.fileDoesNotExist)
        }
        if let asset = await validatedAsset(url) { return asset }

        // Never rename or remove a provider's own file outside our cache.
        try Task.checkCancellation()
        guard url.deletingLastPathComponent().standardizedFileURL == AppPathManager.current.audioCacheDirectory
            .standardizedFileURL else {
            throw URLError(.cannotDecodeContentData)
        }
        var candidate = url
        if let ext = try? audioExtension(url), ext != url.pathExtension {
            candidate = url.deletingPathExtension().appendingPathExtension(ext)
            if FileManager.default.fileExists(atPath: candidate.path) {
                guard (try candidate.resourceValues(forKeys: [.isRegularFileKey])).isRegularFile == true else {
                    throw URLError(.cannotDecodeContentData)
                }
                try? FileManager.default.removeItem(at: url)
            } else {
                try FileManager.default.moveItem(at: url, to: candidate)
            }
            if let asset = await validatedAsset(candidate) { return asset }
        }
        try Task.checkCancellation()
        try? FileManager.default.removeItem(at: candidate)
        throw URLError(.cannotDecodeContentData)
    }

    private static func validatedAsset(_ url: URL) async -> AVURLAsset? {
        let asset = AVURLAsset(url: url)
        guard let (readable, playable) = try? await asset.load(.isReadable, .isPlayable),
              readable, playable, let player = try? AVAudioPlayer(contentsOf: url),
              player.prepareToPlay() else { return nil }
        return asset
    }

    private static func audioExtension(_ url: URL) throws -> String? {
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        let bytes = try file.read(upToCount: 4) ?? Data()
        if bytes.starts(with: "RIFF".utf8) { return "wav" }
        if bytes.starts(with: "ID3".utf8) { return "mp3" }
        return nil
    }
}
