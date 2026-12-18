import AVFoundation
import Foundation
import MediaToolbox
import Speech

/// Plays a LiveATC stream with AVPlayer, taps the decoded PCM audio with an
/// MTAudioProcessingTap (pre-effects, so muting the monitor does not silence
/// recognition), and feeds it to SFSpeechRecognizer running on-device.
///
/// This avoids the WebKit problem where cross-origin stream audio is
/// silenced before it reaches WebAudio: here the PCM comes straight from
/// the player pipeline.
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
    private var tap: AudioTap?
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
    private var task: SFSpeechRecognitionTask?
    private var restartTimer: Timer?
    private var currentFeed: Feed?
    /// Serial queue for appending buffers / restarting recognition.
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
                    return
                }
                self.beginPlayback(feed: feed)
            }
        }
    }

    func stop() {
        restartTimer?.invalidate()
        restartTimer = nil
        task?.cancel()
        task = nil
        request?.endAudio()
        request = nil
        player?.pause()
        player = nil
        tap = nil
        if isRunning { commitPartial() }
        isRunning = false
        levelDB = -80
        if status != "停止中" { status = "停止中" }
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

        let item = AVPlayerItem(url: feed.url)
        let player = AVPlayer(playerItem: item)
        player.volume = monitorOn ? 1 : 0
        self.player = player
        isRunning = true
        status = "\(feed.name) に接続中…"

        Task {
            // Attach the tap once the audio track is known.
            let tracks = (try? await item.asset.loadTracks(withMediaType: .audio)) ?? []
            guard self.isRunning, self.currentFeed == feed else { return }
            if let track = tracks.first {
                let tap = AudioTap { [weak self] buffer in
                    self?.handle(buffer: buffer)
                }
                tap.attach(to: item, track: track)
                self.tap = tap
            } else {
                self.status = "音声トラックが見つかりません。フィード名を確認してください"
            }
            self.startRecognition()
            player.play()
            self.status = "\(feed.name) 受信中（端末内認識）"
        }
    }

    /// Called on the tap's render thread.
    private nonisolated func handle(buffer: AVAudioPCMBuffer) {
        // Level meter (float buffers only; tap converts to float32).
        if let ch = buffer.floatChannelData?[0], buffer.frameLength > 0 {
            var sum: Float = 0
            let n = Int(buffer.frameLength)
            for i in 0..<n { sum += ch[i] * ch[i] }
            let rms = sqrt(sum / Float(n))
            let db = rms > 0 ? 20 * log10(Double(rms)) : -80
            Task { @MainActor [weak self] in
                self?.levelDB = max(-80, db)
            }
        }
        audioQueue.async { [weak self] in
            guard let self else { return }
            // request is only touched on audioQueue / main during restart;
            // append is documented thread-safe for the request object.
            self.currentRequest()?.append(buffer)
        }
    }

    private nonisolated func currentRequest() -> SFSpeechAudioBufferRecognitionRequest? {
        requestLock.lock()
        defer { requestLock.unlock() }
        return sharedRequest
    }

    // MARK: - Speech recognition (restarted periodically; iOS caps a task)

    private func startRecognition() {
        guard let recognizer, recognizer.isAvailable else {
            status = "音声認識が利用できません"
            return
        }
        task?.cancel()
        request?.endAudio()

        let req = SFSpeechAudioBufferRecognitionRequest()
        req.shouldReportPartialResults = true
        req.addsPunctuation = false
        req.taskHint = .dictation
        if recognizer.supportsOnDeviceRecognition {
            req.requiresOnDeviceRecognition = true
        }
        request = req

        task = recognizer.recognitionTask(with: req) { [weak self] result, error in
            Task { @MainActor in
                guard let self, self.isRunning else { return }
                if let result {
                    let text = result.bestTranscription.formattedString
                    if result.isFinal {
                        if !text.isEmpty { self.appendLine(text) }
                        self.partial = ""
                        self.startRecognition()
                    } else {
                        self.partial = text
                    }
                }
                if error != nil {
                    // Silence timeouts etc. are routine on ATC feeds: restart.
                    self.commitPartial()
                    self.startRecognition()
                }
            }
        }

        // Proactively roll the task before the ~1 minute system limit.
        restartTimer?.invalidate()
        restartTimer = Timer.scheduledTimer(withTimeInterval: 50, repeats: false) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.isRunning else { return }
                self.commitPartial()
                self.startRecognition()
            }
        }
    }

    private func commitPartial() {
        let text = partial.trimmingCharacters(in: .whitespaces)
        if !text.isEmpty { appendLine(text) }
        partial = ""
    }

    private func appendLine(_ text: String) {
        let time = DateFormatter.localizedString(from: Date(), dateStyle: .none, timeStyle: .medium)
        lines.append("[\(time)] \(text)")
        if lines.count > 500 { lines.removeFirst(lines.count - 500) }
    }
}

// MARK: - MTAudioProcessingTap wrapper

/// Extracts PCM from an AVPlayerItem and delivers float32 mono buffers
/// resampled to 16 kHz (what SFSpeechRecognizer prefers).
final class AudioTap {
    private let onBuffer: (AVAudioPCMBuffer) -> Void
    private var tapRef: MTAudioProcessingTap?
    private var inputFormat: AVAudioFormat?
    private var converter: AVAudioConverter?
    private let targetFormat = AVAudioFormat(
        commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)!

    init(onBuffer: @escaping (AVAudioPCMBuffer) -> Void) {
        self.onBuffer = onBuffer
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
            converter = AVAudioConverter(from: inputFormat, to: targetFormat)
        }
    }

    private func process(bufferList: UnsafeMutablePointer<AudioBufferList>, frames: CMItemCount) {
        guard let inputFormat, frames > 0 else { return }
        let frameCount = AVAudioFrameCount(frames)
        guard let pcm = AVAudioPCMBuffer(pcmFormat: inputFormat, frameCapacity: frameCount) else { return }
        pcm.frameLength = frameCount

        // Copy source audio into the PCM buffer.
        let src = UnsafeMutableAudioBufferListPointer(bufferList)
        let dst = UnsafeMutableAudioBufferListPointer(pcm.mutableAudioBufferList)
        for i in 0..<min(src.count, dst.count) {
            guard let s = src[i].mData, let d = dst[i].mData else { continue }
            let bytes = min(Int(src[i].mDataByteSize), Int(dst[i].mDataByteSize))
            memcpy(d, s, bytes)
            dst[i].mDataByteSize = UInt32(bytes)
        }

        // Convert to 16 kHz float32 mono.
        guard let converter else { onBuffer(pcm); return }
        let ratio = targetFormat.sampleRate / inputFormat.sampleRate
        let outCapacity = AVAudioFrameCount(Double(frameCount) * ratio) + 64
        guard let out = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: outCapacity) else { return }
        var fed = false
        var convError: NSError?
        converter.convert(to: out, error: &convError) { _, outStatus in
            if fed {
                outStatus.pointee = .noDataNow
                return nil
            }
            fed = true
            outStatus.pointee = .haveData
            return pcm
        }
        if convError == nil, out.frameLength > 0 {
            onBuffer(out)
        }
    }
}
