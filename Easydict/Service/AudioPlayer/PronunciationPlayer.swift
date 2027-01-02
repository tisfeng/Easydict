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

    override init() {
        super.init()
        for name in [
            AVPlayerItem.didPlayToEndTimeNotification,
            AVPlayerItem.failedToPlayToEndTimeNotification,
            AVPlayerItem.playbackStalledNotification,
            AVPlayerItem.newErrorLogEntryNotification,
        ] {
            NotificationCenter.default.publisher(for: name)
                .receive(on: DispatchQueue.main)
                .sink { [weak self] notification in
                    guard let self, let item = notification.object as? AVPlayerItem,
                          item === player?.currentItem else { return }
                    let ended = notification.name == AVPlayerItem.didPlayToEndTimeNotification
                    logInfo("[TTS] \(ended ? "Finished" : "Interrupted") | \(audioSource)")
                    self.isPlaying = false
                }
                .store(in: &subscriptions)
        }
    }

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
        let request = Pronunciation(text: phonetic.word, language: phonetic.language, accent: phonetic.accent)
        start(request, audioURL: phonetic.speakURL, service: service, isPhonetic: true)
    }

    func play(
        _ text: String,
        language: TranslationLanguage,
        accent: String?,
        audioURL: String? = nil,
        service: QueryService?,
        explicitService: Bool = false
    ) {
        let request = Pronunciation(text: text, language: language, accent: accent)
        start(request, audioURL: audioURL, service: service, isPhonetic: false, explicitService: explicitService)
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
        playbackObserver = nil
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
    private var playbackObserver: AnyCancellable?
    private var pcm: PCMPlayer?
    private var synthesizer: AVSpeechSynthesizer?
    private var subscriptions = Set<AnyCancellable>()

    private static func resolve(
        _ request: Pronunciation, audioURL: String?,
        service: QueryService, preferYoudao: Bool
    ) async throws
        -> WordAudioCache.Audio {
        let source: String
        if let audioURL, !audioURL.isEmpty {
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
            serviceType: service.serviceType(), preferYoudao: preferYoudao
        )
    }

    private nonisolated func finishSpeech(_ sender: AVSpeechSynthesizer, cancelled: Bool) {
        let finished = ObjectIdentifier(sender)
        DispatchQueue.main.async { [weak self] in
            guard let self, let synthesizer, ObjectIdentifier(synthesizer) == finished else { return }
            logInfo("[TTS] \(cancelled ? "Cancelled" : "Finished") | Apple")
            self.synthesizer = nil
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
        let voice = Defaults[.offlineVoice]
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
        audioURL: String?,
        service: QueryService?,
        isPhonetic: Bool,
        explicitService: Bool = false
    ) {
        guard !request.text.isEmpty else { return }
        stop()
        isPlaying = true
        audioSource = "pending"
        let defaultType = AppConfiguration.shared.defaultTTSServiceType
        let preferYoudao = AppConfiguration.shared.preferYoudaoTTSForEnglishWord
        task = Task { [weak self] in
            guard !Task.isCancelled else { return }
            let local = !explicitService && Defaults[.offlineSpeech] &&
                request.supportsOffline(preferBritish: AppConfiguration.shared.pronunciation == .uk)
            let recorded = isPhonetic || audioURL?.isEmpty == false
            if local, !recorded {
                if await self?.playOffline(request) != false { return }
                logInfo("[TTS] Falling back from mili-tts")
            } else if !explicitService, !recorded, Defaults[.offlineSpeech], request.language == .english {
                logInfo("[TTS] Skipped mili-tts | English accent: \(request.accent ?? "UK")")
            }
            guard !Task.isCancelled else { return }
            let primary = service ?? QueryServiceFactory.shared.service(withTypeId: defaultType.rawValue)
            if let primary, primary.serviceType() != .apple || audioURL?.isEmpty == false {
                self?.audioSource = primary.serviceType().rawValue
                do {
                    let asset = try await Self.resolve(
                        request, audioURL: audioURL,
                        service: primary, preferYoudao: preferYoudao && !isPhonetic
                    )
                    try Task.checkCancellation()
                    self?.play(asset, request: request)
                    return
                } catch {
                    guard !Task.isCancelled else { return }
                    logWarn(
                        "[TTS] \(primary.serviceType().rawValue) unavailable, trying fallback | \((error as NSError).code)"
                    )
                }

                if local, recorded, await self?.playOffline(request) != false { return }
                if primary.serviceType() != defaultType, defaultType != .apple,
                   let fallback = QueryServiceFactory.shared.service(withTypeId: defaultType.rawValue),
                   let asset = try? await Self.resolve(
                       request, audioURL: nil,
                       service: fallback, preferYoudao: preferYoudao
                   ) {
                    guard !Task.isCancelled else { return }
                    self?.play(asset, request: request)
                    return
                }
            }
            guard !Task.isCancelled else { return }
            self?.speak(request)
        }
    }

    private func speak(_ request: Pronunciation) {
        let speech = AVSpeechSynthesizer()
        speech.delegate = self
        synthesizer = speech
        let utterance = AppleSpeechService.utterance(for: request.text, language: request.language, rate: request.rate)
        audioSource = "Apple | \(utterance.voice?.language ?? "") | \(request.rateLabel)"
        speech.speak(utterance)
    }

    private func play(_ audio: WordAudioCache.Audio, request: Pronunciation) {
        audioSource = audio.source
        let player = player ?? AVPlayer()
        self.player = player
        let item = AVPlayerItem(asset: audio.asset)
        if request.rate != 1 { item.audioTimePitchAlgorithm = .timeDomain }
        player.defaultRate = request.rate
        player.replaceCurrentItem(with: item)
        let description = "\(audioSource) | \(request.logDescription)"
        playbackObserver = player.publisher(for: \.timeControlStatus)
            .first { $0 == .playing }
            .sink { _ in logInfo("[TTS] Playing | \(description)") }
        player.play()
    }
}
