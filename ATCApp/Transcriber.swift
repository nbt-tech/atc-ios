import AVFoundation
import Foundation
import MediaToolbox
import Speech

/// Plays a LiveATC stream with AVPlayer, taps the decoded PCM audio with an
/// MTAudioProcessingTap (pre-effects, so muting the monitor does not silence
/// recognition), and feeds it to SFSpeechRecognizer.
///
/// Playback starts immediately; the tap is attached as soon as the audio
/// track loads. (Gating play() on loadTracks left the app silent on live
/// streams.) Diagnostic lines are written into the log so failures on a
/// real device are visible instead of silent.
@MainActor
final class Transcriber: NSObject, ObservableObject {
    @Published var isRunning = false
    @Published var status = "停止中"
    @Published var lines: [String] = []
    @Published var partial = ""
    @Published var levelDB: Double = -80
    @Published var monitorOn = true {
        didSet { player?.volume = monitorOn ? 1 : 0 }
    }

    private var player: AVPlayer?
    private var playerItem: AVPlayerItem?
    private var tap: AudioTap?
    private var resolver: RedirectResolver?
    private var itemObservation: NSKeyValueObservation?
    private var timeControlObservation: NSKeyValueObservation?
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
    /// Incremented on every start/stop/recognition restart so stale
    /// callbacks from a previous task cannot restart recognition again.
    private var generation = 0
    private nonisolated let audioQueue = DispatchQueue(label: "atc.audio")

    // MARK: - Public control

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
        itemObservation?.invalidate()
        itemObservation = nil
        timeControlObservation?.invalidate()
        timeControlObservation = nil
        player?.pause()
        player = nil
        playerItem = nil
        tap = nil
        if isRunning { commitPartial() }
        isRunning = false
        levelDB = -80
        status = "停止中"
    }

    func clearLog() {
        lines.removeAll()
        partial = ""
    }

    // MARK: - Playback + tap

    private func beginPlayback(feed: Feed) {
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playback, mode: .default)
            try session.setActive(true)
        } catch {
            status = "オーディオセッション設定失敗: \(error.localizedDescription)"
            return
        }

        // d.liveatc.net redirects to the actual Icecast server. AVPlayer
        // never produced an audio track through that redirect, so resolve
        // it with URLSession first and hand AVPlayer the final URL.
        isRunning = true
        status = "\(feed.name) に接続中…"
        diag("connecting: \(feed.url.absoluteString)")
        let gen = generation
        resolveStreamURL(feed.url) { [weak self] resolved, info in
            Task { @MainActor in
                guard let self, self.isRunning, gen == self.generation else { return }
                self.diag("resolved: \(info)")
                self.startPlayer(url: resolved ?? feed.url, feed: feed)
            }
        }
    }

    private func resolveStreamURL(_ url: URL,
                                  completion: @escaping (URL?, String) -> Void) {
        var request = URLRequest(url: url)
        // LiveATC refuses some non-browser clients; present as Safari.
        request.setValue(
            "Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) "
                + "AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Mobile/15E148 Safari/604.1",
            forHTTPHeaderField: "User-Agent")
        request.setValue("https://www.liveatc.net/", forHTTPHeaderField: "Referer")
        request.setValue("0", forHTTPHeaderField: "Icy-MetaData")
        let resolver = RedirectResolver(completion: completion)
        self.resolver = resolver
        let session = URLSession(configuration: .default, delegate: resolver, delegateQueue: nil)
        session.dataTask(with: request).resume()
    }

    private func startPlayer(url: URL, feed: Feed) {
        // LiveATC returns 403 to AVPlayer's default AppleCoreMedia agent
        // ("You do not have permission to access the requested resource"),
        // while the same URL answers 200 to a Safari agent. Keep the
        // browser headers on the resolved URL too.
        let headers = [
            "User-Agent": "Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) "
                + "AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Mobile/15E148 Safari/604.1",
            "Referer": "https://www.liveatc.net/",
        ]
        let asset = AVURLAsset(
            url: url,
            options: ["AVURLAssetHTTPHeaderFieldsKey": headers])
        let item = AVPlayerItem(asset: asset)
        let player = AVPlayer(playerItem: item)
        player.volume = monitorOn ? 1 : 0
        player.automaticallyWaitsToMinimizeStalling = false
        self.player = player
        self.playerItem = item

        itemObservation = item.observe(\.status, options: [.new]) { [weak self] item, _ in
            Task { @MainActor in
                guard let self, self.isRunning else { return }
                switch item.status {
                case .readyToPlay:
                    self.diag("player item readyToPlay (itemTracks=\(item.tracks.count))")
                    self.player?.play()
                case .failed:
                    let message = item.error?.localizedDescription ?? "unknown"
                    self.status = "再生失敗: \(message)"
                    self.diag("player item failed: \(message)")
                    if let log = item.errorLog()?.events.last {
                        self.diag("errorLog: \(log.errorStatusCode) \(log.errorComment ?? "") \(log.uri ?? "")")
                    }
                default:
                    break
                }
            }
        }
        timeControlObservation = player.observe(\.timeControlStatus, options: [.new]) { [weak self] player, _ in
            Task { @MainActor in
                guard let self, self.isRunning else { return }
                self.diag("timeControlStatus: \(player.timeControlStatus.rawValue) "
                    + "rate=\(player.rate) reason=\(player.reasonForWaitingToPlay?.rawValue ?? "-")")
            }
        }

        // Start recognition and playback now; attach the tap when the
        // track shows up. Never gate play() on loadTracks for a live stream.
        startRecognition()
        player.play()
        status = "\(feed.name) 受信中"

        Task {
            for attempt in 1...30 {
                // loadTracks can stay empty on a live Icecast stream even
                // after readyToPlay; the item's own track list is the
                // other place the audio track shows up.
                var tracks = (try? await asset.loadTracks(withMediaType: .audio)) ?? []
                if tracks.isEmpty {
                    tracks = item.tracks
                        .map(\.assetTrack)
                        .filter { $0.mediaType == .audio }
                }
                if tracks.isEmpty {
                    tracks = asset.tracks(withMediaType: .audio)
                }
                // Not generation: recognition restarts bump it and must not
                // cancel tap attachment.
                guard self.isRunning, self.currentFeed == feed, self.playerItem === item else { return }
                if let track = tracks.first {
                    let tap = AudioTap(
                        onBuffer: { [weak self] buffer in self?.handle(buffer: buffer) },
                        onFormat: { [weak self] description in
                            Task { @MainActor in self?.diag("tap format: \(description)") }
                        })
                    tap.attach(to: item, track: track)
                    self.tap = tap
                    self.diag("audio tap attached (attempt \(attempt))")
                    return
                }
                if attempt == 1 || attempt % 5 == 0 {
                    self.diag("no audio track yet (attempt \(attempt), "
                        + "itemTracks=\(item.tracks.count), status=\(item.status.rawValue), "
                        + "likelyToKeepUp=\(item.isPlaybackLikelyToKeepUp))")
                }
                try? await Task.sleep(nanoseconds: 1_000_000_000)
            }
            self.status = "音声トラックが見つかりません。フィード名を確認してください"
        }
    }

    /// Called on the tap's render thread.
    private nonisolated func handle(buffer: AVAudioPCMBuffer) {
        bufferCount += 1
        // Level meter, throttled so we do not flood the main actor.
        if bufferCount % 20 == 0, buffer.frameLength > 0 {
            var db = -80.0
            if let ch = buffer.floatChannelData?[0] {
                var sum: Float = 0
                let n = Int(buffer.frameLength)
                for i in 0..<n { sum += ch[i] * ch[i] }
                let rms = sqrt(sum / Float(n))
                if rms > 0 { db = 20 * log10(Double(rms)) }
            } else if let ch = buffer.int16ChannelData?[0] {
                var sum: Double = 0
                let n = Int(buffer.frameLength)
                for i in 0..<n { let v = Double(ch[i]) / 32768; sum += v * v }
                let rms = sqrt(sum / Double(n))
                if rms > 0 { db = 20 * log10(rms) }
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

    // MARK: - Speech recognition (restarted periodically; iOS caps a task)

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
        // Do not force on-device: the en-US model may not be downloaded on a
        // Japanese device, which makes every task fail instantly. Server
        // recognition is fine while streaming anyway.
        req.requiresOnDeviceRecognition = false
        request = req
        diag("recognition started (onDeviceSupported=\(recognizer.supportsOnDeviceRecognition))")

        task = recognizer.recognitionTask(with: req) { [weak self] result, error in
            Task { @MainActor in
                guard let self, self.isRunning, gen == self.generation else { return }
                if let result {
                    let text = result.bestTranscription.formattedString
                    if result.isFinal {
                        if !text.isEmpty { self.appendLine(text) }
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

        // Proactively roll the task before the ~1 minute system limit.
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

// MARK: - MTAudioProcessingTap wrapper

/// Extracts PCM from an AVPlayerItem and delivers the buffers as-is.
/// SFSpeechRecognizer accepts the player's native format (typically
/// 44.1/48 kHz float32), so no resampling step can silently zero the audio.
final class AudioTap {
    private let onBuffer: (AVAudioPCMBuffer) -> Void
    private let onFormat: (String) -> Void
    private var tapRef: MTAudioProcessingTap?
    private var inputFormat: AVAudioFormat?

    init(onBuffer: @escaping (AVAudioPCMBuffer) -> Void,
         onFormat: @escaping (String) -> Void) {
        self.onBuffer = onBuffer
        self.onFormat = onFormat
    }

    func attach(to item: AVPlayerItem, track: AVAssetTrack) {
        var callbacks = MTAudioProcessingTapCallbacks(
            version: kMTAudioProcessingTapCallbacksVersion_0,
            clientInfo: Unmanaged.passUnretained(self).toOpaque(),
            init: { _, clientInfo, tapStorageOut in
                tapStorageOut.pointee = clientInfo
            },
            finalize: { _ in },
            prepare: { tap, _, processingFormat in
                let storage = MTAudioProcessingTapGetStorage(tap)
                let owner = Unmanaged<AudioTap>.fromOpaque(storage).takeUnretainedValue()
                owner.prepare(format: processingFormat.pointee)
            },
            unprepare: { _ in },
            process: { tap, numberFrames, flags, bufferListInOut, numberFramesOut, flagsOut in
                var timeRange = CMTimeRange()
                let status = MTAudioProcessingTapGetSourceAudio(
                    tap, numberFrames, bufferListInOut, flagsOut, &timeRange, numberFramesOut)
                guard status == noErr else { return }
                let storage = MTAudioProcessingTapGetStorage(tap)
                let owner = Unmanaged<AudioTap>.fromOpaque(storage).takeUnretainedValue()
                owner.process(bufferList: bufferListInOut, frames: numberFramesOut.pointee)
            }
        )

        var tap: Unmanaged<MTAudioProcessingTap>?
        let err = MTAudioProcessingTapCreate(
            kCFAllocatorDefault, &callbacks,
            kMTAudioProcessingTapCreationFlag_PreEffects, &tap)
        guard err == noErr, let tap else { return }
        tapRef = tap.takeRetainedValue()

        let params = AVMutableAudioMixInputParameters(track: track)
        params.audioTapProcessor = tapRef
        let mix = AVMutableAudioMix()
        mix.inputParameters = [params]
        item.audioMix = mix
    }

    private func prepare(format: AudioStreamBasicDescription) {
        var asbd = format
        inputFormat = AVAudioFormat(streamDescription: &asbd)
        if let inputFormat {
            onFormat("\(inputFormat.sampleRate) Hz, \(inputFormat.channelCount) ch, "
                + "commonFormat=\(inputFormat.commonFormat.rawValue), interleaved=\(inputFormat.isInterleaved)")
        }
    }

    private func process(bufferList: UnsafeMutablePointer<AudioBufferList>, frames: CMItemCount) {
        guard let inputFormat, frames > 0 else { return }
        let frameCount = AVAudioFrameCount(frames)
        guard let pcm = AVAudioPCMBuffer(pcmFormat: inputFormat, frameCapacity: frameCount) else { return }
        pcm.frameLength = frameCount

        let src = UnsafeMutableAudioBufferListPointer(bufferList)
        let dst = UnsafeMutableAudioBufferListPointer(pcm.mutableAudioBufferList)
        for i in 0..<min(src.count, dst.count) {
            guard let s = src[i].mData, let d = dst[i].mData else { continue }
            let bytes = min(Int(src[i].mDataByteSize), Int(dst[i].mDataByteSize))
            memcpy(d, s, bytes)
            dst[i].mDataByteSize = UInt32(bytes)
        }
        onBuffer(pcm)
    }
}

// MARK: - Redirect resolution

/// Follows redirects until response headers arrive, reports the final URL,
/// then cancels before the infinite stream body downloads.
final class RedirectResolver: NSObject, URLSessionDataDelegate {
    private var completion: ((URL?, String) -> Void)?

    init(completion: @escaping (URL?, String) -> Void) {
        self.completion = completion
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask,
                    didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        let http = response as? HTTPURLResponse
        let info = "\(http?.statusCode ?? 0) \(response.mimeType ?? "-") "
            + (response.url?.absoluteString ?? "-")
        completion?(response.url, info)
        completion = nil
        completionHandler(.cancel)
        session.invalidateAndCancel()
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    didCompleteWithError error: Error?) {
        if let error, completion != nil {
            completion?(nil, "resolve failed: \(error.localizedDescription)")
            completion = nil
        }
        session.finishTasksAndInvalidate()
    }
}
