import Foundation

// MARK: - 判定灵敏度

public enum SensitivityPreset: String, CaseIterable, Hashable, Sendable, Codable, Identifiable {
    case relaxed
    case balanced
    case strict

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .relaxed: return "宽松"
        case .balanced: return "标准"
        case .strict: return "严格"
        }
    }

    /// 阈值偏移：宽松 -8，标准 0，严格 +8
    public var bias: Double {
        switch self {
        case .relaxed: return -8.0
        case .balanced: return 0.0
        case .strict: return 8.0
        }
    }
}

// MARK: - 批量归一化与自动阈值结果

public struct BatchScoringResult: Sendable {
    public let normalizedScores: [URL: Double]
    public let p90Reference: Double
    public let maxRawScore: Double
    public let isLowSharpnessBatch: Bool
    public let baseAutoThreshold: Double
    public let cappedAutoThreshold: Double
    public let effectiveThreshold: Double

    public init(
        normalizedScores: [URL: Double],
        p90Reference: Double,
        maxRawScore: Double,
        isLowSharpnessBatch: Bool,
        baseAutoThreshold: Double,
        cappedAutoThreshold: Double,
        effectiveThreshold: Double
    ) {
        self.normalizedScores = normalizedScores
        self.p90Reference = p90Reference
        self.maxRawScore = maxRawScore
        self.isLowSharpnessBatch = isLowSharpnessBatch
        self.baseAutoThreshold = baseAutoThreshold
        self.cappedAutoThreshold = cappedAutoThreshold
        self.effectiveThreshold = effectiveThreshold
    }
}

// MARK: - 批量归一化与自动阈值计算器

public enum BatchScorer {
    /// 计算升序数组指定分位点（0...1），使用线性插值
    public static func percentile(_ sortedValues: [Double], fraction: Double) -> Double {
        guard !sortedValues.isEmpty else { return 0 }
        if sortedValues.count == 1 { return sortedValues[0] }
        let p = min(max(0.0, fraction), 1.0)
        let idx = p * Double(sortedValues.count - 1)
        let lower = Int(floor(idx))
        let upper = Int(ceil(idx))
        if lower == upper {
            return sortedValues[lower]
        }
        let weight = idx - Double(lower)
        return sortedValues[lower] * (1.0 - weight) + sortedValues[upper] * weight
    }

    /// 使用 p90 参考分对整批原始分数归一化到 0...100
    public static func normalize(rawScores: [Double]) -> (scores: [Double], p90: Double, maxRaw: Double) {
        guard !rawScores.isEmpty else { return ([], 0, 0) }
        let sanitized = rawScores.map { $0.isFinite ? max(0.0, $0) : 0.0 }
        let sorted = sanitized.sorted()
        let p90 = percentile(sorted, fraction: 0.90)
        let maxRaw = sorted.last ?? 0

        guard p90 > 1e-9 else {
            return (Array(repeating: 0.0, count: sanitized.count), 0, maxRaw)
        }

        let normalized = sanitized.map { raw in
            min(100.0, max(0.0, 100.0 * raw / p90))
        }
        return (normalized, p90, maxRaw)
    }

    /// 双峰最大 gap 自动阈值：
    /// 找相邻分数最大 gap；如果 gap >= 24、两侧都有照片、lowerMean <= 72、upperMean >= 52、差值 >= 28，
    /// 则用 gap 中点 clamp 12...60；否则回退 50。
    public static func computeBaseAutoThreshold(normalizedScores: [Double]) -> Double {
        guard normalizedScores.count >= 2 else { return 50.0 }
        let sorted = normalizedScores.sorted()

        var bestGap: Double = -1
        var bestIndex: Int = -1

        for i in 0..<(sorted.count - 1) {
            let gap = sorted[i + 1] - sorted[i]
            if gap > bestGap {
                bestGap = gap
                bestIndex = i
            }
        }

        guard bestIndex >= 0, bestGap >= 24.0 else {
            return 50.0
        }

        let lowerSlice = sorted[0...bestIndex]
        let upperSlice = sorted[(bestIndex + 1)..<sorted.count]
        guard !lowerSlice.isEmpty, !upperSlice.isEmpty else {
            return 50.0
        }

        let lowerMean = lowerSlice.reduce(0.0, +) / Double(lowerSlice.count)
        let upperMean = upperSlice.reduce(0.0, +) / Double(upperSlice.count)

        if lowerMean <= 72.0 && upperMean >= 52.0 && (upperMean - lowerMean) >= 28.0 {
            let midpoint = (sorted[bestIndex] + sorted[bestIndex + 1]) * 0.5
            return min(max(midpoint, 12.0), 60.0)
        }

        return 50.0
    }

    /// 应用「最多疑似失焦比例」上限，避免 500 张里 300 多张被误标成失焦
    public static func applyMaxBlurCap(
        baseAutoThreshold: Double,
        normalizedScores: [Double],
        maxBlurFraction: Double
    ) -> Double {
        guard normalizedScores.count >= 2 else { return baseAutoThreshold }
        let clampedFraction = min(max(0.10, maxBlurFraction), 0.70)
        let sorted = normalizedScores.sorted()
        let cap = percentile(sorted, fraction: clampedFraction)
        return min(baseAutoThreshold, cap)
    }

    /// 完整批量评估（当 PhotoAnalysis 带有分类器 focusProbability 且 preferProbability 为 true 时，优先按校准概率判定）
    public static func evaluate(
        analyses: [PhotoAnalysis],
        maxBlurFraction: Double = 0.45,
        sensitivity: SensitivityPreset = .balanced,
        isAutoThreshold: Bool = true,
        manualThreshold: Double = 50.0,
        preferProbability: Bool = true
    ) -> BatchScoringResult {
        let valid = analyses.filter { !$0.isFailed }
        guard !valid.isEmpty else {
            let eff = isAutoThreshold
                ? min(max(50.0 + sensitivity.bias, 0.0), 100.0)
                : min(max(manualThreshold, 0.0), 100.0)
            return BatchScoringResult(
                normalizedScores: [:],
                p90Reference: 0,
                maxRawScore: 0,
                isLowSharpnessBatch: false,
                baseAutoThreshold: 50.0,
                cappedAutoThreshold: 50.0,
                effectiveThreshold: eff
            )
        }

        let rawList = valid.map(\.rawScore)
        let (normList, p90, maxRaw) = normalize(rawScores: rawList)

        let useProbabilityMode = preferProbability && valid.contains {
            if let p = $0.focusProbability, p.isFinite { return true }
            return false
        }

        if useProbabilityMode {
            var scoreMap: [URL: Double] = [:]
            scoreMap.reserveCapacity(valid.count)
            var maxProb = 0.0
            for (item, fallbackNorm) in zip(valid, normList) {
                if let prob = item.focusProbability, prob.isFinite {
                    let clamped = min(1.0, max(0.0, prob))
                    maxProb = max(maxProb, clamped)
                    scoreMap[item.url] = clamped * 100.0
                } else {
                    scoreMap[item.url] = fallbackNorm
                }
            }

            let baseAuto = 50.0
            let cappedAuto = 50.0
            let finalAuto = min(max(cappedAuto + sensitivity.bias, 0.0), 100.0)
            let effective = isAutoThreshold ? finalAuto : min(max(manualThreshold, 0.0), 100.0)

            return BatchScoringResult(
                normalizedScores: scoreMap,
                p90Reference: p90,
                maxRawScore: maxRaw,
                isLowSharpnessBatch: maxProb < 0.35 && maxRaw < 120.0,
                baseAutoThreshold: baseAuto,
                cappedAutoThreshold: cappedAuto,
                effectiveThreshold: effective
            )
        }

        var scoreMap: [URL: Double] = [:]
        scoreMap.reserveCapacity(valid.count)
        for (item, score) in zip(valid, normList) {
            scoreMap[item.url] = score
        }

        let baseAuto = computeBaseAutoThreshold(normalizedScores: normList)
        let cappedAuto = applyMaxBlurCap(
            baseAutoThreshold: baseAuto,
            normalizedScores: normList,
            maxBlurFraction: maxBlurFraction
        )
        let finalAuto = min(max(cappedAuto + sensitivity.bias, 0.0), 100.0)
        let effective = isAutoThreshold ? finalAuto : min(max(manualThreshold, 0.0), 100.0)

        return BatchScoringResult(
            normalizedScores: scoreMap,
            p90Reference: p90,
            maxRawScore: maxRaw,
            isLowSharpnessBatch: maxRaw < 120.0,
            baseAutoThreshold: baseAuto,
            cappedAutoThreshold: cappedAuto,
            effectiveThreshold: effective
        )
    }
}
