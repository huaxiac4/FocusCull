import Foundation

// MARK: - 多尺度锐度、全向各向同性与显著性前景辅助统计

public struct FocusAuxiliaryMetrics: Hashable, Sendable, Codable {
    /// 全局高能量块的中尺度（步长 4）梯度能量，用于计算对比度无关的边缘锐度比
    public let globalMediumGradient: Double
    /// 全局高能量块在 45°/135° 对角方向的二阶导数平衡度（0...1）
    public let globalDiagonalIsotropy: Double
    /// 灰度图全局像素标准差（反映整体反差）
    public let globalIntensityStd: Double
    /// Immerkaer 3×3 拉普拉斯中位数噪声标准差估计（区分高 ISO 噪点与真实边缘）
    public let madNoiseSigma: Double
    /// Vision 显著性掩膜前景核心区域的清晰度能量（无显著性图时为 nil）
    public let saliencyForegroundEnergy: Double?
    /// Vision 显著性掩膜背景区域的清晰度能量（无显著性图时为 nil）
    public let saliencyBackgroundEnergy: Double?
    /// 主体区域中尺度梯度能量（无主体时为 nil）
    public let subjectMediumGradient: Double?
    /// 主体区域全角度最小各向同性度（无主体时为 nil）
    public let subjectMinIsotropy: Double?
    /// 未经主体框替换前的全局最锐焦点框
    public let rawGlobalFocusRect: FocusRect?

    public init(
        globalMediumGradient: Double,
        globalDiagonalIsotropy: Double,
        globalIntensityStd: Double,
        madNoiseSigma: Double = 1.5,
        saliencyForegroundEnergy: Double? = nil,
        saliencyBackgroundEnergy: Double? = nil,
        subjectMediumGradient: Double? = nil,
        subjectMinIsotropy: Double? = nil,
        rawGlobalFocusRect: FocusRect? = nil
    ) {
        self.globalMediumGradient = globalMediumGradient
        self.globalDiagonalIsotropy = globalDiagonalIsotropy
        self.globalIntensityStd = globalIntensityStd
        self.madNoiseSigma = madNoiseSigma
        self.saliencyForegroundEnergy = saliencyForegroundEnergy
        self.saliencyBackgroundEnergy = saliencyBackgroundEnergy
        self.subjectMediumGradient = subjectMediumGradient
        self.subjectMinIsotropy = subjectMinIsotropy
        self.rawGlobalFocusRect = rawGlobalFocusRect
    }
}

// MARK: - 特征向量与轻量合焦分类器

public struct FocusFeatureVector: Sendable, Codable, Hashable {
    public let values: [Double]

    public init(values: [Double]) {
        self.values = values
    }

    public static var count: Int {
        FocusClassifierModel.featureNames.count
    }
}

public enum FocusClassifier {
    /// 从灰度缓冲按块补充计算中尺度梯度（步长 4）、对角线（45°/135°）二阶导数平衡度与 Immerkaer MAD 噪点估计
    public static func computeMultiScaleAndDiagonalStats(
        pixels: [UInt8],
        width: Int,
        height: Int,
        blocks: [FocusBlockSample],
        subjectRect: FocusRect?
    ) -> (
        globalMedGrad: Double,
        globalDiagIso: Double,
        intensityStd: Double,
        madNoiseSigma: Double,
        subjectMedGrad: Double?,
        subjectMinIso: Double?
    ) {
        guard width >= 8, height >= 8, pixels.count >= width * height, !blocks.isEmpty else {
            return (1.0, 0.85, 32.0, 1.5, nil, nil)
        }

        // 1. 快速采样计算整图灰度标准差 + Immerkaer 拉普拉斯绝对值直方图（步长 4 降采样，耗时 < 0.25ms）
        var sumI: Double = 0
        var sumI2: Double = 0
        var sampleCount: Int = 0
        var lapHist = [Int](repeating: 0, count: 256)
        var lapTotal = 0

        pixels.withUnsafeBufferPointer { buf in
            var y = 1
            while y < height - 1 {
                let rUp = (y - 1) * width
                let row = y * width
                let rDn = (y + 1) * width
                var x = 1
                while x < width - 1 {
                    let c = Int(buf[row + x])
                    let v = Double(c)
                    sumI += v
                    sumI2 += v * v
                    sampleCount += 1

                    // Immerkaer 3x3 噪声核 [1 -2 1; -2 4 -2; 1 -2 1]
                    let lap = abs(
                        Int(buf[rUp + x - 1]) - 2 * Int(buf[rUp + x]) + Int(buf[rUp + x + 1])
                        - 2 * Int(buf[row + x - 1]) + 4 * c - 2 * Int(buf[row + x + 1])
                        + Int(buf[rDn + x - 1]) - 2 * Int(buf[rDn + x]) + Int(buf[rDn + x + 1])
                    )
                    lapHist[min(255, lap)] += 1
                    lapTotal += 1
                    x += 4
                }
                y += 4
            }
        }
        let meanI = sampleCount > 0 ? sumI / Double(sampleCount) : 128.0
        let varI = sampleCount > 0 ? max(1.0, sumI2 / Double(sampleCount) - meanI * meanI) : 256.0
        let stdI = sqrt(varI)

        // 从直方图求中位数 |L * I|，换算 Immerkaer 噪声标准差估计
        var medianLap = 0.0
        if lapTotal > 0 {
            let half = lapTotal / 2
            var acc = 0
            for bin in 0..<256 {
                acc += lapHist[bin]
                if acc >= half {
                    medianLap = Double(bin)
                    break
                }
            }
        }
        let madNoiseSigma = medianLap * (sqrt(Double.pi * 0.5) / 6.0)

        // 2. 辅助闭包：计算指定块集合的中尺度梯度方差与对角各向同性度
        func blockDetailStats(for subset: ArraySlice<FocusBlockSample>) -> (medGrad: Double, diagIso: Double, xyIso: Double) {
            guard !subset.isEmpty else { return (1.0, 0.85, 0.85) }
            var totalMedGrad: Double = 0
            var totalDiagIso: Double = 0
            var totalXYIso: Double = 0
            var validCount: Int = 0

            pixels.withUnsafeBufferPointer { buf in
                for blk in subset {
                    let x0 = max(2, Int(floor(blk.rect.minX * Double(width))))
                    let y0 = max(2, Int(floor(blk.rect.minY * Double(height))))
                    let x1 = min(width - 3, Int(ceil(blk.rect.maxX * Double(width))))
                    let y1 = min(height - 3, Int(ceil(blk.rect.maxY * Double(height))))
                    guard x0 < x1, y0 < y1 else { continue }

                    var sumG2: Double = 0
                    var sumD1_2: Double = 0
                    var sumD2_2: Double = 0
                    var cnt: Int = 0

                    var y = y0
                    while y <= y1 {
                        let r = y * width
                        let rUp1 = (y - 1) * width
                        let rDn1 = (y + 1) * width
                        let rUp2 = (y - 2) * width
                        let rDn2 = (y + 2) * width
                        var x = x0
                        while x <= x1 {
                            let c = Double(buf[r + x])
                            let gx = Double(buf[r + x + 2]) - Double(buf[r + x - 2])
                            let gy = Double(buf[rDn2 + x]) - Double(buf[rUp2 + x])
                            sumG2 += (gx * gx + gy * gy) * 0.25

                            let d1 = Double(buf[rUp1 + x - 1]) - 2.0 * c + Double(buf[rDn1 + x + 1])
                            let d2 = Double(buf[rUp1 + x + 1]) - 2.0 * c + Double(buf[rDn1 + x - 1])
                            sumD1_2 += d1 * d1
                            sumD2_2 += d2 * d2
                            cnt += 1
                            x += 2
                        }
                        y += 2
                    }

                    if cnt > 0 {
                        let inv = 1.0 / Double(cnt)
                        let medG = sumG2 * inv
                        let vd1 = sumD1_2 * inv
                        let vd2 = sumD2_2 * inv
                        let dIso = (vd1 + vd2 > 1e-6) ? (2.0 * sqrt(vd1 * vd2) / (vd1 + vd2)) : 0.85
                        let xyIso = (blk.energy > 1e-6) ? min(1.0, 2.0 * blk.directional / blk.energy) : 0.85
                        totalMedGrad += medG
                        totalDiagIso += min(1.0, max(0.0, dIso))
                        totalXYIso += min(1.0, max(0.0, xyIso))
                        validCount += 1
                    }
                }
            }

            guard validCount > 0 else { return (1.0, 0.85, 0.85) }
            let invN = 1.0 / Double(validCount)
            return (totalMedGrad * invN, totalDiagIso * invN, totalXYIso * invN)
        }

        let sortedGlobal = blocks.sorted { $0.energy > $1.energy }
        let topGlobalCount = max(1, min(32, Int(ceil(Double(sortedGlobal.count) * 0.02))))
        let globalStats = blockDetailStats(for: sortedGlobal.prefix(topGlobalCount))

        var subjMedGrad: Double?
        var subjMinIso: Double?
        if let sRect = subjectRect {
            let inside = blocks
                .filter { sRect.contains(x: $0.rect.midX, y: $0.rect.midY) }
                .sorted { $0.energy > $1.energy }
            let chosen: [FocusBlockSample]
            if inside.count >= 3 {
                chosen = inside
            } else {
                // 小目标平滑退化：取距离主体中心最近的 3 块
                chosen = blocks.sorted { lhs, rhs in
                    let d1 = hypot(lhs.rect.midX - sRect.midX, lhs.rect.midY - sRect.midY)
                    let d2 = hypot(rhs.rect.midX - sRect.midX, rhs.rect.midY - sRect.midY)
                    return d1 < d2
                }.prefix(3).sorted { $0.energy > $1.energy }
            }
            if !chosen.isEmpty {
                let k = max(2, min(6, Int(ceil(Double(chosen.count) * 0.20))))
                let sStats = blockDetailStats(for: chosen.prefix(min(k, chosen.count)))
                subjMedGrad = sStats.medGrad
                subjMinIso = min(sStats.xyIso, sStats.diagIso)
            }
        }

        return (globalStats.medGrad, globalStats.diagIso, stdI, madNoiseSigma, subjMedGrad, subjMinIso)
    }

    /// 从 PhotoAnalysis 提取 25 维标准化前特征向量
    public static func extractFeatures(
        from analysis: PhotoAnalysis,
        auxiliary: FocusAuxiliaryMetrics? = nil
    ) -> FocusFeatureVector {
        let validBlocks = analysis.focusBlocks.filter { $0.energy.isFinite && $0.directional.isFinite }
        guard !validBlocks.isEmpty else {
            return FocusFeatureVector(values: Array(repeating: 0.0, count: FocusFeatureVector.count))
        }

        let sortedDesc = validBlocks.sorted { $0.energy > $1.energy }
        let energiesAsc = sortedDesc.reversed().map { max(0.0, $0.energy) }

        func blockIsotropy(_ b: FocusBlockSample) -> Double {
            let e = max(0.0, b.energy)
            let d = max(0.0, b.directional)
            guard e > 1e-6 else { return 0.0 }
            return min(1.0, max(0.0, (2.0 * d) / e))
        }

        func meanTopCount(_ kRaw: Int, of list: [FocusBlockSample]) -> (energy: Double, dir: Double, iso: Double) {
            guard !list.isEmpty else { return (0, 0, 0) }
            let k = max(1, min(list.count, kRaw))
            let slice = list.prefix(k)
            let e = slice.reduce(0.0) { $0 + max(0.0, $1.energy) } / Double(k)
            let d = slice.reduce(0.0) { $0 + max(0.0, $1.directional) } / Double(k)
            let iso = slice.reduce(0.0) { $0 + blockIsotropy($1) } / Double(k)
            return (e, d, iso)
        }

        func meanTopFraction(_ fraction: Double, of list: [FocusBlockSample]) -> (energy: Double, dir: Double, iso: Double) {
            let k = max(1, Int(ceil(Double(list.count) * fraction)))
            return meanTopCount(k, of: list)
        }

        let top1 = meanTopFraction(0.01, of: sortedDesc)
        let top2 = meanTopFraction(0.02, of: sortedDesc)
        let p90 = BatchScorer.percentile(energiesAsc, fraction: 0.90)
        let p50 = BatchScorer.percentile(energiesAsc, fraction: 0.50)
        // 全局底噪估计：最低 15% 块的中位数（即约 P7.5）
        let noiseFloor = BatchScorer.percentile(energiesAsc, fraction: 0.075)

        let logTop1 = log1p(top1.energy)
        let logTop2 = log1p(top2.energy)
        let logP90 = log1p(p90)
        let logMedian = log1p(p50)
        let logNoiseFloor = log1p(noiseFloor)
        let peakToMedian = logTop2 - logMedian

        let xyIsotropy = top2.iso
        let diagIsotropy = auxiliary?.globalDiagonalIsotropy ?? xyIsotropy
        let minAngleIsotropy = min(xyIsotropy, diagIsotropy)

        let medGrad = max(1e-3, auxiliary?.globalMediumGradient ?? (top2.energy * 0.65))
        let globalAcutance = logTop2 - log1p(medGrad)

        let intensityStd = max(1.0, auxiliary?.globalIntensityStd ?? 40.0)
        let contrastNormalizedPeak = logTop2 - 2.0 * log1p(intensityStd)
        let logMadNoise = log1p(max(0.0, auxiliary?.madNoiseSigma ?? 1.5))

        // 主体与背景对比特征（含小目标 <3 块平滑退化与追焦横移对比指数）
        let hasSubjectFlag: Double
        let subjectConf = min(1.0, max(0.0, analysis.subject?.confidence ?? 0.0))
        let subjectArea: Double
        let logSubjectBlockCount: Double
        let logSubjectCore: Double
        let subjectCoreSNR: Double
        let logSaliencyFG: Double
        let subjectToBgRatio: Double
        let subjectBoxToGlobalRatio: Double
        let subjectAcutance: Double
        let subjectIsotropy: Double
        let panningContrastIndex: Double
        let focusOverlap: Double

        if let sRect = analysis.subjectRect, sRect.area > 0.001 {
            let strictInside = sortedDesc.filter { sRect.contains(x: $0.rect.midX, y: $0.rect.midY) }
            let subjBlocks: [FocusBlockSample]
            if strictInside.count >= 3 {
                subjBlocks = strictInside
                hasSubjectFlag = 1.0
            } else {
                // 小目标平滑退化：取距主体中心最近的 3 个块，避免 <3 块断崖跳变
                subjBlocks = sortedDesc.sorted { lhs, rhs in
                    let d1 = hypot(lhs.rect.midX - sRect.midX, lhs.rect.midY - sRect.midY)
                    let d2 = hypot(rhs.rect.midX - sRect.midX, rhs.rect.midY - sRect.midY)
                    return d1 < d2
                }.prefix(3).sorted { $0.energy > $1.energy }
                hasSubjectFlag = strictInside.isEmpty ? 0.3 : 0.7
            }

            subjectArea = min(1.0, max(0.0, sRect.area))
            logSubjectBlockCount = log1p(Double(strictInside.count))

            // 计数型核心切片 k_S = clamp(ceil(0.20 * |S|), 2, 6)，避免退化为单块 argmax
            let kS = max(2, min(6, Int(ceil(Double(subjBlocks.count) * 0.20))))
            let coreStats = meanTopCount(kS, of: subjBlocks)
            let rawSubjEnergy = coreStats.energy
            logSubjectCore = log1p(max(0.0, rawSubjEnergy))
            subjectCoreSNR = log((rawSubjEnergy + 1.0) / (noiseFloor + 1.0))

            let outside = sortedDesc.filter { !sRect.intersects($0.rect) }
            let bgTopStats = outside.isEmpty ? (energy: p50, dir: p50 * 0.4, iso: xyIsotropy) : meanTopFraction(0.10, of: outside)
            let rawBgEnergy = analysis.backgroundSharpness ?? auxiliary?.saliencyBackgroundEnergy ?? bgTopStats.energy

            let fgEnergy = auxiliary?.saliencyForegroundEnergy ?? rawSubjEnergy
            logSaliencyFG = log1p(max(0.0, fgEnergy))

            subjectToBgRatio = logSaliencyFG - log1p(max(0.0, rawBgEnergy))
            subjectBoxToGlobalRatio = logSubjectCore - logTop2

            let sMedG = max(1e-3, auxiliary?.subjectMediumGradient ?? (fgEnergy * 0.65))
            subjectAcutance = logSubjectCore - log1p(sMedG)

            subjectIsotropy = auxiliary?.subjectMinIsotropy ?? coreStats.iso
            // 追焦横移对比指数：主体各向同性高 + 背景方向拉丝低 => 显著正值
            panningContrastIndex = coreStats.iso - bgTopStats.iso

            let gRect = auxiliary?.rawGlobalFocusRect ?? analysis.focusRect
            if let gRect {
                let ix0 = max(sRect.minX, gRect.minX)
                let iy0 = max(sRect.minY, gRect.minY)
                let ix1 = min(sRect.maxX, gRect.maxX)
                let iy1 = min(sRect.maxY, gRect.maxY)
                let interArea = max(0.0, ix1 - ix0) * max(0.0, iy1 - iy0)
                let denom = max(1e-6, min(sRect.area, gRect.area))
                focusOverlap = min(1.0, interArea / denom)
            } else {
                focusOverlap = 0.5
            }
        } else {
            hasSubjectFlag = 0.0
            subjectArea = 0.0
            logSubjectBlockCount = 0.0
            let centerRect = FocusRect(x: 0.20, y: 0.20, width: 0.60, height: 0.60)
            let centerBlocks = sortedDesc.filter { centerRect.contains(x: $0.rect.midX, y: $0.rect.midY) }
            let outerBlocks = sortedDesc.filter { !centerRect.contains(x: $0.rect.midX, y: $0.rect.midY) }
            let cTop = centerBlocks.isEmpty ? top2 : meanTopFraction(0.05, of: centerBlocks)
            let oTop = outerBlocks.isEmpty ? (energy: p50, dir: p50 * 0.4, iso: xyIsotropy) : meanTopFraction(0.10, of: outerBlocks)

            let fgEnergy = auxiliary?.saliencyForegroundEnergy ?? cTop.energy
            let bgEnergy = auxiliary?.saliencyBackgroundEnergy ?? oTop.energy

            logSubjectCore = log1p(max(0.0, cTop.energy))
            subjectCoreSNR = log((cTop.energy + 1.0) / (noiseFloor + 1.0))
            logSaliencyFG = log1p(max(0.0, fgEnergy))
            subjectToBgRatio = logSaliencyFG - log1p(max(0.0, bgEnergy))
            subjectBoxToGlobalRatio = logSubjectCore - logTop2
            subjectAcutance = globalAcutance
            subjectIsotropy = minAngleIsotropy
            panningContrastIndex = cTop.iso - oTop.iso
            focusOverlap = 0.5
        }

        let origMax = Double(max(analysis.pixelWidth, analysis.pixelHeight))
        let anaMax = Double(max(1, max(analysis.analyzedWidth, analysis.analyzedHeight)))
        let downscale = max(1.0, origMax / anaMax)
        let logDownscale = log(downscale)

        let values: [Double] = [
            logTop1,
            logTop2,
            logP90,
            logMedian,
            logNoiseFloor,
            peakToMedian,
            xyIsotropy,
            minAngleIsotropy,
            globalAcutance,
            contrastNormalizedPeak,
            logMadNoise,
            hasSubjectFlag,
            subjectConf,
            subjectArea,
            logSubjectBlockCount,
            logSubjectCore,
            subjectCoreSNR,
            logSaliencyFG,
            subjectToBgRatio,
            subjectBoxToGlobalRatio,
            subjectAcutance,
            subjectIsotropy,
            panningContrastIndex,
            focusOverlap,
            logDownscale
        ]

        let sanitized = values.map { $0.isFinite ? $0 : 0.0 }
        return FocusFeatureVector(values: sanitized)
    }

    /// 计算模型原始对数几率（logit）
    public static func predictLogit(
        features: FocusFeatureVector,
        parameters: FocusClassifierParameters = FocusClassifierModel.defaultParameters
    ) -> Double {
        let x = features.values
        switch parameters.kind {
        case .logisticRegression:
            let dim = min(x.count, min(parameters.linearWeights.count, min(parameters.featureMeans.count, parameters.featureStds.count)))
            var logit = parameters.linearBias
            for i in 0..<dim {
                let std = max(1e-6, parameters.featureStds[i])
                let z = min(6.0, max(-6.0, (x[i] - parameters.featureMeans[i]) / std))
                logit += parameters.linearWeights[i] * z
            }
            return logit.isFinite ? logit : 0.0

        case .gbdt:
            var score = parameters.gbdtBaseScore
            let lr = parameters.gbdtLearningRate
            for tree in parameters.gbdtTrees where !tree.isEmpty {
                var idx = 0
                var steps = 0
                while idx >= 0 && idx < tree.count && steps < 32 {
                    let node = tree[idx]
                    if node.featureIndex < 0 || node.featureIndex >= x.count {
                        score += lr * node.leafValue
                        break
                    }
                    let featVal = x[node.featureIndex]
                    idx = (featVal <= node.threshold) ? node.left : node.right
                    steps += 1
                }
            }
            return score.isFinite ? score : 0.0
        }
    }

    /// 预测单张照片合焦概率（0.0...1.0）
    public static func predictProbability(
        features: FocusFeatureVector,
        parameters: FocusClassifierParameters = FocusClassifierModel.defaultParameters
    ) -> Double {
        let logit = predictLogit(features: features, parameters: parameters)
        return sigmoid(logit)
    }

    /// 计算连拍组内推荐排序综合分：兼顾合焦概率（防背景抢焦）与主体/全局连续清晰度（精细区分同组各帧锐度梯度）
    public static func computeRankingScore(
        probability: Double,
        effectiveSharpness: Double,
        features: FocusFeatureVector
    ) -> Double {
        let safeP = probability.isFinite ? min(1.0, max(0.0, probability)) : 0.0
        let safeSharp = effectiveSharpness.isFinite ? max(0.0, effectiveSharpness) : 0.0
        let subjectLog = features.values.count > 15 ? max(0.0, features.values[15]) : log1p(safeSharp)
        let detailBonus = (0.35 + 0.65 * safeP) * (0.65 * subjectLog + 0.35 * log1p(safeSharp)) * 2.5
        return safeP * 100.0 + detailBonus
    }

    @inline(__always)
    public static func sigmoid(_ z: Double) -> Double {
        if !z.isFinite { return 0.5 }
        if z >= 35.0 { return 1.0 }
        if z <= -35.0 { return 0.0 }
        return 1.0 / (1.0 + exp(-z))
    }
}
