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

// MARK: - OfflineRetention

enum OfflineRetention {
    // CLI presets use zero for forever. Keep their persisted seconds compatible.
    static let immediate = -1
}

extension Defaults.Keys {
    static let offlineSpeech = Key<Bool>("offlineSpeech", default: true)
    static let offlineVoice = Key<MiliVoice>("offlineVoice", default: .suqing)
    static let offlineLifetime = Key<Int>("offlineSpeechLifetime", default: CLIIdleLifetime.tenMinutes.rawValue)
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
            Task { await self?.releaseIfIdle("memory pressure") }
        }
        pressure.resume()
    }

    // MARK: Internal

    static let shared = OfflineSpeech()

    func updateLifetime() {
        expiry?.cancel()
        expiry = nil
        guard model != nil, active == 0 else { return }
        guard Defaults[.offlineSpeech] else { return releaseIfIdle("disabled") }
        let seconds = Defaults[.offlineLifetime]
        if seconds == OfflineRetention.immediate { return releaseIfIdle("immediate") }
        guard seconds > 0 else { return }
        let deadline = lastUse.advanced(by: .seconds(seconds))
        expiry = Task {
            do {
                try await Task.sleep(until: deadline, clock: .continuous)
                try Task.checkCancellation()
                releaseIfIdle("expired")
            } catch {}
        }
    }

    func synthesize(
        _ text: String,
        voice: MiliVoice,
        rate: Float,
        deliver: @Sendable ([Float]) async throws -> (),
        finish: @Sendable () async -> () = {}
    ) async throws {
        try Task.checkCancellation()
        let startTime = ContinuousClock.now
        if model == nil, let path = Bundle.main.url(forResource: "Mili", withExtension: nil) {
            model = ed_model_create(path.path)
            if model != nil { logInfo("[TTS] Loaded mili-tts in \(elapsed(since: startTime))") }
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
            let count = ed_next_at_rate(model, reading, voice.rawValue, rate, &samples)
            if count == 0 { break }
            guard count > 0, let samples else { throw OfflineSpeechError.unavailable }
            let buffer = UnsafeBufferPointer(start: samples, count: count)
            let start = produced ? 0 : Self.leadingSilence(buffer)
            try Task.checkCancellation()
            if !produced { logInfo("[TTS] mili-tts first buffer ready in \(elapsed(since: startTime))") }
            try await deliver(Array(buffer.dropFirst(start)))
            produced = true
        }
        guard produced else { throw OfflineSpeechError.empty }
        await finish()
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

    private func elapsed(since start: ContinuousClock.Instant) -> String {
        let duration = start.duration(to: .now).components
        let milliseconds = Double(duration.seconds) * 1000 + Double(duration.attoseconds) / 1e15
        return String(format: "%.2f ms", milliseconds)
    }

    private func releaseIfIdle(_ reason: String) {
        guard active == 0, let model else { return }
        let start = ContinuousClock.now
        ed_model_destroy(model)
        self.model = nil
        logInfo("[TTS] Released mili-tts in \(elapsed(since: start)) | \(reason)")
    }
}

// MARK: - PCMPlayer

/// Keep at most two sentences queued. Cancellation wakes the stream waiter.
@MainActor
final class PCMPlayer {
    // MARK: Lifecycle

    init(onInterruption: @escaping @MainActor @Sendable (PCMPlayer) -> ()) {
        self.onInterruption = onInterruption
    }

    // MARK: Internal

    var started: Bool { pending != nil }

    func enqueue(_ samples: [Float], description: String) async throws {
        try Task.checkCancellation()
        let previous = pending
        let (stream, completion) = AsyncStream<()>.makeStream()
        try await output.schedule(samples, completion: completion)
        pending = stream
        if let previous {
            for await _ in previous {}
        } else if !Task.isCancelled {
            logInfo("[TTS] Playing | \(description)")
        }
    }

    func finish() async {
        if let pending { for await _ in pending {} }
    }

    func stop() {
        guard !stopped else { return }
        stopped = true
        output.stop()
    }

    // MARK: Private

    /// Only the serial queue touches the engine and node. Enforce its QoS even for UI requests.
    private final class Output: @unchecked Sendable {
        // MARK: Lifecycle

        init(interrupt: @escaping @MainActor @Sendable () -> ()) {
            self.interrupt = interrupt
        }

        // MARK: Internal

        @MainActor
        func schedule(_ samples: [Float], completion: AsyncStream<()>.Continuation) async throws {
            try await withCheckedThrowingContinuation { (result: CheckedContinuation<(), Error>) in
                Self.queue.async(qos: .default, flags: .enforceQoS) { [self] in
                    result.resume(with: Result { try play(samples, completion: completion) })
                }
            }
        }

        func stop() {
            Self.queue.async(qos: .default, flags: .enforceQoS) { [self] in
                if let observer {
                    NotificationCenter.default.removeObserver(observer)
                    self.observer = nil
                }
                guard engine.isRunning else { return }
                node.stop()
                engine.stop()
            }
        }

        // MARK: Private

        private static let queue = DispatchQueue(label: "Easydict.PCMPlayer", qos: .default)

        private let interrupt: @MainActor @Sendable () -> ()
        private var observer: NSObjectProtocol?
        private lazy var engine = AVAudioEngine()
        private lazy var node = AVAudioPlayerNode()

        private func play(_ samples: [Float], completion: AsyncStream<()>.Continuation) throws {
            guard let format = AVAudioFormat(standardFormatWithSampleRate: 24000, channels: 1),
                  let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count)),
                  let channel = buffer.floatChannelData?[0] else { throw OfflineSpeechError.empty }
            buffer.frameLength = buffer.frameCapacity
            samples.withUnsafeBufferPointer { channel.update(from: $0.baseAddress!, count: $0.count) }
            if node.engine == nil {
                engine.attach(node)
                engine.connect(node, to: engine.mainMixerNode, format: format)
                try engine.start()
                // A reconfiguration can discard queued buffers. Never tear down the
                // engine on its notification thread. Cancellation wakes the waiter.
                observer = NotificationCenter.default.addObserver(
                    forName: .AVAudioEngineConfigurationChange,
                    object: engine,
                    queue: nil
                ) { [interrupt] _ in
                    Task { @MainActor in interrupt() }
                }
                node.play()
            }
            guard engine.isRunning else { throw OfflineSpeechError.unavailable }
            node.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack) { _ in completion.finish() }
        }
    }

    private let onInterruption: @MainActor @Sendable (PCMPlayer) -> ()
    private lazy var output = Output { [weak self] in
        guard let self, !stopped else { return }
        onInterruption(self)
    }

    private var pending: AsyncStream<()>?
    private var stopped = false
}
