import AppKit
import Metal
import QuartzCore

/// Direct GPU Metal presenter for Blood Browser's shared-memory raw pixel surface.
///
/// Renders zero-copy `MTLTexture` views of Blood's triple-buffered shared memory
/// directly into a `CAMetalLayer` (IOSurface-backed CoreAnimation drawable) using
/// a lightweight fullscreen-triangle shader — zero PNG encoding, zero base64,
/// zero `NSImage` copies on the live rendering path.
@MainActor
final class BloodMetalRenderer {
    private static let shaderSource = """
    #include <metal_stdlib>
    using namespace metal;

    struct VertexOut {
        float4 position [[position]];
        float2 uv;
    };

    struct SurfaceUniforms {
        float2 scale;
    };

    vertex VertexOut blood_surface_vertex(uint vid [[vertex_id]]) {
        float2 pos[3] = {
            float2(-1.0, -1.0),
            float2( 3.0, -1.0),
            float2(-1.0,  3.0)
        };
        float2 uv[3] = {
            float2(0.0, 1.0),
            float2(2.0, 1.0),
            float2(0.0, -1.0)
        };
        VertexOut out;
        out.position = float4(pos[vid], 0.0, 1.0);
        out.uv = uv[vid];
        return out;
    }

    fragment float4 blood_surface_fragment(
        VertexOut in [[stage_in]],
        texture2d<float> surfaceTex [[texture(0)]],
        constant SurfaceUniforms &uniforms [[buffer(0)]]
    ) {
        constexpr sampler s(mag_filter::linear, min_filter::linear, address::clamp_to_edge);
        float2 sampleUV = in.uv * uniforms.scale;
        if (sampleUV.x > 1.0 || sampleUV.y > 1.0) {
            return float4(1.0, 1.0, 1.0, 1.0);
        }
        float4 c = surfaceTex.sample(s, sampleUV);
        // Blood outputs premultiplied RGBA8 over white backdrop; composite cleanly onto white.
        float3 rgb = c.rgb + (1.0 - c.a);
        return float4(rgb, 1.0);
    }
    """

    private struct SurfaceUniforms {
        var scaleX: Float
        var scaleY: Float
    }

    let device: MTLDevice?
    private let commandQueue: MTLCommandQueue?
    private let pipelineState: MTLRenderPipelineState?

    private weak var metalLayer: CAMetalLayer?
    private var lastSurface: BloodNativeSurface?
    private var lastFrame: BloodNativeSurfaceFrame?
    private(set) var presentedFrameCount: UInt64 = 0

    init(device: MTLDevice? = MTLCreateSystemDefaultDevice()) {
        self.device = device
        guard let device,
              let queue = device.makeCommandQueue(),
              let library = try? device.makeLibrary(source: Self.shaderSource, options: nil),
              let vfn = library.makeFunction(name: "blood_surface_vertex"),
              let ffn = library.makeFunction(name: "blood_surface_fragment") else {
            self.commandQueue = nil
            self.pipelineState = nil
            return
        }

        let desc = MTLRenderPipelineDescriptor()
        desc.vertexFunction = vfn
        desc.fragmentFunction = ffn
        desc.colorAttachments[0].pixelFormat = .bgra8Unorm

        self.commandQueue = queue
        self.pipelineState = try? device.makeRenderPipelineState(descriptor: desc)
    }

    var isReady: Bool {
        device != nil && commandQueue != nil && pipelineState != nil
    }

    func attach(to layer: CAMetalLayer) {
        self.metalLayer = layer
        layer.device = device
        layer.pixelFormat = .bgra8Unorm
        layer.colorspace = CGColorSpace(name: CGColorSpace.sRGB)
        layer.framebufferOnly = true
        layer.presentsWithTransaction = false
        layer.maximumDrawableCount = 3
        layer.isOpaque = true
        layer.backgroundColor = NSColor.white.cgColor
    }

    func updateDrawableSize(boundsSize: NSSize, backingScale: CGFloat) {
        guard let layer = metalLayer else { return }
        let scale = max(1.0, backingScale)
        let width = max(1, Int((boundsSize.width * scale).rounded()))
        let height = max(1, Int((boundsSize.height * scale).rounded()))
        layer.contentsScale = scale
        let target = CGSize(width: width, height: height)
        if layer.drawableSize != target {
            layer.drawableSize = target
            redrawLastFrame()
        }
    }

    @discardableResult
    func present(surface: BloodNativeSurface, frame: BloodNativeSurfaceFrame) -> Bool {
        lastSurface = surface
        lastFrame = frame
        return encodePresent(surface: surface, frame: frame)
    }

    func redrawLastFrame() {
        guard let surface = lastSurface, let frame = lastFrame, !surface.isClosed else { return }
        _ = encodePresent(surface: surface, frame: frame)
    }

    func clear() {
        lastSurface = nil
        lastFrame = nil
    }

    private func encodePresent(surface: BloodNativeSurface, frame: BloodNativeSurfaceFrame) -> Bool {
        guard let layer = metalLayer,
              let commandQueue,
              let pipelineState,
              layer.drawableSize.width >= 1,
              layer.drawableSize.height >= 1 else {
            return false
        }

        guard let lease = surface.acquireMetalLease(for: frame) else {
            return false
        }

        guard let drawable = layer.nextDrawable(),
              let commandBuffer = commandQueue.makeCommandBuffer() else {
            lease.release()
            return false
        }

        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = drawable.texture
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].storeAction = .store
        pass.colorAttachments[0].clearColor = MTLClearColor(red: 1, green: 1, blue: 1, alpha: 1)

        guard let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: pass) else {
            lease.release()
            return false
        }

        // Top-left anchored 1:1 pixel mapping during transient resize windows
        // prevents stretching while the engine rasterizes the next viewport size.
        let drawableW = Float(drawable.texture.width)
        let drawableH = Float(drawable.texture.height)
        let texW = max(1.0, Float(lease.pixelWidth))
        let texH = max(1.0, Float(lease.pixelHeight))
        var uniforms = SurfaceUniforms(
            scaleX: drawableW / texW,
            scaleY: drawableH / texH
        )

        encoder.setRenderPipelineState(pipelineState)
        encoder.setFragmentTexture(lease.texture, index: 0)
        encoder.setFragmentBytes(&uniforms, length: MemoryLayout<SurfaceUniforms>.stride, index: 0)
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        encoder.endEncoding()

        commandBuffer.addCompletedHandler { _ in
            lease.release()
        }
        commandBuffer.present(drawable)
        commandBuffer.commit()
        presentedFrameCount += 1
        return true
    }
}
