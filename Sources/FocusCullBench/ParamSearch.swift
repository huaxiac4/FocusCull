import FocusCullCore
import Foundation

// MARK: - 超参数网格搜索（主体权重、方向权重、峰值比例、边缘裁剪）

public struct ParamSearchResult: Sendable {
    public let subjectWeight: Double
    public let directionalWeight: Double
    public let topFraction: Double
    public let edgeTrim: Double
    public let aucAll: Double
    public let aucReal: Double?
    public let burstTop1: Double
    public let burstSpearman: Double
    public let compositeScore: Double
}

public enum FocusParamSearch {
    /// 复用已缓存的 focusBlocks 在毫秒级完成权重与峰值比例网格搜索
    public static func searchWeightGrid(
        samples: [ManifestSample],
        cachedAnalyses: [PhotoAnalysis]
    ) -> [ParamSearchResult] {
        let subjectWeights = [0.50, 0.65, 0.80, 0.90, 1.00]
        let directionalWeights = [0.25, 0.45, 0.65, 0.80]
        let topFractions = [0.01, 0.02, 0.05, 0.10]
        let edgeTrims = [0.0, 0.05]

        var results: [ParamSearchResult] = []

        for sw in subjectWeights {
            for dw in directionalWeights {
                for tf in topFractions {
                    for trim in edgeTrims {
                        let opts = FocusAnalyzerOptions(
                            topFraction: tf,
                            directionalWeight: dw,
                            edgeTrim: trim,
                            enableSubjectDetection: true,
                            subjectFocusWeight: sw,
                            useClassifier: false,
                            legacyBaselineMode: false
                        )
                        var evaluated: [EvaluatedSample] = []
                        evaluated.reserveCapacity(samples.count)
                        for (sample, base) in zip(samples, cachedAnalyses) {
                            let recomputed = FocusAnalyzer.recomputeFromCachedBlocks(base, options: opts)
                            evaluated.append(EvaluatedSample(
                                sample: sample,
                                score: recomputed.rawScore,
                                rankingScore: recomputed.rawScore,
                                predictedSharpAtDefault: recomputed.rawScore >= 120.0,
                                failed: recomputed.isFailed
                            ))
                        }

                        let valid = evaluated.filter { !$0.failed }
                        let aucAll = BenchmarkMetrics.rocAUC(
                            scores: valid.map(\.score),
                            labels: valid.map(\.sample.isSharp)
                        ) ?? 0.5

                        let realValid = valid.filter { $0.sample.isRealData }
                        let aucReal = BenchmarkMetrics.rocAUC(
                            scores: realValid.map(\.score),
                            labels: realValid.map(\.sample.isSharp)
                        )
                        let burst = BenchmarkMetrics.evaluateBursts(valid)
                        let composite = 0.40 * aucAll
                            + 0.30 * (aucReal ?? aucAll)
                            + 0.20 * (burst.groupCount > 0 ? burst.top1Accuracy : aucAll)
                            + 0.10 * (burst.groupCount > 0 ? max(0.0, burst.meanSpearman) : aucAll)

                        results.append(ParamSearchResult(
                            subjectWeight: sw,
                            directionalWeight: dw,
                            topFraction: tf,
                            edgeTrim: trim,
                            aucAll: aucAll,
                            aucReal: aucReal,
                            burstTop1: burst.top1Accuracy,
                            burstSpearman: burst.meanSpearman,
                            compositeScore: composite
                        ))
                    }
                }
            }
        }

        return results.sorted { $0.compositeScore > $1.compositeScore }
    }
}
