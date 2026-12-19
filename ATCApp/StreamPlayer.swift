import AudioToolbox
import AVFoundation
import Foundation

/// Streams an Icecast MP3 feed with URLSession and decodes it with
/// AudioFileStream + AudioConverter, bypassing AVPlayer entirely.
///
/// Why not AVPlayer: on LiveATC it reaches readyToPlay with rate 1.0 but
/// produces no sound and exposes no audio track to tap (verified on device
/// 2026-12-18). URLSession with a Safari User-Agent gets a clean 200
/// audio/mpeg, so we decode the MP3 ourselves.
///
/// Output is 16 kHz mono float32 PCM: ideal for WhisperKit and
/// fine for monitor playback.
///
/// Channel handling: the converter outputs stereo and we keep the
/// louder channel per buffer instead of downmixing. Combined LiveATC
/// feeds carry different frequencies on L/R, so a downmix garbles
/// simultaneous calls into each other; louder-channel selection lets
/// one call win cleanly. Mono feeds are duplicated to both channels
/// by the converter, so this is a no-op for them.
///
/// Gain: device test 2026-12-19 showed decoded peak ~0.0003 (-70 dB),
/// far too quiet for the monitor and for Whisper/VAD. An AGC below
/// normalizes toward peak ~0.6 with up to +40 dB, smoothed, and holds
/// gain during silence so hiss is not pumped up between calls.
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
    /// Monitor buffers currently queued on the player node. If decoding
    /// bursts ahead of playback (reconnect catch-up), scheduling without
    /// a cap makes the monitor lag further and further behind live.
    private var scheduledMonitorBuffers = 0
    private let monitorLock = NSLock()

    private struct Packet {
        var data: Data
        var desc: AudioStreamPacketDescription
    }
    private var packetQueue: [Packet] = []
    private var currentPacket: Packet?
    private var currentDesc = AudioStreamPacketDescription()
    /// Retains the packet bytes the converter is reading; the raw pointer
    /// handed out in providePacket must stay valid until the next packet.
    private var retainedPacketData: Data?
    private var streamURL: URL?
    private var reconnectCount = 0
    private var bytesReceived = 0
    private var buffersDecoded = 0
    // AGC state (see header). Start at +26 dB: raw LiveATC level is
    // consistently very low, and adapting from 1x would leave the
    // first seconds inaudible.
    private var agcGain: Float = 20
    private var peakEnvelope: Float = 0
    private var lastDiagAt = Date.distantPast
    // ICY metadata stripping state (some Icecast servers insert metadata
    // blocks into the MP3 stream despite Icy-MetaData: 0).
    private var icyMetaInt = 0
    private var icyAudioRemaining = 0
    private var icyMetaRemaining = -1 // -1: in audio, >=0: skipping metadata

    init(onBuffer: @escaping (AVAudioPCMBuffer) -> Void,
         onDiag: @escaping (String) -> Void) {
        self.onBuffer = onBuffer
        self.onDiag = onDiag
        super.init()
    }

    func start(url: URL) {
        streamURL = url
        // Monitor playback graph.
        engine.attach(playerNode)
        engine.connect(playerNode, to: engine.mainMixerNode, format: outputFormat)
        playerNode.volume = monitorOn ? 1 : 0
        do {
            try engine.start()
            playerNode.play()
        } catch {
            onDiag("audio engine start failed: \(error.localizedDescription)")
        }

        // MP3 parser.
        connect()
    }

    private func connect() {
        guard let url = streamURL, !stopped else { return }
        // Fresh parser/converter per connection.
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
            return
        }

        var request = URLRequest(url: url)
        // LiveATC 403s non-browser agents; present as Safari.
        request.setValue(
            "Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) "
                + "AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Mobile/15E148 Safari/604.1",
            forHTTPHeaderField: "User-Agent")
        request.setValue("https://www.liveatc.net/", forHTTPHeaderField: "Referer")
        request.setValue("0", forHTTPHeaderField: "Icy-MetaData")
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1
        let session = URLSession(
            configuration: .default, delegate: self, delegateQueue: queue)
        self.session = session
        task = session.dataTask(with: request)
        task?.resume()
    }

    func stop() {
        stopped = true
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
        onDiag("stream response: \(http?.statusCode ?? 0) \(response.mimeType ?? "-")"
            + " icy-metaint=\(icyMetaInt)")
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask,
                    didReceive data: Data) {
        guard let streamID, !stopped else { return }
        bytesReceived += data.count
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
                // Skipping a metadata block; first byte was its length/16.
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
        reconnectCount += 1
        onDiag("stream ended: \(error?.localizedDescription ?? "closed")"
            + " (bytes=\(bytesReceived), buffers=\(buffersDecoded))"
            + " reconnecting #\(reconnectCount)")
        let delay = min(15.0, 1.0 * pow(2.0, Double(min(reconnectCount, 4))))
        DispatchQueue.global().asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, !self.stopped else { return }
            self.connect()
        }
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
            + "\(format.mChannelsPerFrame) ch, formatID \(format.mFormatID)")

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
        let capacity = 8192
        let samplesL = UnsafeMutablePointer<Float>.allocate(capacity: capacity)
        let samplesR = UnsafeMutablePointer<Float>.allocate(capacity: capacity)
        defer { samplesL.deallocate(); samplesR.deallocate() }

        for _ in 0..<64 {
            if packetQueue.isEmpty && currentPacket == nil { break }
            var ioPackets = UInt32(capacity)
            // AudioBufferList has room for one AudioBuffer inline; allocate
            // raw storage for the second. (AudioBufferList.allocate's
            // UnsafeMutableAudioBufferListPointer has no deallocate().)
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
            if frames > 0,
               let buffer = AVAudioPCMBuffer(
                   pcmFormat: outputFormat, frameCapacity: AVAudioFrameCount(frames)),
               let channel = buffer.floatChannelData?[0] {
                buffer.frameLength = AVAudioFrameCount(frames)
                // Louder channel wins (see header).
                var sumL: Float = 0, sumR: Float = 0
                for i in 0..<frames {
                    sumL += samplesL[i] * samplesL[i]
                    sumR += samplesR[i] * samplesR[i]
                }
                channel.update(from: sumL >= sumR ? samplesL : samplesR,
                               count: frames)
                applyAGC(channel, frames: frames)
                if !loggedFirstBuffer {
                    loggedFirstBuffer = true
                    onDiag("first decoded buffer: \(frames) frames")
                }
                buffersDecoded += 1
                if Date().timeIntervalSince(lastDiagAt) >= 30 {
                    lastDiagAt = Date()
                    var peak: Float = 0
                    for i in 0..<frames { peak = max(peak, abs(channel[i])) }
                    onDiag("decoded buffers=\(buffersDecoded) peak=\(peak) "
                        + "gain=\(String(format: "%.1f", agcGain))x "
                        + "nodePlaying=\(playerNode.isPlaying) engine=\(engine.isRunning)")
                }
                onBuffer(buffer)
                scheduleMonitor(buffer)
            }
            if status != noErr || frames == 0 { break }
        }
    }

    /// Automatic gain: normalize toward peak 0.6, max +40 dB (100x),
    /// smoothed so level does not pump within a call. Gain only adapts
    /// while signal is present and holds during silence, so background
    /// hiss between transmissions is not amplified up to speech level.
    /// Soft-clamps at 0.98 to avoid harsh clipping on sudden loud calls.
    private func applyAGC(_ samples: UnsafeMutablePointer<Float>, frames: Int) {
        var peak: Float = 0
        for i in 0..<frames { peak = max(peak, abs(samples[i])) }
        // Envelope: instant attack, slow decay (~seconds).
        peakEnvelope = max(peak, peakEnvelope * 0.995)
        if peakEnvelope > 0.0001 {
            let desired = min(100, max(1, 0.6 / peakEnvelope))
            // Fast attack when too loud, slow release when too quiet.
            let rate: Float = desired < agcGain ? 0.5 : 0.05
            agcGain += (desired - agcGain) * rate
        }
        for i in 0..<frames {
            samples[i] = max(-0.98, min(0.98, samples[i] * agcGain))
        }
    }

    /// Schedule a decoded buffer for monitor playback.
    ///
    /// Run #23's monitor went silent: after an underrun the player node
    /// stops, and nothing revived it reliably. So: always schedule
    /// (never gate on isPlaying), restart the engine if it stopped,
    /// call play() after scheduling, and cap the queued backlog so a
    /// decode burst cannot push the monitor seconds behind live audio.
    private func scheduleMonitor(_ buffer: AVAudioPCMBuffer) {
        monitorLock.lock()
        let backlog = scheduledMonitorBuffers
        if backlog < 40 { scheduledMonitorBuffers += 1 }
        monitorLock.unlock()
        guard backlog < 40 else { return }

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
                return 1 // no more data right now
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
