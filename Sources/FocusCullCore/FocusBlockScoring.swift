import Foundation

// MARK: - 局部清晰度块评分与合焦框定位

public struct FocusScoreSummary: Hashable, Sendable {
    public let rawScore: Double
    public let isotropicScore: Double
    public let directionalScore: Double
    public let focusRect: FocusRect?
    public let blocks: [FocusBlockSample]

    public init(
        rawScore: Double,
        isotropicScore: Double,
        directionalScore: Double,
        focusRect: FocusRect?,
        blocks: [FocusBlockSample]
    ) {
        self.rawScore = rawScore
        self.isotropicScore = isotropicScore
        self.directionalScore = directionalScore
        self.focusRect = focusRect
        self.blocks = blocks
    }
}

public enum FocusBlockScoring {
    /// 水平和垂直二阶导数方差合并为各向同性能量
    @inline(__always)
    public static func combined(varianceX: Double, varianceY: Double) -> Double {
        let vx = varianceX.isFinite ? max(0.0, varianceX) : 0.0
        let vy = varianceY.isFinite ? max(0.0, varianceY) : 0.0
        return vx + vy
    }

    /// 方向平衡指标：sqrt(varianceX * varianceY)，用于识别单向运动模糊
    @inline(__always)
    public static func directional(varianceX: Double, varianceY: Double) -> Double {
        let vx = varianceX.isFinite ? max(0.0, varianceX) : 0.0
        let vy = varianceY.isFinite ? max(0.0, varianceY) : 0.0
        return sqrt(vx * vy)
    }

    /// 按方向模糊权重混合各向同性峰值与方向平衡峰值
    @inline(__always)
    public static func blendedScore(
        isotropicPeak: Double,
        directionalPeak: Double,
        directionalWeight: Double
    ) -> Double {
        let iso = isotropicPeak.isFinite ? max(0.0, isotropicPeak) : 0.0
        let dir = directionalPeak.isFinite ? max(0.0, directionalPeak) : 0.0
        let w = directionalWeight.isFinite ? min(max(0.0, directionalWeight), 1.0) : 0.45
        return iso * (1.0 - w) + dir * w
    }

    // MARK: - CPU 3×3 二项式平滑

    /// 3×3 二项式平滑核 [1 2 1; 2 4 2; 1 2 1] / 16，抑制高 ISO 噪点和 JPEG 振铃
    public static func binomialBlur3x3(pixels: [UInt8], width: Int, height: Int) -> [Float] {
        guard width >= 3, height >= 3 else {
            return pixels.map { Float($0) }
        }
        var output = [Float](repeating: 0, count: width * height)

        // 先复制边缘像素
        for x in 0..<width {
            output[x] = Float(pixels[x])
            output[(height - 1) * width + x] = Float(pixels[(height - 1) * width + x])
        }
        for y in 0..<height {
            output[y * width] = Float(pixels[y * width])
            output[y * width + (width - 1)] = Float(pixels[y * width + (width - 1)])
        }

        pixels.withUnsafeBufferPointer { src in
            output.withUnsafeMutableBufferPointer { dst in
                for y in 1..<(height - 1) {
                    let rowPrev = (y - 1) * width
                    let rowCurr = y * width
                    let rowNext = (y + 1) * width
                    for x in 1..<(width - 1) {
                        let sum =
                            Int(src[rowPrev + x - 1]) + 2 * Int(src[rowPrev + x]) + Int(src[rowPrev + x + 1]) +
                            2 * Int(src[rowCurr + x - 1]) + 4 * Int(src[rowCurr + x]) + 2 * Int(src[rowCurr + x + 1]) +
                            Int(src[rowNext + x - 1]) + 2 * Int(src[rowNext + x]) + Int(src[rowNext + x + 1])
                        dst[rowCurr + x] = Float(sum) * 0.0625
                    }
                }
            }
        }
        return output
    }

    // MARK: - CPU Block 方差计算

    /// 计算网格布局参数
    public static func blockGridDimensions(
        width: Int,
        height: Int,
        blockSize: Int,
        blockStride: Int
    ) -> (cols: Int, rows: Int) {
        guard width >= 4, height >= 4 else { return (0, 0) }
        let effBlock = min(blockSize, min(width, height))
        let stride = max(4, min(blockStride, effBlock))
        let cols = max(1, (width - effBlock) / stride + 1)
        let rows = max(1, (height - effBlock) / stride + 1)
        return (cols, rows)
    }

    /// CPU 计算每个 block 的 (varianceX, varianceY)，与 Metal kernel 保持数学一致
    public static func computeBlockVariancesCPU(
        blurred: [Float],
        width: Int,
        height: Int,
        blockSize: Int,
        blockStride: Int
    ) -> [(x: Int, y: Int, w: Int, h: Int, varX: Double, varY: Double)] {
        let effBlock = min(blockSize, min(width, height))
        guard effBlock >= 4 else { return [] }
        let stride = max(4, min(blockStride, effBlock))
        let (cols, rows) = blockGridDimensions(width: width, height: height, blockSize: effBlock, blockStride: stride)

        var results: [(Int, Int, Int, Int, Double, Double)] = []
        results.reserveCapacity(cols * rows)

        blurred.withUnsafeBufferPointer { buf in
            for r in 0..<rows {
                let y0 = min(r * stride, height - effBlock)
                let yStart = max(1, y0 + 1)
                let yEnd = min(height - 2, y0 + effBlock - 2)
                for c in 0..<cols {
                    let x0 = min(c * stride, width - effBlock)
                    let xStart = max(1, x0 + 1)
                    let xEnd = min(width - 2, x0 + effBlock - 2)

                    var sumX: Double = 0
                    var sumX2: Double = 0
                    var sumY: Double = 0
                    var sumY2: Double = 0
                    var count: Int = 0

                    if yStart <= yEnd && xStart <= xEnd {
                        for y in yStart...yEnd {
                            let row = y * width
                            let rowUp = (y - 1) * width
                            let rowDown = (y + 1) * width
                            for x in xStart...xEnd {
                                let center = Double(buf[row + x])
                                let dxx = Double(buf[row + x - 1]) - 2.0 * center + Double(buf[row + x + 1])
                                let dyy = Double(buf[rowUp + x]) - 2.0 * center + Double(buf[rowDown + x])
                                sumX += dxx
                                sumX2 += dxx * dxx
                                sumY += dyy
                                sumY2 += dyy * dyy
                                count += 1
                            }
                        }
                    }

                    if count > 0 {
                        let inv = 1.0 / Double(count)
                        let meanX = sumX * inv
                        let meanY = sumY * inv
                        let varX = max(0.0, sumX2 * inv - meanX * meanX)
                        let varY = max(0.0, sumY2 * inv - meanY * meanY)
                        results.append((x0, y0, effBlock, effBlock, varX, varY))
                    } else {
                        results.append((x0, y0, effBlock, effBlock, 0.0, 0.0))
                    }
                }
            }
        }
        return results
    }

    // MARK: - 从块方差汇总分数与合焦框

    public static func summarize(
        rawBlocks: [(x: Int, y: Int, w: Int, h: Int, varX: Double, varY: Double)],
        imageWidth: Int,
        imageHeight: Int,
        options: FocusAnalyzerOptions
    ) -> FocusScoreSummary {
        guard !rawBlocks.isEmpty, imageWidth > 0, imageHeight > 0 else {
            return FocusScoreSummary(rawScore: 0, isotropicScore: 0, directionalScore: 0, focusRect: nil, blocks: [])
        }

        let invW = 1.0 / Double(imageWidth)
        let invH = 1.0 / Double(imageHeight)

        let allSamples: [FocusBlockSample] = rawBlocks.map { b in
            let rect = FocusRect(
                x: Double(b.x) * invW,
                y: Double(b.y) * invH,
                width: Double(b.w) * invW,
                height: Double(b.h) * invH
            ).clamped()
            let energy = combined(varianceX: b.varX, varianceY: b.varY)
            let dir = directional(varianceX: b.varX, varianceY: b.varY)
            return FocusBlockSample(rect: rect, energy: energy, directional: dir)
        }

        // 排除边缘 edgeTrim 比例内的块
        let trim = min(max(0.0, options.edgeTrim), 0.25)
        let activeBlocks: [FocusBlockSample]
        if trim > 0 {
            let filtered = allSamples.filter { block in
                block.rect.midX >= trim &&
                block.rect.midX <= (1.0 - trim) &&
                block.rect.midY >= trim &&
                block.rect.midY <= (1.0 - trim)
            }
            activeBlocks = filtered.isEmpty ? allSamples : filtered
        } else {
            activeBlocks = allSamples
        }

        let (isoPeak, dirPeak, score) = scoreBlocks(
            activeBlocks,
            topFraction: options.topFraction,
            directionalWeight: options.directionalWeight
        )

        let focusRect = computeFocusRect(
            from: activeBlocks,
            imageWidth: imageWidth,
            imageHeight: imageHeight
        )

        return FocusScoreSummary(
            rawScore: score,
            isotropicScore: isoPeak,
            directionalScore: dirPeak,
            focusRect: focusRect,
            blocks: allSamples
        )
    }

    /// 对给定块集合计算 topFraction 峰值分
    public static func scoreBlocks(
        _ blocks: [FocusBlockSample],
        topFraction: Double,
        directionalWeight: Double
    ) -> (isotropicPeak: Double, directionalPeak: Double, blended: Double) {
        let valid = blocks.filter { $0.energy.isFinite && $0.directional.isFinite }
        guard !valid.isEmpty else { return (0, 0, 0) }
        let sorted = valid.sorted { $0.energy > $1.energy }
        let safeTopFraction = topFraction.isFinite ? min(max(0.005, topFraction), 1.0) : 0.02
        let topCount = max(1, Int(ceil(Double(sorted.count) * safeTopFraction)))
        let topSlice = sorted.prefix(topCount)

        let isoPeak = topSlice.reduce(0.0) { $0 + max(0.0, $1.energy) } / Double(topSlice.count)
        let dirPeak = topSlice.reduce(0.0) { $0 + max(0.0, $1.directional) } / Double(topSlice.count)
        let score = blendedScore(
            isotropicPeak: isoPeak,
            directionalPeak: dirPeak,
            directionalWeight: directionalWeight
        )
        return (isoPeak, dirPeak, score)
    }

    // MARK: - 局部合焦框定位

    /// 基于局部清晰度块聚类计算合焦框（不出现全屏框）
    public static func computeFocusRect(
        from blocks: [FocusBlockSample],
        imageWidth: Int,
        imageHeight: Int
    ) -> FocusRect? {
        guard !blocks.isEmpty, imageWidth > 0, imageHeight > 0 else { return nil }
        let valid = blocks.filter {
            $0.energy.isFinite &&
            $0.rect.x.isFinite && $0.rect.y.isFinite &&
            $0.rect.width.isFinite && $0.rect.height.isFinite
        }
        guard !valid.isEmpty else { return nil }
        let sorted = valid.sorted { $0.energy > $1.energy }
        guard let anchor = sorted.first, anchor.energy > 0 else { return nil }

        let w = Double(imageWidth)
        let h = Double(imageHeight)
        let maxDim = max(w, h)
        let maxDistancePx = maxDim * 0.36
        let minEnergy = anchor.energy * 0.28

        let anchorCx = anchor.rect.midX * w
        let anchorCy = anchor.rect.midY * h

        var cluster: [FocusBlockSample] = [anchor]
        cluster.reserveCapacity(48)

        for block in sorted.dropFirst() {
            if cluster.count >= 48 { break }
            if block.energy < minEnergy { break }
            let cx = block.rect.midX * w
            let cy = block.rect.midY * h
            let dist = hypot(cx - anchorCx, cy - anchorCy)
            if dist <= maxDistancePx {
                cluster.append(block)
            }
        }

        var minX = cluster[0].rect.minX
        var minY = cluster[0].rect.minY
        var maxX = cluster[0].rect.maxX
        var maxY = cluster[0].rect.maxY

        for block in cluster.dropFirst() {
            minX = min(minX, block.rect.minX)
            minY = min(minY, block.rect.minY)
            maxX = max(maxX, block.rect.maxX)
            maxY = max(maxY, block.rect.maxY)
        }

        // 向四周扩 5.5% + 10px
        let padX = 0.055 + 10.0 / w
        let padY = 0.055 + 10.0 / h

        var rect = FocusRect(
            x: minX - padX,
            y: minY - padY,
            width: (maxX - minX) + 2.0 * padX,
            height: (maxY - minY) + 2.0 * padY
        ).clamped()

        // 如果框超过画面宽或高的 78%，围绕 anchor 收缩成紧凑框，避免无意义的全屏框
        if rect.width > 0.78 || rect.height > 0.78 {
            let compactW = min(max(anchor.rect.width * 3.0 + 0.08, 0.16), 0.36)
            let compactH = min(max(anchor.rect.height * 3.0 + 0.08, 0.16), 0.36)
            let cx = anchor.rect.midX
            let cy = anchor.rect.midY
            let x = min(max(0.0, cx - compactW * 0.5), 1.0 - compactW)
            let y = min(max(0.0, cy - compactH * 0.5), 1.0 - compactH)
            rect = FocusRect(x: x, y: y, width: compactW, height: compactH).clamped()
        }

        return rect
    }

    // MARK: - 主体区域重评分

    /// 在给定主体候选框内利用已有 focusBlocks 重新计算局部清晰度分数
    /// 要求主体框至少包含 3 个块，否则返回 nil（回退全局分）
    public static func rescoreInRegion(
        region: FocusRect,
        blocks: [FocusBlockSample],
        topFraction: Double = 0.02,
        directionalWeight: Double = 0.45
    ) -> (isotropicPeak: Double, directionalPeak: Double, score: Double, matchingBlocks: [FocusBlockSample])? {
        // 仅纳入中心点落在主体框内的块，避免紧贴主体边缘的高频背景块污染主体清晰度评分
        let inside = blocks.filter { block in
            region.contains(x: block.rect.midX, y: block.rect.midY)
        }
        guard inside.count >= 3 else { return nil }
        let (iso, dir, score) = scoreBlocks(
            inside,
            topFraction: topFraction,
            directionalWeight: directionalWeight
        )
        return (iso, dir, score, inside)
    }

    /// 混合全局分数与主体区域分数
    public static func blendGlobalAndSubject(
        globalScore: Double,
        subjectScore: Double?,
        subjectWeight: Double
    ) -> Double {
        guard let subjectScore else { return globalScore }
        let w = min(max(0.0, subjectWeight), 1.0)
        return globalScore * (1.0 - w) + subjectScore * w
    }
}
