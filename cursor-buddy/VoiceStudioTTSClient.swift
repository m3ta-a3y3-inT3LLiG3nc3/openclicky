//
//  VoiceStudioTTSClient.swift
//  cursor-buddy
//

import AVFoundation
import Foundation

/// Speaks through the user's local VoiceStudio app via its OpenAI-compatible
/// `POST /v1/audio/speech` endpoint (default `http://127.0.0.1:3900`). No API
/// key or token is needed; the server only listens on loopback.
///
/// Failure behaviour: if VoiceStudio is down, slow or returns bad audio, the
/// reply text itself is spoken with the macOS system voice (never an error
/// message), and VoiceStudio is skipped for `unavailableCooldown` seconds so a
/// backlog of sentences does not hammer a dead server or stall each sentence.
@MainActor
final class VoiceStudioTTSClient: OpenClickyTTSClient {
    nonisolated static let streamSampleRate: Double = 24_000
    nonisolated static let defaultBaseURL = "http://127.0.0.1:3900"
    nonisolated static let defaultVoice = "JARVIS"
    /// VoiceStudio's neutral 1.0 delivery is noticeably rushed for assistant
    /// replies. Keep the local JARVIS route measured and conversational.
    private nonisolated static let conversationalSpeed = 0.65
    private nonisolated static let unavailableCooldown: TimeInterval = 120

    /// VoiceStudio voice profile name or id (e.g. "JARVIS").
    private(set) var voiceID: String
    private var baseURLString: String
    private let session: URLSession
    private var audioEngine: AVAudioEngine?
    private var playerNode: AVAudioPlayerNode?
    private var streamingTask: Task<Void, Error>?
    private weak var activeStreamingSession: StreamingTTSSession?
    private var unavailableUntil = Date.distantPast
    private static let systemVoice = AVSpeechSynthesizer()

    init(voiceID: String, baseURL: String) {
        let trimmed = voiceID.trimmingCharacters(in: .whitespacesAndNewlines)
        self.voiceID = trimmed.isEmpty ? Self.defaultVoice : trimmed
        let trimmedURL = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        self.baseURLString = trimmedURL.isEmpty ? Self.defaultBaseURL : trimmedURL

        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 45
        configuration.timeoutIntervalForResource = 90
        configuration.waitsForConnectivity = false
        self.session = URLSession(configuration: configuration)
    }

    func updateConfiguration(apiKey: String?, voiceID: String) {
        let trimmed = voiceID.trimmingCharacters(in: .whitespacesAndNewlines)
        self.voiceID = trimmed.isEmpty ? Self.defaultVoice : trimmed
        unavailableUntil = .distantPast
    }

    func updateBaseURL(_ baseURL: String) {
        let trimmed = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        baseURLString = trimmed.isEmpty ? Self.defaultBaseURL : trimmed
        unavailableUntil = .distantPast
    }

    /// Loads the model once so the first spoken sentence is not the slow one.
    /// Failure is silent; the real request will fall back to the system voice.
    func warmUpConnection() {
        guard let url = Self.speechURL(baseURLString), Date() >= unavailableUntil else { return }
        let request = Self.makeRequest(url: url, text: "Ready.", voice: voiceID)
        session.dataTask(with: request) { _, _, _ in }.resume()
    }

    var isPlaying: Bool {
        if Self.systemVoice.isSpeaking { return true }
        guard let playerNode, playerNode.engine != nil else { return false }
        return playerNode.isPlaying
    }

    func stopPlayback() {
        activeStreamingSession?.cancel()
        activeStreamingSession = nil
        Self.systemVoice.stopSpeaking(at: .immediate)
        stopPlaybackInternal()
    }

    private func stopPlaybackInternal() {
        streamingTask?.cancel()
        streamingTask = nil
        if let playerNode {
            TTSStreamingPlaybackEngine.stopPlayerIfAttached(playerNode)
        }
        playerNode = nil
        audioEngine?.stop()
        audioEngine = nil
    }

    func speakText(
        _ text: String,
        waitUntilFinished: Bool = true,
        onPlaybackStarted: (() -> Void)? = nil
    ) async throws {
        stopPlaybackInternal()
        let samples = try await fetchSentenceSamples(text)
        if samples.isEmpty {
            // fetchSentenceSamples already handed the text to the system voice.
            onPlaybackStarted?()
            if waitUntilFinished {
                while Self.systemVoice.isSpeaking {
                    try Task.checkCancellation()
                    try await Task.sleep(nanoseconds: 100_000_000)
                }
            }
            return
        }

        let engine = AVAudioEngine()
        let player = AVAudioPlayerNode()
        guard let streamFormat = Self.makeStreamFormat() else {
            throw Self.makeError(-102, "Could not build VoiceStudio PCM stream format")
        }
        engine.attach(player)
        engine.connect(player, to: engine.mainMixerNode, format: streamFormat)
        do { try engine.start() } catch {
            throw Self.makeError(-103, "Audio engine failed to start: \(error.localizedDescription)")
        }
        self.audioEngine = engine
        self.playerNode = player

        let playerRef = player
        let engineRef = engine
        let scheduledFrames = TTSStreamingPlaybackEngine.scheduleSamples(samples, on: playerRef, format: streamFormat)
        if scheduledFrames > 0 { onPlaybackStarted?() }

        let task = Task<Void, Error> { [weak self] in
            await TTSStreamingPlaybackEngine.waitForPlaybackToDrain(
                playerRef,
                scheduledFrameCount: scheduledFrames,
                sampleRate: Self.streamSampleRate
            )
            await MainActor.run { [weak self] in
                guard let self else { return }
                if self.audioEngine === engineRef {
                    self.audioEngine?.stop()
                    self.audioEngine = nil
                    self.playerNode = nil
                }
            }
        }
        self.streamingTask = task
        if waitUntilFinished {
            do { try await task.value }
            catch is CancellationError { stopPlaybackInternal(); throw CancellationError() }
            catch { stopPlaybackInternal(); throw error }
        }
    }

    func beginStreamingResponse(onPlaybackStarted: @escaping @MainActor () -> Void) -> StreamingTTSSession {
        stopPlaybackInternal()
        let fetch: @Sendable (String) async throws -> [Int16] = { [weak self] text in
            guard let self else { throw CancellationError() }
            return try await self.fetchSentenceSamples(text)
        }
        let engine = AVAudioEngine()
        let player = AVAudioPlayerNode()
        var playerForSession: AVAudioPlayerNode?
        var formatForSession: AVAudioFormat?
        if let streamFormat = Self.makeStreamFormat() {
            engine.attach(player)
            engine.connect(player, to: engine.mainMixerNode, format: streamFormat)
            do {
                try engine.start()
                self.audioEngine = engine
                self.playerNode = player
                playerForSession = player
                formatForSession = streamFormat
            } catch {
                print("⚠️ AVAudioEngine failed to start VoiceStudio streaming session: \(error)")
            }
        }
        let streaming = StreamingTTSSession(
            fetchSamples: fetch,
            playerNode: playerForSession,
            format: formatForSession,
            sampleRate: Self.streamSampleRate,
            onPlaybackStarted: onPlaybackStarted
        )
        self.activeStreamingSession = streaming
        return streaming
    }

    /// Returns 24 kHz mono Int16 samples from VoiceStudio. On ANY failure the
    /// text is spoken by the system voice instead and `[]` is returned (the
    /// playback paths treat empty samples as "already handled").
    func fetchSentenceSamples(_ text: String) async throws -> [Int16] {
        let spoken = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !spoken.isEmpty else { return [] }
        try Task.checkCancellation()

        if Date() < unavailableUntil {
            speakWithSystemVoice(spoken)
            return []
        }
        guard let url = Self.speechURL(baseURLString) else {
            markUnavailable("invalid VoiceStudio URL")
            speakWithSystemVoice(spoken)
            return []
        }
        let request = Self.makeRequest(url: url, text: spoken, voice: voiceID)
        do {
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
                throw Self.makeError((response as? HTTPURLResponse)?.statusCode ?? -12, "VoiceStudio HTTP error")
            }
            let samples = try Self.decodeWAV(data)
            if samples.isEmpty { throw Self.makeError(-13, "VoiceStudio returned no audio") }
            return samples
        } catch {
            if Self.isCancellation(error) { throw CancellationError() }
            markUnavailable(error.localizedDescription)
            speakWithSystemVoice(spoken)
            return []
        }
    }

    // MARK: - Fallback

    private func markUnavailable(_ reason: String) {
        unavailableUntil = Date().addingTimeInterval(Self.unavailableCooldown)
        print("⚠️ VoiceStudio TTS unavailable (\(reason)); using system voice for \(Int(Self.unavailableCooldown))s")
    }

    private func speakWithSystemVoice(_ text: String) {
        // Queues behind any sentence already being spoken; never an error message.
        let utterance = AVSpeechUtterance(string: text)
        utterance.voice = Self.preferredSystemFallbackVoice()
        utterance.rate = AVSpeechUtteranceDefaultSpeechRate * 0.84
        utterance.pitchMultiplier = 0.94
        utterance.preUtteranceDelay = 0.04
        utterance.postUtteranceDelay = 0.08
        Self.systemVoice.speak(utterance)
    }

    private static func preferredSystemFallbackVoice() -> AVSpeechSynthesisVoice? {
        let voices = AVSpeechSynthesisVoice.speechVoices()
        let preferredNames = ["Daniel", "Reed (English (UK))", "Eddy (English (UK))"]
        return preferredNames.lazy.compactMap { name in
            voices.first { $0.name == name }
        }.first ?? AVSpeechSynthesisVoice(language: "en-GB")
    }

    private nonisolated static func isCancellation(_ error: Error) -> Bool {
        if error is CancellationError { return true }
        let ns = error as NSError
        return ns.domain == NSURLErrorDomain && ns.code == NSURLErrorCancelled
    }

    // MARK: - Request / decode

    private static func makeStreamFormat() -> AVAudioFormat? {
        AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: streamSampleRate,
            channels: 1,
            interleaved: false
        )
    }

    nonisolated private static func speechURL(_ base: String) -> URL? {
        var trimmed = base.trimmingCharacters(in: .whitespacesAndNewlines)
        while trimmed.hasSuffix("/") { trimmed.removeLast() }
        guard let url = URL(string: trimmed + "/v1/audio/speech"),
              let scheme = url.scheme, scheme == "http" || scheme == "https" else { return nil }
        return url
    }

    nonisolated private static func makeRequest(url: URL, text: String, voice: String) -> URLRequest {
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let body: [String: Any] = [
            "model": "omnivoice",
            "input": String(text.prefix(4000)),
            "voice": voice,
            "speed": conversationalSpeed,
            "response_format": "wav"
        ]
        request.httpBody = try? JSONSerialization.data(withJSONObject: body)
        return request
    }

    /// Parses a RIFF/WAVE body: 16-bit PCM, mono, 24 kHz (what VoiceStudio emits).
    nonisolated static func decodeWAV(_ data: Data) throws -> [Int16] {
        let bytes = [UInt8](data)
        guard bytes.count > 44,
              bytes[0] == 0x52, bytes[1] == 0x49, bytes[2] == 0x46, bytes[3] == 0x46 else {
            throw makeError(-14, "VoiceStudio did not return WAV audio")
        }
        func u16(_ i: Int) -> Int { Int(bytes[i]) | (Int(bytes[i + 1]) << 8) }
        func u32(_ i: Int) -> Int { u16(i) | (u16(i + 2) << 16) }
        var offset = 12
        var channels = 0, rate = 0, bits = 0
        while offset + 8 <= bytes.count {
            let id = String(bytes: bytes[offset..<offset + 4], encoding: .ascii) ?? ""
            let size = u32(offset + 4)
            let body = offset + 8
            if id == "fmt " && body + 16 <= bytes.count {
                channels = u16(body + 2)
                rate = u32(body + 4)
                bits = u16(body + 14)
            } else if id == "data" {
                guard channels == 1, bits == 16, rate == Int(streamSampleRate) else {
                    throw makeError(-15, "Unexpected VoiceStudio audio format (\(channels)ch \(rate)Hz \(bits)bit)")
                }
                // A streamed WAV may carry a placeholder size; clamp to what we have.
                let end = min(body + size, bytes.count)
                var samples: [Int16] = []
                samples.reserveCapacity((end - body) / 2)
                var i = body
                while i + 1 < end {
                    samples.append(Int16(bitPattern: UInt16(bytes[i]) | (UInt16(bytes[i + 1]) << 8)))
                    i += 2
                }
                return samples
            }
            offset = body + size + (size % 2)
        }
        throw makeError(-16, "VoiceStudio WAV had no data chunk")
    }

    nonisolated private static func makeError(_ code: Int, _ message: String) -> NSError {
        NSError(domain: "VoiceStudioTTS", code: code, userInfo: [NSLocalizedDescriptionKey: message])
    }
}
