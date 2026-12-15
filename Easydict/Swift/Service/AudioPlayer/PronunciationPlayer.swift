//
//  PronunciationPlayer.swift
//  Easydict
//
//  Created by tisfeng on 2022/12/13.
//  Copyright © 2022 izual. All rights reserved.
//

import AppKit
import AVFoundation

/// Owns one playback session. A new request or a stop invalidates outstanding work
/// before a provider can finish downloading audio and start playing an old word.
@MainActor
@objc(EZAudioPlayer)
final class PronunciationPlayer: NSObject, NSSpeechSynthesizerDelegate {
    // MARK: Lifecycle

    override init() {
        super.init()
        for name in [
            AVPlayerItem.didPlayToEndTimeNotification,
            AVPlayerItem.failedToPlayToEndTimeNotification,
            AVPlayerItem.playbackStalledNotification,
            AVPlayerItem.newErrorLogEntryNotification,
        ] {
            NotificationCenter.default.addObserver(
                self,
                selector: #selector(itemDidFinish(_:)),
                name: name,
                object: nil
            )
        }
    }

    deinit {
        task?.cancel()
    }

    // MARK: Internal

    @objc var playingBlock: ((Bool) -> ())?

    @objc private(set) var isPlaying = false {
        didSet {
            if oldValue != isPlaying { playingBlock?(isPlaying) }
        }
    }

    @objc(playWordPhonetic:designatedService:)
    func play(_ phonetic: EZWordPhonetic, service: QueryService?) {
        // A phonetic button belongs to a particular dictionary, even when it needs to generate its URL.
        let request = Pronunciation(text: phonetic.word, language: phonetic.language, accent: phonetic.accent)
        start(request, audioURL: phonetic.speakURL, service: service, isPhonetic: true)
    }

    @objc(playTextAudio:language:accent:audioURL:designatedService:)
    func play(_ text: String, language: Language, accent: String?, audioURL: String? = nil, service: QueryService?) {
        let request = Pronunciation(text: text, language: language, accent: accent)
        start(request, audioURL: audioURL, service: service, isPhonetic: false)
    }

    @objc
    func stop() {
        task?.cancel()
        task = nil
        player?.pause()
        player?.replaceCurrentItem(with: nil)
        synthesizer?.delegate = nil
        synthesizer?.stopSpeaking()
        synthesizer = nil
        isPlaying = false
    }

    nonisolated func speechSynthesizer(_ sender: NSSpeechSynthesizer, didFinishSpeaking finishedSpeaking: Bool) {
        let finished = ObjectIdentifier(sender)
        DispatchQueue.main.async { [weak self] in
            guard let self, let synthesizer, ObjectIdentifier(synthesizer) == finished else { return }
            isPlaying = false
        }
    }

    // MARK: Private

    private var task: Task<(), Never>?
    private var player: AVPlayer?
    private var synthesizer: NSSpeechSynthesizer?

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

    private func start(_ request: Pronunciation, audioURL: String?, service: QueryService?, isPhonetic: Bool) {
        guard !request.text.isEmpty else { return }
        stop()
        isPlaying = true
        let defaultType = MyConfiguration.shared.defaultTTSServiceType
        let preferYoudao = MyConfiguration.shared.preferYoudaoTTSForEnglishWord
        task = Task { [weak self] in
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

    @objc
    nonisolated private func itemDidFinish(_ notification: Notification) {
        guard let item = notification.object as? AVPlayerItem else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self, item === player?.currentItem else { return }
            isPlaying = false
        }
    }

    private func speak(_ text: String, language: Language) {
        let speech = AppleService.shared.playTextAudio(text, textLanguage: language)
        speech?.delegate = self
        synthesizer = speech
        isPlaying = speech != nil
    }

    private func play(_ asset: AVURLAsset) {
        let player = player ?? AVPlayer()
        self.player = player
        player.replaceCurrentItem(with: AVPlayerItem(asset: asset))
        player.play()
    }
}
