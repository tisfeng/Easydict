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
final class PronunciationPlayer: NSObject, AVSpeechSynthesizerDelegate {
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

    private(set) var isPlaying = false {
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

    func preview() {
        stop()
        isPlaying = true
        task = Task { [weak self] in
            _ = await self?.playOffline("欢迎使用 Easydict，让语言不再成为交流的障碍。")
            if !Task.isCancelled { self?.isPlaying = false }
        }
    }

    func stop() {
        task?.cancel()
        task = nil
        pcm?.stop()
        pcm = nil
        player?.pause()
        player?.replaceCurrentItem(with: nil)
        synthesizer?.delegate = nil
        synthesizer?.stopSpeaking(at: .immediate)
        synthesizer = nil
        isPlaying = false
    }

    nonisolated func speechSynthesizer(_ sender: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        finishSpeech(sender)
    }

    nonisolated func speechSynthesizer(_ sender: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        finishSpeech(sender)
    }

    // MARK: Private

    private var task: Task<(), Never>?
    private var player: AVPlayer?
    private var pcm: PCMPlayer?
    private var synthesizer: AVSpeechSynthesizer?
    private var subscriptions = Set<AnyCancellable>()

    private static func resolve(
        _ request: Pronunciation, audioURL: String?,
        service: QueryService, preferYoudao: Bool
    ) async throws
        -> AVURLAsset {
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

    private nonisolated func finishSpeech(_ sender: AVSpeechSynthesizer) {
        let finished = ObjectIdentifier(sender)
        DispatchQueue.main.async { [weak self] in
            guard let self, let synthesizer, ObjectIdentifier(synthesizer) == finished else { return }
            self.synthesizer = nil
            isPlaying = false
        }
    }

    /// Once audio starts, never repeat the text through another service.
    private func playOffline(_ text: String) async -> Bool {
        let playback = PCMPlayer()
        pcm = playback
        defer {
            playback.stop()
            if pcm === playback { pcm = nil }
        }
        do {
            try await OfflineSpeech.shared.synthesize(text, voice: Defaults[.offlineVoice]) { samples in
                try await playback.enqueue(samples)
            }
            await playback.finish()
        } catch {
            if !Task.isCancelled { logWarn("Offline speech failed: \(error)") }
        }
        if playback.started, !Task.isCancelled { isPlaying = false }
        return playback.started || Task.isCancelled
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
        let defaultType = AppConfiguration.shared.defaultTTSServiceType
        let preferYoudao = AppConfiguration.shared.preferYoudaoTTSForEnglishWord
        task = Task { [weak self] in
            let local = !explicitService && Defaults[.offlineSpeech] &&
                request.supportsOffline(preferBritish: AppConfiguration.shared.pronunciation == .uk)
            let recorded = isPhonetic || audioURL?.isEmpty == false
            if local, !recorded, await self?.playOffline(request.text) != false { return }
            guard !Task.isCancelled else { return }
            let primary = service ?? QueryServiceFactory.shared.service(withTypeId: defaultType.rawValue)
            if let primary, primary.serviceType() != .apple || audioURL?.isEmpty == false {
                do {
                    let asset = try await Self.resolve(
                        request, audioURL: audioURL,
                        service: primary, preferYoudao: preferYoudao && !isPhonetic
                    )
                    try Task.checkCancellation()
                    self?.play(asset)
                    return
                } catch {
                    guard !Task.isCancelled else { return }
                    logWarn(
                        "Pronunciation unavailable for \(primary.serviceType().rawValue): \(error.localizedDescription)"
                    )
                }

                if local, recorded, await self?.playOffline(request.text) != false { return }
                if primary.serviceType() != defaultType, defaultType != .apple,
                   let fallback = QueryServiceFactory.shared.service(withTypeId: defaultType.rawValue),
                   let asset = try? await Self.resolve(
                       request, audioURL: nil,
                       service: fallback, preferYoudao: preferYoudao
                   ) {
                    guard !Task.isCancelled else { return }
                    self?.play(asset)
                    return
                }
            }
            guard !Task.isCancelled else { return }
            self?.speak(request.text, language: request.language)
        }
    }

    private func speak(_ text: String, language: TranslationLanguage) {
        let speech = AVSpeechSynthesizer()
        speech.delegate = self
        synthesizer = speech
        speech.speak(AppleSpeechService.utterance(for: text, language: language))
    }

    private func play(_ asset: AVURLAsset) {
        let player = player ?? AVPlayer()
        self.player = player
        player.replaceCurrentItem(with: AVPlayerItem(asset: asset))
        player.play()
    }
}
