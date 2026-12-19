import AVFoundation
import Foundation
import WhisperKit

/// Streams LiveATC via StreamPlayer (URLSession + MP3 decode; AVPlayer
/// produced no sound or audio track on these feeds), segments the PCM
/// into per-transmission chunks with a simple energy VAD, and transcribes
/// each chunk on-device with WhisperKit (CoreML / Neural Engine).
///
/// Why WhisperKit: the web version's ATC whisper-small.en took ~10 s/item
/// in iPhone WASM and WebGPU is unavailable in the iOS web view, so it
/// could never keep up with live traffic. CoreML on the Neural Engine is
/// expected to be far faster; every segment logs its inference seconds in
/// [diag] so the real speed is visible on device.
///
/// Model note: this uses the stock OpenAI small.en CoreML model
/// ("small.en" in argmaxinc/whisperkit-coreml, downloaded on first use).
/// No ready-made ATCO2/ATC-fine-tuned CoreML small.en was found on
/// Hugging Face (the ATC models used by the web version are ONNX only);
/// producing one would require conversion with whisperkittools. The ATC
/// phraseology prompt below partially compensates.
@MainActor
final class Transcriber: NSObject, ObservableObject {
    @Published var isRunning = false
    @Published var status = "停止中"
    /// Transcript only (timestamped lines), shown in the main tab.
    @Published var transcriptLines: [String] = []
    /// Diagnostic log, kept separate so it cannot bury the transcript.
    @Published var diagLines: [String] = []
    @Published var partial = ""
    @Published var levelDB: Double = -80
    @Published var monitorOn = true {
        didSet { streamPlayer?.monitorOn = monitorOn }
    }

    private var streamPlayer: StreamPlayer?
    private var currentFeed: Feed?
    /// Incremented on every start/stop so stale async work (model load,
    /// inference) from a previous session cannot write into the log.
    private var generation = 0

    // WhisperKit pipeline, kept across stop/start so the model is only
    // downloaded and loaded once per app launch.
    private var whisper: WhisperKit?
    private var modelLoadTask: Task<WhisperKit, Error>?
    private var lastDownloadPercent = -1

    // VAD segmentation runs on the decoder thread; finished segments are
    // handed to the main actor for queueing.
    private nonisolated let segmenter = Segmenter()
    private nonisolated(unsafe) var bufferCount = 0

    // Inference queue: at most 2 waiting segments; when a third arrives
    // the oldest waiting one is discarded so we always transcribe the
    // freshest traffic instead of falling further behind.
    private var waitingSegments: [[Float]] = []
    private var inferenceTask: Task<Void, Never>?
    private var inferenceBusy = false

    private static let modelName = "small.en"
    private static var promptDiagLogged = false

    /// Per-segment level normalization before Whisper: whatever the
    /// stream AGC did, the model always sees speech RMS ~0.15.
    /// Device log 2026-12-19 showed gain collapsing to 1.7x on a
    /// -68 dBFS feed, starving both VAD and the model; this makes
    /// transcription level independent of AGC state.
    private static func normalized(_ segment: [Float]) -> [Float] {
        guard !segment.isEmpty else { return segment }
        var sum: Float = 0
        var peak: Float = 0
        for sample in segment {
            sum += sample * sample
            peak = max(peak, abs(sample))
        }
        let rms = sqrt(sum / Float(segment.count))
        guard rms > 0.000_1, peak > 0 else { return segment }
        let gain = min(0.15 / rms, 0.95 / peak, 50)
        guard gain > 1.2 || gain < 0.8 else { return segment }
        return segment.map { max(-0.98, min(0.98, $0 * gain)) }
    }
    private static let atcPrompt =
        "Tokyo Tower, Japan Air 558, All Nippon 118, runway 34 right, "
        + "cleared to land, cleared for takeoff, line up and wait, "
        + "contact ground 121.85, squawk 2000, descend and maintain "
        + "8000, climb flight level 240, heading 270, speed 210 knots, "
        + "QNH 1013, roger, wilco, affirm, negative."

    // MARK: - Public control

    func start(feed: Feed) {
        stop()
        currentFeed = feed
        generation += 1
        let gen = generation
        beginPlayback(feed: feed)
        // Load (and on first launch download) the model in parallel with
        // connecting, so early audio is segmented and queued, not lost.
        Task { @MainActor in
            do {
                _ = try await self.loadWhisperIfNeeded()
                guard gen == self.generation, self.isRunning else { return }
                self.pumpQueue(generation: gen)
            } catch {
                guard gen == self.generation else { return }
                self.status = "Whisperモデル読み込み失敗: \(error.localizedDescription)"
                self.diag("whisper load failed: \(error)")
            }
        }
    }

    func stop() {
        generation += 1
        streamPlayer?.stop()
        streamPlayer = nil
        segmenter.reset()
        waitingSegments.removeAll()
        inferenceTask?.cancel()
        inferenceTask = nil
        inferenceBusy = false
        partial = ""
        isRunning = false
        levelDB = -80
        status = "停止中"
    }

    func clearLog() {
        transcriptLines.removeAll()
        diagLines.removeAll()
        partial = ""
    }

    // MARK: - WhisperKit loading

    private func loadWhisperIfNeeded() async throws -> WhisperKit {
        if let whisper { return whisper }
        if let modelLoadTask { return try await modelLoadTask.value }

        status = "Whisper small.en モデル準備中（初回はダウンロード）…"
        diag("whisper loading model=\(Self.modelName) "
            + "(first launch downloads ~500MB from Hugging Face)")
        lastDownloadPercent = -1
        let started = Date()
        let task = Task<WhisperKit, Error> { [weak self] in
            // WhisperKitConfig has no download-progress parameter; progress
            // is reported by the static download(variant:progressCallback:)
            // instead. Download (or reuse the cached copy) first, then hand
            // the resulting folder to the config so init does not download
            // a second time.
            let modelFolder = try await WhisperKit.download(
                variant: Self.modelName,
                progressCallback: { progress in
                    let percent = Int(progress.fractionCompleted * 100)
                    Task { @MainActor [weak self] in
                        guard let self,
                              percent >= self.lastDownloadPercent + 5
                                || percent == 100 else { return }
                        self.lastDownloadPercent = percent
                        self.diag("whisper download \(percent)%")
                        self.status = "Whisperモデルダウンロード中 \(percent)%"
                    }
                })
            let config = WhisperKitConfig(
                modelFolder: modelFolder.path,
                verbose: false,
                prewarm: true,
                load: true)
            return try await WhisperKit(config)
        }
        modelLoadTask = task
        do {
            let pipe = try await task.value
            whisper = pipe
            modelLoadTask = nil
            let seconds = Date().timeIntervalSince(started)
            diag(String(format: "whisper ready model=%@ load=%.1fs",
                        Self.modelName, seconds))
            if isRunning, let currentFeed {
                status = "\(currentFeed.name) 受信中（Whisper small.en）"
            }
            return pipe
        } catch {
            modelLoadTask = nil
            throw error
        }
    }

    // MARK: - Streaming

    private func beginPlayback(feed: Feed) {
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playback, mode: .default)
            try session.setActive(true)
        } catch {
            status = "オーディオセッション設定失敗: \(error.localizedDescription)"
            return
        }

        // AVPlayer reached readyToPlay on LiveATC but produced no sound
        // and no audio track (device-verified 2026-12-18), so the stream
        // is downloaded with URLSession and MP3-decoded ourselves.
        // Combined stereo feeds are downmixed to mono by the converter:
        // simultaneous L/R calls can garble each other (known v1 limit).
        isRunning = true
        status = "\(feed.name) に接続中…"
        diag("connecting: \(feed.url.absoluteString)")
        let gen = generation
        let player = StreamPlayer(
            onBuffer: { [weak self] buffer in
                self?.handle(buffer: buffer, generation: gen)
            },
            onDiag: { [weak self] message in
                Task { @MainActor in
                    guard let self, gen == self.generation else { return }
                    self.diag(message)
                }
            })
        player.monitorOn = monitorOn
        streamPlayer = player
        player.start(url: feed.url)
        status = "\(feed.name) 受信中（モデル準備中）"
    }

    /// Called on the stream decoder thread.
    private nonisolated func handle(buffer: AVAudioPCMBuffer, generation gen: Int) {
        guard let channel = buffer.floatChannelData?[0], buffer.frameLength > 0
        else { return }
        let count = Int(buffer.frameLength)
        let samples = Array(UnsafeBufferPointer(start: channel, count: count))

        bufferCount += 1
        if bufferCount % 20 == 0 {
            var sum: Float = 0
            for sample in samples { sum += sample * sample }
            let rms = sqrt(sum / Float(count))
            let level = rms > 0 ? max(-80, 20 * log10(Double(rms))) : -80
            Task { @MainActor [weak self] in
                guard let self, gen == self.generation else { return }
                self.levelDB = level
            }
        }

        for segment in segmenter.append(samples) {
            Task { @MainActor [weak self] in
                guard let self, gen == self.generation, self.isRunning
                else { return }
                self.enqueue(segment: segment, generation: gen)
            }
        }
    }

    // MARK: - Inference queue

    private func enqueue(segment: [Float], generation gen: Int) {
        if waitingSegments.count >= 2 {
            waitingSegments.removeFirst()
            diag("queue full: discarded oldest waiting segment")
        }
        waitingSegments.append(segment)
        pumpQueue(generation: gen)
    }

    private func pumpQueue(generation gen: Int) {
        guard !inferenceBusy, let whisper, !waitingSegments.isEmpty else { return }
        let segment = waitingSegments.removeFirst()
        inferenceBusy = true
        partial = "認識中…"
        inferenceTask = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.transcribe(segment: segment, pipe: whisper, generation: gen)
            self.inferenceBusy = false
            self.partial = ""
            guard gen == self.generation, self.isRunning else { return }
            self.pumpQueue(generation: gen)
        }
    }

    private func transcribe(segment: [Float], pipe: WhisperKit,
                            generation gen: Int) async {
        var options = DecodingOptions(
            task: .transcribe,
            language: "en",
            temperature: 0,
            usePrefillPrompt: true,
            skipSpecialTokens: true,
            withoutTimestamps: true)
        if let tokenizer = pipe.tokenizer {
            options.promptTokens = tokenizer
                .encode(text: Self.atcPrompt)
                .filter { $0 < tokenizer.specialTokens.specialTokenBegin }
            if !Self.promptDiagLogged {
                Self.promptDiagLogged = true
                diag("atc prompt tokens=\(options.promptTokens?.count ?? 0)")
            }
        }
        // ATC audio is noisy and clipped; tighten no-speech / log-prob
        // thresholds so noise/silence segments are less likely to be
        // recognized as speech.
        options.noSpeechThreshold = 0.55
        options.compressionRatioThreshold = 2.6
        options.logProbThreshold = -1.0
        let audioSeconds = Double(segment.count) / 16_000
        let started = Date()
        do {
            let results = try await pipe.transcribe(
                audioArray: Self.normalized(segment), decodeOptions: options)
            let elapsed = Date().timeIntervalSince(started)
            guard gen == generation, isRunning else { return }
            diag(String(format: "whisper segment audio=%.1fs inference=%.2fs queue=%d",
                        audioSeconds, elapsed, waitingSegments.count))
            let text = results.map(\.text).joined(separator: " ")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !text.isEmpty, !Self.isHallucination(text) {
                appendTranscript(Self.natoConverted(text))
            }
        } catch {
            guard gen == generation, isRunning else { return }
            diag("whisper transcribe failed: \(error.localizedDescription)")
        }
    }

    /// Stock phrases / acoustic-event labels / repetitive noise that Whisper
    /// emits on noise or silence; not real ATC traffic.
    private static func isHallucination(_ text: String) -> Bool {
        let lowered = text.lowercased()
            .trimmingCharacters(in: CharacterSet(charactersIn: " .,!?"))

        // 既知のストックフレーズ
        let stock = ["thank you", "thanks for watching", "you",
                     "[music]", "(music)", "music", "bye", "goodbye",
                     "[inaudible]", "(inaudible)", "inaudible"]
        if stock.contains(lowered) || lowered.hasPrefix("[") {
            return true
        }

        // (gunshot), (buzzer), (static), (engine roaring) などの
        // 音響イベント表記（括弧で囲まれた1〜数語）
        if lowered.first == "(" && lowered.last == ")" {
            return true
        }

        // 1〜2語の連続同一語（"the the", "and and", "uh uh" など）
        let words = lowered.split(separator: " ", omittingEmptySubsequences: true)
        if words.count >= 2, words.count <= 4,
           Set(words).count == 1 {
            return true
        }

        return false
    }

    /// "bravo one four" -> "B14", "five six six hotel" -> "566H".
    static func natoConverted(_ text: String) -> String {
        let map: [String: String] = [
            "alpha": "A", "alfa": "A", "bravo": "B", "charlie": "C",
            "delta": "D", "echo": "E", "foxtrot": "F", "golf": "G",
            "hotel": "H", "india": "I", "juliett": "J", "juliet": "J",
            "kilo": "K", "lima": "L", "mike": "M", "november": "N",
            "oscar": "O", "papa": "P", "quebec": "Q", "romeo": "R",
            "sierra": "S", "tango": "T", "uniform": "U", "victor": "V",
            "whiskey": "W", "xray": "X", "x-ray": "X", "yankee": "Y",
            "zulu": "Z",
            "zero": "0", "one": "1", "two": "2", "three": "3", "tree": "3",
            "four": "4", "five": "5", "fife": "5", "six": "6",
            "seven": "7", "eight": "8", "nine": "9", "niner": "9",
        ]
        var out: [String] = []
        var chunk = ""
        func flush() {
            if !chunk.isEmpty { out.append(chunk); chunk = "" }
        }
        for raw in text.split(separator: " ") {
            let token = String(raw)
            let core = token.trimmingCharacters(in: CharacterSet(charactersIn: ".,!?"))
            if let mapped = map[core.lowercased()] {
                chunk += mapped
                let suffix = String(token.dropFirst(core.count))
                if !suffix.isEmpty { flush(); out[out.count - 1] += suffix }
            } else {
                flush()
                out.append(token)
            }
        }
        flush()
        return out.joined(separator: " ")
    }

    private func appendTranscript(_ text: String) {
        let time = DateFormatter.localizedString(from: Date(), dateStyle: .none, timeStyle: .medium)
        transcriptLines.append("[\(time)] \(text)")
        if transcriptLines.count > 500 {
            transcriptLines.removeFirst(transcriptLines.count - 500)
        }
    }

    private func diag(_ message: String) {
        let time = DateFormatter.localizedString(from: Date(), dateStyle: .none, timeStyle: .medium)
        diagLines.append("[\(time)] [diag] \(message)")
        if diagLines.count > 500 { diagLines.removeFirst(diagLines.count - 500) }
    }
}

/// Energy-VAD segmenter: 16 kHz mono float32 in (AGC-normalized by
/// StreamPlayer, hence thresholds around 0.01-0.02), per-transmission
/// segments out. A segment starts when a 20 ms frame's RMS crosses the
/// speech threshold (with 0.35 s of pre-roll so the first syllable is not
/// clipped), ends after ~0.35 s of silence, and is force-cut at 8 s so
/// a stuck-open squelch cannot produce one endless segment.
final class Segmenter: @unchecked Sendable {
    private let lock = NSLock()
    private let frameSize = 320          // 20 ms at 16 kHz
    private let speechThreshold: Float = 0.008
    private let silenceThreshold: Float = 0.005
    private let silenceFramesToEnd = 18  // ~0.36 s
    private let maxSegmentSamples = 8 * 16_000
    private let minSegmentSamples = 4_000  // 0.25 s; short calls like "roger" count
    private let preRollSamples = 8_000     // 0.5 s, keeps first syllable

    private var pending: [Float] = []    // partial frame remainder
    private var preRoll: [Float] = []
    private var current: [Float] = []
    private var inSpeech = false
    private var silentFrames = 0
    /// Adaptive hiss floor: AGC can raise between-call hiss near the
    /// fixed threshold, so speech must also clear 3x the recent floor.
    private var noiseFloor: Float = 0.001

    func reset() {
        lock.lock()
        defer { lock.unlock() }
        pending.removeAll()
        preRoll.removeAll()
        current.removeAll()
        inSpeech = false
        silentFrames = 0
    }

    /// Returns any segments completed by this chunk of audio.
    func append(_ samples: [Float]) -> [[Float]] {
        lock.lock()
        defer { lock.unlock() }
        pending.append(contentsOf: samples)
        var finished: [[Float]] = []
        while pending.count >= frameSize {
            let frame = Array(pending.prefix(frameSize))
            pending.removeFirst(frameSize)
            var sum: Float = 0
            for sample in frame { sum += sample * sample }
            let rms = sqrt(sum / Float(frameSize))

            if inSpeech {
                current.append(contentsOf: frame)
                if rms < max(silenceThreshold, noiseFloor * 2) {
                    silentFrames += 1
                } else {
                    silentFrames = 0
                }
                if silentFrames >= silenceFramesToEnd
                    || current.count >= maxSegmentSamples {
                    if current.count >= minSegmentSamples {
                        finished.append(current)
                    }
                    current = []
                    inSpeech = false
                    silentFrames = 0
                    preRoll = []
                }
            } else if rms >= max(speechThreshold, noiseFloor * 3) {
                inSpeech = true
                silentFrames = 0
                current = preRoll + frame
                preRoll = []
            } else {
                // Track hiss floor slowly downward, faster upward.
                noiseFloor += (rms - noiseFloor) * (rms < noiseFloor ? 0.02 : 0.002)
                preRoll.append(contentsOf: frame)
                if preRoll.count > preRollSamples {
                    preRoll.removeFirst(preRoll.count - preRollSamples)
                }
            }
        }
        return finished
    }
}
