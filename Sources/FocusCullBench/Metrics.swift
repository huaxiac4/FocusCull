import Foundation

// MARK: - 评测指标计算（二分类 AUC / Acc / Prec / Rec / F1 + 连拍组 Top-1 / Spearman）

public struct BinaryMetrics: Sendable {
    public let count: Int
    public let positiveCount: Int
    public let negativeCount: Int
    public let auc: Double?
    public let threshold: Double
    public let accuracy: Double
    public let precision: Double
    public let recall: Double
    public let f1: Double
    public let tp: Int
    public let fp: Int
    public let tn: Int
    public let fn: Int
}

public struct BurstMetrics: Sendable {
    public let groupCount: Int
    public let top1HitCount: Int
    public let top1Accuracy: Double
    public let meanSpearman: Double
}

public struct EvaluatedSample: Sendable {
    public let sample: ManifestSample
    public let score: Double            // 用于二分类和 AUC 的分数（概率 0...1 或归一化分 0...100）
    public let rankingScore: Double     // 用于连拍组内排序的分数
    public let predictedSharpAtDefault: Bool
    public let failed: Bool
}

public enum BenchmarkMetrics {
    /// 计算精确 ROC-AUC（Wilcoxon-Mann-Whitney，正确处理并列分数）
    public static func rocAUC(scores: [Double], labels: [Bool]) -> Double? {
        guard scores.count == labels.count, !scores.isEmpty else { return nil }
        let posCount = labels.filter { $0 }.count
        let negCount = labels.count - posCount
        guard posCount > 0, negCount > 0 else { return nil }

        let paired = zip(scores, labels).sorted { $0.0 < $1.0 }
        var rankSumPos: Double = 0
        var i = 0
        while i < paired.count {
            var j = i + 1
            while j < paired.count && abs(paired[j].0 - paired[i].0) <= 1e-12 {
                j += 1
            }
            let avgRank = Double(i + 1 + j) * 0.5
            for k in i..<j where paired[k].1 {
                rankSumPos += avgRank
            }
            i = j
        }
        let u = rankSumPos - Double(posCount * (posCount + 1)) * 0.5
        return u / Double(posCount * negCount)
    }

    /// 在给定阈值下计算二分类指标
    public static func evaluateBinary(scores: [Double], labels: [Bool], threshold: Double) -> BinaryMetrics {
        var tp = 0, fp = 0, tn = 0, fn = 0
        for (s, y) in zip(scores, labels) {
            let pred = s >= threshold
            if pred && y { tp += 1 }
            else if pred && !y { fp += 1 }
            else if !pred && !y { tn += 1 }
            else { fn += 1 }
        }
        let total = max(1, tp + fp + tn + fn)
        let acc = Double(tp + tn) / Double(total)
        let prec = (tp + fp) > 0 ? Double(tp) / Double(tp + fp) : 0.0
        let rec = (tp + fn) > 0 ? Double(tp) / Double(tp + fn) : 0.0
        let f1 = (prec + rec) > 0 ? (2.0 * prec * rec / (prec + rec)) : 0.0
        return BinaryMetrics(
            count: scores.count,
            positiveCount: tp + fn,
            negativeCount: tn + fp,
            auc: rocAUC(scores: scores, labels: labels),
            threshold: threshold,
            accuracy: acc,
            precision: prec,
            recall: rec,
            f1: f1,
            tp: tp,
            fp: fp,
            tn: tn,
            fn: fn
        )
    }

    /// 在给定样本上搜索最大化平衡准确率 / F1 的最优阈值
    public static func findOptimalThreshold(scores: [Double], labels: [Bool]) -> (threshold: Double, metrics: BinaryMetrics) {
        guard !scores.isEmpty else {
            return (0.5, evaluateBinary(scores: [], labels: [], threshold: 0.5))
        }
        let uniqueSorted = Array(Set(scores)).sorted()
        var candidates: [Double] = []
        candidates.reserveCapacity(uniqueSorted.count + 2)
        if let first = uniqueSorted.first { candidates.append(first - 1e-6) }
        for i in 0..<(uniqueSorted.count - 1) {
            candidates.append((uniqueSorted[i] + uniqueSorted[i + 1]) * 0.5)
        }
        if let last = uniqueSorted.last { candidates.append(last + 1e-6) }

        // 若候选点过多，均匀采样至 400 个
        let evalThresholds: [Double]
        if candidates.count > 400 {
            let step = Double(candidates.count - 1) / 399.0
            evalThresholds = (0..<400).map { candidates[Int(round(Double($0) * step))] }
        } else {
            evalThresholds = candidates
        }

        var bestThreshold = 0.5
        var bestObjective = -1.0
        var bestMetrics = evaluateBinary(scores: scores, labels: labels, threshold: 0.5)

        for t in evalThresholds {
            let m = evaluateBinary(scores: scores, labels: labels, threshold: t)
            // 使用平衡准确率（TPR + TNR）/ 2 与 F1 综合优化，避免类别不平衡时退化为全预测负类
            let tpr = m.positiveCount > 0 ? Double(m.tp) / Double(m.positiveCount) : 0.0
            let tnr = m.negativeCount > 0 ? Double(m.tn) / Double(m.negativeCount) : 0.0
            let balancedAcc = 0.5 * (tpr + tnr)
            let obj = 0.55 * balancedAcc + 0.45 * m.f1
            if obj > bestObjective {
                bestObjective = obj
                bestThreshold = t
                bestMetrics = m
            }
        }
        return (bestThreshold, bestMetrics)
    }

    /// 计算连拍组 Top-1 命中率与组内 Spearman 秩相关
    public static func evaluateBursts(_ evaluated: [EvaluatedSample]) -> BurstMetrics {
        let grouped = Dictionary(grouping: evaluated.filter { !$0.failed && $0.sample.burstId != nil && $0.sample.burstRank != nil }) {
            $0.sample.burstId!
        }

        var validGroups = 0
        var top1Hits = 0
        var spearmanSum = 0.0

        for (_, items) in grouped where items.count >= 2 {
            guard let minRank = items.compactMap(\.sample.burstRank).min() else { continue }
            validGroups += 1

            // 选出预测 rankingScore 最高的帧
            if let bestPred = items.max(by: { $0.rankingScore < $1.rankingScore }),
               bestPred.sample.burstRank == minRank {
                top1Hits += 1
            }

            // 真实清晰度越大越好，因此将 burstRank（越小越清晰）取负号与 predicted rankingScore 计算 Spearman
            let truth = items.map { -Double($0.sample.burstRank ?? 999) }
            let pred = items.map(\.rankingScore)
            if let rho = spearmanCorrelation(truth, pred) {
                spearmanSum += rho
            }
        }

        guard validGroups > 0 else {
            return BurstMetrics(groupCount: 0, top1HitCount: 0, top1Accuracy: 0, meanSpearman: 0)
        }
        return BurstMetrics(
            groupCount: validGroups,
            top1HitCount: top1Hits,
            top1Accuracy: Double(top1Hits) / Double(validGroups),
            meanSpearman: spearmanSum / Double(validGroups)
        )
    }

    public static func spearmanCorrelation(_ x: [Double], _ y: [Double]) -> Double? {
        guard x.count == y.count, x.count >= 2 else { return nil }
        let rx = averageRanks(x)
        let ry = averageRanks(y)
        let n = Double(x.count)
        let meanX = rx.reduce(0, +) / n
        let meanY = ry.reduce(0, +) / n
        var num = 0.0
        var denX = 0.0
        var denY = 0.0
        for i in 0..<x.count {
            let dx = rx[i] - meanX
            let dy = ry[i] - meanY
            num += dx * dy
            denX += dx * dx
            denY += dy * dy
        }
        let denom = sqrt(denX * denY)
        guard denom > 1e-12 else { return 0.0 }
        return num / denom
    }

    private static func averageRanks(_ values: [Double]) -> [Double] {
        let indexed = values.enumerated().sorted { $0.element < $1.element }
        var ranks = [Double](repeating: 0, count: values.count)
        var i = 0
        while i < indexed.count {
            var j = i + 1
            while j < indexed.count && abs(indexed[j].element - indexed[i].element) <= 1e-12 {
                j += 1
            }
            let avg = Double(i + 1 + j) * 0.5
            for k in i..<j {
                ranks[indexed[k].offset] = avg
            }
            i = j
        }
        return ranks
    }

    /// 格式化打印详细分层报告（严格区分真实数据与合成数据）
    public static func printDetailedReport(
        title: String,
        evaluated: [EvaluatedSample],
        fixedThreshold: Double
    ) {
        let valid = evaluated.filter { !$0.failed }
        let failedCount = evaluated.count - valid.count
        print("============================================================")
        print("评测报告：\(title)（有效 \(valid.count) / 总计 \(evaluated.count)，失败 \(failedCount)）")
        print("============================================================")

        func pad(_ text: String, width: Int) -> String {
            var displayW = 0
            for scalar in text.unicodeScalars {
                displayW += scalar.value > 0x7F ? 2 : 1
            }
            if displayW >= width { return text }
            return text + String(repeating: " ", count: width - displayW)
        }

        func printRow(_ label: String, subset: [EvaluatedSample]) {
            guard !subset.isEmpty else { return }
            let scores = subset.map(\.score)
            let labels = subset.map(\.sample.isSharp)
            let fixed = evaluateBinary(scores: scores, labels: labels, threshold: fixedThreshold)
            let (_, opt) = findOptimalThreshold(scores: scores, labels: labels)
            let aucStr = fixed.auc.map { String(format: "%.4f", $0) } ?? "  N/A "
            let prefix = pad(label, width: 28)
            print("\(prefix) | " + String(
                format: "n=%4d (+%3d/-%3d) | AUC=%@ | @%.2f Acc=%5.1f%% P=%5.1f%% R=%5.1f%% F1=%5.1f%% | OptAcc=%5.1f%% OptF1=%5.1f%%",
                fixed.count, fixed.positiveCount, fixed.negativeCount,
                aucStr,
                fixedThreshold,
                fixed.accuracy * 100, fixed.precision * 100, fixed.recall * 100, fixed.f1 * 100,
                opt.accuracy * 100, opt.f1 * 100
            ))
        }

        printRow("ALL（全集）", subset: valid)
        printRow("REAL（仅真实图像）", subset: valid.filter { $0.sample.isRealData })
        printRow("SYNTHETIC（仅合成图像）", subset: valid.filter { !$0.sample.isRealData })

        print("--- 按类别（Category） ---")
        for cat in Set(valid.map(\.sample.category)).sorted() {
            printRow("cat:\(cat)", subset: valid.filter { $0.sample.category == cat })
        }

        print("--- 按来源（Source） ---")
        for src in Set(valid.map(\.sample.source)).sorted() {
            printRow("src:\(src)", subset: valid.filter { $0.sample.source == src })
        }

        print("--- 按类别 × 来源 ---")
        let catSources = Set(valid.map { "\($0.sample.category) × \($0.sample.source)" }).sorted()
        for cs in catSources {
            let parts = cs.components(separatedBy: " × ")
            guard parts.count == 2 else { continue }
            printRow(cs, subset: valid.filter { $0.sample.category == parts[0] && $0.sample.source == parts[1] })
        }

        print("--- 按模糊类型（Blur Type） ---")
        let blurTypes = Set(valid.map(\.sample.blurType)).sorted()
        for bt in blurTypes {
            let subset = valid.filter { $0.sample.blurType == bt }
            let scores = subset.map(\.score)
            let labels = subset.map(\.sample.isSharp)
            let fixed = evaluateBinary(scores: scores, labels: labels, threshold: fixedThreshold)
            let meanScore = scores.isEmpty ? 0 : scores.reduce(0, +) / Double(scores.count)
            let prefix = pad(bt, width: 28)
            print("\(prefix) | " + String(
                format: "n=%4d (+%3d/-%3d) | @%.2f Acc=%5.1f%% | 均分=%.3f",
                fixed.count, fixed.positiveCount, fixed.negativeCount,
                fixedThreshold, fixed.accuracy * 100, meanScore
            ))
        }

        let burst = evaluateBursts(valid)
        if burst.groupCount > 0 {
            print("--- 连拍组排序（Burst Groups） ---")
            print(String(
                format: "连拍组数=%d | Top-1 命中率=%.1f%% (%d/%d) | 组内平均 Spearman=%.4f",
                burst.groupCount, burst.top1Accuracy * 100, burst.top1HitCount, burst.groupCount, burst.meanSpearman
            ))
            for cat in Set(valid.filter { $0.sample.burstId != nil }.map(\.sample.category)).sorted() {
                let bCat = evaluateBursts(valid.filter { $0.sample.category == cat })
                if bCat.groupCount > 0 {
                    print("  \(pad("cat:\(cat)", width: 14)) | " + String(
                        format: "组数=%3d | Top-1=%5.1f%% (%d/%d) | Spearman=%.4f",
                        bCat.groupCount, bCat.top1Accuracy * 100, bCat.top1HitCount, bCat.groupCount, bCat.meanSpearman
                    ))
                }
            }
        }
    }
}
