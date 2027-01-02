//
//  PronunciationPlayer.swift
//  Easydict
//
//  Created by tisfeng on 2022/12/13.
//  Copyright © 2022 izual. All rights reserved.
//

import AppKit
import AVFoundation
import Combine
import Defaults

/// Owns one playback session. A new request or a stop invalidates outstanding work
/// before a provider can finish downloading audio and start playing an old word.
@MainActor
final class PronunciationPlayer: NSObject, ObservableObject, AVSpeechSynthesizerDelegate {
    // MARK: Lifecycle

    deinit {
        task?.cancel()
    }

    // MARK: Internal

    var playingBlock: ((Bool) -> ())?

    @Published private(set) var isPlaying = false {
        didSet {
            if oldValue != isPlaying { playingBlock?(isPlaying) }
        }
    }

    func play(_ phonetic: WordPhonetic, service: QueryService?) {
        // A phonetic button belongs to a particular dictionary, even when it needs to generate its URL.
        let preferred = AppConfiguration.shared.pronunciation == .uk ? "uk" : "us"
        let request = Pronunciation(
            text: phonetic.word, language: phonetic.language,
            accent: phonetic.accent ?? (phonetic.language == .english ? preferred : nil)
        )
        start(request, dictionary: service, audioURL: phonetic.speakURL)
    }

    func play(
        _ text: String,
        language: TranslationLanguage,
        accent: String?,
        explicitService: TTSServiceType? = nil,
        rate: Double? = nil,
        voice: MiliVoice? = nil,
        lookup: ((ServiceType) -> QueryService?)? = nil
    ) {
        let preferred = AppConfiguration.shared.pronunciation == .uk ? "uk" : "us"
        let request = Pronunciation(
            text: text, language: language,
            accent: language == .english ? (accent ?? preferred) : nil,
            rate: rate,
            voice: voice
        )
        start(request, explicitService: explicitService, lookup: lookup)
    }

    func preview(_ text: String) {
        stop()
        isPlaying = true
        task = Task { [weak self] in
            guard !Task.isCancelled else { return }
            _ = await self?.playOffline(Pronunciation(
                text: text,
                language: .simplifiedChinese,
                accent: nil
            ))
            if !Task.isCancelled { self?.isPlaying = false }
        }
    }

    func stop() {
        if isPlaying { logInfo("[TTS] Cancelled | \(audioSource)") }
        task?.cancel()
        task = nil
        pcm?.stop()
        pcm = nil
        completeStartup(false)
        subscriptions.removeAll()
        player?.pause()
        player?.replaceCurrentItem(with: nil)
        synthesizer?.delegate = nil
        synthesizer?.stopSpeaking(at: .immediate)
        synthesizer = nil
        isPlaying = false
    }

    nonisolated func speechSynthesizer(_ sender: AVSpeechSynthesizer, didStart utterance: AVSpeechUtterance) {
        let identifier = ObjectIdentifier(sender)
        let snippet = Pronunciation.logSnippet(utterance.speechString)
        DispatchQueue.main.async { [weak self] in
            guard let self, let synthesizer, ObjectIdentifier(synthesizer) == identifier else { return }
            completeStartup(true)
            logInfo("[TTS] Playing | \(audioSource)\(snippet)")
        }
    }

    nonisolated func speechSynthesizer(_ sender: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        finishSpeech(sender, cancelled: false)
    }

    nonisolated func speechSynthesizer(_ sender: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        finishSpeech(sender, cancelled: true)
    }

    // MARK: Private

    private var audioSource = "pending"
    private var task: Task<(), Never>?
    private var player: AVPlayer?
    private var startup: AsyncStream<Bool>.Continuation?
    private var startupTimeout: Task<(), Never>?
    private var pcm: PCMPlayer?
    private var synthesizer: AVSpeechSynthesizer?
    private var subscriptions = Set<AnyCancellable>()

    private static func resolve(
        _ request: Pronunciation, audioURL: String?,
        service: QueryService
    ) async throws
        -> WordAudioCache.Audio {
        let source: String
        if let audioURL, !audioURL.isEmpty {
            if let plugin = service as? PluginQueryService {
                return try await WordAudioCache.pluginAsset(
                    source: audioURL, serviceType: plugin.serviceType(), policy: plugin.pronunciationPolicy()
                )
            }
            source = audioURL
        } else {
            guard let response = try await service.textToAudio(
                      request.text,
                      fromLanguage: request.language,
                      accent: request.accent
                  ),
                  !response.isEmpty else { throw URLError(.resourceUnavailable) }
            source = response
        }
        try Task.checkCancellation()
        return try await WordAudioCache.asset(
            source: source, for: request,
            serviceType: service.serviceType()
        )
    }

    private nonisolated func finishSpeech(_ sender: AVSpeechSynthesizer, cancelled: Bool) {
        let finished = ObjectIdentifier(sender)
        DispatchQueue.main.async { [weak self] in
            guard let self, let synthesizer, ObjectIdentifier(synthesizer) == finished else { return }
            logInfo("[TTS] \(cancelled ? "Cancelled" : "Finished") | Apple")
            self.synthesizer = nil
            if startup != nil {
                completeStartup(!cancelled)
                if cancelled { return }
            }
            isPlaying = false
        }
    }

    /// Once audio starts, never repeat the text through another service.
    private func playOffline(_ request: Pronunciation) async -> Bool {
        let playback = PCMPlayer { [weak self] interrupted in
            guard let self, pcm === interrupted else { return }
            logInfo("[TTS] Audio configuration changed | mili-tts")
            stop()
        }
        pcm = playback
        let voice = request.voice
        audioSource = "mili-tts | \(voice.rawValue)"
        let description = "\(audioSource) | \(request.logDescription)"
        logInfo("[TTS] Synthesizing | \(audioSource)")
        do {
            try await OfflineSpeech.shared.synthesize(request.text, voice: voice, rate: request.rate) { samples in
                try await playback.enqueue(samples, description: description)
            } finish: {
                await playback.finish()
                if !Task.isCancelled { logInfo("[TTS] Finished | mili-tts") }
            }
        } catch {
            if !Task.isCancelled { logWarn("[TTS] mili-tts failed | \(error)") }
        }
        playback.stop()
        let started = playback.started
        if pcm === playback { pcm = nil }
        guard !Task.isCancelled else { return true }
        if started { isPlaying = false }
        return started
    }

    private func start(
        _ request: Pronunciation,
        dictionary: QueryService? = nil,
        audioURL: String? = nil,
        explicitService: TTSServiceType? = nil,
        lookup: ((ServiceType) -> QueryService?)? = nil
    ) {
        guard !request.text.isEmpty else { return }
        stop()
        isPlaying = true
        audioSource = "pending"
        let order = TTSServiceType.playbackOrder(
            for: request,
            primary: Defaults[.defaultTTSServiceType],
            fallback: Defaults[.fallbackTTSService],
            englishWord: dictionary == nil ? Defaults[.englishWordTTSService] : nil,
            explicit: explicitService
        )
        let route = order.map(\.rawValue).joined(separator: " → ")
        logInfo("[TTS] Request | \(request.text.count) chars | \(request.logDescription) | Route: \(route)")
        task = Task { [weak self] in
            guard !Task.isCancelled else { return }
            @MainActor
            func playService(_ service: QueryService, audioURL: String? = nil) async -> Bool {
                self?.audioSource = service.serviceType().rawValue
                let start = ContinuousClock.now
                do {
                    let asset = try await Self.resolve(request, audioURL: audioURL, service: service)
                    try Task.checkCancellation()
                    guard let events = self?.play(asset, request: request) else { return true }
                    for await started in events { return started }
                    return true
                } catch {
                    guard !Task.isCancelled else { return true }
                    let failure = error as NSError
                    logWarn(
                        "[TTS] \(service.serviceType().rawValue) failed | \(failure.domain) \(failure.code) | \(start.duration(to: .now))"
                    )
                    return false
                }
            }

            if let dictionary, dictionary.serviceType() != .apple || audioURL?.isEmpty == false,
               await playService(dictionary, audioURL: audioURL) { return }

            for type in order {
                guard !Task.isCancelled else { return }
                if let source = self?.audioSource, source != "pending" {
                    logInfo("[TTS] Fallback | \(source) → \(type.rawValue)")
                }
                switch type {
                case .offline:
                    if await self?.playOffline(request) != false { return }
                case .apple:
                    guard let events = self?.speak(request) else { return }
                    for await started in events where started { return }
                default:
                    let id = ServiceType(rawValue: type.rawValue)
                    guard dictionary?.serviceType() != id,
                          let service = lookup?(id) ?? QueryServiceFactory.shared.service(withTypeId: type.rawValue)
                    else { continue }
                    if await playService(service) { return }
                }
            }
            if !Task.isCancelled { self?.isPlaying = false }
        }
    }

    // Keep the route pending only until playback begins. Later interruptions must not replay text.
    private func beginStartup() -> AsyncStream<Bool> {
        let (stream, continuation) = AsyncStream<Bool>.makeStream()
        startup = continuation
        startupTimeout = Task { [weak self] in
            try? await Task.sleep(for: .seconds(AppConstants.networkTimeoutInterval))
            guard !Task.isCancelled, let self else { return }
            logWarn("[TTS] Playback start timed out | \(audioSource)")
            completeStartup(false)
        }
        return stream
    }

    private func completeStartup(_ started: Bool) {
        guard let startup else { return }
        self.startup = nil
        startupTimeout?.cancel()
        startupTimeout = nil
        if !started {
            subscriptions.removeAll()
            player?.replaceCurrentItem(with: nil)
            synthesizer?.delegate = nil
            synthesizer?.stopSpeaking(at: .immediate)
            synthesizer = nil
        }
        startup.yield(started)
        startup.finish()
    }

    private func speak(_ request: Pronunciation) -> AsyncStream<Bool> {
        let speech = AVSpeechSynthesizer()
        speech.delegate = self
        synthesizer = speech
        let utterance = AppleSpeechService.utterance(
            for: request.text, language: request.language, rate: request.rate, accent: request.accent
        )
        audioSource = "Apple | \(utterance.voice?.language ?? "") | \(request.rateLabel)"
        let events = beginStartup()
        speech.speak(utterance)
        return events
    }

    private func play(_ audio: WordAudioCache.Audio, request: Pronunciation) -> AsyncStream<Bool> {
        audioSource = audio.source
        let player = player ?? AVPlayer()
        self.player = player
        let item = AVPlayerItem(asset: audio.asset)
        if request.rate != 1 { item.audioTimePitchAlgorithm = .timeDomain }
        player.defaultRate = request.rate
        player.replaceCurrentItem(with: item)
        let description = "\(audioSource) | \(request.logDescription)"
        let events = beginStartup()
        player.publisher(for: \.timeControlStatus)
            .first { $0 == .playing }
            .receive(on: DispatchQueue.main)
            .sink { [weak self, weak item] _ in
                guard let self, let item, item === self.player?.currentItem else { return }
                completeStartup(true)
                logInfo("[TTS] Playing | \(description)")
            }
            .store(in: &subscriptions)
        item.publisher(for: \.status)
            .first { $0 == .failed }
            .receive(on: DispatchQueue.main)
            .sink { [weak self, weak item] _ in
                if let item { self?.finishAudio(item, failed: true) }
            }
            .store(in: &subscriptions)
        for name in [
            AVPlayerItem.didPlayToEndTimeNotification,
            AVPlayerItem.failedToPlayToEndTimeNotification,
            AVPlayerItem.playbackStalledNotification,
        ] {
            NotificationCenter.default.publisher(for: name, object: item)
                .receive(on: DispatchQueue.main)
                .sink { [weak self, weak item] notification in
                    guard let self, let item else { return }
                    // Initial buffering has its own timeout.
                    if notification.name == AVPlayerItem.playbackStalledNotification, startup != nil { return }
                    finishAudio(item, failed: notification.name != AVPlayerItem.didPlayToEndTimeNotification)
                }
                .store(in: &subscriptions)
        }
        player.play()
        return events
    }

    private func finishAudio(_ item: AVPlayerItem, failed: Bool) {
        guard item === player?.currentItem else { return }
        subscriptions.removeAll()
        player?.replaceCurrentItem(with: nil)
        if failed {
            let error = item.error as NSError?
            logWarn("[TTS] Playback failed | \(audioSource) | \(error?.domain ?? "unknown") \(error?.code ?? 0)")
            if startup != nil {
                completeStartup(false)
                return
            }
        } else {
            completeStartup(true)
            logInfo("[TTS] Finished | \(audioSource)")
        }
        isPlaying = false
    }
}
