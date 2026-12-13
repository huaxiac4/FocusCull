import Foundation

// MARK: - 数据集样本与 Manifest 加载

public enum DatasetSplit: String, CaseIterable, Sendable, Codable {
    case train
    case val
    case test
}

public struct ManifestSample: Sendable, Codable {
    public let path: String
    public let resolvedURL: URL
    public let category: String          // bird / wildlife / aircraft / other
    public let source: String            // commons_sharp / commons_blur / academic / synthetic
    public let isSharp: Bool             // true = sharp, false = soft
    public let blurType: String          // none / defocus_light / motion / subject_blur / ...
    public let blurStrength: Double?
    public let burstId: String?
    public let burstRank: Int?           // 越小越清晰（1 或 0 为最清晰帧）
    public let sourceImageId: String     // 原图 ID，严格用于分组划分防泄漏
    public let license: String?

    public var isRealData: Bool {
        let s = source.lowercased()
        return s != "synthetic" && !s.contains("synth")
    }
}

public enum ManifestLoader {
    /// 加载 manifest.json 或 CSV；支持多种常见字段别名与相对路径解析
    public static func load(from manifestPath: String) throws -> [ManifestSample] {
        let manifestURL = URL(fileURLWithPath: (manifestPath as NSString).expandingTildeInPath).standardizedFileURL
        let data = try Data(contentsOf: manifestURL)
        let manifestDir = manifestURL.deletingLastPathComponent()
        let cwdDir = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)

        if manifestURL.pathExtension.lowercased() == "csv" {
            return try parseCSV(data: data, manifestDir: manifestDir, cwdDir: cwdDir)
        }

        let rawObj = try JSONSerialization.jsonObject(with: data, options: [])
        let dicts: [[String: Any]]
        if let arr = rawObj as? [[String: Any]] {
            dicts = arr
        } else if let root = rawObj as? [String: Any] {
            if let arr = (root["items"] as? [[String: Any]])
                ?? (root["samples"] as? [[String: Any]])
                ?? (root["images"] as? [[String: Any]])
                ?? (root["entries"] as? [[String: Any]])
                ?? (root["records"] as? [[String: Any]]) {
                dicts = arr
            } else {
                throw NSError(domain: "FocusCullBench", code: 1, userInfo: [NSLocalizedDescriptionKey: "无法在 manifest JSON 中找到样本数组字段（items/samples/images/entries）"])
            }
        } else {
            throw NSError(domain: "FocusCullBench", code: 2, userInfo: [NSLocalizedDescriptionKey: "manifest JSON 顶层必须是数组或对象"])
        }

        var samples: [ManifestSample] = []
        samples.reserveCapacity(dicts.count)
        for dict in dicts {
            guard let sample = parseDict(dict, manifestDir: manifestDir, cwdDir: cwdDir) else {
                continue
            }
            samples.append(sample)
        }
        return samples
    }

    /// 从用户自己在 FocusCull App 中打标导出的 marks JSON（pick=合焦, reject=失焦）构造训练样本
    /// 兼容 CullMarksStore 落盘的 FolderMarksSnapshot (`marksByRelativePath`)、`marks` 包装对象或顶层字典
    public static func loadFromUserMarks(folderPath: String, marksPath: String) throws -> [ManifestSample] {
        let marksURL = URL(fileURLWithPath: (marksPath as NSString).expandingTildeInPath).standardizedFileURL
        let data = try Data(contentsOf: marksURL)
        let rawObj = try JSONSerialization.jsonObject(with: data, options: [])

        guard let root = rawObj as? [String: Any] else {
            throw NSError(domain: "FocusCullBench", code: 3, userInfo: [NSLocalizedDescriptionKey: "marks JSON 格式无效"])
        }

        let resolvedFolderPath: String
        if !folderPath.isEmpty {
            resolvedFolderPath = folderPath
        } else if let snapshotFolder = root["folderPath"] as? String, !snapshotFolder.isEmpty {
            resolvedFolderPath = snapshotFolder
        } else {
            resolvedFolderPath = marksURL.deletingLastPathComponent().path
        }
        let folderURL = URL(fileURLWithPath: (resolvedFolderPath as NSString).expandingTildeInPath).standardizedFileURL

        let marksDict: [String: Any]
        if let nested = root["marksByRelativePath"] as? [String: Any] {
            marksDict = nested
        } else if let nested = root["marks"] as? [String: Any] {
            marksDict = nested
        } else {
            marksDict = root
        }

        let fm = FileManager.default
        var samples: [ManifestSample] = []

        for (key, value) in marksDict {
            guard let entry = value as? [String: Any],
                  let flag = (entry["flag"] as? String)?.lowercased(),
                  flag == "pick" || flag == "reject" else {
                continue
            }
            let candidateURL: URL
            if key.hasPrefix("/") {
                candidateURL = URL(fileURLWithPath: key).standardizedFileURL
            } else if key.hasPrefix("file://"), let u = URL(string: key) {
                candidateURL = u.standardizedFileURL
            } else {
                candidateURL = folderURL.appendingPathComponent(key).standardizedFileURL
            }
            guard fm.fileExists(atPath: candidateURL.path) else { continue }

            let isSharp = (flag == "pick")
            samples.append(ManifestSample(
                path: candidateURL.path,
                resolvedURL: candidateURL,
                category: "user",
                source: "user_marked",
                isSharp: isSharp,
                blurType: isSharp ? "none" : "user_reject",
                blurStrength: nil,
                burstId: nil,
                burstRank: nil,
                sourceImageId: candidateURL.lastPathComponent,
                license: "user"
            ))
        }
        return samples.sorted { $0.path < $1.path }
    }

    /// 严格按原图 ID (`sourceImageId`) 分组、并按 (source, category) 分层划分 train / val / test
    /// 保证同一个 sourceImageId 的所有原图与合成变体全部落入同一子集，零数据泄漏
    public static func splitBySourceId(
        _ samples: [ManifestSample],
        trainRatio: Double = 0.60,
        valRatio: Double = 0.20,
        seed: UInt64 = 20260501
    ) -> [DatasetSplit: [ManifestSample]] {
        // 按 sourceImageId 聚合
        var groupsById: [String: [ManifestSample]] = [:]
        for s in samples {
            groupsById[s.sourceImageId, default: []].append(s)
        }

        // 每个原图组按代表性分层键 (hasRealBlur / isRealSharp / hasSynthetic, category) 归桶
        struct GroupBucketItem {
            let sourceId: String
            let stratum: String
            let hashKey: UInt64
        }

        var strata: [String: [GroupBucketItem]] = [:]
        for (sid, items) in groupsById {
            let primaryCategory = items.first?.category ?? "other"
            let hasSynth = items.contains { !$0.isRealData }
            let hasRealBlur = items.contains { $0.isRealData && !$0.isSharp }
            let hasRealSharp = items.contains { $0.isRealData && $0.isSharp }
            let kindKey: String
            if hasSynth {
                kindKey = "synth_group"
            } else if hasRealBlur {
                kindKey = "real_blur_\(items.first?.source ?? "blur")"
            } else if hasRealSharp {
                kindKey = "real_sharp"
            } else {
                kindKey = "other"
            }
            let stratum = "\(kindKey)::\(primaryCategory)"
            let h = stableHash64("\(seed)::\(sid)")
            strata[stratum, default: []].append(GroupBucketItem(sourceId: sid, stratum: stratum, hashKey: h))
        }

        var splitOfGroup: [String: DatasetSplit] = [:]
        for (_, list) in strata.sorted(by: { $0.key < $1.key }) {
            let ordered = list.sorted { lhs, rhs in
                if lhs.hashKey != rhs.hashKey { return lhs.hashKey < rhs.hashKey }
                return lhs.sourceId < rhs.sourceId
            }
            let n = ordered.count
            let nTrain: Int
            let nVal: Int
            if n == 1 {
                nTrain = 0
                nVal = 0 // 单样本层优先放 test 以便评测覆盖
            } else if n == 2 {
                nTrain = 1
                nVal = 0
            } else {
                nTrain = max(1, Int(round(Double(n) * trainRatio)))
                nVal = max(1, Int(round(Double(n) * valRatio)))
            }
            for (idx, item) in ordered.enumerated() {
                if idx < nTrain {
                    splitOfGroup[item.sourceId] = .train
                } else if idx < nTrain + nVal && idx < n - 1 {
                    splitOfGroup[item.sourceId] = .val
                } else {
                    splitOfGroup[item.sourceId] = .test
                }
            }
        }

        var result: [DatasetSplit: [ManifestSample]] = [.train: [], .val: [], .test: []]
        for s in samples {
            let sp = splitOfGroup[s.sourceImageId] ?? .test
            result[sp, default: []].append(s)
        }

        // 零泄漏校验断言
        let trainIds = Set((result[.train] ?? []).map(\.sourceImageId))
        let valIds = Set((result[.val] ?? []).map(\.sourceImageId))
        let testIds = Set((result[.test] ?? []).map(\.sourceImageId))
        precondition(trainIds.isDisjoint(with: valIds), "检测到 train/val 原图 ID 泄漏！")
        precondition(trainIds.isDisjoint(with: testIds), "检测到 train/test 原图 ID 泄漏！")
        precondition(valIds.isDisjoint(with: testIds), "检测到 val/test 原图 ID 泄漏！")

        return result
    }

    // MARK: - 内部解析辅助

    private static func parseDict(_ dict: [String: Any], manifestDir: URL, cwdDir: URL) -> ManifestSample? {
        guard let rawPath = stringValue(dict, keys: ["path", "file_path", "filePath", "rel_path", "image_path", "file", "url"]),
              !rawPath.isEmpty else {
            return nil
        }

        let resolved = resolvePath(rawPath, manifestDir: manifestDir, cwdDir: cwdDir)
        let rawCat = (stringValue(dict, keys: ["category", "subject", "class", "domain"]) ?? "other").lowercased()
        let category = normalizeCategory(rawCat)
        let source = (stringValue(dict, keys: ["source", "origin", "dataset"]) ?? "unknown").lowercased()

        let isSharp: Bool
        if let b = dict["is_sharp"] as? Bool ?? dict["isSharp"] as? Bool {
            isSharp = b
        } else if let n = intValue(dict, keys: ["label", "is_sharp", "sharp"]) {
            isSharp = n != 0
        } else {
            let lbl = (stringValue(dict, keys: ["label", "focus_label", "status"]) ?? "sharp").lowercased()
            isSharp = (lbl == "sharp" || lbl == "in_focus" || lbl == "clear" || lbl == "focused" || lbl == "1" || lbl == "true" || lbl == "pick")
        }

        let blurTypeRaw = stringValue(dict, keys: ["blur_type", "blurType", "degradation", "corruption"]) ?? (isSharp ? "none" : "real_blur")
        let blurType = blurTypeRaw.isEmpty ? (isSharp ? "none" : "real_blur") : blurTypeRaw.lowercased()
        let blurStrength = doubleValue(dict, keys: ["blur_strength", "blurStrength", "severity", "blur_level"])
        let burstId = nonEmptyString(dict, keys: ["burst_id", "burstId", "group_id", "burst_group_id", "burstGroupId"])
        let burstRank = intValue(dict, keys: ["burst_rank", "burstRank", "sharpness_rank", "rank_in_burst", "rank"])
        let sourceImageId = nonEmptyString(dict, keys: ["source_image_id", "sourceImageId", "source_id", "sourceId", "original_id", "originalId", "origin_id", "parent_id", "base_id"])
            ?? burstId
            ?? rawPath
        let license = nonEmptyString(dict, keys: ["license", "licence"])

        return ManifestSample(
            path: rawPath,
            resolvedURL: resolved,
            category: category,
            source: source,
            isSharp: isSharp,
            blurType: blurType,
            blurStrength: blurStrength,
            burstId: burstId,
            burstRank: burstRank,
            sourceImageId: sourceImageId,
            license: license
        )
    }

    private static func parseCSV(data: Data, manifestDir: URL, cwdDir: URL) throws -> [ManifestSample] {
        guard let text = String(data: data, encoding: .utf8) else {
            throw NSError(domain: "FocusCullBench", code: 4, userInfo: [NSLocalizedDescriptionKey: "CSV 编码无效"])
        }
        let lines = text.split(whereSeparator: \.isNewline).map(String.init)
        guard lines.count >= 2 else { return [] }
        let headers = splitCSVLine(lines[0]).map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
        var samples: [ManifestSample] = []
        for line in lines.dropFirst() {
            let cols = splitCSVLine(line)
            if cols.isEmpty { continue }
            var dict: [String: Any] = [:]
            for (idx, h) in headers.enumerated() where idx < cols.count {
                dict[h] = cols[idx].trimmingCharacters(in: .whitespacesAndNewlines)
            }
            if let s = parseDict(dict, manifestDir: manifestDir, cwdDir: cwdDir) {
                samples.append(s)
            }
        }
        return samples
    }

    private static func resolvePath(_ raw: String, manifestDir: URL, cwdDir: URL) -> URL {
        let fm = FileManager.default
        if raw.hasPrefix("/") {
            return URL(fileURLWithPath: raw).standardizedFileURL
        }
        let fromManifest = manifestDir.appendingPathComponent(raw).standardizedFileURL
        if fm.fileExists(atPath: fromManifest.path) {
            return fromManifest
        }
        let fromCwd = cwdDir.appendingPathComponent(raw).standardizedFileURL
        if fm.fileExists(atPath: fromCwd.path) {
            return fromCwd
        }
        // 也尝试 manifest 父目录（如 workspace 根目录）
        let fromParent = manifestDir.deletingLastPathComponent().appendingPathComponent(raw).standardizedFileURL
        if fm.fileExists(atPath: fromParent.path) {
            return fromParent
        }
        return fromManifest
    }

    private static func normalizeCategory(_ raw: String) -> String {
        switch raw {
        case "bird", "birds", "avian": return "bird"
        case "wildlife", "animal", "animals", "mammal", "mammals": return "wildlife"
        case "aircraft", "airplane", "airplanes", "aviation", "plane": return "aircraft"
        default: return raw.isEmpty ? "other" : raw
        }
    }

    private static func stringValue(_ dict: [String: Any], keys: [String]) -> String? {
        for k in keys {
            if let s = dict[k] as? String { return s }
            if let n = dict[k] as? NSNumber { return n.stringValue }
        }
        return nil
    }

    private static func nonEmptyString(_ dict: [String: Any], keys: [String]) -> String? {
        guard let s = stringValue(dict, keys: keys) else { return nil }
        let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func intValue(_ dict: [String: Any], keys: [String]) -> Int? {
        for k in keys {
            if let v = dict[k] as? Int { return v }
            if let v = dict[k] as? Double { return Int(v) }
            if let s = dict[k] as? String, let v = Int(s.trimmingCharacters(in: .whitespacesAndNewlines)) { return v }
        }
        return nil
    }

    private static func doubleValue(_ dict: [String: Any], keys: [String]) -> Double? {
        for k in keys {
            if let v = dict[k] as? Double { return v }
            if let v = dict[k] as? Int { return Double(v) }
            if let s = dict[k] as? String, let v = Double(s.trimmingCharacters(in: .whitespacesAndNewlines)) { return v }
        }
        return nil
    }

    private static func stableHash64(_ str: String) -> UInt64 {
        var hash: UInt64 = 14695981039346656037
        for b in str.utf8 {
            hash ^= UInt64(b)
            hash = hash &* 1099511628211
        }
        return hash
    }

    public static func splitCSVLine(_ line: String) -> [String] {
        var result: [String] = []
        var current = ""
        var inQuotes = false
        var i = line.startIndex
        while i < line.endIndex {
            let ch = line[i]
            if ch == "\"" {
                let next = line.index(after: i)
                if inQuotes && next < line.endIndex && line[next] == "\"" {
                    current.append("\"")
                    i = line.index(after: next)
                    continue
                }
                inQuotes.toggle()
            } else if ch == "," && !inQuotes {
                result.append(current)
                current = ""
            } else {
                current.append(ch)
            }
            i = line.index(after: i)
        }
        result.append(current)
        return result
    }
}
