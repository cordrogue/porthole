import CMoonlight
import Foundation

public enum StreamEvent: Sendable, Equatable {
    case stage(String)
    case started
    case failed(String)
    /// `clean` means the computer ended the session on purpose.
    case ended(clean: Bool)
    case struggling(Bool)
}

/// A live connection carrying video, sound and input.
///
/// moonlight-common-c keeps its state in C globals, so a process can hold only one of these at a time.
/// Every window in the app draws from the same one.
public final class Stream: @unchecked Sendable {
    public let decoder: Decoder
    let audio = Audio()
    private let onEvent: @Sendable (StreamEvent) -> Void
    private let worker = DispatchQueue(label: "porthole.stream", qos: .userInteractive)
    private let lock = NSLock()
    private var running = false
    private var stopped = false

    /// The C callbacks carry no context pointer, so they find their stream here.
    nonisolated(unsafe) private static weak var current: Stream?
    nonisolated(unsafe) static var log: (@Sendable (String) -> Void)?

    public static func setLog(_ log: @escaping @Sendable (String) -> Void) { Self.log = log }

    public init(onFrame: @escaping @Sendable (Frame) -> Void, onEvent: @escaping @Sendable (StreamEvent) -> Void) {
        decoder = Decoder(onFrame: onFrame)
        self.onEvent = onEvent
    }

    /// Reports the sound that arrives, for measuring. Call before `start`.
    public func measureSound(_ heard: @escaping @Sendable ([Float]) -> Void) { audio.onSound = heard }

    /// Connects in the background. Watch `onEvent` for the outcome.
    public func start(client: HostClient, info: HostInfo, settings: StreamSettings, key: StreamKey, session: String) async {
        let address = await Route.resolve(client.host.address) ?? client.host.address
        worker.async { self.connect(address: address, info: info, settings: settings, key: key, session: session) }
    }

    private func connect(address: String, info: HostInfo, settings: StreamSettings, key: StreamKey, session: String) {
        guard !lock.withLock({ stopped }) else { return }
        GCM.install()
        PHSetLogSink { line in
            guard let line else { return }
            Stream.log?(String(cString: line).trimmingCharacters(in: .whitespacesAndNewlines))
        }
        Self.current = self

        let route = Route(address: address)
        var stream = STREAM_CONFIGURATION()
        LiInitializeStreamConfiguration(&stream)
        stream.width = Int32(settings.width)
        stream.height = Int32(settings.height)
        stream.fps = Int32(settings.fps)
        stream.bitrate = Int32(settings.megabits * 1000)
        stream.packetSize = route.packetSize
        stream.streamingRemotely = route.isRemote ? STREAM_CFG_REMOTE : STREAM_CFG_LOCAL
        stream.audioConfiguration = 0x3 << 16 | 2 << 8 | 0xCA // Stereo.
        stream.supportedVideoFormats = StreamSettings.formats(sharpText: settings.sharpText && Decoder.sharpTextWorks, host: info)
        stream.clientRefreshRateX100 = Int32(settings.fps * 100)
        stream.colorSpace = COLORSPACE_REC_709
        stream.colorRange = COLOR_RANGE_FULL
        stream.encryptionFlags = Int32(bitPattern: route.encryption)
        withUnsafeMutableBytes(of: &stream.remoteInputAesKey) { _ = key.key.copyBytes(to: $0) }
        withUnsafeMutableBytes(of: &stream.remoteInputAesIv) { _ = key.iv.copyBytes(to: $0) }
        Self.log?("route \(route), \(settings.width)x\(settings.height)@\(settings.fps), up to \(settings.megabits) Mbps, formats \(String(stream.supportedVideoFormats, radix: 16))")

        var listener = CONNECTION_LISTENER_CALLBACKS()
        LiInitializeConnectionCallbacks(&listener)
        listener.stageStarting = { stage in Stream.current?.onEvent(.stage(String(cString: LiGetStageName(stage)))) }
        listener.stageFailed = { stage, code in
            Stream.current?.onEvent(.failed("Couldn't start the stream (\(String(cString: LiGetStageName(stage))), \(code))."))
        }
        listener.connectionStarted = { Stream.current?.onEvent(.started) }
        listener.connectionTerminated = { code in
            Stream.log?("terminated \(code)")
            Stream.current?.onEvent(.ended(clean: code == ML_ERROR_GRACEFUL_TERMINATION))
        }
        listener.connectionStatusUpdate = { status in Stream.current?.onEvent(.struggling(status == CONN_STATUS_POOR)) }

        var video = DECODER_RENDERER_CALLBACKS()
        LiInitializeVideoCallbacks(&video)
        // Decoding is asynchronous, so frames can come straight from the receive thread with no queue between.
        video.capabilities = CAPABILITY_DIRECT_SUBMIT | CAPABILITY_REFERENCE_FRAME_INVALIDATION_HEVC
        video.setup = { format, width, height, _, _, _ in
            Stream.current?.decoder.prepare(format: format, width: Int(width), height: Int(height))
            return 0
        }
        video.submitDecodeUnit = { unit in
            guard let unit, let stream = Stream.current else { return DR_OK }
            return stream.decoder.submit(unit.pointee) ? DR_OK : DR_NEED_IDR
        }
        video.cleanup = { Stream.current?.decoder.finish() }

        var sound = AUDIO_RENDERER_CALLBACKS()
        LiInitializeAudioCallbacks(&sound)
        sound.capabilities = CAPABILITY_DIRECT_SUBMIT | CAPABILITY_SUPPORTS_ARBITRARY_AUDIO_DURATION
        sound.`init` = { _, config, _, _ in
            guard let config, let stream = Stream.current else { return -1 }
            // A silent stream beats no stream, so a sound failure doesn't stop the connection.
            stream.audio.start(sampleRate: Double(config.pointee.sampleRate), framesPerPacket: UInt32(config.pointee.samplesPerFrame))
            return 0
        }
        sound.cleanup = { Stream.current?.audio.stop() }
        sound.decodeAndPlaySample = { data, length in
            guard let data, length > 0 else { return }
            Stream.current?.audio.play(UnsafeRawBufferPointer(start: data, count: Int(length)))
        }

        let result = address.withCString { address in
            info.appVersion.withCString { app in
                info.gfeVersion.withCString { gfe in
                    session.withCString { url in
                        var server = SERVER_INFORMATION()
                        LiInitializeServerInformation(&server)
                        server.address = address
                        server.serverInfoAppVersion = app
                        server.serverInfoGfeVersion = gfe
                        server.rtspSessionUrl = url
                        server.serverCodecModeSupport = Int32(truncatingIfNeeded: info.codecs)
                        return LiStartConnection(&server, &stream, &listener, &video, &sound, nil, 0, nil, 0)
                    }
                }
            }
        }
        lock.withLock { running = result == 0 }
        if result != 0 { Self.current = nil }
    }

    /// Ends the connection and returns once the C core is idle, so another stream can start.
    public func stop() async {
        let alreadyStopped = lock.withLock { defer { stopped = true }; return stopped }
        guard !alreadyStopped else { return }
        LiInterruptConnection()
        await withCheckedContinuation { done in
            worker.async {
                if self.lock.withLock({ defer { self.running = false }; return self.running }) { LiStopConnection() }
                if Self.current === self { Self.current = nil }
                done.resume()
            }
        }
    }

    public var isLive: Bool { lock.withLock { running && !stopped } }

    // MARK: Input

    private func whenLive(_ action: () -> Void) { if isLive { action() } }

    /// Moves the pointer to a place in the video, in video pixels.
    public func point(x: Double, y: Double, width: Int, height: Int) {
        whenLive {
            _ = LiSendMousePositionEvent(Int16(clamping: Int(x.rounded())), Int16(clamping: Int(y.rounded())), Int16(clamping: width), Int16(clamping: height))
        }
    }

    public func button(_ button: PointerButton, down: Bool) {
        whenLive { _ = LiSendMouseButtonEvent(CChar(down ? BUTTON_ACTION_PRESS : BUTTON_ACTION_RELEASE), button.rawValue) }
    }

    /// In wheel units, where 120 is one notch of a mouse wheel.
    public func scroll(dx: Double, dy: Double) {
        whenLive {
            if dy != 0 { _ = LiSendHighResScrollEvent(Int16(clamping: Int(dy.rounded()))) }
            if dx != 0 { _ = LiSendHighResHScrollEvent(Int16(clamping: Int(dx.rounded()))) }
        }
    }

    public func key(_ key: UInt8, down: Bool, modifiers: Modifiers = []) {
        whenLive {
            _ = LiSendKeyboardEvent(Int16(bitPattern: 0x8000 | UInt16(key)), CChar(down ? KEY_ACTION_DOWN : KEY_ACTION_UP), CChar(bitPattern: modifiers.rawValue))
        }
    }

    /// The fallback for text when there is no helper on the computer.
    public func text(_ text: String) {
        whenLive { _ = text.withCString { LiSendUtf8TextEvent($0, UInt32(strlen($0))) } }
    }

    // MARK: Measurements

    public struct Network: Sendable {
        public var roundTrip = 0.0
        public var bytes: UInt32 = 0
        public var packets: UInt32 = 0
        public var recovered: UInt32 = 0
        public var lost: UInt32 = 0
    }

    public func network() -> Network {
        var out = Network()
        whenLive {
            var trip: UInt32 = 0, variance: UInt32 = 0
            if LiGetEstimatedRttInfo(&trip, &variance) { out.roundTrip = Double(trip) }
            var stats = RTP_VIDEO_STATS()
            LiGetRTPVideoStats(&stats)
            out.bytes = stats.byteCountReceived
            out.packets = stats.packetCountVideo
            out.recovered = stats.packetCountFecRecovered
            out.lost = stats.packetCountFecFailed
        }
        return out
    }
}

public enum PointerButton: Int32, Sendable { case left = 1, middle = 2, right = 3 }

public struct Modifiers: OptionSet, Sendable, Hashable {
    public let rawValue: UInt8
    public init(rawValue: UInt8) { self.rawValue = rawValue }
    public static let shift = Modifiers(rawValue: 1)
    public static let control = Modifiers(rawValue: 2)
    public static let alt = Modifiers(rawValue: 4)
    public static let `super` = Modifiers(rawValue: 8)
}
