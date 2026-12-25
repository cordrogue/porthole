import QuartzCore
import Metal
import CMoonlight
import CoreVideo
import Foundation
import Testing
@testable import PortholeKit

private func fixture(_ name: String) throws -> Data {
    try Data(contentsOf: URL(filePath: #filePath).deletingLastPathComponent().appending(path: "Fixtures/\(name)"))
}

@Test func findsUnitsBetweenMarkers() {
    let stream = Data([0, 0, 0, 1, 0x40, 9, 0, 0, 1, 0x42, 0, 0, 3, 1, 7, 0, 0, 0, 0, 1, 0x44, 5])
    #expect(NAL.split(stream) == [Data([0x40, 9]), Data([0x42, 0, 0, 3, 1, 7]), Data([0x44, 5])])
    #expect(NAL.lengthPrefixed(stream).prefix(6) == Data([0, 0, 0, 2, 0x40, 9]))
    #expect(NAL.split(Data([1, 2])).isEmpty)
}

/// Feeds a real encoded clip through the same path the network uses.
@Test(.timeLimit(.minutes(1)), arguments: [("motion-444.hevc", VIDEO_FORMAT_H265_REXT8_444, true), ("motion-420.hevc", VIDEO_FORMAT_H265, false)])
func decodesHEVC(file: String, format: Int32, full: Bool) async throws {
    let units = NAL.split(try fixture(file))
    let frames = Collected<Frame>()
    let decoder = Decoder { frames.append($0) }
    decoder.prepare(format: format, width: 640, height: 360)

    var access: [(sets: [Data], slices: [Data])] = []
    var sets: [Data] = [], slices: [Data] = []
    for unit in units {
        let kind = (unit[unit.startIndex] >> 1) & 0x3F
        let firstSlice = kind < 32 && unit[unit.startIndex + 2] & 0x80 != 0
        if (32...34).contains(kind) || firstSlice, !slices.isEmpty { access.append((sets, slices)); (sets, slices) = ([], []) }
        if (32...34).contains(kind) { sets.append(unit) } else if kind < 32 { slices.append(unit) }
    }
    access.append((sets, slices))
    #expect(access.count == 12)

    let marker = Data([0, 0, 0, 1])
    for unit in access {
        var pieces: [(Data, Int32)] = unit.sets.map { (marker + $0, BUFFER_TYPE_SPS) }
        pieces += unit.slices.map { (marker + $0, BUFFER_TYPE_PICDATA) }
        #expect(submit(pieces, to: decoder))
    }
    for _ in 0..<100 where frames.all.count < 12 { try await Task.sleep(for: .milliseconds(20)) }
    #expect(frames.all.count == 12)
    let picture = try #require(frames.all.first?.picture)
    #expect(CVPixelBufferGetWidthOfPlane(picture, 1) == (full ? 640 : 320))
    #expect(decoder.summary.contains(full ? "4:4:4" : "4:2:0"))
    decoder.finish()
}

private func submit(_ pieces: [(Data, Int32)], to decoder: PortholeKit.Decoder) -> Bool {
    let entries = UnsafeMutablePointer<_LENTRY>.allocate(capacity: pieces.count)
    let buffers = pieces.map { piece in
        let bytes = UnsafeMutablePointer<CChar>.allocate(capacity: piece.0.count)
        piece.0.withUnsafeBytes { UnsafeMutableRawPointer(bytes).copyMemory(from: $0.baseAddress!, byteCount: $0.count) }
        return bytes
    }
    defer { buffers.forEach { $0.deallocate() }; entries.deallocate() }
    for (i, piece) in pieces.enumerated() {
        entries[i] = _LENTRY(next: i + 1 < pieces.count ? entries + i + 1 : nil, data: buffers[i], length: Int32(piece.0.count), bufferType: piece.1)
    }
    var unit = DECODE_UNIT()
    unit.fullLength = Int32(pieces.reduce(0) { $0 + $1.0.count })
    unit.bufferList = entries
    return decoder.submit(unit)
}

/// The host sends sound in 5 ms packets, shorter than most Opus files use.
@Test func decodesShortOpusPackets() throws {
    var data = try fixture("tone.opus-packets")
    let audio = Audio()
    audio.prepare(sampleRate: 48_000, framesPerPacket: 240)
    var heard: [Float] = []
    while data.count > 2 {
        let length = Int(data[data.startIndex]) << 8 | Int(data[data.startIndex + 1])
        let packet = Data(data.dropFirst(2).prefix(length))
        data = Data(data.dropFirst(2 + length))
        packet.withUnsafeBytes { heard += audio.decode($0) }
    }
    #expect(heard.count > 48_000 / 5)
    // A 1 kHz tone crosses zero 2000 times a second.
    let steady = heard.dropFirst(2400).prefix(9600)
    let crossings = zip(steady, steady.dropFirst()).count { ($0 < 0) != ($1 < 0) }
    #expect((380...420).contains(crossings))
}

@Test func soundBufferFillsBeforePlayingAndSkipsWhenBehind() {
    let ring = Audio.Ring(capacity: 1000)
    var samples = [Float](repeating: 1, count: 100), left = [Float](repeating: 9, count: 100), right = left
    func write() { samples.withUnsafeMutableBufferPointer { ring.write([$0.baseAddress!, $0.baseAddress!], count: 100) } }
    func read() { left.withUnsafeMutableBufferPointer { l in right.withUnsafeMutableBufferPointer { r in ring.read(into: [l.baseAddress!, r.baseAddress!], count: 100) } } }
    write(); read()
    #expect(left.allSatisfy { $0 == 0 }, "still filling")
    write(); read()
    #expect(left.allSatisfy { $0 == 1 })
    for _ in 0..<8 { write() }
    #expect(ring.count <= 360)
}

final class Collected<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [T] = []
    func append(_ item: T) { lock.withLock { items.append(item) } }
    var all: [T] { lock.withLock { items } }
}

/// Draws a picture of four solid quarters and reads the colors back.
@Test(arguments: [kCVPixelFormatType_444YpCbCr8BiPlanarFullRange, kCVPixelFormatType_420YpCbCr8BiPlanarFullRange])
func drawsTheRightPartInTheRightColors(format: OSType) throws {
    let side = 64
    var made: CVPixelBuffer?
    CVPixelBufferCreate(nil, side, side, format, [kCVPixelBufferIOSurfacePropertiesKey: [:], kCVPixelBufferMetalCompatibilityKey: true] as CFDictionary, &made)
    let picture = try #require(made)
    // Red, green, blue and white, as a BT.709 full-range encoder would write them.
    let colors: [(y: UInt8, cb: UInt8, cr: UInt8)] = [(54, 99, 255), (182, 30, 12), (18, 255, 116), (255, 128, 128)]
    CVPixelBufferLockBaseAddress(picture, [])
    for plane in 0..<2 {
        let base = CVPixelBufferGetBaseAddressOfPlane(picture, plane)!.assumingMemoryBound(to: UInt8.self)
        let row = CVPixelBufferGetBytesPerRowOfPlane(picture, plane)
        let width = CVPixelBufferGetWidthOfPlane(picture, plane), height = CVPixelBufferGetHeightOfPlane(picture, plane)
        for y in 0..<height {
            for x in 0..<width {
                let color = colors[(y * 2 / height) * 2 + x * 2 / width]
                if plane == 0 { base[y * row + x] = color.y } else { (base[y * row + x * 2], base[y * row + x * 2 + 1]) = (color.cb, color.cr) }
            }
        }
    }
    CVPixelBufferUnlockBaseAddress(picture, [])

    let renderer = Renderer(layer: CAMetalLayer())
    let shape = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: 16, height: 16, mipmapped: false)
    shape.usage = .renderTarget
    shape.storageMode = .shared
    /// The colors a quarter of the way in from each corner, as red, green, blue.
    func corners(of region: Region) throws -> [[Int]] {
        let target = try #require(Renderer.device.makeTexture(descriptor: shape))
        let buffer = try #require(Renderer.commands.makeCommandBuffer())
        #expect(renderer.encode(picture, region, to: target, buffer))
        buffer.commit()
        buffer.waitUntilCompleted()
        return [(4, 4), (12, 4), (4, 12), (12, 12)].map { x, y in
            var pixel = [UInt8](repeating: 0, count: 4)
            target.getBytes(&pixel, bytesPerRow: 4, from: MTLRegionMake2D(x, y, 1, 1), mipmapLevel: 0)
            return [Int(pixel[2]), Int(pixel[1]), Int(pixel[0])]
        }
    }
    func near(_ a: [Int], _ b: [Int]) -> Bool { zip(a, b).allSatisfy { abs($0 - $1) <= 4 } }
    let whole = try corners(of: Region(x: 0, y: 0, width: 64, height: 64))
    for (got, want) in zip(whole, [[255, 0, 0], [0, 255, 0], [0, 0, 255], [255, 255, 255]]) { #expect(near(got, want), "\(got) should be \(want)") }
    // Cropping to the bottom left quarter leaves only blue.
    for got in try corners(of: Region(x: 0, y: 32, width: 30, height: 30)) { #expect(near(got, [0, 0, 255]), "\(got) should be blue") }
}

/// Closing a window while the GPU is still drawing its last frame used to crash the app.
@Test func aRendererCanGoAwayWhileItsLastFrameIsDrawing() throws {
    var made: CVPixelBuffer?
    CVPixelBufferCreate(nil, 1920, 1080, kCVPixelFormatType_444YpCbCr8BiPlanarFullRange, [kCVPixelBufferIOSurfacePropertiesKey: [:], kCVPixelBufferMetalCompatibilityKey: true] as CFDictionary, &made)
    let picture = try #require(made)
    let shape = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: 1920, height: 1080, mipmapped: false)
    shape.usage = .renderTarget
    let target = try #require(Renderer.device.makeTexture(descriptor: shape))
    var last: MTLCommandBuffer?
    for _ in 0..<50 {
        let buffer = try #require(Renderer.commands.makeCommandBuffer())
        do {
            let renderer = Renderer(layer: CAMetalLayer())
            #expect(renderer.encode(picture, Region(x: 0, y: 0, width: 1920, height: 1080), to: target, buffer))
        }
        buffer.commit()
        last = buffer
    }
    last?.waitUntilCompleted()
}
