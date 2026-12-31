//
//  OfflineSpeech.swift
//  Easydict
//
//  Created by tisfeng on 2026/12/31.
//  Copyright © 2026 izual. All rights reserved.
//

import AVFoundation
import Defaults
import MiliNative

// MARK: - MiliVoice

enum MiliVoice: String, CaseIterable, Defaults.Serializable {
    case suqing, linxi, luchuan

    // MARK: Internal

    var title: LocalizedStringResource {
        switch self {
        case .suqing: "setting.speech.suqing"
        case .linxi: "setting.speech.linxi"
        case .luchuan: "setting.speech.luchuan"
        }
    }
}

extension Defaults.Keys {
    static let offlineSpeech = Key<Bool>("offlineSpeech", default: true)
    static let offlineVoice = Key<MiliVoice>("offlineVoice", default: .suqing)
    static let offlineLifetime = Key<CLIIdleLifetime>("offlineSpeechLifetime", default: .tenMinutes)
}

extension Pronunciation {
    func supportsOffline(preferBritish: Bool) -> Bool {
        guard !text.utf8.contains(0) else { return false }
        switch language {
        case .simplifiedChinese, .traditionalChinese: return true
        case .english:
            guard let accent, !accent.isEmpty else { return !preferBritish }
            return ["us", "en-us"].contains(accent.lowercased())
        default: return false
        }
    }
}

// MARK: - OfflineSpeechError

enum OfflineSpeechError: Error {
    case unavailable
    case empty
}

// MARK: - OfflineSpeech

/// The model is shared across windows. Each request owns its sentence cursor.
actor OfflineSpeech {
    // MARK: Lifecycle

    private init() {
        pressure.setEventHandler { [weak self] in
            Task { await self?.releaseIfIdle() }
        }
        pressure.resume()
    }

    // MARK: Internal

    static let shared = OfflineSpeech()

    func updateLifetime() {
        expiry?.cancel()
        expiry = nil
        guard model != nil, active == 0 else { return }
        guard Defaults[.offlineSpeech] else { return releaseIfIdle() }
        let seconds = Defaults[.offlineLifetime].rawValue
        guard seconds > 0 else { return }
        let deadline = lastUse.advanced(by: .seconds(seconds))
        expiry = Task {
            do {
                try await Task.sleep(until: deadline, clock: .continuous)
                try Task.checkCancellation()
                releaseIfIdle()
            } catch {}
        }
    }

    func synthesize(
        _ text: String,
        voice: MiliVoice,
        deliver: @MainActor @Sendable ([Float]) async throws -> ()
    ) async throws {
        try Task.checkCancellation()
        if model == nil, let path = Bundle.main.url(forResource: "Mili", withExtension: nil) {
            model = ed_model_create(path.path)
            if model != nil { logInfo("Loaded mili-tts offline speech model") }
        }
        guard let model else { throw OfflineSpeechError.unavailable }
        expiry?.cancel()
        active += 1
        defer {
            active -= 1
            lastUse = .now
            updateLifetime()
        }
        try Task.checkCancellation()
        guard let reading = ed_read(model, text) else { throw OfflineSpeechError.unavailable }
        defer { ed_reading_destroy(reading) }
        var produced = false
        while true {
            try Task.checkCancellation()
            var samples: UnsafePointer<Float>?
            let count = ed_next(model, reading, voice.rawValue, &samples)
            if count == 0 { break }
            guard count > 0, let samples else { throw OfflineSpeechError.unavailable }
            let buffer = UnsafeBufferPointer(start: samples, count: count)
            let start = produced ? 0 : Self.leadingSilence(buffer)
            try Task.checkCancellation()
            try await deliver(Array(buffer.dropFirst(start)))
            produced = true
        }
        guard produced else { throw OfflineSpeechError.empty }
    }

    // MARK: Private

    private var model: OpaquePointer?
    private var expiry: Task<(), Never>?
    private var lastUse = ContinuousClock.now
    private var active = 0
    private let pressure = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical])

    // Retain 40 ms ahead of the first quiet consonant. Only trim the first sentence.
    private static func leadingSilence(_ samples: UnsafeBufferPointer<Float>) -> Int {
        guard let onset = samples.prefix(4800).firstIndex(where: { abs($0) > 0.001 }) else { return 0 }
        return max(0, onset - 960)
    }

    private func releaseIfIdle() {
        guard active == 0, let model else { return }
        ed_model_destroy(model)
        self.model = nil
        logInfo("Released mili-tts offline speech model")
    }
}

// MARK: - PCMPlayer

/// Keep at most two sentences queued. Stopping the owning player cancels its stream waiter.
@MainActor
final class PCMPlayer {
    // MARK: Internal

    var started: Bool { pending != nil }

    func enqueue(_ samples: [Float]) async throws {
        try Task.checkCancellation()
        guard let format = AVAudioFormat(standardFormatWithSampleRate: 24000, channels: 1),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count)),
              let channel = buffer.floatChannelData?[0] else { throw OfflineSpeechError.empty }
        buffer.frameLength = buffer.frameCapacity
        samples.withUnsafeBufferPointer { channel.update(from: $0.baseAddress!, count: $0.count) }
        if !started {
            engine.attach(node)
            engine.connect(node, to: engine.mainMixerNode, format: format)
            try engine.start()
            node.play()
        }
        let previous = pending
        let (stream, completion) = AsyncStream<()>.makeStream()
        pending = stream
        node.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack) { _ in completion.finish() }
        if let previous { for await _ in previous {} }
    }

    func finish() async {
        if let pending { for await _ in pending {} }
        stop()
    }

    func stop() {
        if engine.isRunning {
            node.stop()
            engine.stop()
        }
    }

    // MARK: Private

    private let engine = AVAudioEngine()
    private let node = AVAudioPlayerNode()
    private var pending: AsyncStream<()>?
}
