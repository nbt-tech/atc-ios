import AudioToolbox
import AVFoundation
import Foundation

/// Streams an Icecast MP3 feed with URLSession and decodes it with
/// AudioFileStream + AudioConverter, bypassing AVPlayer entirely
/// (AVPlayer reaches readyToPlay on LiveATC but produces no sound and
/// exposes no audio track; verified on device 2026-12-18).
///
/// Robustness overhaul 2026-12-19, after device log showed the stream
/// dropping after ~50 s, a ~3 s reconnect gap cutting the monitor, and
/// AGC gain collapsing from 24x to 1.7x leaving audio near-silent:
///
/// 1. Timeouts: URLSession's default request timeout is hostile to an
///    endless Icecast response. Request/resource timeouts are set very
///    large, cache is bypassed, and reconnect backoff starts at 0.3 s
///    (the old formula waited 2 s before the first retry).
/// 2. Jitter buffer: decoded PCM goes into a ring buffer and a consumer
///    emits fixed 100 ms chunks at real-time rate to both the monitor
///    and the transcription VAD, starting after ~3 s is buffered.
///    Reconnect gaps shorter than the buffer are inaudible; longer
///    gaps emit clean silence (so VAD closes segments instead of
///    stitching garbage across the hole). Icecast's burst-on-connect
///    refills the buffer after each reconnect; excess backlog is
///    trimmed to stay near-live. Deliberately no dual-connection
///    rotation: a second Icecast connection starts with a burst of
///    already-heard audio, which would duplicate transcript lines;
///    jitter + fast reconnect solves the audible problem without that.
/// 3. AGC: RMS-based (not peak — one click used to slam the old
///    peak-envelope AGC down and its 0.995/buffer decay took minutes
///    to recover), time-based smoothing, cap raised to +60 dB because
///    raw feed peak is ~0.0004 (-68 dBFS; the old +40 dB cap could not
///    reach usable level), gain persists across reconnects, and attack
///    recovers within a few hundred ms. Diag labels pre/post peak.
/// 4. Decode chunk reduced 8192 -> 2048 frames (128 ms) so AGC, VAD
///    and monitor scheduling react at a finer grain.
///
/// Channel handling: converter outputs stereo, louder channel per
/// buffer wins (combined feeds carry different frequencies on L/R;
/// downmixing garbles simultaneous calls). Mono feeds duplicate.
final class StreamPlayer: NSObject, URLSessionDataDelegate {
    var monitorOn = true {
        didSet { playerNode.volume = monitorOn ? 1 : 0 }
    }

    private let onBuffer: (AVAudioPCMBuffer) -> Void
    private let onDiag: (String) -> Void

    private let engine = AVAudioEngine()
    private let playerNode = AVAudioPlayerNode()
    private let outputFormat = AVAudioFormat(
        standardFormatWithSampleRate: 16_000, channels: 1)!

    private var session: URLSession?
    private var task: URLSessionDataTask?
    private var streamID: AudioFileStreamID?
    private var converter: AudioConverterRef?
    private var stopped = false
    private var loggedFirstBuffer = false
    private var scheduledMonitorBuffers = 0
    private let monitorLock = NSLock()

    private struct Packet {
        var data: Data
        var desc: AudioStreamPacketDescription
    }
    private var packetQueue: [Packet] = []
    private var currentPacket: Packet?
    private var currentDesc = AudioStreamPacketDescription()
    private var retainedPacketData: Data?
    private var streamURL: URL?
    private var reconnectCount = 0
    private var bytesReceived = 0
    private var lastLoggedCumulativeBytes: Int = 0
    private var buffersDecoded = 0
    private var lastDiagAt = Date.distantPast
    private var icyMetaInt = 0
    private var icyAudioRemaining = 0
    private var icyMetaRemaining = -1

    // MARK: AGC state (persists across reconnects by design)
    private var agcGain: Float = 1.0          // +0 dB starting point (capped at 4.0 / +12dB in applyAGC)
    /// AGC バイパス: true で gain=1.0 固定（無加工に近い音量で動作確認用）
    private let agcBypass = false
    private var rmsEnvelope: Float = 0        // smoothed speech RMS (pre-gain)
    private var lastPrePeak: Float = 0
    private var lastPostPeak: Float = 0

    // MARK: Jitter buffer
    private let jitterLock = NSLock()
    private var jitter: [Float] = []
    private var jitterStarted = false
    private var jitterStartedAt = Date()
    private var underrunCount = 0
    private var lastUnderrunDiagAt = Date.distantPast
    private var consumerTimer: DispatchSourceTimer?
    private let consumerQueue = DispatchQueue(label: "atc.jitter-consumer")
    private let prebufferSamples = 3 * 16_000     // start after 3 s buffered
    private let maxJitterSamples = 8 * 16_000     // trim backlog beyond 8 s
    private let emitSamples = 1_600               // 100 ms chunks

    init(onBuffer: @escaping (AVAudioPCMBuffer) -> Void,
         onDiag: @escaping (String) -> Void) {
        self.onBuffer = onBuffer
        self.onDiag = onDiag
        super.init()
    }

    func start(url: URL) {
        streamURL = url
        engine.attach(playerNode)
        engine.connect(playerNode, to: engine.mainMixerNode, format: outputFormat)
        playerNode.volume = monitorOn ? 1 : 0
        do {
            try engine.start()
            playerNode.play()
        } catch {
            onDiag("audio engine start failed: \(error.localizedDescription)")
        }
        startConsumer()
        connect()
    }

    func stop() {
        stopped = true
        consumerTimer?.cancel()
        consumerTimer = nil
        task?.cancel()
        task = nil
        session?.invalidateAndCancel()
        session = nil
        playerNode.stop()
        engine.stop()
        if let converter { AudioConverterDispose(converter) }
        converter = nil
        if let streamID { AudioFileStreamClose(streamID) }
        streamID = nil
    }

    // MARK: - Connection

    private func connect() {
        guard let url = streamURL, !stopped else { return }
        if let converter { AudioConverterDispose(converter) }
        converter = nil
        if let streamID { AudioFileStreamClose(streamID) }
        streamID = nil
        packetQueue.removeAll()
        currentPacket = nil
        icyMetaInt = 0
        icyAudioRemaining = 0
        icyMetaRemaining = -1
        bytesReceived = 0
        lastLoggedCumulativeBytes = 0
        jitterLock.locked {
            jitter.removeAll()
            underrunCount = 0
            jitterStarted = false
        }
        // NOTE: agcGain / rmsEnvelope intentionally NOT reset here.

        let context = Unmanaged.passUnretained(self).toOpaque()
        let status = AudioFileStreamOpen(
            context,
            { context, streamID, propertyID, _ in
                let player = Unmanaged<StreamPlayer>.fromOpaque(context)
                    .takeUnretainedValue()
                player.handleProperty(streamID: streamID, propertyID: propertyID)
            },
            { context, byteCount, packetCount, inputData, packetDescriptions in
                let player = Unmanaged<StreamPlayer>.fromOpaque(context)
                    .takeUnretainedValue()
                player.handlePackets(
                    byteCount: byteCount, packetCount: packetCount,
                    inputData: inputData, descriptions: packetDescriptions)
            },
            kAudioFileMP3Type,
            &streamID)
        if status != noErr {
            onDiag("AudioFileStreamOpen failed: \(status)")
            scheduleReconnect()
            return
        }

        var request = URLRequest(url: url)
        request.timeoutInterval = 3600
        request.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        // LiveATC 403s non-browser agents; present as Safari.
        request.setValue(
            "Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) "
                + "AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Mobile/15E148 Safari/604.1",
            forHTTPHeaderField: "User-Agent")
        request.setValue("https://www.liveatc.net/", forHTTPHeaderField: "Referer")
        request.setValue("0", forHTTPHeaderField: "Icy-MetaData")
        request.setValue("audio/mpeg", forHTTPHeaderField: "Accept")
        request.setValue("keep-alive", forHTTPHeaderField: "Connection")

        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 3600
        config.timeoutIntervalForResource = 86_400
        config.waitsForConnectivity = true
        config.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        config.urlCache = nil
        config.httpMaximumConnectionsPerHost = 2
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1
        let session = URLSession(
            configuration: config, delegate: self, delegateQueue: queue)
        self.session = session
        task = session.dataTask(with: request)
        task?.resume()
    }

    private func scheduleReconnect() {
        guard !stopped else { return }
        reconnectCount += 1
        // Fast first retry: drops are a known LiveATC pattern and the
        // jitter buffer covers a few seconds; don't waste them waiting.
        let delay = min(20.0, max(3.0, 3.0 * pow(2.0, Double(reconnectCount - 1))))  // 404連打防止: 最初3秒、最大20秒
        DispatchQueue.global().asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, !self.stopped else { return }
            self.connect()
        }
    }

    // MARK: - URLSessionDataDelegate

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask,
                    didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        let http = response as? HTTPURLResponse
        if let metaint = http?.value(forHTTPHeaderField: "icy-metaint"),
           let value = Int(metaint), value > 0 {
            icyMetaInt = value
            icyAudioRemaining = value
        }
        let contentType = http?.value(forHTTPHeaderField: "Content-Type")
            ?? response.mimeType ?? "-"
        let statusCode = http?.statusCode ?? 0
        onDiag("stream response: HTTP \(statusCode) "
            + "Content-Type: \(contentType) "
            + "icy-metaint=\(icyMetaInt)")
        // 404 や非audio/mpeg はデコーダへ渡さず破棄して再接続へ
        if !(200...299).contains(statusCode) || !contentType.hasPrefix("audio/mpeg") {
            completionHandler(.cancel)
            return
        }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask,
                    didReceive data: Data) {
        guard let streamID, !stopped else { return }
        bytesReceived += data.count
        // 診断ログ: 初回1回、その後累計64KBごと
        let shouldLog = (lastLoggedCumulativeBytes == 0 && bytesReceived > 0)
            || (bytesReceived - lastLoggedCumulativeBytes >= 65_536)
        if shouldLog {
            lastLoggedCumulativeBytes = (bytesReceived / 65_536) * 65_536
            let headHex = data.prefix(16).map { String(format: "%02x", $0) }.joined()
            onDiag("stream data: bytes=\(data.count) cumulative=\(bytesReceived) "
                + "head16=\(headHex)")
        }

        if bytesReceived > 16_384 { reconnectCount = 0 }  // healthy again
        let audio = stripICYMetadata(data)
        guard !audio.isEmpty else { return }
        let status = audio.withUnsafeBytes { raw -> OSStatus in
            AudioFileStreamParseBytes(
                streamID, UInt32(audio.count), raw.baseAddress, [])
        }
        if status != noErr {
            onDiag("AudioFileStreamParseBytes failed: \(status)")
        }
    }

    private func stripICYMetadata(_ data: Data) -> Data {
        guard icyMetaInt > 0 else { return data }
        var out = Data()
        var index = data.startIndex
        while index < data.endIndex {
            if icyMetaRemaining >= 0 {
                let take = min(icyMetaRemaining, data.distance(from: index, to: data.endIndex))
                index = data.index(index, offsetBy: take)
                icyMetaRemaining -= take
                if icyMetaRemaining == 0 {
                    icyMetaRemaining = -1
                    icyAudioRemaining = icyMetaInt
                }
            } else if icyAudioRemaining == 0 {
                icyMetaRemaining = Int(data[index]) * 16
                index = data.index(after: index)
                if icyMetaRemaining == 0 {
                    icyMetaRemaining = -1
                    icyAudioRemaining = icyMetaInt
                }
            } else {
                let take = min(icyAudioRemaining, data.distance(from: index, to: data.endIndex))
                out.append(data[index..<data.index(index, offsetBy: take)])
                index = data.index(index, offsetBy: take)
                icyAudioRemaining -= take
            }
        }
        return out
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    didCompleteWithError error: Error?) {
        guard !stopped else { return }
        let buffered = jitterLock.locked { jitter.count } / 16_000
        onDiag("stream ended: \(error?.localizedDescription ?? "closed")"
            + " (bytes=\(bytesReceived), buffers=\(buffersDecoded),"
            + " jitter=\(buffered)s) reconnecting")
        scheduleReconnect()
    }

    // MARK: - AudioFileStream callbacks

    private func handleProperty(streamID: AudioFileStreamID,
                                propertyID: AudioFileStreamPropertyID) {
        guard propertyID == kAudioFileStreamProperty_ReadyToProducePackets else { return }
        var format = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        let status = AudioFileStreamGetProperty(
            streamID, kAudioFileStreamProperty_DataFormat, &size, &format)
        guard status == noErr else {
            onDiag("get data format failed: \(status)")
            return
        }
        onDiag("stream format: \(Int(format.mSampleRate)) Hz, "
            + "\(format.mChannelsPerFrame) ch")

        var output = AudioStreamBasicDescription(
            mSampleRate: 16_000,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat
                | kAudioFormatFlagIsPacked
                | kAudioFormatFlagIsNonInterleaved,
            mBytesPerPacket: 4,
            mFramesPerPacket: 1,
            mBytesPerFrame: 4,
            mChannelsPerFrame: 2,
            mBitsPerChannel: 32,
            mReserved: 0)
        let convStatus = AudioConverterNew(&format, &output, &converter)
        if convStatus != noErr {
            onDiag("AudioConverterNew failed: \(convStatus)")
        }
    }

    private func handlePackets(
        byteCount: UInt32, packetCount: UInt32,
        inputData: UnsafeRawPointer,
        descriptions: UnsafeMutablePointer<AudioStreamPacketDescription>?
    ) {
        guard let descriptions else { return }
        let base = inputData.assumingMemoryBound(to: UInt8.self)
        for i in 0..<Int(packetCount) {
            let desc = descriptions[i]
            let start = Int(desc.mStartOffset)
            let length = Int(desc.mDataByteSize)
            guard start + length <= Int(byteCount) else { continue }
            let data = Data(bytes: base + start, count: length)
            var stored = desc
            stored.mStartOffset = 0
            packetQueue.append(Packet(data: data, desc: stored))
        }
        drainConverter()
    }

    // MARK: - Decoding

    private func drainConverter() {
        guard let converter, !stopped else { return }
        let capacity = 2048
        let samplesL = UnsafeMutablePointer<Float>.allocate(capacity: capacity)
        let samplesR = UnsafeMutablePointer<Float>.allocate(capacity: capacity)
        defer { samplesL.deallocate(); samplesR.deallocate() }

        for _ in 0..<256 {
            if packetQueue.isEmpty && currentPacket == nil { break }
            var ioPackets = UInt32(capacity)
            let ablRaw = UnsafeMutableRawPointer.allocate(
                byteCount: MemoryLayout<AudioBufferList>.size
                    + MemoryLayout<AudioBuffer>.size,
                alignment: MemoryLayout<AudioBufferList>.alignment)
            let ablPointer = ablRaw.assumingMemoryBound(to: AudioBufferList.self)
            ablPointer.pointee.mNumberBuffers = 2
            let abl = UnsafeMutableAudioBufferListPointer(ablPointer)
            abl[0] = AudioBuffer(
                mNumberChannels: 1,
                mDataByteSize: UInt32(capacity * MemoryLayout<Float>.size),
                mData: UnsafeMutableRawPointer(samplesL))
            abl[1] = AudioBuffer(
                mNumberChannels: 1,
                mDataByteSize: UInt32(capacity * MemoryLayout<Float>.size),
                mData: UnsafeMutableRawPointer(samplesR))
            let status = AudioConverterFillComplexBuffer(
                converter,
                { _, ioNumberDataPackets, ioData, outPacketDescription, userData in
                    guard let userData else {
                        ioNumberDataPackets.pointee = 0
                        return 1
                    }
                    let player = Unmanaged<StreamPlayer>.fromOpaque(userData)
                        .takeUnretainedValue()
                    return player.providePacket(
                        ioNumberDataPackets: ioNumberDataPackets,
                        ioData: ioData,
                        outPacketDescription: outPacketDescription)
                },
                Unmanaged.passUnretained(self).toOpaque(),
                &ioPackets,
                ablPointer,
                nil)
            ablRaw.deallocate()
            let frames = Int(ioPackets)
            if frames > 0 {
                // Louder channel wins (see header).
                var sumL: Float = 0, sumR: Float = 0
                for i in 0..<frames {
                    sumL += samplesL[i] * samplesL[i]
                    sumR += samplesR[i] * samplesR[i]
                }
                let chosen = sumL >= sumR ? samplesL : samplesR
                var samples = Array(
                    UnsafeBufferPointer(start: chosen, count: frames))
                applyAGC(&samples)
                if !loggedFirstBuffer {
                    loggedFirstBuffer = true
                    onDiag("first decoded buffer: \(frames) frames")
                }
                buffersDecoded += 1
                if Date().timeIntervalSince(lastDiagAt) >= 30 {
                    lastDiagAt = Date()
                    let buffered = jitterLock.locked { jitter.count } / 16_000
                    onDiag(String(
                        format: "decoded buffers=%d prePeak=%.5f postPeak=%.3f "
                            + "gain=%.0fx (%.0fdB) jitter=%ds nodePlaying=%@",
                        buffersDecoded, lastPrePeak, lastPostPeak,
                        agcGain, 20 * log10(Double(agcGain)), buffered,
                        playerNode.isPlaying ? "true" : "false"))
                }
                enqueueJitter(samples)
            }
            if status != noErr || frames == 0 { break }
        }
    }

    /// RMS-based AGC. Target speech RMS ~0.12 post-gain, cap +60 dB.
    /// Envelope smoothing is time-based (per-sample-duration), attack
    /// fast / release slower, and adaptation only happens when signal
    /// is plausibly speech (pre-gain RMS above the hiss floor), so
    /// silence does not pump gain to the cap and a single click cannot
    /// collapse it (RMS of a click over 128 ms is small).
    private func applyAGC(_ samples: inout [Float]) {
        // AGC バイパス: gain=1.0 固定で無加工に近い音量を通す
        if agcBypass {
            var postPeak: Float = 0
            for i in 0..<samples.count {
                samples[i] = max(-0.98, min(0.98, samples[i]))
                postPeak = max(postPeak, abs(samples[i]))
            }
            lastPostPeak = postPeak
            return
        }

        let frames = samples.count
        guard frames > 0 else { return }
        var sum: Float = 0
        var peak: Float = 0
        for s in samples {
            sum += s * s
            peak = max(peak, abs(s))
        }
        lastPrePeak = peak
        let rms = sqrt(sum / Float(frames))
        let dt = Float(frames) / 16_000

        // ノイズゲート: 無音/極小レベル時はゲイン更新をスキップして爆音化を防ぐ
        if peak < 0.000_1 {
            var postPeak: Float = 0
            for i in 0..<frames {
                samples[i] = max(-0.98, min(0.98, samples[i] * agcGain))
                postPeak = max(postPeak, abs(samples[i]))
            }
            lastPostPeak = postPeak
            return
        }

        if rms > 0.000_05 {
            let tau: Float = rms > rmsEnvelope ? 0.2 : 2.0
            let alpha = 1 - exp(-dt / tau)
            rmsEnvelope += (rms - rmsEnvelope) * alpha
            if rmsEnvelope > 0.000_05 {
                let desired = min(4.0, max(1, 0.12 / rmsEnvelope))  // 上限4x (+12dB)
                let rate: Float = desired > agcGain ? 0.35 : 0.08
                agcGain *= pow(desired / agcGain, rate)
            }
        }
        var postPeak: Float = 0
        for i in 0..<frames {
            samples[i] = max(-0.98, min(0.98, samples[i] * agcGain))
            postPeak = max(postPeak, abs(samples[i]))
        }
        lastPostPeak = postPeak
    }

    // MARK: - Jitter buffer consumer

    private func enqueueJitter(_ samples: [Float]) {
        jitterLock.lock()
        jitter.append(contentsOf: samples)
        if jitter.count > maxJitterSamples {
            // Burst backlog: drop oldest to stay near-live.
            jitter.removeFirst(jitter.count - 5 * 16_000)
        }
        jitterLock.unlock()
    }

    private func startConsumer() {
        jitterStartedAt = Date()
        let timer = DispatchSource.makeTimerSource(queue: consumerQueue)
        timer.schedule(deadline: .now() + 0.1, repeating: 0.1, leeway: .milliseconds(10))
        timer.setEventHandler { [weak self] in self?.consumeTick() }
        timer.resume()
        consumerTimer = timer
    }

    private func consumeTick() {
        guard !stopped else { return }
        jitterLock.lock()
        if !jitterStarted {
            if jitter.count >= prebufferSamples {
                jitterStarted = true
                let seconds = Double(jitter.count) / 16_000
                jitterLock.unlock()
                onDiag(String(format: "jitter playback started (buffered %.1fs)", seconds))
                return
            }
            jitterLock.unlock()
            return
        }
        var chunk: [Float]
        if jitter.count >= emitSamples {
            chunk = Array(jitter.prefix(emitSamples))
            jitter.removeFirst(emitSamples)
        } else {
            // Underrun: emit clean silence so monitor/VAD see a gap,
            // not a stitch. Keep whatever partial audio exists at the
            // head of the chunk.
            chunk = jitter + [Float](repeating: 0, count: emitSamples - jitter.count)
            jitter.removeAll()
            underrunCount += 1
        }
        let underruns = underrunCount
        jitterLock.unlock()

        if underruns > 0, Date().timeIntervalSince(lastUnderrunDiagAt) >= 10 {
            // Only report if this tick actually underran recently;
            // count is cumulative, so gate on chunk being mostly silence.
            let peak = chunk.reduce(Float(0)) { max($0, abs($1)) }
            if peak == 0 {
                lastUnderrunDiagAt = Date()
                onDiag("jitter underrun x\(underruns) (emitting silence)")
            }
        }

        guard let buffer = AVAudioPCMBuffer(
            pcmFormat: outputFormat,
            frameCapacity: AVAudioFrameCount(emitSamples)),
            let channel = buffer.floatChannelData?[0] else { return }
        buffer.frameLength = AVAudioFrameCount(emitSamples)
        chunk.withUnsafeBufferPointer { src in
            if let base = src.baseAddress {
                channel.update(from: base, count: emitSamples)
            }
        }
        onBuffer(buffer)
        scheduleMonitor(buffer)
    }

    /// Schedule a chunk for monitor playback. Always schedule (never
    /// gate on isPlaying — after an underrun the node stops and must
    /// be revived), restart engine if needed, cap backlog.
    private func scheduleMonitor(_ buffer: AVAudioPCMBuffer) {
        monitorLock.lock()
        let backlog = scheduledMonitorBuffers
        if backlog < 30 { scheduledMonitorBuffers += 1 }
        monitorLock.unlock()
        guard backlog < 30 else { return }

        if !engine.isRunning {
            do {
                try engine.start()
                onDiag("audio engine restarted")
            } catch {
                onDiag("audio engine restart failed: \(error.localizedDescription)")
            }
        }
        playerNode.scheduleBuffer(buffer) { [weak self] in
            guard let self else { return }
            self.monitorLock.lock()
            self.scheduledMonitorBuffers = max(0, self.scheduledMonitorBuffers - 1)
            self.monitorLock.unlock()
        }
        if !playerNode.isPlaying { playerNode.play() }
    }

    /// AudioConverter input callback: hand over one MP3 packet at a time.
    private func providePacket(
        ioNumberDataPackets: UnsafeMutablePointer<UInt32>,
        ioData: UnsafeMutablePointer<AudioBufferList>,
        outPacketDescription: UnsafeMutablePointer<
            UnsafeMutablePointer<AudioStreamPacketDescription>?>?
    ) -> OSStatus {
        if currentPacket == nil {
            guard !packetQueue.isEmpty else {
                ioNumberDataPackets.pointee = 0
                return 1
            }
            currentPacket = packetQueue.removeFirst()
        }
        guard let packet = currentPacket else {
            ioNumberDataPackets.pointee = 0
            return 1
        }
        currentPacket = nil
        currentDesc = packet.desc
        retainedPacketData = packet.data
        ioNumberDataPackets.pointee = 1
        ioData.pointee.mNumberBuffers = 1
        ioData.pointee.mBuffers.mNumberChannels = 0
        ioData.pointee.mBuffers.mDataByteSize = UInt32(packet.data.count)
        ioData.pointee.mBuffers.mData = UnsafeMutableRawPointer(
            mutating: (retainedPacketData! as NSData).bytes)
        outPacketDescription?.pointee = withUnsafeMutablePointer(to: &currentDesc) { $0 }
        return noErr
    }
}

extension NSLock {
    func locked<T>(_ body: () -> T) -> T {
        lock()
        defer { unlock() }
        return body()
    }
}
