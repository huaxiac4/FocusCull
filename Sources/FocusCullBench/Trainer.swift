import FocusCullCore
import Foundation

#if canImport(CreateML) && canImport(TabularData)
import CreateML
import TabularData
#endif

// MARK: - 轻量分类器训练器（L2 逻辑回归 / 正则化 GBDT + 可选 CreateML 对照）

public struct FeatureRow: Sendable {
    public let sample: ManifestSample
    public let features: [Double]
    public let rawScore: Double
    public let failed: Bool
}

public struct TrainedModelReport: Sendable {
    public let name: String
    public let parameters: FocusClassifierParameters
    public let valAUC: Double
    public let valRealAUC: Double?
    public let valF1: Double
    public let testAUC: Double
    public let testRealAUC: Double?
    public let testF1: Double
}

public enum FocusModelTrainer {
    /// 计算样本权重：平衡正负样本，并适度提升真实模糊样本权重，防止模型只拟合合成退化
    public static func computeSampleWeights(_ rows: [FeatureRow], realBlurBoost: Double = 2.5) -> [Double] {
        let posCount = max(1, rows.filter { $0.sample.isSharp }.count)
        let negCount = max(1, rows.count - posCount)
        let total = Double(rows.count)
        let wPos = total / (2.0 * Double(posCount))
        let wNeg = total / (2.0 * Double(negCount))

        var weights = rows.map { row -> Double in
            var w = row.sample.isSharp ? wPos : wNeg
            if row.sample.isRealData && !row.sample.isSharp {
                w *= realBlurBoost
            }
            return w
        }
        let meanW = weights.reduce(0, +) / max(1.0, Double(weights.count))
        if meanW > 1e-9 {
            weights = weights.map { $0 / meanW }
        }
        return weights
    }

    /// 仅基于训练集统计均值与标准差（防验证/测试泄漏）
    public static func fitStandardizer(_ trainRows: [FeatureRow]) -> (means: [Double], stds: [Double]) {
        let dim = FocusFeatureVector.count
        guard !trainRows.isEmpty else {
            return (Array(repeating: 0, count: dim), Array(repeating: 1, count: dim))
        }
        let n = Double(trainRows.count)
        var means = [Double](repeating: 0, count: dim)
        for row in trainRows {
            for j in 0..<min(dim, row.features.count) {
                means[j] += row.features[j]
            }
        }
        for j in 0..<dim { means[j] /= n }

        var vars = [Double](repeating: 0, count: dim)
        for row in trainRows {
            for j in 0..<min(dim, row.features.count) {
                let d = row.features[j] - means[j]
                vars[j] += d * d
            }
        }
        let stds = vars.map { v -> Double in
            let s = sqrt(v / n)
            return s > 1e-6 ? s : 1.0
        }
        return (means, stds)
    }

    /// 训练 L2 正则化逻辑回归（Adam + 全批量梯度 + 验证集网格选 λ + 偏置校准至 0.50 最优阈值）
    public static func trainLogisticRegression(
        trainRows: [FeatureRow],
        valRows: [FeatureRow],
        version: String = "2.0.0-lr"
    ) -> FocusClassifierParameters {
        let dim = FocusFeatureVector.count
        let (means, stds) = fitStandardizer(trainRows)
        let weightsSample = computeSampleWeights(trainRows)

        let xTrain: [[Double]] = trainRows.map { row in
            (0..<dim).map { j in
                let v = j < row.features.count ? row.features[j] : 0.0
                return min(6.0, max(-6.0, (v - means[j]) / stds[j]))
            }
        }
        let yTrain: [Double] = trainRows.map { $0.sample.isSharp ? 1.0 : 0.0 }

        let lambdas: [Double] = [0.02, 0.1, 0.5, 2.0, 8.0, 25.0]
        var bestParams: FocusClassifierParameters?
        var bestValScore = -1.0

        for lambda in lambdas {
            var w = [Double](repeating: 0.0, count: dim)
            var b = 0.0
            var mW = [Double](repeating: 0.0, count: dim)
            var vW = [Double](repeating: 0.0, count: dim)
            var mB = 0.0
            var vB = 0.0

            let lr = 0.06
            let beta1 = 0.9
            let beta2 = 0.999
            let eps = 1e-8
            let nDouble = max(1.0, Double(xTrain.count))

            for step in 1...450 {
                var gradW = [Double](repeating: 0.0, count: dim)
                var gradB = 0.0

                for i in 0..<xTrain.count {
                    var z = b
                    let xi = xTrain[i]
                    for j in 0..<dim { z += w[j] * xi[j] }
                    let p = FocusClassifier.sigmoid(z)
                    let err = (p - yTrain[i]) * weightsSample[i]
                    gradB += err
                    for j in 0..<dim {
                        gradW[j] += err * xi[j]
                    }
                }

                gradB /= nDouble
                for j in 0..<dim {
                    gradW[j] = gradW[j] / nDouble + (lambda / nDouble) * w[j]
                }

                let t = Double(step)
                let corr1 = 1.0 - pow(beta1, t)
                let corr2 = 1.0 - pow(beta2, t)

                mB = beta1 * mB + (1.0 - beta1) * gradB
                vB = beta2 * vB + (1.0 - beta2) * gradB * gradB
                b -= lr * (mB / corr1) / (sqrt(vB / corr2) + eps)

                for j in 0..<dim {
                    mW[j] = beta1 * mW[j] + (1.0 - beta1) * gradW[j]
                    vW[j] = beta2 * vW[j] + (1.0 - beta2) * gradW[j] * gradW[j]
                    w[j] -= lr * (mW[j] / corr1) / (sqrt(vW[j] / corr2) + eps)
                }
            }

            let rawParams = FocusClassifierParameters(
                version: version,
                kind: .logisticRegression,
                featureNames: FocusClassifierModel.featureNames,
                featureMeans: means,
                featureStds: stds,
                linearWeights: w,
                linearBias: b
            )

            let evalSource = valRows.isEmpty ? trainRows : valRows
            let valProbs = evalSource.map { FocusClassifier.predictProbability(features: FocusFeatureVector(values: $0.features), parameters: rawParams) }
            let valLabels = evalSource.map(\.sample.isSharp)
            let aucAll = BenchmarkMetrics.rocAUC(scores: valProbs, labels: valLabels) ?? 0.5

            let realIndices = evalSource.indices.filter { evalSource[$0].sample.isRealData }
            let aucReal = BenchmarkMetrics.rocAUC(
                scores: realIndices.map { valProbs[$0] },
                labels: realIndices.map { valLabels[$0] }
            )
            // 综合验证集全集 AUC 与真实数据 AUC，避免向合成数据过拟合
            let objective = aucReal.map { 0.5 * aucAll + 0.5 * $0 } ?? aucAll
            if objective > bestValScore {
                bestValScore = objective
                bestParams = calibrateBias(rawParams, on: evalSource)
            }
        }

        return bestParams ?? FocusClassifierModel.defaultParameters
    }

    /// 训练轻量正则化梯度提升树（GBDT，二阶牛顿叶权 + 验证集早停 + 偏置校准）
    public static func trainGBDT(
        trainRows: [FeatureRow],
        valRows: [FeatureRow],
        version: String = "2.0.0-gbdt"
    ) -> FocusClassifierParameters {
        let dim = FocusFeatureVector.count
        let (means, stds) = fitStandardizer(trainRows)
        let sampleWeights = computeSampleWeights(trainRows)
        let evalSource = valRows.isEmpty ? trainRows : valRows

        let yTrain = trainRows.map { $0.sample.isSharp ? 1.0 : 0.0 }
        let posW = zip(yTrain, sampleWeights).reduce(0.0) { $0 + $1.0 * $1.1 }
        let negW = zip(yTrain, sampleWeights).reduce(0.0) { $0 + (1.0 - $1.0) * $1.1 }
        let initLogOdds = log(max(1e-6, posW) / max(1e-6, negW))

        // 预计算每个特征的候选分位分裂阈值（最多 24 个）
        var candidateThresholds = [[Double]](repeating: [], count: dim)
        for j in 0..<dim {
            let vals = trainRows.map { j < $0.features.count ? $0.features[j] : 0.0 }.sorted()
            guard vals.count >= 4 else { continue }
            var cuts: [Double] = []
            let bins = min(24, vals.count - 1)
            for b in 1...bins {
                let idx = Int(Double(b) * Double(vals.count - 1) / Double(bins + 1))
                let v = vals[idx]
                if cuts.isEmpty || abs(v - cuts.last!) > 1e-9 {
                    cuts.append(v)
                }
            }
            candidateThresholds[j] = cuts
        }

        struct Config {
            let maxDepth: Int
            let learningRate: Double
            let lambda: Double
            let minChildWeight: Double
            let maxTrees: Int
        }

        let configs: [Config] = [
            Config(maxDepth: 2, learningRate: 0.08, lambda: 4.0, minChildWeight: 3.0, maxTrees: 55),
            Config(maxDepth: 3, learningRate: 0.06, lambda: 8.0, minChildWeight: 4.0, maxTrees: 65),
            Config(maxDepth: 3, learningRate: 0.08, lambda: 15.0, minChildWeight: 5.0, maxTrees: 60)
        ]

        var overallBest: FocusClassifierParameters?
        var overallBestScore = -1.0

        for cfg in configs {
            var trainLogits = [Double](repeating: initLogOdds, count: trainRows.count)
            var valLogits = [Double](repeating: initLogOdds, count: evalSource.count)
            var trees: [[FocusTreeNode]] = []
            var bestTreeCount = 0
            var bestCfgScore = -1.0
            var noImproveRounds = 0

            for _ in 0..<cfg.maxTrees {
                // 计算二阶梯度 g_i, h_i
                var grads = [Double](repeating: 0, count: trainRows.count)
                var hess = [Double](repeating: 0, count: trainRows.count)
                for i in 0..<trainRows.count {
                    let p = FocusClassifier.sigmoid(trainLogits[i])
                    let w = sampleWeights[i]
                    grads[i] = (p - yTrain[i]) * w
                    hess[i] = max(1e-6, p * (1.0 - p) * w)
                }

                let tree = buildTree(
                    rows: trainRows,
                    indices: Array(0..<trainRows.count),
                    grads: grads,
                    hess: hess,
                    candidateThresholds: candidateThresholds,
                    depth: 0,
                    maxDepth: cfg.maxDepth,
                    lambda: cfg.lambda,
                    minChildWeight: cfg.minChildWeight,
                    minGain: 0.05
                )
                trees.append(tree)

                for i in 0..<trainRows.count {
                    trainLogits[i] += cfg.learningRate * evalTree(tree, features: trainRows[i].features)
                }
                for i in 0..<evalSource.count {
                    valLogits[i] += cfg.learningRate * evalTree(tree, features: evalSource[i].features)
                }

                let valProbs = valLogits.map(FocusClassifier.sigmoid)
                let valLabels = evalSource.map(\.sample.isSharp)
                let aucAll = BenchmarkMetrics.rocAUC(scores: valProbs, labels: valLabels) ?? 0.5
                let realIdx = evalSource.indices.filter { evalSource[$0].sample.isRealData }
                let aucReal = BenchmarkMetrics.rocAUC(
                    scores: realIdx.map { valProbs[$0] },
                    labels: realIdx.map { valLabels[$0] }
                )
                let obj = aucReal.map { 0.5 * aucAll + 0.5 * $0 } ?? aucAll
                if obj > bestCfgScore + 1e-4 {
                    bestCfgScore = obj
                    bestTreeCount = trees.count
                    noImproveRounds = 0
                } else {
                    noImproveRounds += 1
                    if noImproveRounds >= 12 && trees.count >= 15 {
                        break
                    }
                }
            }

            if bestCfgScore > overallBestScore && bestTreeCount > 0 {
                overallBestScore = bestCfgScore
                let prunedTrees = Array(trees.prefix(bestTreeCount))
                let rawParams = FocusClassifierParameters(
                    version: version,
                    kind: .gbdt,
                    featureNames: FocusClassifierModel.featureNames,
                    featureMeans: means,
                    featureStds: stds,
                    linearWeights: Array(repeating: 0, count: dim),
                    linearBias: 0,
                    gbdtBaseScore: initLogOdds,
                    gbdtLearningRate: cfg.learningRate,
                    gbdtTrees: prunedTrees
                )
                overallBest = calibrateBias(rawParams, on: evalSource)
            }
        }

        return overallBest ?? trainLogisticRegression(trainRows: trainRows, valRows: valRows)
    }

    /// 校准模型偏置，使验证集最优决策阈值精确对齐到概率 0.50
    private static func calibrateBias(_ params: FocusClassifierParameters, on rows: [FeatureRow]) -> FocusClassifierParameters {
        guard !rows.isEmpty else { return params }
        let logits = rows.map { FocusClassifier.predictLogit(features: FocusFeatureVector(values: $0.features), parameters: params) }
        let labels = rows.map(\.sample.isSharp)
        let (optLogitThreshold, _) = BenchmarkMetrics.findOptimalThreshold(scores: logits, labels: labels)

        switch params.kind {
        case .logisticRegression:
            return FocusClassifierParameters(
                version: params.version,
                kind: .logisticRegression,
                featureNames: params.featureNames,
                featureMeans: params.featureMeans,
                featureStds: params.featureStds,
                linearWeights: params.linearWeights,
                linearBias: params.linearBias - optLogitThreshold
            )
        case .gbdt:
            return FocusClassifierParameters(
                version: params.version,
                kind: .gbdt,
                featureNames: params.featureNames,
                featureMeans: params.featureMeans,
                featureStds: params.featureStds,
                linearWeights: params.linearWeights,
                linearBias: 0,
                gbdtBaseScore: params.gbdtBaseScore - optLogitThreshold,
                gbdtLearningRate: params.gbdtLearningRate,
                gbdtTrees: params.gbdtTrees
            )
        }
    }

    private static func buildTree(
        rows: [FeatureRow],
        indices: [Int],
        grads: [Double],
        hess: [Double],
        candidateThresholds: [[Double]],
        depth: Int,
        maxDepth: Int,
        lambda: Double,
        minChildWeight: Double,
        minGain: Double
    ) -> [FocusTreeNode] {
        var nodes: [FocusTreeNode] = []

        @discardableResult
        func buildNode(_ idxs: [Int], _ d: Int) -> Int {
            let myIndex = nodes.count
            var sumG = 0.0
            var sumH = 0.0
            for i in idxs {
                sumG += grads[i]
                sumH += hess[i]
            }
            let leafVal = min(3.0, max(-3.0, -sumG / (sumH + lambda)))
            nodes.append(FocusTreeNode(featureIndex: -1, threshold: 0, left: -1, right: -1, leafValue: leafVal))

            if d >= maxDepth || idxs.count < 6 || sumH < minChildWeight * 2.0 {
                return myIndex
            }

            let parentScore = (sumG * sumG) / (sumH + lambda)
            var bestGain = minGain
            var bestFeat = -1
            var bestThresh = 0.0

            for f in 0..<candidateThresholds.count {
                for thr in candidateThresholds[f] {
                    var gL = 0.0, hL = 0.0
                    for i in idxs {
                        let v = f < rows[i].features.count ? rows[i].features[f] : 0.0
                        if v <= thr {
                            gL += grads[i]
                            hL += hess[i]
                        }
                    }
                    let hR = sumH - hL
                    if hL < minChildWeight || hR < minChildWeight { continue }
                    let gR = sumG - gL
                    let gain = 0.5 * ((gL * gL) / (hL + lambda) + (gR * gR) / (hR + lambda) - parentScore)
                    if gain > bestGain {
                        bestGain = gain
                        bestFeat = f
                        bestThresh = thr
                    }
                }
            }

            if bestFeat < 0 {
                return myIndex
            }

            var leftIdxs: [Int] = []
            var rightIdxs: [Int] = []
            for i in idxs {
                let v = bestFeat < rows[i].features.count ? rows[i].features[bestFeat] : 0.0
                if v <= bestThresh { leftIdxs.append(i) } else { rightIdxs.append(i) }
            }
            if leftIdxs.isEmpty || rightIdxs.isEmpty {
                return myIndex
            }

            let leftChild = buildNode(leftIdxs, d + 1)
            let rightChild = buildNode(rightIdxs, d + 1)
            nodes[myIndex] = FocusTreeNode(
                featureIndex: bestFeat,
                threshold: bestThresh,
                left: leftChild,
                right: rightChild,
                leafValue: leafVal
            )
            return myIndex
        }

        buildNode(indices, depth)
        return nodes
    }

    private static func evalTree(_ tree: [FocusTreeNode], features: [Double]) -> Double {
        var idx = 0
        var steps = 0
        while idx >= 0 && idx < tree.count && steps < 32 {
            let node = tree[idx]
            if node.featureIndex < 0 || node.featureIndex >= features.count {
                return node.leafValue
            }
            idx = (features[node.featureIndex] <= node.threshold) ? node.left : node.right
            steps += 1
        }
        return 0.0
    }

    /// 可选 CreateML 对照实验（仅作基准参考，最终部署优先嵌入式纯 Swift 模型）
    public static func runCreateMLComparison(trainRows: [FeatureRow], testRows: [FeatureRow]) {
        #if canImport(CreateML) && canImport(TabularData)
        guard !trainRows.isEmpty, !testRows.isEmpty else { return }
        func makeDataFrame(_ rows: [FeatureRow]) -> DataFrame {
            var df = DataFrame()
            let names = FocusClassifierModel.featureNames
            for (j, name) in names.enumerated() {
                let col = rows.map { j < $0.features.count ? $0.features[j] : 0.0 }
                df.append(column: Column(name: name, contents: col))
            }
            let labels = rows.map { $0.sample.isSharp ? "sharp" : "soft" }
            df.append(column: Column(name: "label", contents: labels))
            return df
        }

        let trainDF = makeDataFrame(trainRows)
        let testDF = makeDataFrame(testRows)

        do {
            let bt = try MLBoostedTreeClassifier(trainingData: trainDF, targetColumn: "label")
            let probs = try bt.predictions(from: testDF)
            let preds = probs.map { ($0 as? String) == "sharp" }
            let truths = testRows.map(\.sample.isSharp)
            let correct = zip(preds, truths).filter { $0 == $1 }.count
            let acc = Double(correct) / Double(max(1, truths.count))
            print(String(format: "[CreateML 对照] MLBoostedTreeClassifier 测试集准确率 = %.2f%% (%d/%d)", acc * 100, correct, truths.count))
        } catch {
            print("[CreateML 对照] MLBoostedTreeClassifier 训练跳过：\(error.localizedDescription)")
        }

        do {
            let lr = try MLLogisticRegressionClassifier(trainingData: trainDF, targetColumn: "label")
            let probs = try lr.predictions(from: testDF)
            let preds = probs.map { ($0 as? String) == "sharp" }
            let truths = testRows.map(\.sample.isSharp)
            let correct = zip(preds, truths).filter { $0 == $1 }.count
            let acc = Double(correct) / Double(max(1, truths.count))
            print(String(format: "[CreateML 对照] MLLogisticRegressionClassifier 测试集准确率 = %.2f%% (%d/%d)", acc * 100, correct, truths.count))
        } catch {
            print("[CreateML 对照] MLLogisticRegressionClassifier 训练跳过：\(error.localizedDescription)")
        }
        #else
        print("[CreateML 对照] 当前环境不支持 CreateML，已跳过。")
        #endif
    }

    /// 将训练好的参数生成为可直接嵌入 FocusCullCore 的 Swift 源码（FocusClassifierModel.swift）
    public static func generateSwiftModelSource(parameters: FocusClassifierParameters) -> String {
        func formatDoubleArray(_ arr: [Double], indent: String = "            ") -> String {
            var lines: [String] = []
            var current: [String] = []
            for (i, v) in arr.enumerated() {
                current.append(String(format: "%.6f", v))
                if current.count == 6 || i == arr.count - 1 {
                    lines.append(indent + current.joined(separator: ", "))
                    current = []
                }
            }
            return lines.joined(separator: ",\n")
        }

        var treesCode = "[]"
        if parameters.kind == .gbdt && !parameters.gbdtTrees.isEmpty {
            var treeBlocks: [String] = []
            for tree in parameters.gbdtTrees {
                let nodeLines = tree.map { n in
                    String(
                        format: "                FocusTreeNode(featureIndex: %d, threshold: %.6f, left: %d, right: %d, leafValue: %.6f)",
                        n.featureIndex, n.threshold, n.left, n.right, n.leafValue
                    )
                }.joined(separator: ",\n")
                treeBlocks.append("            [\n\(nodeLines)\n            ]")
            }
            treesCode = "[\n" + treeBlocks.joined(separator: ",\n") + "\n        ]"
        }

        let kindLiteral = parameters.kind == .gbdt ? ".gbdt" : ".logisticRegression"

        let featureNamesLiteral = parameters.featureNames.map { "                \"\($0)\"" }.joined(separator: ",\n")

        return """
        import Foundation

        // MARK: - 嵌入式轻量合焦分类器模型参数（由 focuscull-bench 自动生成）

        public enum FocusClassifierModelKind: String, Sendable, Codable {
            case logisticRegression
            case gbdt
        }

        /// 单棵定长决策树节点：featureIndex < 0 表示叶子节点，此时 leafValue 生效
        public struct FocusTreeNode: Sendable, Codable, Hashable {
            public let featureIndex: Int
            public let threshold: Double
            public let left: Int
            public let right: Int
            public let leafValue: Double

            public init(featureIndex: Int, threshold: Double, left: Int, right: Int, leafValue: Double) {
                self.featureIndex = featureIndex
                self.threshold = threshold
                self.left = left
                self.right = right
                self.leafValue = leafValue
            }
        }

        public struct FocusClassifierParameters: Sendable, Codable {
            public let version: String
            public let kind: FocusClassifierModelKind
            public let featureNames: [String]
            public let featureMeans: [Double]
            public let featureStds: [Double]

            /// 逻辑回归权重与偏置（已校准使 0.50 概率对应最优判定阈值）
            public let linearWeights: [Double]
            public let linearBias: Double

            /// 梯度提升树（GBDT）参数：初始对数几率 + 学习率 + 树节点数组（校准后 0.50 为最优阈值）
            public let gbdtBaseScore: Double
            public let gbdtLearningRate: Double
            public let gbdtTrees: [[FocusTreeNode]]

            public init(
                version: String,
                kind: FocusClassifierModelKind,
                featureNames: [String],
                featureMeans: [Double],
                featureStds: [Double],
                linearWeights: [Double],
                linearBias: Double,
                gbdtBaseScore: Double = 0.0,
                gbdtLearningRate: Double = 0.1,
                gbdtTrees: [[FocusTreeNode]] = []
            ) {
                self.version = version
                self.kind = kind
                self.featureNames = featureNames
                self.featureMeans = featureMeans
                self.featureStds = featureStds
                self.linearWeights = linearWeights
                self.linearBias = linearBias
                self.gbdtBaseScore = gbdtBaseScore
                self.gbdtLearningRate = gbdtLearningRate
                self.gbdtTrees = gbdtTrees
            }
        }

        public enum FocusClassifierModel {
            /// \(parameters.featureNames.count) 维标准特征名称（训练导出与运行时推理严格对齐）
            public static let featureNames: [String] = [
        \(featureNamesLiteral)
            ]

            public static let defaultParameters = FocusClassifierParameters(
                version: "\(parameters.version)",
                kind: \(kindLiteral),
                featureNames: featureNames,
                featureMeans: [
        \(formatDoubleArray(parameters.featureMeans))
                ],
                featureStds: [
        \(formatDoubleArray(parameters.featureStds))
                ],
                linearWeights: [
        \(formatDoubleArray(parameters.linearWeights))
                ],
                linearBias: \(String(format: "%.6f", parameters.linearBias)),
                gbdtBaseScore: \(String(format: "%.6f", parameters.gbdtBaseScore)),
                gbdtLearningRate: \(String(format: "%.6f", parameters.gbdtLearningRate)),
                gbdtTrees: \(treesCode)
            )
        }
        """
    }
}
