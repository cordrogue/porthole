import CMoonlight
import CoreMedia
import QuartzCore
import Foundation
import VideoToolbox

/// One decoded picture and how long it took to get here.
public struct Frame: @unchecked Sendable {
    public let picture: CVPixelBuffer
    /// Milliseconds from capture to leaving the encoder, as reported by the computer.
    public let hostTime: Double
    /// Milliseconds between the frame's first and last packet.
    public let receiveTime: Double
    /// Milliseconds in the video decoder.
    public let decodeTime: Double
    /// When decoding finished, on `CACurrentMediaTime`'s clock.
    public let readyAt: Double
}

/// Turns the received H.264 or HEVC stream into pictures on the media engine.
public final class Decoder: @unchecked Sendable {
    private let onFrame: @Sendable (Frame) -> Void
    private let lock = NSLock()
    private var session: VTDecompressionSession?
    private var format: CMVideoFormatDescription?
    private var parameterSets: [Data] = []
    private var isHEVC = true
    private var is444 = false
    private var describe = ""

    /// Guards only the counts below. A full decoder makes `submit` wait for a callback while it
    /// holds `lock`, so a callback that took `lock` would freeze both.
    private let tally = NSLock()
    private var failures = 0
    private var decoded = 0

    private static let sharpTextKey = "decoder.sharpTextFailed"
    /// False once this device has shown it can't decode 4:4:4. Later streams then ask for 4:2:0.
    public static var sharpTextWorks: Bool { !UserDefaults.standard.bool(forKey: sharpTextKey) }

    init(onFrame: @escaping @Sendable (Frame) -> Void) { self.onFrame = onFrame }

    /// Such as "HEVC 4:4:4, hardware".
    public var summary: String { lock.withLock { describe } }

    func prepare(format: Int32, width: Int, height: Int) {
        lock.withLock {
            isHEVC = format & VIDEO_FORMAT_MASK_H265 != 0
            is444 = format & VIDEO_FORMAT_MASK_YUV444 != 0
            parameterSets = []
        }
        tally.withLock { (failures, decoded) = (0, 0) }
        Stream.log?("video format \(String(format, radix: 16)) \(width)x\(height)")
    }

    func finish() {
        let old = lock.withLock { defer { session = nil; self.format = nil }; return session }
        if let old {
            VTDecompressionSessionWaitForAsynchronousFrames(old)
            VTDecompressionSessionInvalidate(old)
        }
    }

    /// Returns false when a fresh key frame is needed.
    func submit(_ unit: DECODE_UNIT) -> Bool {
        var sets: [Data] = []
        var picture = Data(capacity: Int(unit.fullLength) + 64)
        var entry = unit.bufferList
        while let item = entry?.pointee {
            let bytes = UnsafeRawBufferPointer(start: item.data, count: Int(item.length))
            if item.bufferType == BUFFER_TYPE_PICDATA {
                picture.append(contentsOf: bytes)
            } else {
                sets.append(contentsOf: NAL.split(Data(bytes)))
            }
            entry = item.next
        }

        lock.lock()
        defer { lock.unlock() }
        if !sets.isEmpty, sets != parameterSets || session == nil {
            guard rebuild(sets) else { return false }
        }
        guard let session, let format else { return false }
        guard let sample = Self.sample(NAL.lengthPrefixed(picture), format: format) else { return false }

        let sharp = is444
        let submitted = CACurrentMediaTime()
        let host = Double(unit.frameHostProcessingLatency) / 10
        let receive = Double(unit.enqueueTimeUs &- unit.receiveTimeUs) / 1000
        var info = VTDecodeInfoFlags()
        let status = VTDecompressionSessionDecodeFrame(session, sampleBuffer: sample, flags: [._EnableAsynchronousDecompression], infoFlagsOut: &info) { [weak self] status, _, image, _, _ in
            guard let self else { return }
            guard status == noErr, let image else { return self.failed(status, sharp: sharp) }
            self.tally.withLock { self.decoded += 1; self.failures = 0 }
            let now = CACurrentMediaTime()
            self.onFrame(Frame(picture: image, hostTime: host, receiveTime: receive, decodeTime: (now - submitted) * 1000, readyAt: now))
        }
        if status != noErr {
            // The system takes the decoder away when the headset sleeps. A new one needs a key frame.
            Stream.log?("decode refused \(status)")
            self.session = nil
            parameterSets = []
            return false
        }
        return true
    }

    private func failed(_ status: OSStatus, sharp: Bool) {
        let (count, neverWorked) = tally.withLock { failures += 1; return (failures, decoded == 0 && sharp) }
        if count == 1 { Stream.log?("decode failed \(status)") }
        if neverWorked, count == 3 { Self.giveUpOnSharpText() }
        LiRequestIdrFrame()
    }

    private static func giveUpOnSharpText() {
        UserDefaults.standard.set(true, forKey: sharpTextKey)
        Stream.log?("this device can't decode 4:4:4, so the next connection uses 4:2:0")
    }

    private func rebuild(_ sets: [Data]) -> Bool {
        guard let format = Self.describe(sets, hevc: isHEVC) else {
            Stream.log?("unusable parameter sets, \(sets.count) of them")
            return false
        }
        self.format = format
        parameterSets = sets
        if let session, VTDecompressionSessionCanAcceptFormatDescription(session, formatDescription: format) { return true }
        if let session { VTDecompressionSessionInvalidate(session) }
        session = nil

        let kind = is444 ? kCVPixelFormatType_444YpCbCr8BiPlanarFullRange : kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
        let output: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: kind,
            kCVPixelBufferMetalCompatibilityKey: true,
            kCVPixelBufferIOSurfacePropertiesKey: [CFString: Any](),
        ]
        var made: VTDecompressionSession?
        let status = VTDecompressionSessionCreate(allocator: nil, formatDescription: format, decoderSpecification: nil,
                                                  imageBufferAttributes: output as CFDictionary, outputCallback: nil, decompressionSessionOut: &made)
        guard status == noErr, let made else {
            Stream.log?("no decoder for this format: \(status)")
            if is444 { Self.giveUpOnSharpText() }
            return false
        }
        VTSessionSetProperty(made, key: kVTDecompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        var hardware: CFBoolean?
        withUnsafeMutablePointer(to: &hardware) {
            _ = VTSessionCopyProperty(made, key: kVTDecompressionPropertyKey_UsingHardwareAcceleratedVideoDecoder, allocator: nil, valueOut: $0)
        }
        describe = "\(isHEVC ? "HEVC" : "H.264") \(is444 ? "4:4:4" : "4:2:0")\(hardware == kCFBooleanFalse ? ", software" : "")"
        Stream.log?("decoder ready: \(describe)")
        session = made
        return true
    }

    static func describe(_ sets: [Data], hevc: Bool) -> CMVideoFormatDescription? {
        let held = sets.map { $0 as NSData }
        let pointers = held.map { $0.bytes.assumingMemoryBound(to: UInt8.self) }
        let sizes = held.map(\.length)
        var format: CMVideoFormatDescription?
        let status = withExtendedLifetime(held) {
            hevc
                ? CMVideoFormatDescriptionCreateFromHEVCParameterSets(allocator: nil, parameterSetCount: sets.count, parameterSetPointers: pointers, parameterSetSizes: sizes, nalUnitHeaderLength: 4, extensions: nil, formatDescriptionOut: &format)
                : CMVideoFormatDescriptionCreateFromH264ParameterSets(allocator: nil, parameterSetCount: sets.count, parameterSetPointers: pointers, parameterSetSizes: sizes, nalUnitHeaderLength: 4, formatDescriptionOut: &format)
        }
        return status == noErr ? format : nil
    }

    static func sample(_ data: Data, format: CMVideoFormatDescription) -> CMSampleBuffer? {
        var block: CMBlockBuffer?
        let size = data.count
        guard CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: size, blockAllocator: nil, customBlockSource: nil,
                                                 offsetToData: 0, dataLength: size, flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block) == noErr, let block,
              data.withUnsafeBytes({ CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: block, offsetIntoDestination: 0, dataLength: size) }) == noErr
        else { return nil }
        var sample: CMSampleBuffer?
        CMSampleBufferCreateReady(allocator: nil, dataBuffer: block, formatDescription: format, sampleCount: 1, sampleTimingEntryCount: 0, sampleTimingArray: nil,
                                  sampleSizeEntryCount: 1, sampleSizeArray: [size], sampleBufferOut: &sample)
        return sample
    }
}

/// The network carries units separated by 00 00 01 markers. Apple's decoder wants each one prefixed by its length.
enum NAL {
    /// Offsets of each unit's body, without its marker or the zeros around it.
    static func ranges(_ data: Data) -> [Range<Int>] {
        data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            let bytes = raw.bindMemory(to: UInt8.self)
            var starts: [(marker: Int, body: Int)] = []
            var i = 2
            while i < bytes.count {
                // Look at every third byte: only 0 or 1 can be part of a marker.
                if bytes[i] > 1 { i += 3; continue }
                if bytes[i] == 1 {
                    if bytes[i - 1] == 0, bytes[i - 2] == 0 { starts.append((i - 2, i + 1)) }
                    i += 3
                } else {
                    i += 1
                }
            }
            return starts.indices.compactMap { n in
                var end = n + 1 < starts.count ? starts[n + 1].marker : bytes.count
                while end > starts[n].body, bytes[end - 1] == 0 { end -= 1 }
                return end > starts[n].body ? starts[n].body..<end : nil
            }
        }
    }

    static func split(_ data: Data) -> [Data] {
        ranges(data).map { data.subdata(in: (data.startIndex + $0.lowerBound)..<(data.startIndex + $0.upperBound)) }
    }

    static func lengthPrefixed(_ data: Data) -> Data {
        let units = ranges(data)
        var out = Data(capacity: data.count + units.count * 2)
        for unit in units {
            withUnsafeBytes(of: UInt32(unit.count).bigEndian) { out.append(contentsOf: $0) }
            out.append(data[(data.startIndex + unit.lowerBound)..<(data.startIndex + unit.upperBound)])
        }
        return out
    }
}
