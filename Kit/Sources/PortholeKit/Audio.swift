import AVFoundation
import Foundation

/// Decodes Opus with the system codec and plays it with as little buffering as stays smooth.
final class Audio: @unchecked Sendable {
    private var engine: AVAudioEngine?
    private var converter: AVAudioConverter?
    private var packet: AVAudioCompressedBuffer?
    private var pcm: AVAudioPCMBuffer?
    private var ring = Ring(capacity: 1)
    /// Gets the left channel of everything that arrives, for measuring. Set before starting.
    var onSound: (@Sendable ([Float]) -> Void)?
    private var watching: [NSObjectProtocol] = []

    /// Sets up decoding. Returns the format it produces, or nil without a system Opus decoder.
    @discardableResult
    func prepare(sampleRate: Double, framesPerPacket: UInt32) -> AVAudioFormat? {
        var opus = AudioStreamBasicDescription(
            mSampleRate: sampleRate, mFormatID: kAudioFormatOpus, mFormatFlags: 0, mBytesPerPacket: 0,
            mFramesPerPacket: framesPerPacket, mBytesPerFrame: 0, mChannelsPerFrame: 2, mBitsPerChannel: 0, mReserved: 0)
        guard let source = AVAudioFormat(streamDescription: &opus),
              let output = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 2),
              let converter = AVAudioConverter(from: source, to: output) else {
            Stream.log?("no sound: Opus isn't available")
            return nil
        }
        self.converter = converter
        packet = AVAudioCompressedBuffer(format: source, packetCapacity: 1, maximumPacketSize: 4000)
        pcm = AVAudioPCMBuffer(pcmFormat: output, frameCapacity: max(framesPerPacket, 5760))
        return output
    }

    func start(sampleRate: Double, framesPerPacket: UInt32) {
        guard let output = prepare(sampleRate: sampleRate, framesPerPacket: framesPerPacket) else { return }
        let ring = Ring(capacity: Int(sampleRate / 4))
        self.ring = ring

        let engine = AVAudioEngine()
        let node = AVAudioSourceNode(format: output) { _, _, frames, list in
            let buffers = UnsafeMutableAudioBufferListPointer(list)
            ring.read(into: buffers.map { $0.mData!.assumingMemoryBound(to: Float.self) }, count: Int(frames))
            return noErr
        }
        engine.attach(node)
        engine.connect(node, to: engine.mainMixerNode, format: output)
        do {
            #if !os(macOS)
            // Playing and recording together lets dictation run without interrupting the sound.
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playAndRecord, mode: .default, options: [.mixWithOthers, .defaultToSpeaker, .allowBluetoothA2DP])
            try session.setPreferredIOBufferDuration(0.005)
            try session.setActive(true)
            #endif
            try engine.start()
            self.engine = engine
            keepPlaying(engine)
        } catch {
            Stream.log?("no sound: \(error.localizedDescription)")
        }
    }

    /// Putting in AirPods or taking a call stops the engine, and nothing starts it again by itself.
    private func keepPlaying(_ engine: AVAudioEngine) {
        let resume: @Sendable (Notification) -> Void = { _ in
            guard !engine.isRunning else { return }
            #if !os(macOS)
            try? AVAudioSession.sharedInstance().setActive(true)
            #endif
            do { try engine.start() } catch { Stream.log?("sound stopped: \(error.localizedDescription)") }
        }
        watching = [NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main, using: resume)]
        #if !os(macOS)
        watching.append(NotificationCenter.default.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { note in
            if note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt == AVAudioSession.InterruptionType.ended.rawValue { resume(note) }
        })
        #endif
    }

    func stop() {
        watching.forEach(NotificationCenter.default.removeObserver)
        watching = []
        engine?.stop()
        (engine, converter, packet, pcm) = (nil, nil, nil, nil)
    }

    func play(_ data: UnsafeRawBufferPointer) {
        guard let pcm = decompress(data), let channels = pcm.floatChannelData else { return }
        ring.write([channels[0], channels[1]], count: Int(pcm.frameLength))
        onSound?(Array(UnsafeBufferPointer(start: channels[0], count: Int(pcm.frameLength))))
    }

    /// The left channel of one packet, for tests.
    func decode(_ data: UnsafeRawBufferPointer) -> [Float] {
        guard let pcm = decompress(data), let channels = pcm.floatChannelData else { return [] }
        return Array(UnsafeBufferPointer(start: channels[0], count: Int(pcm.frameLength)))
    }

    private func decompress(_ data: UnsafeRawBufferPointer) -> AVAudioPCMBuffer? {
        guard let converter, let packet, let pcm, data.count <= packet.maximumPacketSize else { return nil }
        packet.data.copyMemory(from: data.baseAddress!, byteCount: data.count)
        packet.byteLength = UInt32(data.count)
        packet.packetCount = 1
        packet.packetDescriptions?.pointee = AudioStreamPacketDescription(mStartOffset: 0, mVariableFramesInPacket: 0, mDataByteSize: UInt32(data.count))
        var given = false
        var error: NSError?
        pcm.frameLength = 0
        nonisolated(unsafe) let input = packet
        withUnsafeMutablePointer(to: &given) { given in
            nonisolated(unsafe) let given = given
            _ = converter.convert(to: pcm, error: &error) { _, status in
                if given.pointee { status.pointee = .noDataNow; return nil }
                given.pointee = true
                status.pointee = .haveData
                return input
            }
        }
        return error == nil && pcm.frameLength > 0 ? pcm : nil
    }

    /// Holds a little sound so uneven network arrival isn't heard, and drops any that piles up.
    final class Ring: @unchecked Sendable {
        private let lock = NSLock()
        private var storage: [[Float]]
        private let capacity: Int
        private var head = 0
        private(set) var count = 0
        private var filling = true
        /// 30 ms to begin, never more than 90 ms behind.
        private var cushion: Int { capacity * 12 / 100 }
        private var limit: Int { capacity * 36 / 100 }

        init(capacity: Int) {
            self.capacity = capacity
            storage = [[Float](repeating: 0, count: capacity), [Float](repeating: 0, count: capacity)]
        }

        func write(_ source: [UnsafeMutablePointer<Float>], count frames: Int) {
            lock.withLock {
                guard frames <= capacity else { return }
                if count + frames > limit {
                    let excess = min(count, count + frames - cushion)
                    head = (head + excess) % capacity
                    count -= excess
                }
                let tail = (head + count) % capacity
                for channel in 0..<2 {
                    for i in 0..<frames { storage[channel][(tail + i) % capacity] = source[channel][i] }
                }
                count += frames
                if count >= cushion { filling = false }
            }
        }

        func read(into out: [UnsafeMutablePointer<Float>], count frames: Int) {
            lock.withLock {
                let ready = filling ? 0 : min(frames, count)
                for channel in out.indices {
                    for i in 0..<ready { out[channel][i] = storage[min(channel, 1)][(head + i) % capacity] }
                    for i in ready..<frames { out[channel][i] = 0 }
                }
                head = (head + ready) % capacity
                count -= ready
                if ready < frames { filling = true }
            }
        }
    }
}
