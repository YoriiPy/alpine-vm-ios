import SwiftUI
import MetalKit

/// GPU presentation of the guest framebuffer.
///
/// Why not SwiftUI Image(CGImage): every frame used to allocate a
/// Data copy of the whole framebuffer, wrap it in a CGImage and
/// redraw the SwiftUI hierarchy. Here the VNC pixel buffer is
/// uploaded straight into a reused Metal texture
/// (replace(region:) is one memcpy into GPU-visible memory) and a
/// fullscreen triangle samples it with nearest-neighbour scaling.
/// No per-frame allocation, no SwiftUI redraw — MTKView draws on
/// demand only when the VNC client bumps its frame version.
struct MetalDisplayView: UIViewRepresentable {
    let vnc: VNCClient
    var integerScaling: Bool
    /// Fullscreen: aspect-fill (crop) instead of aspect-fit, so
    /// no black bars ever show; normally the guest resolution is
    /// matched to the device aspect and nothing is cropped.
    var fillScreen: Bool = false

    func makeCoordinator() -> Coordinator { Coordinator(vnc: vnc) }

    func makeUIView(context: Context) -> MTKView {
        let view = MTKView()
        view.device = context.coordinator.device
        view.delegate = context.coordinator
        view.colorPixelFormat = .bgra8Unorm
        view.framebufferOnly = true
        view.isPaused = true            // draw on demand only
        view.preferredFramesPerSecond = 60
        view.enableSetNeedsDisplay = true
        view.contentScaleFactor = UIScreen.main.scale
        context.coordinator.view = view
        view.setNeedsDisplay()
        let coordinator = context.coordinator
        vnc.onFrameReady = { [weak view, weak coordinator] in
            // Coalesce: at high FPS caps a main-queue hop per
            // frame backlogs stale draws. One pending flag.
            guard coordinator?.claimPendingDraw() == true else { return }
            DispatchQueue.main.async {
                coordinator?.clearPendingDraw()
                view?.setNeedsDisplay()
            }
        }
        return view
    }

    func updateUIView(_ view: MTKView, context: Context) {
        // Redraw only when presentation actually changes; parent
        // updates (drag, typing, vm publishes) must not cost a
        // drawable + clear + triangle with no new guest frame.
        let changed = context.coordinator.integerScaling != integerScaling
            || context.coordinator.fillScreen != fillScreen
        context.coordinator.integerScaling = integerScaling
        context.coordinator.fillScreen = fillScreen
        if changed { view.setNeedsDisplay() }
        // Static first frame may have arrived before mount.
        view.setNeedsDisplay()
    }

    final class Coordinator: NSObject, MTKViewDelegate {
        let device: MTLDevice?
        weak var view: MTKView?
        var integerScaling = false
        var fillScreen = false

        private let vnc: VNCClient
        private var queue: MTLCommandQueue?
        private var pipeline: MTLRenderPipelineState?
        private var texture: MTLTexture?
        private var textureSize = (w: 0, h: 0)
        private var pendingDraw = false
        private let pendingLock = NSLock()
        func claimPendingDraw() -> Bool {
            pendingLock.lock(); defer { pendingLock.unlock() }
            if pendingDraw { return false }
            pendingDraw = true
            return true
        }
        func clearPendingDraw() {
            pendingLock.lock(); pendingDraw = false; pendingLock.unlock()
        }

        init(vnc: VNCClient) {
            self.vnc = vnc
            self.device = MTLCreateSystemDefaultDevice()
            super.init()
            guard let device else { return }
            queue = device.makeCommandQueue()
            // Shader compile off the main thread: makeLibrary
            // (source:) blocks for tens of ms and this init runs
            // inside makeCoordinator on main, hitching the first
            // display. Draws before the pipeline lands return
            // early without consuming dirty regions; the ready
            // callback schedules the redraw that uploads them.
            // MTLDevice is thread-safe; assignment hops to main,
            // where draw() reads it.
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                let compiled = Self.makePipeline(device: device)
                DispatchQueue.main.async { [weak self] in
                    self?.pipeline = compiled
                    self?.view?.setNeedsDisplay()
                }
            }
        }

        private static func makePipeline(device: MTLDevice) -> MTLRenderPipelineState? {
            // Fullscreen triangle, no vertex buffer: positions and
            // UVs are derived from the vertex id in the shader.
            let source = """
            #include <metal_stdlib>
            using namespace metal;
            struct VOut { float4 pos [[position]]; float2 uv; };
            vertex VOut vmain(uint vid [[vertex_id]],
                              constant float2 &scale [[buffer(0)]]) {
                float2 p = float2((vid << 1) & 2, vid & 2);
                VOut out;
                out.pos = float4((p * 2.0 - 1.0) * scale, 0.0, 1.0);
                out.uv = float2(p.x, 1.0 - p.y);
                return out;
            }
            fragment float4 fmain(VOut in [[stage_in]],
                                  texture2d<float> tex [[texture(0)]]) {
                constexpr sampler s(mag_filter::nearest,
                                    min_filter::nearest);
                return tex.sample(s, in.uv);
            }
            """
            guard let library = try? device.makeLibrary(source: source, options: nil),
                  let vertex = library.makeFunction(name: "vmain"),
                  let fragment = library.makeFunction(name: "fmain")
            else { return nil }
            let desc = MTLRenderPipelineDescriptor()
            desc.vertexFunction = vertex
            desc.fragmentFunction = fragment
            desc.colorAttachments[0].pixelFormat = .bgra8Unorm
            return try? device.makeRenderPipelineState(descriptor: desc)
        }

        func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {
            view.setNeedsDisplay()   // redraw at the new size
        }

        func draw(in view: MTKView) {
            guard let device, let queue, let pipeline,
                  let drawable = view.currentDrawable,
                  let pass = view.currentRenderPassDescriptor
            else { return }

            // Upload only when the guest produced a new frame,
            // and only the changed rectangles of it (BOOST tile
            // plan): a typed character or cursor move uploads
            // kilobytes into the texture instead of the whole
            // frame, and diagonal changes no longer upload the
            // whole union rect either.
            // No drawnVersion gate: frameVersion is written on
            // the VNC thread and read here unsynchronised, so a
            // stale read equal to the last drawn version skipped
            // the upload and stranded a stale frame until the
            // guest happened to produce another. Draws are
            // on-demand only, and withUploadRegions is a lock +
            // dirty check when nothing changed (dirty state is
            // cleared only on a successful upload), so asking
            // every draw is cheap and cannot skip a frame.
            if texture == nil || textureSize.w != vnc.guestWidth
                || textureSize.h != vnc.guestHeight {
                // Fresh texture: dirty rectangles alone would
                // leave the rest uninitialised.
                vnc.requestFullUpload()
            }
            _ = vnc.withUploadRegions {
                pixels, w, h, regions, stride in
                upload(device: device, pixels: pixels, w: w, h: h,
                       regions: regions, stride: stride)
            }
            guard let texture else { return }

            // Aspect-fit (or integer) scaling computed in the
            // shader via a scale uniform: the quad shrinks, the
            // texture is never resampled on CPU.
            let drawableSize = view.drawableSize
            var scale = SIMD2<Float>(1, 1)
            if drawableSize.width > 0, drawableSize.height > 0,
               textureSize.w > 0, textureSize.h > 0 {
                let gw = Float(textureSize.w), gh = Float(textureSize.h)
                let dw = Float(drawableSize.width), dh = Float(drawableSize.height)
                // 12 pt breathing room on every side (not in
                // fullscreen): the console's first letter was
                // clipped at the screen edge on device
                // («elcome to Alpine»). Whole frame, centred,
                // scaled to the available width.
                let pxPerPt = view.bounds.width > 0
                    ? dw / Float(view.bounds.width) : 1
                let inset: Float = fillScreen ? 0 : 24 * pxPerPt
                var s = fillScreen ? max(dw / gw, dh / gh)
                    : min(max(dw - inset, 1) / gw,
                          max(dh - inset, 1) / gh)
                // Integer scaling must never shrink the
                // guest to a stamp: in landscape fit was
                // 1.6x, floor() made it 1x and the console
                // took half the screen (1.5.84 video).
                // Only snap when it keeps >=90% of fit.
                if integerScaling, !fillScreen, s >= 1,
                   floor(s) >= s * 0.9 {
                    s = floor(s)
                }
                scale = SIMD2<Float>(gw * s / dw, gh * s / dh)
            }

            pass.colorAttachments[0].loadAction = .clear
            pass.colorAttachments[0].clearColor =
                MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)
            guard let buffer = queue.makeCommandBuffer(),
                  let encoder = buffer.makeRenderCommandEncoder(descriptor: pass)
            else { return }
            encoder.setRenderPipelineState(pipeline)
            encoder.setVertexBytes(&scale,
                                   length: MemoryLayout<SIMD2<Float>>.size,
                                   index: 0)
            encoder.setFragmentTexture(texture, index: 0)
            encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
            encoder.endEncoding()
            buffer.present(drawable)
            buffer.commit()
        }

        private func upload(device: MTLDevice, pixels: UnsafePointer<UInt8>,
                            w: Int, h: Int,
                            regions: UnsafeBufferPointer<CoreRect>,
                            stride: Int) -> Bool {
            guard w > 0, h > 0 else { return false }
            if texture == nil || textureSize.w != w || textureSize.h != h {
                let desc = MTLTextureDescriptor.texture2DDescriptor(
                    pixelFormat: .bgra8Unorm, width: w, height: h,
                    mipmapped: false)
                desc.usage = .shaderRead
                desc.storageMode = .shared
                texture = device.makeTexture(descriptor: desc)
                textureSize = (w, h)
            }
            guard let texture else { return false }
            for region in regions {
                // Metal aborts on a region outside the texture;
                // never trust the caller alone.
                guard region.x >= 0, region.y >= 0,
                      region.w > 0, region.h > 0,
                      Int(region.x) + Int(region.w) <= w,
                      Int(region.y) + Int(region.h) <= h
                else { continue }
                texture.replace(
                    region: MTLRegionMake2D(Int(region.x), Int(region.y),
                                            Int(region.w), Int(region.h)),
                    mipmapLevel: 0,
                    withBytes: pixels + (Int(region.y) * w
                                         + Int(region.x)) * 4,
                    bytesPerRow: stride)
            }
            return true
        }
    }
}
