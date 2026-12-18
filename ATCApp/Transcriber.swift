import AVFoundation
import Foundation
import Speech

/// Streams LiveATC via StreamPlayer (URLSession + MP3 decode; AVPlayer
/// produced no sound or audio track on these feeds) and feeds the PCM to
/// SFSpeechRecognizer. Diagnostic lines are written into the log so
/// failures on a real device are visible instead of silent.
@MainActor
final class Transcriber: NSObject, ObservableObject {
    @Published var isRunning = false
    @Published var status = "停止中"
    @Published var lines: [String] = []
    @Published var partial = ""
    @Published var levelDB: Double = -80
    @Published var monitorOn = true {
        didSet { streamPlayer?.monitorOn = monitorOn }
    }

    private var streamPlayer: StreamPlayer?
    private let recognizer = SFSpeechRecognizer(locale: Locale(identifier: "en-US"))
    private var request: SFSpeechAudioBufferRecognitionRequest? {
        didSet {
            requestLock.lock()
            sharedRequest = request
            requestLock.unlock()
        }
    }
    private nonisolated let requestLock = NSLock()
    private nonisolated(unsafe) var sharedRequest: SFSpeechAudioBufferRecognitionRequest?
    private nonisolated(unsafe) var bufferCount = 0
    private var task: SFSpeechRecognitionTask?
    private var restartTimer: Timer?
    private var currentFeed: Feed?
    private var generation = 0
    private nonisolated let audioQueue = DispatchQueue(label: "atc.audio")

    func start(feed: Feed) {
        stop()
        currentFeed = feed
        status = "音声認識の許可を確認中…"
        SFSpeechRecognizer.requestAuthorization { [weak self] auth in
            Task { @MainActor in
                guard let self else { return }
                guard auth == .authorized else {
                    self.status = "音声認識が許可されていません（設定 > プライバシー > 音声認識）"
                    self.diag("speech authorization: \(auth.rawValue)")
                    return
                }
                self.beginPlayback(feed: feed)
            }
        }
    }

    func stop() {
        generation += 1
        restartTimer?.invalidate()
        restartTimer = nil
        task?.cancel()
        task = nil
        request?.endAudio()
        request = nil
        streamPlayer?.stop()
        streamPlayer = nil
        if isRunning { commitPartial() }
        isRunning = false
        levelDB = -80
        status = "停止中"
    }

    func clearLog() {
        lines.removeAll()
        partial = ""
    }

    private func beginPlayback(feed: Feed) {
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playback, mode: .default)
            try session.setActive(true)
        } catch {
            status = "オーディオセッション設定失敗: \(error.localizedDescription)"
            return
        }

        isRunning = true
        status = "\(feed.name) に接続中…"
        diag("connecting: \(feed.url.absoluteString)")
        let player = StreamPlayer(
            onBuffer: { [weak self] buffer in self?.handle(buffer: buffer) },
            onDiag: { [weak self] message in
                Task { @MainActor in self?.diag(message) }
            })
        player.monitorOn = monitorOn
        streamPlayer = player
        startRecognition()
        player.start(url: feed.url)
        status = "\(feed.name) 受信中"
    }

    /// Called on the stream decoder thread.
    private nonisolated func handle(buffer: AVAudioPCMBuffer) {
        bufferCount += 1
        if bufferCount % 20 == 0, buffer.frameLength > 0 {
            var db = -80.0
            if let ch = buffer.floatChannelData?[0] {
                var sum: Float = 0
                let n = Int(buffer.frameLength)
                for i in 0..<n { sum += ch[i] * ch[i] }
                let rms = sqrt(sum / Float(n))
                if rms > 0 { db = 20 * log10(Double(rms)) }
            }
            let level = max(-80, db)
            Task { @MainActor [weak self] in self?.levelDB = level }
        }
        audioQueue.async { [weak self] in
            self?.currentRequest()?.append(buffer)
        }
    }

    private nonisolated func currentRequest() -> SFSpeechAudioBufferRecognitionRequest? {
        requestLock.lock()
        defer { requestLock.unlock() }
        return sharedRequest
    }

    private func startRecognition() {
        guard let recognizer else {
            status = "音声認識（en-US）が利用できません"
            diag("recognizer is nil")
            return
        }
        guard recognizer.isAvailable else {
            status = "音声認識が利用できません"
            diag("recognizer not available")
            return
        }
        generation += 1
        let gen = generation
        task?.cancel()
        request?.endAudio()

        let req = SFSpeechAudioBufferRecognitionRequest()
        req.shouldReportPartialResults = true
        req.addsPunctuation = false
        req.taskHint = .dictation
        req.requiresOnDeviceRecognition = false
        request = req
        diag("recognition started (onDeviceSupported=\(recognizer.supportsOnDeviceRecognition))")

        task = recognizer.recognitionTask(with: req) { [weak self] result, error in
            Task { @MainActor in
                guard let self, self.isRunning, gen == self.generation else { return }
                if let result {
                    let text = result.bestTranscription.formattedString
                    if result.isFinal {
                        if !text.isEmpty { self.appendLine(Self.natoConverted(text)) }
                        self.partial = ""
                        self.scheduleRestart(after: 0.3)
                        return
                    }
                    self.partial = text
                }
                if let error {
                    let nsError = error as NSError
                    self.diag("recognition error: \(nsError.domain) \(nsError.code) \(nsError.localizedDescription)")
                    self.commitPartial()
                    self.scheduleRestart(after: 0.7)
                }
            }
        }

        restartTimer?.invalidate()
        restartTimer = Timer.scheduledTimer(withTimeInterval: 50, repeats: false) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.isRunning, gen == self.generation else { return }
                self.commitPartial()
                self.startRecognition()
            }
        }
    }

    private func scheduleRestart(after seconds: Double) {
        let gen = generation
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            guard self.isRunning, gen == self.generation else { return }
            self.startRecognition()
        }
    }

    private func commitPartial() {
        let text = partial.trimmingCharacters(in: .whitespaces)
        if !text.isEmpty { appendLine(Self.natoConverted(text)) }
        partial = ""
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

    private func appendLine(_ text: String) {
        let time = DateFormatter.localizedString(from: Date(), dateStyle: .none, timeStyle: .medium)
        lines.append("[\(time)] \(text)")
        if lines.count > 500 { lines.removeFirst(lines.count - 500) }
    }

    private func diag(_ message: String) {
        appendLine("[diag] \(message)")
    }
}
