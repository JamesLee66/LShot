import Foundation
import Metal
import CoreGraphics
import CoreImage

/// Compiles Metal Shading Language (MSL) compute kernels at runtime via `MTLDevice.makeLibrary(source:options:)`.
/// Completely avoids requiring Xcode's offline `xcrun metal` CLI tool while delivering native Apple Silicon GPU speed.
public final class MetalShaderEngine: @unchecked Sendable {
    public static let shared = MetalShaderEngine()

    public let device: MTLDevice?
    public let commandQueue: MTLCommandQueue?
    public let ciContext: CIContext

    private var motionBlurPipeline: MTLComputePipelineState?
    private var pixelatePipeline: MTLComputePipelineState?

    private static let shaderSource = """
    #include <metal_stdlib>
    using namespace metal;

    struct MotionBlurParams {
        float2 velocityUV;
        int sampleCount;
    };

    kernel void lshot_directional_motion_blur(
        texture2d<float, access::read> inTex [[texture(0)]],
        texture2d<float, access::write> outTex [[texture(1)]],
        constant MotionBlurParams &params [[buffer(0)]],
        uint2 gid [[thread_position_in_grid]]
    ) {
        uint width = outTex.get_width();
        uint height = outTex.get_height();
        if (gid.x >= width || gid.y >= height) { return; }

        int taps = max(params.sampleCount, 1);
        if (taps <= 1 || (abs(params.velocityUV.x) < 0.0002 && abs(params.velocityUV.y) < 0.0002)) {
            outTex.write(inTex.read(gid), gid);
            return;
        }

        float2 sizeF = float2(float(width), float(height));
        float2 basePos = float2(float(gid.x), float(gid.y));
        float2 stepPx = (params.velocityUV * sizeF) / float(taps - 1);

        float4 accum = float4(0.0);
        float weightSum = 0.0;
        float center = float(taps - 1) * 0.5;

        for (int i = 0; i < taps; ++i) {
            float offset = float(i) - center;
            float w = 1.0 - (abs(offset) / (center + 1.0)) * 0.45;
            float2 samplePos = clamp(basePos + stepPx * offset, float2(0.0), sizeF - float2(1.0));
            uint2 coord = uint2(uint(samplePos.x + 0.5), uint(samplePos.y + 0.5));
            accum += inTex.read(coord) * w;
            weightSum += w;
        }

        outTex.write(accum / max(weightSum, 0.001), gid);
    }

    struct PixelateParams {
        uint4 region;
        uint blockSize;
    };

    kernel void lshot_pixelate_region(
        texture2d<float, access::read> inTex [[texture(0)]],
        texture2d<float, access::write> outTex [[texture(1)]],
        constant PixelateParams &params [[buffer(0)]],
        uint2 gid [[thread_position_in_grid]]
    ) {
        uint width = outTex.get_width();
        uint height = outTex.get_height();
        if (gid.x >= width || gid.y >= height) { return; }

        if (gid.x >= params.region.x && gid.x < params.region.x + params.region.z &&
            gid.y >= params.region.y && gid.y < params.region.y + params.region.w) {
            uint bs = max(params.blockSize, 2u);
            uint sx = params.region.x + ((gid.x - params.region.x) / bs) * bs + bs / 2;
            uint sy = params.region.y + ((gid.y - params.region.y) / bs) * bs + bs / 2;
            sx = min(sx, width - 1);
            sy = min(sy, height - 1);
            outTex.write(inTex.read(uint2(sx, sy)), gid);
        } else {
            outTex.write(inTex.read(gid), gid);
        }
    }
    """

    public init() {
        let dev = MTLCreateSystemDefaultDevice()
        self.device = dev
        self.commandQueue = dev?.makeCommandQueue()
        if let dev {
            self.ciContext = CIContext(mtlDevice: dev, options: [
                .workingColorSpace: CGColorSpace(name: CGColorSpace.sRGB)!,
                .outputColorSpace: CGColorSpace(name: CGColorSpace.sRGB)!
            ])
            compilePipelines(on: dev)
        } else {
            self.ciContext = CIContext()
        }
    }

    public var isGPUAccelerated: Bool {
        motionBlurPipeline != nil && commandQueue != nil
    }

    private func compilePipelines(on dev: MTLDevice) {
        let opts = MTLCompileOptions()
        guard let library = try? dev.makeLibrary(source: Self.shaderSource, options: opts) else {
            return
        }
        if let fnBlur = library.makeFunction(name: "lshot_directional_motion_blur") {
            motionBlurPipeline = try? dev.makeComputePipelineState(function: fnBlur)
        }
        if let fnPix = library.makeFunction(name: "lshot_pixelate_region") {
            pixelatePipeline = try? dev.makeComputePipelineState(function: fnPix)
        }
    }

    private struct MotionBlurParams {
        var velocityUV: SIMD2<Float>
        var sampleCount: Int32
        var padding: Int32 = 0
    }

    /// Applies directional GPU motion blur along `(velocityX, velocityY)` in normalized UV coordinates `[-0.1, 0.1]`.
    public func applyDirectionalMotionBlur(
        to image: CGImage,
        velocityUV: CGVector,
        sampleCount: Int = 11
    ) -> CGImage {
        let clampedX = Float(min(max(velocityUV.dx, -0.12), 0.12))
        let clampedY = Float(min(max(velocityUV.dy, -0.12), 0.12))
        guard abs(clampedX) >= 0.0003 || abs(clampedY) >= 0.0003 else {
            return image
        }

        guard let dev = device,
              let queue = commandQueue,
              let pipeline = motionBlurPipeline,
              let inTex = makeTexture(from: image, device: dev, usage: [.shaderRead]),
              let outTex = makeEmptyTexture(width: image.width, height: image.height, device: dev, usage: [.shaderWrite, .shaderRead]),
              let cmd = queue.makeCommandBuffer(),
              let enc = cmd.makeComputeCommandEncoder() else {
            return fallbackCoreImageMotionBlur(image: image, velocityUV: velocityUV)
        }

        var params = MotionBlurParams(
            velocityUV: SIMD2<Float>(clampedX, clampedY),
            sampleCount: Int32(min(max(sampleCount, 3), 21))
        )
        enc.setComputePipelineState(pipeline)
        enc.setTexture(inTex, index: 0)
        enc.setTexture(outTex, index: 1)
        enc.setBytes(&params, length: MemoryLayout<MotionBlurParams>.stride, index: 0)

        let w = max(1, pipeline.threadExecutionWidth)
        let h = max(1, pipeline.maxTotalThreadsPerThreadgroup / w)
        let threadsPerGroup = MTLSize(width: w, height: h, depth: 1)
        // Use uniform threadgroup dispatch (`dispatchThreadgroups`) so both Apple Silicon and older Intel GPUs
        // lacking non-uniform threadgroup support (`MTLGPUFamily.mac1`) execute safely (shader guards gid bounds).
        let threadgroups = MTLSize(
            width: (image.width + w - 1) / w,
            height: (image.height + h - 1) / h,
            depth: 1
        )
        enc.dispatchThreadgroups(threadgroups, threadsPerThreadgroup: threadsPerGroup)
        enc.endEncoding()
        cmd.commit()
        cmd.waitUntilCompleted()

        return makeCGImage(from: outTex) ?? image
    }

    private func fallbackCoreImageMotionBlur(image: CGImage, velocityUV: CGVector) -> CGImage {
        let ciInput = CIImage(cgImage: image)
        let dx = velocityUV.dx * Double(image.width)
        let dy = velocityUV.dy * Double(image.height)
        let radius = hypot(dx, dy) * 0.5
        let angle = atan2(dy, dx)
        guard let filter = CIFilter(name: "CIMotionBlur") else { return image }
        filter.setValue(ciInput, forKey: kCIInputImageKey)
        filter.setValue(radius, forKey: kCIInputRadiusKey)
        filter.setValue(angle, forKey: kCIInputAngleKey)
        guard let output = filter.outputImage?.cropped(to: ciInput.extent),
              let cg = ciContext.createCGImage(output, from: ciInput.extent) else {
            return image
        }
        return cg
    }

    private func makeTexture(from image: CGImage, device: MTLDevice, usage: MTLTextureUsage) -> MTLTexture? {
        let width = image.width
        let height = image.height
        guard let tex = makeEmptyTexture(width: width, height: height, device: device, usage: usage) else {
            return nil
        }
        let bytesPerRow = width * 4
        var rawBytes = [UInt8](repeating: 0, count: bytesPerRow * height)
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
        guard let ctx = CGContext(
            data: &rawBytes,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: bytesPerRow,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        tex.replace(
            region: MTLRegionMake2D(0, 0, width, height),
            mipmapLevel: 0,
            withBytes: rawBytes,
            bytesPerRow: bytesPerRow
        )
        return tex
    }

    private func makeEmptyTexture(width: Int, height: Int, device: MTLDevice, usage: MTLTextureUsage) -> MTLTexture? {
        guard width > 0 && height > 0 else { return nil }
        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rgba8Unorm,
            width: width,
            height: height,
            mipmapped: false
        )
        desc.usage = usage
        return device.makeTexture(descriptor: desc)
    }

    private func makeCGImage(from texture: MTLTexture) -> CGImage? {
        let width = texture.width
        let height = texture.height
        let bytesPerRow = width * 4
        var rawBytes = [UInt8](repeating: 0, count: bytesPerRow * height)
        texture.getBytes(
            &rawBytes,
            bytesPerRow: bytesPerRow,
            from: MTLRegionMake2D(0, 0, width, height),
            mipmapLevel: 0
        )
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
        guard let provider = CGDataProvider(data: Data(rawBytes) as CFData) else { return nil }
        return CGImage(
            width: width,
            height: height,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: bytesPerRow,
            space: colorSpace,
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
            provider: provider,
            decode: nil,
            shouldInterpolate: true,
            intent: .defaultIntent
        )
    }
}
