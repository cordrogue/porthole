import AVFoundation
import Observation
import PortholeKit
import Speech
import SwiftUI

/// The headset's microphone, used for dictation, as a microphone for the computer, or both.
@MainActor @Observable
final class Voice {
    private(set) var isDictating = false
    private(set) var isSending = false
    /// Words heard but not yet settled.
    private(set) var hearing = ""

    @ObservationIgnored var onText: ((String) -> Void)?
    @ObservationIgnored var onProblem: ((String) -> Void)?
    @ObservationIgnored private let capture = Capture()
    @ObservationIgnored private var work: Task<Void, Never>?
    @ObservationIgnored private var needsSpace = false
    @ObservationIgnored private var wantsToSend = false

    /// Turns speech into text on the headset. The sound itself never leaves it.
    func dictate() {
        guard !isDictating else { return }
        isDictating = true
        needsSpace = false
        work = Task {
            do {
                try await listen()
            } catch is CancellationError {
            } catch { onProblem?("Dictation stopped. \(error.localizedDescription)") }
            capture.words = nil
            (isDictating, hearing) = (false, "")
            settle()
        }
    }

    /// Finishes with what has been said so far. Before listening has begun, calls it off instead.
    func stopDictating() {
        if capture.words == nil { work?.cancel() }
        capture.words?.finish()
        capture.words = nil
        settle()
    }

    /// `deliver` is called on the audio thread, so sound doesn't wait for the main one.
    func startSending(to deliver: @escaping @Sendable (Data) -> Void) async throws {
        wantsToSend = true
        try await permit()
        // The connection may have ended while permission was being asked.
        guard wantsToSend else { throw CancellationError() }
        capture.sound = deliver
        do { try capture.start() } catch { capture.sound = nil; throw error }
        isSending = true
    }

    func stopSending() {
        wantsToSend = false
        capture.sound = nil
        isSending = false
        settle()
    }

    func stop() {
        work?.cancel()
        stopDictating()
        stopSending()
    }

    /// Turns the microphone off when nothing needs it.
    private func settle() { if capture.isIdle { capture.stop() } }

    private func permit() async throws {
        guard await AVAudioApplication.requestRecordPermission() else {
            throw LinkError.failed("Porthole needs the microphone. Allow it in Settings, Privacy & Security, Microphone.")
        }
    }

    private func listen() async throws {
        try await permit()
        let (module, results) = try await Self.transcriber()
        if let request = try await AssetInventory.assetInstallationRequest(supporting: [module]) {
            hearing = "Downloading the language"
            try await request.downloadAndInstall()
            hearing = ""
        }
        guard let format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [module]) else { throw LinkError.failed("This language isn't available.") }
        let analyzer = SpeechAnalyzer(modules: [module])
        // Permission or a download can take a while. The microphone must not come on after a change of mind.
        try Task.checkCancellation()
        let (input, feed) = AsyncStream.makeStream(of: AnalyzerInput.self, bufferingPolicy: .bufferingNewest(200))
        capture.format = format
        capture.words = feed
        try capture.start()
        try await analyzer.start(inputSequence: input)
        // Once the microphone stops feeding words, let the last ones settle and then finish.
        let ending = Task {
            while capture.words != nil { try await Task.sleep(for: .milliseconds(50)) }
            try await analyzer.finalizeAndFinishThroughEndOfInput()
        }
        defer { ending.cancel() }
        do {
            for try await (text, settled) in results {
                try Task.checkCancellation()
                if settled { enter(text) }
                hearing = settled ? "" : text
            }
        } catch {
            await analyzer.cancelAndFinishNow()
            throw error
        }
    }

    private func enter(_ text: String) {
        guard !text.isEmpty else { return }
        onText?((needsSpace && text.first?.isWhitespace == false ? " " : "") + text)
        needsSpace = text.last?.isWhitespace == false
    }

    private typealias Results = AsyncThrowingStream<(String, Bool), Error>

    /// The newer, more accurate recognizer if this headset has it, or else the one behind the system keyboard.
    private static func transcriber() async throws -> (any SpeechModule, Results) {
        if SpeechTranscriber.isAvailable, let locale = await SpeechTranscriber.supportedLocale(equivalentTo: .current) {
            let module = SpeechTranscriber(locale: locale, preset: .progressiveTranscription)
            return (module, relay(module.results) { (String($0.text.characters), $0.isFinal) })
        }
        guard let locale = await DictationTranscriber.supportedLocale(equivalentTo: .current) else { throw LinkError.failed("Dictation doesn't support this language yet.") }
        let module = DictationTranscriber(locale: locale, preset: .progressiveLongDictation)
        return (module, relay(module.results) { (String($0.text.characters), $0.isFinal) })
    }

    private nonisolated static func relay<S: AsyncSequence & Sendable>(_ source: S, _ read: @escaping @Sendable (S.Element) -> (String, Bool)) -> Results {
        let (stream, feed) = Results.makeStream()
        let task = Task {
            do {
                for try await result in source { feed.yield(read(result)) }
                feed.finish()
            } catch { feed.finish(throwing: error) }
        }
        feed.onTermination = { _ in task.cancel() }
        return stream
    }
}

/// Reads the microphone on the audio thread and converts it for whoever is listening.
private final class Capture: @unchecked Sendable {
    private let lock = NSLock()
    private var engine: AVAudioEngine?
    private var feed: AsyncStream<AnalyzerInput>.Continuation?
    private var wanted: AVAudioFormat?
    private var deliver: (@Sendable (Data) -> Void)?
    private var converters: [AVAudioFormat: AVAudioConverter] = [:]
    /// What the computer expects: 48 kHz, one channel, 16-bit.
    private static let wire = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 48000, channels: 1, interleaved: true)!

    var words: AsyncStream<AnalyzerInput>.Continuation? { get { lock.withLock { feed } } set { lock.withLock { feed = newValue } } }
    var format: AVAudioFormat? { get { lock.withLock { wanted } } set { lock.withLock { wanted = newValue } } }
    var sound: (@Sendable (Data) -> Void)? { get { lock.withLock { deliver } } set { lock.withLock { deliver = newValue } } }
    var isIdle: Bool { lock.withLock { feed == nil && deliver == nil } }

    func start() throws {
        guard engine == nil else { return }
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.playAndRecord, mode: .default, options: [.mixWithOthers, .defaultToSpeaker, .allowBluetoothA2DP])
        try session.setActive(true)
        let engine = AVAudioEngine()
        let format = engine.inputNode.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else { throw LinkError.failed("The microphone isn't available.") }
        engine.inputNode.installTap(onBus: 0, bufferSize: 960, format: format) { [weak self] buffer, _ in self?.heard(buffer) }
        try engine.start()
        self.engine = engine
    }

    func stop() {
        engine?.inputNode.removeTap(onBus: 0)
        engine?.stop()
        engine = nil
        lock.withLock { converters = [:] }
    }

    private func heard(_ buffer: AVAudioPCMBuffer) {
        lock.withLock {
            if let feed, let wanted, let ready = convert(buffer, to: wanted) { feed.yield(AnalyzerInput(buffer: ready)) }
            if let deliver, let ready = convert(buffer, to: Self.wire), let samples = ready.int16ChannelData {
                deliver(Data(bytes: samples[0], count: Int(ready.frameLength) * 2))
            }
        }
    }

    private func convert(_ buffer: AVAudioPCMBuffer, to format: AVAudioFormat) -> AVAudioPCMBuffer? {
        if converters[format] == nil { converters[format] = AVAudioConverter(from: buffer.format, to: format) }
        let room = AVAudioFrameCount(Double(buffer.frameLength) * format.sampleRate / buffer.format.sampleRate) + 32
        guard let converter = converters[format], let out = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: room) else { return nil }
        nonisolated(unsafe) var given = false
        nonisolated(unsafe) let source = buffer
        var error: NSError?
        converter.convert(to: out, error: &error) { _, status in
            if given { status.pointee = .noDataNow; return nil }
            given = true
            status.pointee = .haveData
            return source
        }
        return error == nil && out.frameLength > 0 ? out : nil
    }
}
