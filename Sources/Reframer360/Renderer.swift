import AppKit
import AVFoundation
import CoreVideo
import Metal
import MetalKit
import QuartzCore
import simd

struct ShaderUniforms {
    var rot: simd_float4x4
    var params: SIMD4<Float>
    var modes: SIMD4<Int32>
    var lens0: SIMD4<Float>
    var lens1: SIMD4<Float>
    var lensRot0: simd_float4x4
    var lensRot1: simd_float4x4
    var fish: SIMD4<Float>
    var crop: SIMD4<Float>
}

final class Renderer: NSObject, MTKViewDelegate {
    let device: MTLDevice
    private let queue: MTLCommandQueue
    private let pipeline: MTLRenderPipelineState
    private var cache: CVMetalTextureCache?
    weak var model: PlayerModel?
    /// Lens model used for dual-fisheye sources.
    var fisheye: FisheyeCalibration?
    /// Regular video: clockwise quarter turns to show the frame upright.
    var quarterTurns = 0

    private var frameTexture: MTLTexture?
    private var frameCVTexture: CVMetalTexture?
    private var generation = -1

    var currentFrameSize: CGSize? {
        guard let t = frameTexture else { return nil }
        return CGSize(width: t.width, height: t.height)
    }

    init?(model: PlayerModel?) {
        guard let dev = MTLCreateSystemDefaultDevice(), let q = dev.makeCommandQueue() else { return nil }
        device = dev
        queue = q
        do {
            let lib = try dev.makeLibrary(source: Shaders.source, options: nil)
            let pd = MTLRenderPipelineDescriptor()
            pd.vertexFunction = lib.makeFunction(name: "vmain")
            pd.fragmentFunction = lib.makeFunction(name: "fmain")
            pd.colorAttachments[0].pixelFormat = .bgra8Unorm
            pipeline = try dev.makeRenderPipelineState(descriptor: pd)
        } catch {
            print("Metal setup failed: \(error)")
            return nil
        }
        var c: CVMetalTextureCache?
        CVMetalTextureCacheCreate(kCFAllocatorDefault, nil, dev, nil, &c)
        cache = c
        self.model = model
        super.init()
        model?.renderer = self
    }

    func makeTexture(from pb: CVPixelBuffer) -> (MTLTexture, CVMetalTexture)? {
        guard let cache else { return nil }
        var cv: CVMetalTexture?
        let w = CVPixelBufferGetWidth(pb), h = CVPixelBufferGetHeight(pb)
        let r = CVMetalTextureCacheCreateTextureFromImage(kCFAllocatorDefault, cache, pb, nil, .bgra8Unorm, w, h, 0, &cv)
        guard r == kCVReturnSuccess, let cv, let t = CVMetalTextureGetTexture(cv) else { return nil }
        return (t, cv)
    }

    private func encode(_ enc: MTLRenderCommandEncoder, texture: MTLTexture, view: ViewParams, kind: SourceKind, aspect: Float) {
        let f = fisheye ?? FisheyeCalibration.defaultFor(width: Float(texture.width), height: Float(texture.height))
        let (m0, m1) = f.lensMatrices()
        var u = ShaderUniforms(
            rot: view.rotation,
            params: SIMD4<Float>(view.fov * .pi / 180, aspect, Float(texture.width), Float(texture.height)),
            modes: SIMD4<Int32>(Int32(view.projection.rawValue), Int32(kind.rawValue), 0, 0),
            lens0: SIMD4<Float>(f.c0x, f.c0y, f.r0, 0),
            lens1: SIMD4<Float>(f.c1x, f.c1y, f.r1, 0),
            lensRot0: m0,
            lensRot1: m1,
            fish: SIMD4<Float>(f.fov * .pi / 360, 0, 0, 0),
            crop: SIMD4<Float>(view.yaw, view.pitch, Float(kind == .flat ? quarterTurns : 0), 0))
        enc.setRenderPipelineState(pipeline)
        enc.setFragmentTexture(texture, index: 0)
        enc.setFragmentBytes(&u, length: MemoryLayout<ShaderUniforms>.stride, index: 0)
        enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
    }

    // MARK: - On-screen

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}

    func draw(in view: MTKView) {
        guard let model else { return }
        if model.frameGeneration != generation {
            generation = model.frameGeneration
            frameTexture = nil
            frameCVTexture = nil
        }
        model.tick()
        fisheye = model.fisheye
        quarterTurns = model.media?.quarterTurns ?? 0

        if let out = model.videoOutput {
            let t = out.itemTime(forHostTime: CACurrentMediaTime())
            if out.hasNewPixelBuffer(forItemTime: t),
               let pb = out.copyPixelBuffer(forItemTime: t, itemTimeForDisplay: nil),
               let pair = makeTexture(from: pb) {
                frameTexture = pair.0
                frameCVTexture = pair.1
            }
        }

        let size = view.drawableSize
        guard size.width > 0, size.height > 0 else { return }
        model.viewAspect = Float(size.width / size.height)

        guard let rpd = view.currentRenderPassDescriptor,
              let drawable = view.currentDrawable,
              let cb = queue.makeCommandBuffer() else { return }
        rpd.colorAttachments[0].loadAction = .clear
        rpd.colorAttachments[0].clearColor = MTLClearColor(red: 0.035, green: 0.035, blue: 0.04, alpha: 1)
        guard let enc = cb.makeRenderCommandEncoder(descriptor: rpd) else { return }
        if let tex = frameTexture {
            encode(enc, texture: tex, view: model.view, kind: model.sourceKind, aspect: Float(size.width / size.height))
        }
        enc.endEncoding()
        let hold = frameCVTexture
        cb.addCompletedHandler { _ in _ = hold }
        cb.present(drawable)
        cb.commit()
    }

    // MARK: - Off-screen (export / snapshot)

    private func renderSync(view: ViewParams, kind: SourceKind, source: MTLTexture, target: MTLTexture) {
        guard let cb = queue.makeCommandBuffer() else { return }
        let rpd = MTLRenderPassDescriptor()
        rpd.colorAttachments[0].texture = target
        rpd.colorAttachments[0].loadAction = .clear
        rpd.colorAttachments[0].storeAction = .store
        rpd.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)
        guard let enc = cb.makeRenderCommandEncoder(descriptor: rpd) else { return }
        encode(enc, texture: source, view: view, kind: kind, aspect: Float(target.width) / Float(target.height))
        enc.endEncoding()
        cb.commit()
        cb.waitUntilCompleted()
    }

    /// Render one decoded frame into an output pixel buffer (used by the exporter).
    @discardableResult
    func render(view: ViewParams, kind: SourceKind, sourcePixelBuffer: CVPixelBuffer, into output: CVPixelBuffer) -> Bool {
        guard let src = makeTexture(from: sourcePixelBuffer), let dst = makeTexture(from: output) else { return false }
        renderSync(view: view, kind: kind, source: src.0, target: dst.0)
        _ = src.1
        _ = dst.1
        return true
    }

    /// Render the currently displayed frame at any resolution.
    func snapshot(view: ViewParams, kind: SourceKind, width: Int, height: Int) -> CGImage? {
        guard let src = frameTexture, width > 0, height > 0 else { return nil }
        let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: width, height: height, mipmapped: false)
        desc.usage = [.renderTarget, .shaderRead]
        desc.storageMode = .shared
        guard let target = device.makeTexture(descriptor: desc) else { return nil }
        renderSync(view: view, kind: kind, source: src, target: target)

        let bpr = width * 4
        var data = Data(count: bpr * height)
        data.withUnsafeMutableBytes { raw in
            if let base = raw.baseAddress {
                target.getBytes(base, bytesPerRow: bpr, from: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0)
            }
        }
        guard let provider = CGDataProvider(data: data as CFData),
              let cs = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        let info = CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
        return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: bpr,
                       space: cs, bitmapInfo: info, provider: provider, decode: nil,
                       shouldInterpolate: false, intent: .defaultIntent)
    }
}

/// MTKView with mouse / trackpad navigation of the 360 view.
final class InteractiveMTKView: MTKView {
    weak var model: PlayerModel?

    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) {
        model?.isInteracting = true
        if event.clickCount == 2 { model?.resetView() }
    }

    override func mouseUp(with event: NSEvent) {
        model?.isInteracting = false
    }

    override func mouseDragged(with event: NSEvent) {
        model?.drag(dx: Float(event.deltaX), dy: Float(event.deltaY), viewHeight: Float(bounds.height))
    }

    // Middle button (press the scroll wheel) pans the view just like the left button.
    override func otherMouseDown(with event: NSEvent) {
        if event.buttonNumber == 2 { model?.isInteracting = true } else { super.otherMouseDown(with: event) }
    }

    override func otherMouseDragged(with event: NSEvent) {
        if event.buttonNumber == 2 {
            model?.drag(dx: Float(event.deltaX), dy: Float(event.deltaY), viewHeight: Float(bounds.height))
        } else {
            super.otherMouseDragged(with: event)
        }
    }

    override func otherMouseUp(with event: NSEvent) {
        if event.buttonNumber == 2 { model?.isInteracting = false } else { super.otherMouseUp(with: event) }
    }

    override func scrollWheel(with event: NSEvent) {
        let scale: Float = event.hasPreciseScrollingDeltas ? 0.15 : 2.0
        model?.zoom(by: Float(event.scrollingDeltaY) * scale)
    }

    override func magnify(with event: NSEvent) {
        model?.zoom(by: Float(event.magnification) * 60)
    }
}
