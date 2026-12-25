import CoreVideo
import Metal
import QuartzCore

/// The newest frame, shared by every window. Each window draws its own part of the same picture.
public final class Picture: @unchecked Sendable {
    private let lock = NSLock()
    private var latest: Frame?
    private var since: [Frame] = []
    private var renderers: [ObjectIdentifier: Renderer] = [:]

    public init() {}

    /// Called on the decoder's thread. Frames go straight to the renderers without visiting the main thread.
    public func show(_ frame: Frame) {
        let all = lock.withLock {
            latest = frame
            if since.count < 300 { since.append(frame) }
            return Array(renderers.values)
        }
        for renderer in all { renderer.show(frame.picture) }
    }

    public func add(_ renderer: Renderer) {
        let frame = lock.withLock { renderers[ObjectIdentifier(renderer)] = renderer; return latest }
        if let frame { renderer.show(frame.picture) }
    }

    public func remove(_ renderer: Renderer) { lock.withLock { _ = renderers.removeValue(forKey: ObjectIdentifier(renderer)) } }

    /// Frames since the last call, for the statistics.
    public func sample() -> [Frame] { lock.withLock { defer { since = [] }; return since } }

    /// Roughly how bright the newest picture is, from 0 to 255. Zero means entirely black, which is what a sleeping computer sends.
    public func brightness() -> Int? {
        guard let picture = lock.withLock({ latest?.picture }), CVPixelBufferLockBaseAddress(picture, .readOnly) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(picture, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddressOfPlane(picture, 0)?.assumingMemoryBound(to: UInt8.self) else { return nil }
        let row = CVPixelBufferGetBytesPerRowOfPlane(picture, 0), width = CVPixelBufferGetWidth(picture), height = CVPixelBufferGetHeight(picture)
        var total = 0
        for y in 0..<32 { for x in 0..<32 { total += Int(base[(y * height / 32) * row + x * width / 32]) } }
        return total == 0 ? 0 : max(total / 1024, 1)
    }

    public func clear() { lock.withLock { latest = nil; since = [] } }
}

/// Draws one region of the video into one layer, as soon as each frame arrives.
public final class Renderer: @unchecked Sendable {
    static let device = MTLCreateSystemDefaultDevice()!
    static let commands = device.makeCommandQueue()!
    private static let pipeline: MTLRenderPipelineState = {
        // Compiled at launch, so building the app doesn't need Xcode's separate Metal download.
        let library = try! device.makeLibrary(source: shader, options: nil)
        let shape = MTLRenderPipelineDescriptor()
        shape.vertexFunction = library.makeFunction(name: "corner")
        shape.fragmentFunction = library.makeFunction(name: "picture")
        shape.colorAttachments[0].pixelFormat = .bgra8Unorm
        return try! device.makeRenderPipelineState(descriptor: shape)
    }()

    /// Shared, and never freed. Textures hand themselves back to their cache when the GPU finishes,
    /// which can be after the window that drew them has closed.
    nonisolated(unsafe) private static let cache: CVMetalTextureCache? = {
        var made: CVMetalTextureCache?
        CVMetalTextureCacheCreate(nil, nil, device, nil, &made)
        return made
    }()
    private static let cacheLock = NSLock()

    private let layer: CAMetalLayer
    private let queue = DispatchQueue(label: "porthole.renderer", qos: .userInteractive)
    private let lock = NSLock()
    private var waiting: CVPixelBuffer?
    private var drawing = false
    private var region = Region(x: 0, y: 0, width: 0, height: 0)
    private var last: CVPixelBuffer?

    public init(layer: CAMetalLayer) {
        self.layer = layer
        layer.device = Self.device
        layer.pixelFormat = .bgra8Unorm
        layer.colorspace = CGColorSpace(name: CGColorSpace.sRGB)
        layer.framebufferOnly = true
        layer.isOpaque = true
    }

    /// Chooses which part of the video to draw, in video pixels.
    public func crop(to new: Region) {
        let picture: CVPixelBuffer? = lock.withLock {
            guard new != region else { return nil }
            region = new
            return last
        }
        if let picture { show(picture) }
    }

    /// Draws the last picture again, after the layer changes size.
    public func redraw() { if let picture = lock.withLock({ last }) { show(picture) } }

    /// If a frame is still being drawn, only the newest one after it is kept, so delay never builds up.
    public func show(_ picture: CVPixelBuffer) {
        let start = lock.withLock {
            (waiting, last) = (picture, picture)
            defer { drawing = true }
            return !drawing
        }
        if start { queue.async { self.drain() } }
    }

    private func drain() {
        while true {
            let next: (CVPixelBuffer, Region)? = lock.withLock {
                guard let picture = waiting else { drawing = false; return nil }
                waiting = nil
                return (picture, region)
            }
            guard let next else { return }
            autoreleasepool { draw(next.0, next.1) }
        }
    }

    private struct Uniforms {
        var origin: SIMD2<Float>, size: SIMD2<Float>
        var taps: Int32, chromaShift: Float
    }

    private func texture(_ picture: CVPixelBuffer, _ plane: Int, _ format: MTLPixelFormat) -> CVMetalTexture? {
        guard let cache = Self.cache else { return nil }
        return Self.cacheLock.withLock {
            var out: CVMetalTexture?
            CVMetalTextureCacheCreateTextureFromImage(nil, cache, picture, nil, format, CVPixelBufferGetWidthOfPlane(picture, plane),
                                                      CVPixelBufferGetHeightOfPlane(picture, plane), plane, &out)
            return out
        }
    }

    private func draw(_ picture: CVPixelBuffer, _ region: Region) {
        let target = layer.drawableSize
        guard !region.isEmpty, target.width > 0, target.height > 0,
              let drawable = layer.nextDrawable(), let buffer = Self.commands.makeCommandBuffer(),
              encode(picture, region, to: drawable.texture, buffer) else { return }
        buffer.present(drawable)
        buffer.commit()
    }

    /// Adds the drawing to a command buffer. Separate from `draw` so tests can draw without a screen.
    func encode(_ picture: CVPixelBuffer, _ region: Region, to target: MTLTexture, _ buffer: MTLCommandBuffer) -> Bool {
        guard let luma = texture(picture, 0, .r8Unorm), let chroma = texture(picture, 1, .rg8Unorm),
              let lumaTexture = CVMetalTextureGetTexture(luma), let chromaTexture = CVMetalTextureGetTexture(chroma) else { return false }
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = target
        pass.colorAttachments[0].loadAction = .dontCare
        pass.colorAttachments[0].storeAction = .store
        guard let encoder = buffer.makeRenderCommandEncoder(descriptor: pass) else { return false }
        let width = Double(lumaTexture.width), height = Double(lumaTexture.height)
        let shrink = max(region.width / Double(target.width), region.height / Double(target.height))
        var uniforms = Uniforms(
            origin: SIMD2(Float(region.x / width), Float(region.y / height)), size: SIMD2(Float(region.width / width), Float(region.height / height)),
            taps: Int32(min(max(shrink.rounded(.up), 1), 4)),
            // With color at half resolution, each color sample sits on the left pixel of its pair, not between the two.
            chromaShift: chromaTexture.width < lumaTexture.width ? 0.25 / Float(chromaTexture.width) : 0)
        encoder.setRenderPipelineState(Self.pipeline)
        encoder.setVertexBytes(&uniforms, length: MemoryLayout<Uniforms>.stride, index: 0)
        encoder.setFragmentBytes(&uniforms, length: MemoryLayout<Uniforms>.stride, index: 0)
        encoder.setFragmentTexture(lumaTexture, index: 0)
        encoder.setFragmentTexture(chromaTexture, index: 1)
        encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
        encoder.endEncoding()
        nonisolated(unsafe) let held = (picture, luma, chroma)
        // The decoder reuses its memory, so hold this picture until the GPU has read it.
        buffer.addCompletedHandler { _ in withExtendedLifetime(held) {} }
        return true
    }

    /// Averages several samples when shrinking, so thin strokes in small text don't shimmer or vanish.
    private static let shader = """
    #include <metal_stdlib>
    using namespace metal;

    struct Uniforms { float2 origin; float2 size; int taps; float chromaShift; };
    struct Corner { float4 position [[position]]; float2 place; };

    vertex Corner corner(uint id [[vertex_id]], constant Uniforms &u [[buffer(0)]]) {
        float2 unit = float2(id & 1, id >> 1);
        return { float4(unit.x * 2 - 1, 1 - unit.y * 2, 0, 1), u.origin + unit * u.size };
    }

    fragment float4 picture(Corner in [[stage_in]], constant Uniforms &u [[buffer(0)]],
                            texture2d<float> luma [[texture(0)]], texture2d<float> chroma [[texture(1)]]) {
        constexpr sampler smooth(filter::linear, address::clamp_to_edge);
        float2 across = dfdx(in.place), down = dfdy(in.place);
        float3 total = 0;
        for (int y = 0; y < u.taps; y++) {
            for (int x = 0; x < u.taps; x++) {
                float2 step = (float2(x, y) + 0.5) / u.taps - 0.5;
                float2 place = clamp(in.place + across * step.x + down * step.y, u.origin, u.origin + u.size);
                total += float3(luma.sample(smooth, place).r, chroma.sample(smooth, place + float2(u.chromaShift, 0)).rg);
            }
        }
        float3 yuv = total / (u.taps * u.taps) - float3(0, 128.0 / 255, 128.0 / 255);
        // BT.709, full range.
        return float4(saturate(float3(yuv.x + 1.5748 * yuv.z, yuv.x - 0.18732 * yuv.y - 0.46812 * yuv.z, yuv.x + 1.8556 * yuv.y)), 1);
    }
    """
}
