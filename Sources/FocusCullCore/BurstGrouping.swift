import Foundation

// MARK: - 连拍分组器

public enum BurstGrouper {
    /// 文件名数字序号解析结果（用于无拍摄时间时的连拍归组兜底）
    private struct FilenameSequenceToken: Equatable {
        let parentPath: String
        let prefix: String
        let number: Int
        let suffix: String
    }

    /// 默认清晰度评分：直接采用 `PhotoAnalysis.rankingScore`（融合分类器合焦概率与原始清晰度）
    public static func rankingScore(for analysis: PhotoAnalysis) -> Double {
        guard !analysis.isFailed else { return -Double.infinity }
        return analysis.rankingScore.isFinite ? analysis.rankingScore : 0.0
    }

    /// 将照片分析结果归组为连拍组（默认仅返回帧数 >= 2 的连拍组）：
    /// 1. 有拍摄时间时：按拍摄时间升序，相邻间隔 <= maxGap 归为同一连拍组；
    /// 2. 无拍摄时间时：按同目录文件名中的末尾数字序号连续（差值为 0 或 1，且前后缀一致）归组；
    /// 3. 每组推荐最佳帧 `bestURL` 按清晰度评分最高者选出。
    public static func group(
        _ analyses: [PhotoAnalysis],
        maxGap: TimeInterval = 0.7
    ) -> [BurstGroup] {
        group(analyses, maxGap: maxGap, minGroupSize: 2, scoreProvider: nil)
    }

    /// 带扩展参数的连拍分组方法（支持自定义评分闭包与最小成组数量）
    public static func group(
        _ analyses: [PhotoAnalysis],
        maxGap: TimeInterval = 0.7,
        minGroupSize: Int = 2,
        scoreProvider: ((PhotoAnalysis) -> Double)? = nil
    ) -> [BurstGroup] {
        guard !analyses.isEmpty else { return [] }
        let safeGap = max(0.0, maxGap)
        let effectiveMinSize = max(1, minGroupSize)

        // 去重（按标准化 URL 保留首次出现）
        var seen = Set<URL>()
        var unique: [PhotoAnalysis] = []
        unique.reserveCapacity(analyses.count)
        for item in analyses {
            let std = item.url.standardizedFileURL
            if seen.insert(std).inserted {
                unique.append(item)
            }
        }

        // 将有拍摄时间的照片与无拍摄时间的照片分别排序后各自连续分段，避免无时间照片插在中间打断时间序列
        let withDate = unique
            .filter { $0.captureDate != nil }
            .sorted { lhs, rhs in
                let d1 = lhs.captureDate!
                let d2 = rhs.captureDate!
                if d1 != d2 { return d1 < d2 }
                let nameCmp = lhs.fileName.localizedStandardCompare(rhs.fileName)
                if nameCmp != .orderedSame { return nameCmp == .orderedAscending }
                return lhs.url.path.localizedStandardCompare(rhs.url.path) == .orderedAscending
            }

        let withoutDate = unique
            .filter { $0.captureDate == nil }
            .sorted { lhs, rhs in
                let dir1 = lhs.url.standardizedFileURL.deletingLastPathComponent().path
                let dir2 = rhs.url.standardizedFileURL.deletingLastPathComponent().path
                if dir1 != dir2 {
                    return dir1.localizedStandardCompare(dir2) == .orderedAscending
                }
                let nameCmp = lhs.fileName.localizedStandardCompare(rhs.fileName)
                if nameCmp != .orderedSame { return nameCmp == .orderedAscending }
                return lhs.url.path.localizedStandardCompare(rhs.url.path) == .orderedAscending
            }

        var rawSegments: [[PhotoAnalysis]] = []

        // 1. 按拍摄时间归组
        if !withDate.isEmpty {
            var current: [PhotoAnalysis] = [withDate[0]]
            for idx in 1..<withDate.count {
                let prev = current[current.count - 1]
                let next = withDate[idx]
                if shouldJoinByTimestamp(prev: prev, next: next, maxGap: safeGap) {
                    current.append(next)
                } else {
                    rawSegments.append(current)
                    current = [next]
                }
            }
            rawSegments.append(current)
        }

        // 2. 无拍摄时间：按文件名数字序号连续兜底归组
        if !withoutDate.isEmpty {
            var current: [PhotoAnalysis] = [withoutDate[0]]
            var prevToken = parseFilenameSequenceToken(for: withoutDate[0].url)

            for idx in 1..<withoutDate.count {
                let next = withoutDate[idx]
                let nextToken = parseFilenameSequenceToken(for: next.url)
                if let pTok = prevToken, let nTok = nextToken, shouldJoinByFilenameToken(prev: pTok, next: nTok) {
                    current.append(next)
                } else {
                    rawSegments.append(current)
                    current = [next]
                }
                prevToken = nextToken
            }
            rawSegments.append(current)
        }

        // 过滤最小帧数并构造 BurstGroup
        let qualified = rawSegments.filter { $0.count >= effectiveMinSize }
        var results: [BurstGroup] = []
        results.reserveCapacity(qualified.count)

        for (idx, segment) in qualified.enumerated() {
            let urls = segment.map { $0.url.standardizedFileURL }
            let best = pickBestAnalysis(in: segment, scoreProvider: scoreProvider)?.url.standardizedFileURL
            let firstStem = urls.first?.deletingPathExtension().lastPathComponent ?? "\(idx + 1)"
            let groupID = String(format: "B%03d-%@", idx + 1, firstStem)
            results.append(BurstGroup(id: groupID, urls: urls, bestURL: best))
        }

        return results
    }

    // MARK: - 内部判定逻辑

    private static func shouldJoinByTimestamp(
        prev: PhotoAnalysis,
        next: PhotoAnalysis,
        maxGap: TimeInterval
    ) -> Bool {
        guard let t1 = prev.captureDate, let t2 = next.captureDate else {
            return false
        }
        let delta = t2.timeIntervalSince(t1)
        return delta >= -1e-6 && delta <= maxGap + 1e-6
    }

    private static func shouldJoinByFilenameToken(
        prev: FilenameSequenceToken,
        next: FilenameSequenceToken
    ) -> Bool {
        guard prev.parentPath == next.parentPath,
              prev.prefix == next.prefix,
              prev.suffix == next.suffix else {
            return false
        }
        let diff = next.number - prev.number
        return diff == 0 || diff == 1
    }

    /// 提取文件名（去扩展名）中最后一段连续数字，例如 `DSC_0198.ARW` -> prefix `dsc_`, number `198`, suffix ``
    private static func parseFilenameSequenceToken(for url: URL) -> FilenameSequenceToken? {
        let standardized = url.standardizedFileURL
        let parentPath = standardized.deletingLastPathComponent().path
        let stem = standardized.deletingPathExtension().lastPathComponent
        guard !stem.isEmpty else { return nil }

        let chars = Array(stem)
        var endDigitIdx: Int? = nil
        for i in stride(from: chars.count - 1, through: 0, by: -1) {
            if chars[i].isASCII && chars[i].isNumber {
                endDigitIdx = i
                break
            }
        }
        guard let lastDigit = endDigitIdx else { return nil }

        var startDigit = lastDigit
        while startDigit > 0 && chars[startDigit - 1].isASCII && chars[startDigit - 1].isNumber {
            startDigit -= 1
        }

        let numberStr = String(chars[startDigit...lastDigit])
        guard let number = Int(numberStr) else { return nil }

        let prefix = String(chars[0..<startDigit]).lowercased()
        let suffix = String(chars[(lastDigit + 1)..<chars.count]).lowercased()
        return FilenameSequenceToken(
            parentPath: parentPath,
            prefix: prefix,
            number: number,
            suffix: suffix
        )
    }

    private static func pickBestAnalysis(
        in segment: [PhotoAnalysis],
        scoreProvider: ((PhotoAnalysis) -> Double)?
    ) -> PhotoAnalysis? {
        let valid = segment.filter { !$0.isFailed }
        guard !valid.isEmpty else { return nil }

        return valid.max { lhs, rhs in
            let s1 = scoreProvider?(lhs) ?? rankingScore(for: lhs)
            let s2 = scoreProvider?(rhs) ?? rankingScore(for: rhs)
            if abs(s1 - s2) > 1e-9 {
                return s1 < s2
            }
            if abs(lhs.rawScore - rhs.rawScore) > 1e-9 {
                return lhs.rawScore < rhs.rawScore
            }
            // 同分时取组内靠前的帧（`.max` 在返回 false 时保留靠前的元素）
            return false
        }
    }
}
