import Foundation
import Metal

// MARK: - Metal GPU 清晰度计算引擎

public final class MetalFocusEngine: @unchecked Sendable {
    public static let shared = MetalFocusEngine()

    public let isAvailable: Bool
    public let deviceName: String

    private let device: MTLDevice?
    private let commandQueue: MTLCommandQueue?
    private let blurPipeline: MTLComputePipelineState?
    private let blocksPipeline: MTLComputePipelineState?

    private struct BlurParams {
        var width: UInt32
        var height: UInt32
    }

    private struct BlockParams {
        var width: UInt32
        var height: UInt32
        var blockSize: UInt32
        var blockStride: UInt32
        var cols: UInt32
        var rows: UInt32
    }

    private struct BlockOutput {
        var x: UInt32
        var y: UInt32
        var varX: Float
        var varY: Float
    }

    private static let shaderSource = """
    #include <metal_stdlib>
    using namespace metal;

    struct BlurParams {
        uint width;
        uint height;
    };

    struct BlockParams {
        uint width;
        uint height;
        uint blockSize;
        uint blockStride;
        uint cols;
        uint rows;
    };

    struct BlockOutput {
        uint x;
        uint y;
        float varX;
        float varY;
    };

    // 3x3 二项式平滑核 [1 2 1; 2 4 2; 1 2 1] / 16
    kernel void focusBlur(
        device const uchar* input [[buffer(0)]],
        device float* output [[buffer(1)]],
        constant BlurParams& params [[buffer(2)]],
        uint2 gid [[thread_position_in_grid]]
    ) {
        if (gid.x >= params.width || gid.y >= params.height) {
            return;
        }
        uint w = params.width;
        uint h = params.height;
        uint idx = gid.y * w + gid.x;

        if (gid.x == 0 || gid.y == 0 || gid.x + 1 >= w || gid.y + 1 >= h) {
            output[idx] = float(input[idx]);
            return;
        }

        uint rPrev = (gid.y - 1) * w;
        uint rCurr = gid.y * w;
        uint rNext = (gid.y + 1) * w;

        float sum =
            float(input[rPrev + gid.x - 1]) + 2.0f * float(input[rPrev + gid.x]) + float(input[rPrev + gid.x + 1]) +
            2.0f * float(input[rCurr + gid.x - 1]) + 4.0f * float(input[rCurr + gid.x]) + 2.0f * float(input[rCurr + gid.x + 1]) +
            float(input[rNext + gid.x - 1]) + 2.0f * float(input[rNext + gid.x]) + float(input[rNext + gid.x + 1]);

        output[idx] = sum * 0.0625f;
    }

    // 计算每个 block 的水平与垂直二阶导数方差
    kernel void focusBlocks(
        device const float* blurred [[buffer(0)]],
        device BlockOutput* results [[buffer(1)]],
        constant BlockParams& params [[buffer(2)]],
        uint2 gid [[thread_position_in_grid]]
    ) {
        if (gid.x >= params.cols || gid.y >= params.rows) {
            return;
        }
        uint w = params.width;
        uint h = params.height;
        uint effBlock = params.blockSize;
        uint stride = params.blockStride;

        uint x0 = min(gid.x * stride, w - effBlock);
        uint y0 = min(gid.y * stride, h - effBlock);

        uint xStart = max(1u, x0 + 1u);
        uint yStart = max(1u, y0 + 1u);
        uint xEnd = min(w - 2u, x0 + effBlock - 2u);
        uint yEnd = min(h - 2u, y0 + effBlock - 2u);

        float sumX = 0.0f;
        float sumX2 = 0.0f;
        float sumY = 0.0f;
        float sumY2 = 0.0f;
        uint count = 0u;

        if (yStart <= yEnd && xStart <= xEnd) {
            for (uint y = yStart; y <= yEnd; ++y) {
                uint row = y * w;
                uint rowUp = (y - 1u) * w;
                uint rowDown = (y + 1u) * w;
                for (uint x = xStart; x <= xEnd; ++x) {
                    float center = blurred[row + x];
                    float dxx = blurred[row + x - 1u] - 2.0f * center + blurred[row + x + 1u];
                    float dyy = blurred[rowUp + x] - 2.0f * center + blurred[rowDown + x];
                    sumX += dxx;
                    sumX2 += dxx * dxx;
                    sumY += dyy;
                    sumY2 += dyy * dyy;
                    count += 1u;
                }
            }
        }

        float varX = 0.0f;
        float varY = 0.0f;
        if (count > 0u) {
            float inv = 1.0f / float(count);
            float meanX = sumX * inv;
            float meanY = sumY * inv;
            varX = max(0.0f, sumX2 * inv - meanX * meanX);
            varY = max(0.0f, sumY2 * inv - meanY * meanY);
        }

        uint outIdx = gid.y * params.cols + gid.x;
        results[outIdx].x = x0;
        results[outIdx].y = y0;
        results[outIdx].varX = varX;
        results[outIdx].varY = varY;
    }
    """

    private init() {
        guard let dev = MTLCreateSystemDefaultDevice(),
              let queue = dev.makeCommandQueue() else {
            self.device = nil
            self.commandQueue = nil
            self.blurPipeline = nil
            self.blocksPipeline = nil
            self.isAvailable = false
            self.deviceName = "不可用（使用 CPU 回退）"
            return
        }

        do {
            let library = try dev.makeLibrary(source: Self.shaderSource, options: nil)
            guard let blurFn = library.makeFunction(name: "focusBlur"),
                  let blocksFn = library.makeFunction(name: "focusBlocks") else {
                self.device = nil
                self.commandQueue = nil
                self.blurPipeline = nil
                self.blocksPipeline = nil
                self.isAvailable = false
                self.deviceName = "\(dev.name)（内核不可用）"
                return
            }

            let blurPso = try dev.makeComputePipelineState(function: blurFn)
            let blocksPso = try dev.makeComputePipelineState(function: blocksFn)
            self.device = dev
            self.commandQueue = queue
            self.blurPipeline = blurPso
            self.blocksPipeline = blocksPso
            self.isAvailable = true
            self.deviceName = dev.name
        } catch {
            self.device = nil
            self.commandQueue = nil
            self.blurPipeline = nil
            self.blocksPipeline = nil
            self.isAvailable = false
            self.deviceName = "\(dev.name)（编译失败，回退 CPU）"
        }
    }

    /// 使用 Metal GPU 执行 3×3 平滑与分块二阶导数方差计算；失败时返回 nil 触发 CPU 回退
    public func computeBlockVariances(
        pixels: [UInt8],
        width: Int,
        height: Int,
        blockSize: Int,
        blockStride: Int
    ) -> [(x: Int, y: Int, w: Int, h: Int, varX: Double, varY: Double)]? {
        guard isAvailable,
              let device,
              let commandQueue,
              let blurPipeline,
              let blocksPipeline,
              width >= 4,
              height >= 4 else {
            return nil
        }

        let effBlock = min(blockSize, min(width, height))
        guard effBlock >= 4 else { return nil }
        let stride = max(4, min(blockStride, effBlock))
        let (cols, rows) = FocusBlockScoring.blockGridDimensions(
            width: width,
            height: height,
            blockSize: effBlock,
            blockStride: stride
        )
        let blockCount = cols * rows
        guard blockCount > 0 else { return nil }

        let pixelCount = width * height
        guard pixels.count >= pixelCount else { return nil }

        guard let inputBuffer = pixels.withUnsafeBytes({ rawPtr -> MTLBuffer? in
            guard let baseAddress = rawPtr.baseAddress else { return nil }
            return device.makeBuffer(bytes: baseAddress, length: pixelCount, options: .storageModeShared)
        }),
              let blurredBuffer = device.makeBuffer(
                length: pixelCount * MemoryLayout<Float>.stride,
                options: .storageModePrivate
              ),
              let outputBuffer = device.makeBuffer(
                length: blockCount * MemoryLayout<BlockOutput>.stride,
                options: .storageModeShared
              ),
              let commandBuffer = commandQueue.makeCommandBuffer() else {
            return nil
        }

        // Pass 1: focusBlur
        if let encoder = commandBuffer.makeComputeCommandEncoder() {
            var blurParams = BlurParams(width: UInt32(width), height: UInt32(height))
            encoder.setComputePipelineState(blurPipeline)
            encoder.setBuffer(inputBuffer, offset: 0, index: 0)
            encoder.setBuffer(blurredBuffer, offset: 0, index: 1)
            encoder.setBytes(&blurParams, length: MemoryLayout<BlurParams>.stride, index: 2)

            let tgW = min(16, blurPipeline.threadExecutionWidth)
            let tgH = max(1, min(16, blurPipeline.maxTotalThreadsPerThreadgroup / tgW))
            let threadsPerGroup = MTLSize(width: tgW, height: tgH, depth: 1)
            let gridSize = MTLSize(width: width, height: height, depth: 1)
            encoder.dispatchThreads(gridSize, threadsPerThreadgroup: threadsPerGroup)
            encoder.endEncoding()
        } else {
            return nil
        }

        // Pass 2: focusBlocks
        if let encoder = commandBuffer.makeComputeCommandEncoder() {
            var blockParams = BlockParams(
                width: UInt32(width),
                height: UInt32(height),
                blockSize: UInt32(effBlock),
                blockStride: UInt32(stride),
                cols: UInt32(cols),
                rows: UInt32(rows)
            )
            encoder.setComputePipelineState(blocksPipeline)
            encoder.setBuffer(blurredBuffer, offset: 0, index: 0)
            encoder.setBuffer(outputBuffer, offset: 0, index: 1)
            encoder.setBytes(&blockParams, length: MemoryLayout<BlockParams>.stride, index: 2)

            let tgW = min(8, blocksPipeline.threadExecutionWidth)
            let tgH = max(1, min(8, blocksPipeline.maxTotalThreadsPerThreadgroup / tgW))
            let threadsPerGroup = MTLSize(width: tgW, height: tgH, depth: 1)
            let gridSize = MTLSize(width: cols, height: rows, depth: 1)
            encoder.dispatchThreads(gridSize, threadsPerThreadgroup: threadsPerGroup)
            encoder.endEncoding()
        } else {
            return nil
        }

        commandBuffer.commit()
        commandBuffer.waitUntilCompleted()

        if commandBuffer.status != .completed {
            return nil
        }

        let ptr = outputBuffer.contents().bindMemory(to: BlockOutput.self, capacity: blockCount)
        var results: [(x: Int, y: Int, w: Int, h: Int, varX: Double, varY: Double)] = []
        results.reserveCapacity(blockCount)
        for i in 0..<blockCount {
            let item = ptr[i]
            let vx = item.varX.isFinite ? max(0.0, Double(item.varX)) : 0.0
            let vy = item.varY.isFinite ? max(0.0, Double(item.varY)) : 0.0
            results.append((
                x: Int(item.x),
                y: Int(item.y),
                w: effBlock,
                h: effBlock,
                varX: vx,
                varY: vy
            ))
        }
        return results
    }
}
