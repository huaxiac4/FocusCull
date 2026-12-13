import CoreGraphics
import CoreImage
import FocusCullCore
import Foundation
import ImageIO
import UniformTypeIdentifiers

// MARK: - focuscull-bench 评测、调参与轻量分类器训练 CLI

enum BenchMode: String {
    case baseline
    case tuned
    case classifier
}

struct BenchCLI {
    var command: String = "help"
    var manifestPath: String = ""
    var mode: BenchMode = .classifier
    var splitFilter: String = "all"   // all | train | val | test
    var csvPath: String?
    var errorsPath: String?
    var writeSwiftPath: String?
    var modelChoice: String = "auto"  // auto | lr | gbdt
    var compareCreateML: Bool = false
    var concurrency: Int = 6
    var useMetal: Bool = true

    // 自定义参数覆盖（供 resolution / blockSize 评测）
    var maxPixel: Int?
    var blockSize: Int?
    var blockStride: Int?
    var subjectWeight: Double?
    var directionalWeight: Double?
    var topFraction: Double?
    var edgeTrim: Double?

    // train-user & make-smoke
    var folderPath: String = ""
    var marksPath: String = ""
    var outDir: String = ""
}

func printUsage() {
    print("""
    FocusCull 合焦评测与分类器训练工具 (focuscull-bench)

    用法:
      focuscull-bench eval --manifest <manifest.json> [选项]
      focuscull-bench search --manifest <manifest.json> [--split val]
      focuscull-bench train --manifest <manifest.json> [--csv <features.csv>] [--model auto|lr|gbdt] [--write-swift <path>] [--compare-createml]
      focuscull-bench train-user --folder <照片目录> --marks <marks.json> [--write-swift <path>]
      focuscull-bench compare --manifest <manifest.json> [--split test] [--errors <errors.csv>]
      focuscull-bench make-smoke --out <目录>

    常用选项:
      --mode baseline|tuned|classifier   评测模式（默认 classifier）
      --split all|train|val|test         按原图 ID 零泄漏划分的子集（默认 all）
      --csv <路径>                        导出/读取特征 CSV
      --errors <路径>                     导出误判样本 CSV 便于复核
      --concurrency <N>                  并行分析线程数（默认 6）
      --no-metal                         强制 CPU 计算
      --max-pixel / --block-size / --block-stride / --subject-weight / --dir-weight / --top-fraction / --edge-trim
    """)
}

func parseBenchCLI(_ args: [String]) -> BenchCLI {
    var cli = BenchCLI()
    guard args.count >= 2 else { return cli }
    cli.command = args[1]
    var i = 2
    while i < args.count {
        let a = args[i]
        func nextVal() -> String? {
            guard i + 1 < args.count else { return nil }
            i += 1
            return args[i]
        }
        switch a {
        case "--manifest": cli.manifestPath = nextVal() ?? ""
        case "--mode": if let v = nextVal(), let m = BenchMode(rawValue: v) { cli.mode = m }
        case "--split": cli.splitFilter = nextVal() ?? "all"
        case "--csv": cli.csvPath = nextVal()
        case "--errors": cli.errorsPath = nextVal()
        case "--write-swift": cli.writeSwiftPath = nextVal()
        case "--model": cli.modelChoice = nextVal() ?? "auto"
        case "--compare-createml": cli.compareCreateML = true
        case "--concurrency": if let v = nextVal(), let n = Int(v) { cli.concurrency = max(1, min(12, n)) }
        case "--no-metal": cli.useMetal = false
        case "--max-pixel": if let v = nextVal(), let n = Int(v) { cli.maxPixel = n }
        case "--block-size": if let v = nextVal(), let n = Int(v) { cli.blockSize = n }
        case "--block-stride": if let v = nextVal(), let n = Int(v) { cli.blockStride = n }
        case "--subject-weight": if let v = nextVal(), let d = Double(v) { cli.subjectWeight = d }
        case "--dir-weight": if let v = nextVal(), let d = Double(v) { cli.directionalWeight = d }
        case "--top-fraction": if let v = nextVal(), let d = Double(v) { cli.topFraction = d }
        case "--edge-trim": if let v = nextVal(), let d = Double(v) { cli.edgeTrim = d }
        case "--folder": cli.folderPath = nextVal() ?? ""
        case "--marks": cli.marksPath = nextVal() ?? ""
        case "--out": cli.outDir = nextVal() ?? ""
        case "-h", "--help": cli.command = "help"
        default: break
        }
        i += 1
    }
    return cli
}

func csvEsc(_ s: String) -> String {
    if s.contains(",") || s.contains("\"") || s.contains("\n") {
        return "\"\(s.replacingOccurrences(of: "\"", with: "\"\""))\""
    }
    return s
}

func analyzeSamplesConcurrently(
    _ samples: [ManifestSample],
    options: FocusAnalyzerOptions,
    concurrency: Int
) async -> [PhotoAnalysis] {
    let total = samples.count
    guard total > 0 else { return [] }
    let start = Date()
    let results: [PhotoAnalysis] = await withTaskGroup(of: (Int, PhotoAnalysis).self) { group in
        var out = [PhotoAnalysis?](repeating: nil, count: total)
        var nextIdx = 0
        var done = 0

        func enqueue() {
            guard nextIdx < total else { return }
            let idx = nextIdx
            nextIdx += 1
            let url = samples[idx].resolvedURL
            group.addTask {
                (idx, FocusAnalyzer.analyze(url: url, options: options))
            }
        }

        for _ in 0..<min(concurrency, total) { enqueue() }

        for await (idx, analysis) in group {
            out[idx] = analysis
            done += 1
            if done % 100 == 0 || done == total {
                let elapsed = Date().timeIntervalSince(start)
                let rate = Double(done) / max(0.001, elapsed)
                fputs(String(format: "\r[分析进度] %d/%d (%.1f 张/秒)...", done, total, rate), stderr)
            }
            enqueue()
        }
        fputs("\n", stderr)
        return out.compactMap { $0 }
    }
    return results
}

func buildOptions(for mode: BenchMode, cli: BenchCLI) -> FocusAnalyzerOptions {
    var opts: FocusAnalyzerOptions
    switch mode {
    case .baseline:
        opts = FocusAnalyzerOptions.v16Baseline
    case .tuned:
        opts = FocusAnalyzerOptions(useClassifier: false, legacyBaselineMode: false)
    case .classifier:
        opts = FocusAnalyzerOptions(useClassifier: true, legacyBaselineMode: false)
    }
    opts.useMetal = cli.useMetal
    if let v = cli.maxPixel { opts.analysisMaxPixel = v }
    if let v = cli.blockSize { opts.blockSize = v }
    if let v = cli.blockStride { opts.blockStride = v }
    if let v = cli.subjectWeight { opts.subjectFocusWeight = v }
    if let v = cli.directionalWeight { opts.directionalWeight = v }
    if let v = cli.topFraction { opts.topFraction = v }
    if let v = cli.edgeTrim { opts.edgeTrim = v }
    return opts
}

func filterSplit(_ samples: [ManifestSample], splitName: String) -> [ManifestSample] {
    guard splitName != "all" else { return samples }
    let splits = ManifestLoader.splitBySourceId(samples)
    switch splitName.lowercased() {
    case "train": return splits[.train] ?? []
    case "val": return splits[.val] ?? []
    case "test": return splits[.test] ?? []
    default: return samples
    }
}

func evaluateMode(
    samples: [ManifestSample],
    analyses: [PhotoAnalysis],
    mode: BenchMode
) -> (evaluated: [EvaluatedSample], fixedThreshold: Double) {
    let useProb = (mode == .classifier)
    let batch = BatchScorer.evaluate(analyses: analyses, preferProbability: useProb)
    let fixedThreshold: Double
    if useProb {
        fixedThreshold = 0.50
    } else {
        fixedThreshold = batch.effectiveThreshold
    }

    var evaluated: [EvaluatedSample] = []
    evaluated.reserveCapacity(samples.count)
    for (sample, ana) in zip(samples, analyses) {
        let score: Double
        let rankScore: Double
        let predSharp: Bool
        if useProb {
            let p = ana.focusProbability ?? 0.0
            score = p
            rankScore = ana.rankingScore
            predSharp = !ana.isFailed && p >= fixedThreshold
        } else {
            let norm = batch.normalizedScores[ana.url] ?? 0.0
            score = norm
            rankScore = ana.rawScore
            predSharp = !ana.isFailed && norm >= fixedThreshold
        }
        evaluated.append(EvaluatedSample(
            sample: sample,
            score: score,
            rankingScore: rankScore,
            predictedSharpAtDefault: predSharp,
            failed: ana.isFailed
        ))
    }
    return (evaluated, fixedThreshold)
}

func exportFeaturesCSV(
    samples: [ManifestSample],
    analyses: [PhotoAnalysis],
    splitMap: [String: DatasetSplit],
    to path: String
) throws {
    var headers = [
        "path", "resolved_path", "split", "source_image_id", "category", "source",
        "label", "blur_type", "burst_id", "burst_rank", "failed",
        "raw_score", "global_raw_score", "focus_prob", "ranking_score"
    ]
    headers.append(contentsOf: FocusClassifierModel.featureNames)

    var lines: [String] = [headers.joined(separator: ",")]
    lines.reserveCapacity(samples.count + 1)

    for (sample, ana) in zip(samples, analyses) {
        let feats = FocusClassifier.extractFeatures(from: ana, auxiliary: ana.auxiliaryMetrics).values
        let sp = splitMap[sample.sourceImageId]?.rawValue ?? "test"
        var cols: [String] = [
            sample.path,
            sample.resolvedURL.path,
            sp,
            sample.sourceImageId,
            sample.category,
            sample.source,
            sample.isSharp ? "1" : "0",
            sample.blurType,
            sample.burstId ?? "",
            sample.burstRank.map(String.init) ?? "",
            ana.isFailed ? "1" : "0",
            String(format: "%.6f", ana.rawScore),
            String(format: "%.6f", ana.globalRawScore),
            ana.focusProbability.map { String(format: "%.6f", $0) } ?? "",
            String(format: "%.6f", ana.rankingScore)
        ]
        for v in feats {
            cols.append(String(format: "%.6f", v))
        }
        lines.append(cols.map(csvEsc).joined(separator: ","))
    }

    let outURL = URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
    try FileManager.default.createDirectory(at: outURL.deletingLastPathComponent(), withIntermediateDirectories: true)
    try lines.joined(separator: "\n").write(to: outURL, atomically: true, encoding: .utf8)
    print("特征 CSV 已导出：\(outURL.path)（\(samples.count) 行，\(FocusClassifierModel.featureNames.count) 维特征）")
}

func loadFeaturesCSV(from path: String) throws -> [FeatureRow] {
    let text = try String(contentsOfFile: (path as NSString).expandingTildeInPath, encoding: .utf8)
    let lines = text.split(whereSeparator: \.isNewline).map(String.init)
    guard lines.count >= 2 else { return [] }
    let headers = ManifestLoader.splitCSVLine(lines[0])
    var colIndex: [String: Int] = [:]
    for (idx, h) in headers.enumerated() { colIndex[h] = idx }

    let featIndices = FocusClassifierModel.featureNames.compactMap { colIndex[$0] }
    guard featIndices.count == FocusClassifierModel.featureNames.count else {
        throw NSError(domain: "FocusCullBench", code: 10, userInfo: [NSLocalizedDescriptionKey: "特征 CSV 缺少必要特征列"])
    }

    var rows: [FeatureRow] = []
    for line in lines.dropFirst() {
        let cols = ManifestLoader.splitCSVLine(line)
        guard cols.count >= headers.count else { continue }
        let failed = (cols[colIndex["failed"] ?? 0] == "1")
        if failed { continue }
        let rawPath = cols[colIndex["path"] ?? 0]
        let resolvedPath = cols[colIndex["resolved_path"] ?? 1]
        let sid = cols[colIndex["source_image_id"] ?? 3]
        let cat = cols[colIndex["category"] ?? 4]
        let src = cols[colIndex["source"] ?? 5]
        let isSharp = (cols[colIndex["label"] ?? 6] == "1")
        let blurType = cols[colIndex["blur_type"] ?? 7]
        let burstIdStr = cols[colIndex["burst_id"] ?? 8]
        let burstRank = Int(cols[colIndex["burst_rank"] ?? 9])
        let rawScore = Double(cols[colIndex["raw_score"] ?? 11]) ?? 0.0
        let feats = featIndices.map { Double(cols[$0]) ?? 0.0 }

        let sample = ManifestSample(
            path: rawPath,
            resolvedURL: URL(fileURLWithPath: resolvedPath),
            category: cat,
            source: src,
            isSharp: isSharp,
            blurType: blurType,
            blurStrength: nil,
            burstId: burstIdStr.isEmpty ? nil : burstIdStr,
            burstRank: burstRank,
            sourceImageId: sid,
            license: nil
        )
        rows.append(FeatureRow(sample: sample, features: feats, rawScore: rawScore, failed: false))
    }
    return rows
}

func exportErrorsCSV(evaluated: [EvaluatedSample], threshold: Double, to path: String) throws {
    let errors = evaluated.filter { !$0.failed && (($0.score >= threshold) != $0.sample.isSharp) }
    var lines = ["path,resolved_path,category,source,blur_type,true_label,pred_label,score,ranking_score,error_kind"]
    for e in errors.sorted(by: { abs($0.score - threshold) > abs($1.score - threshold) }) {
        let pred = e.score >= threshold
        let kind = pred ? "FP(误判清晰)" : "FN(误判失焦)"
        let cols = [
            e.sample.path,
            e.sample.resolvedURL.path,
            e.sample.category,
            e.sample.source,
            e.sample.blurType,
            e.sample.isSharp ? "sharp" : "soft",
            pred ? "sharp" : "soft",
            String(format: "%.4f", e.score),
            String(format: "%.4f", e.rankingScore),
            kind
        ]
        lines.append(cols.map(csvEsc).joined(separator: ","))
    }
    let outURL = URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
    try FileManager.default.createDirectory(at: outURL.deletingLastPathComponent(), withIntermediateDirectories: true)
    try lines.joined(separator: "\n").write(to: outURL, atomically: true, encoding: .utf8)
    print("误判样本 CSV 已导出：\(outURL.path)（共 \(errors.count) 条）")
}

/// 生成本地小型合成冒烟数据集，用于验证评测/调参/训练全链路（纯 CPU 像素渲染，不依赖 GPU CoreImage）
func generateSmokeDataset(outDir: String) throws {
    let rootURL = URL(fileURLWithPath: (outDir as NSString).expandingTildeInPath).standardizedFileURL
    let imgDir = rootURL.appendingPathComponent("images")
    try FileManager.default.createDirectory(at: imgDir, withIntermediateDirectories: true)

    let categories = ["bird", "wildlife", "aircraft"]
    var manifestItems: [[String: Any]] = []
    let w = 480
    let h = 320

    func saveGray(_ pixels: [UInt8], to url: URL) throws {
        let cs = CGColorSpaceCreateDeviceGray()
        guard let provider = CGDataProvider(data: Data(pixels) as CFData),
              let img = CGImage(
                  width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 8, bytesPerRow: w,
                  space: cs, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue),
                  provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent
              ),
              let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil) else {
            throw NSError(domain: "FocusCullBench", code: 20)
        }
        CGImageDestinationAddImage(dest, img, [kCGImageDestinationLossyCompressionQuality: 0.92] as CFDictionary)
        guard CGImageDestinationFinalize(dest) else {
            throw NSError(domain: "FocusCullBench", code: 21)
        }
    }

    func makeSharpScene(seed: Int) -> [UInt8] {
        var buf = [UInt8](repeating: 80, count: w * h)
        for y in 0..<h {
            for x in 0..<w {
                let bg = 70 + ((x * 3 + y * 5 + seed * 17) % 55)
                let inSubject = (x >= w / 3 && x < w * 2 / 3 && y >= h / 3 && y < h * 2 / 3)
                if inSubject {
                    let fine = (((x / 2) + (y / 2) + seed) % 2 == 0) ? 235 : 25
                    buf[y * w + x] = UInt8(fine)
                } else {
                    // 背景带细枝条纹理，用于验证“仅主体模糊、背景清晰”场景
                    let twig = ((x + y * 2 + seed * 11) % 29 == 0) ? 200 : bg
                    buf[y * w + x] = UInt8(min(255, twig))
                }
            }
        }
        return buf
    }

    func boxBlur(_ src: [UInt8], radius: Int, passes: Int = 2) -> [UInt8] {
        var cur = src.map(Double.init)
        var tmp = [Double](repeating: 0, count: w * h)
        for _ in 0..<passes {
            for y in 0..<h {
                let row = y * w
                for x in 0..<w {
                    var s = 0.0, c = 0
                    for dx in -radius...radius {
                        let nx = min(w - 1, max(0, x + dx))
                        s += cur[row + nx]; c += 1
                    }
                    tmp[row + x] = s / Double(c)
                }
            }
            for y in 0..<h {
                for x in 0..<w {
                    var s = 0.0, c = 0
                    for dy in -radius...radius {
                        let ny = min(h - 1, max(0, y + dy))
                        s += tmp[ny * w + x]; c += 1
                    }
                    cur[y * w + x] = s / Double(c)
                }
            }
        }
        return cur.map { UInt8(min(255, max(0, Int($0.rounded())))) }
    }

    func motionBlur45(_ src: [UInt8], length: Int) -> [UInt8] {
        var out = [UInt8](repeating: 0, count: w * h)
        for y in 0..<h {
            for x in 0..<w {
                var s = 0.0, c = 0
                for d in -length...length {
                    let nx = min(w - 1, max(0, x + d))
                    let ny = min(h - 1, max(0, y + d))
                    s += Double(src[ny * w + nx]); c += 1
                }
                out[y * w + x] = UInt8(min(255, max(0, Int((s / Double(c)).rounded()))))
            }
        }
        return out
    }

    func subjectOnlyBlur(_ sharp: [UInt8], radius: Int) -> [UInt8] {
        let blurred = boxBlur(sharp, radius: radius, passes: 2)
        var out = sharp
        for y in (h / 3)..<(h * 2 / 3) {
            for x in (w / 3)..<(w * 2 / 3) {
                out[y * w + x] = blurred[y * w + x]
            }
        }
        return out
    }

    for idx in 0..<12 {
        let cat = categories[idx % categories.count]
        let sid = String(format: "smoke_%@_%02d", cat, idx)
        let burstId = "burst_\(sid)"
        let sharp = makeSharpScene(seed: idx + 1)

        let variants: [(name: String, img: [UInt8], source: String, label: String, blurType: String, rank: Int)] = [
            ("sharp", sharp, "commons_sharp", "sharp", "none", 1),
            ("defocus_light", boxBlur(sharp, radius: 2, passes: 1), "synthetic", "soft", "defocus_light", 2),
            ("motion_45", motionBlur45(sharp, length: 5), "synthetic", "soft", "motion", 3),
            ("defocus_heavy", boxBlur(sharp, radius: 5, passes: 2), "synthetic", "soft", "defocus_heavy", 4),
            ("subject_blur", subjectOnlyBlur(sharp, radius: 5), "synthetic", "soft", "subject_blur", 5)
        ]

        for v in variants {
            let fname = "\(sid)_\(v.name).jpg"
            try saveGray(v.img, to: imgDir.appendingPathComponent(fname))
            manifestItems.append([
                "path": "images/\(fname)",
                "category": cat,
                "source": v.source,
                "label": v.label,
                "blur_type": v.blurType,
                "burst_id": burstId,
                "burst_rank": v.rank,
                "source_image_id": sid,
                "license": "CC0"
            ])
        }
    }

    for idx in 0..<6 {
        let cat = categories[idx % categories.count]
        let sid = String(format: "smoke_realblur_%02d", idx)
        let sharp = makeSharpScene(seed: 100 + idx)
        let blurred = boxBlur(sharp, radius: 4, passes: 2)
        let fname = "\(sid).jpg"
        try saveGray(blurred, to: imgDir.appendingPathComponent(fname))
        manifestItems.append([
            "path": "images/\(fname)",
            "category": cat,
            "source": "commons_blur",
            "label": "soft",
            "blur_type": "real_blur",
            "source_image_id": sid,
            "license": "CC0"
        ])
    }

    let jsonData = try JSONSerialization.data(withJSONObject: ["items": manifestItems], options: [.prettyPrinted, .sortedKeys])
    let manifestURL = rootURL.appendingPathComponent("manifest.json")
    try jsonData.write(to: manifestURL)
    print("冒烟数据集已生成：\(manifestURL.path)（共 \(manifestItems.count) 张）")
}

@main
struct FocusCullBenchMain {
    static func main() async {
        let cli = parseBenchCLI(CommandLine.arguments)

        do {
            switch cli.command {
            case "make-smoke":
                guard !cli.outDir.isEmpty else {
                    print("请指定 --out <目录>")
                    return
                }
                try generateSmokeDataset(outDir: cli.outDir)

            case "eval":
                guard !cli.manifestPath.isEmpty else { printUsage(); return }
                let allSamples = try ManifestLoader.load(from: cli.manifestPath)
                let splits = ManifestLoader.splitBySourceId(allSamples)
                var splitMap: [String: DatasetSplit] = [:]
                for (sp, list) in splits {
                    for item in list { splitMap[item.sourceImageId] = sp }
                }
                let samples = filterSplit(allSamples, splitName: cli.splitFilter)
                let opts = buildOptions(for: cli.mode, cli: cli)
                print("开始评测：mode=\(cli.mode.rawValue) | split=\(cli.splitFilter) | 样本数=\(samples.count) | maxPixel=\(opts.analysisMaxPixel) | block=\(opts.blockSize)/\(opts.blockStride) | subjW=\(opts.subjectFocusWeight) | dirW=\(opts.directionalWeight)")
                let analyses = await analyzeSamplesConcurrently(samples, options: opts, concurrency: cli.concurrency)
                let (evaluated, threshold) = evaluateMode(samples: samples, analyses: analyses, mode: cli.mode)
                BenchmarkMetrics.printDetailedReport(title: "\(cli.mode.rawValue) (\(cli.splitFilter))", evaluated: evaluated, fixedThreshold: threshold)
                if let csv = cli.csvPath {
                    try exportFeaturesCSV(samples: samples, analyses: analyses, splitMap: splitMap, to: csv)
                }
                if let errPath = cli.errorsPath {
                    try exportErrorsCSV(evaluated: evaluated, threshold: threshold, to: errPath)
                }

            case "search":
                guard !cli.manifestPath.isEmpty else { printUsage(); return }
                let allSamples = try ManifestLoader.load(from: cli.manifestPath)
                let targetSplit = cli.splitFilter == "all" ? "val" : cli.splitFilter
                let samples = filterSplit(allSamples, splitName: targetSplit)
                let baseOpts = buildOptions(for: .tuned, cli: cli)
                print("超参数网格搜索：split=\(targetSplit) | 样本数=\(samples.count) | maxPixel=\(baseOpts.analysisMaxPixel) | block=\(baseOpts.blockSize)/\(baseOpts.blockStride)")
                let cached = await analyzeSamplesConcurrently(samples, options: baseOpts, concurrency: cli.concurrency)
                let ranked = FocusParamSearch.searchWeightGrid(samples: samples, cachedAnalyses: cached)
                print("Top 10 参数组合（按综合分 = 0.4*AUC_all + 0.3*AUC_real + 0.2*Top1 + 0.1*Spearman）：")
                for (i, r) in ranked.prefix(10).enumerated() {
                    let realStr = r.aucReal.map { String(format: "%.4f", $0) } ?? "N/A"
                    print(String(
                        format: "#%2d | subjW=%.2f dirW=%.2f topF=%.2f trim=%.2f | AUC=%.4f RealAUC=%s | Top1=%.1f%% Spearman=%.4f | Comp=%.4f",
                        i + 1, r.subjectWeight, r.directionalWeight, r.topFraction, r.edgeTrim,
                        r.aucAll, (realStr as NSString).utf8String ?? "",
                        r.burstTop1 * 100, r.burstSpearman, r.compositeScore
                    ))
                }

            case "train":
                let allRows: [FeatureRow]
                if let csv = cli.csvPath, FileManager.default.fileExists(atPath: (csv as NSString).expandingTildeInPath) {
                    print("从缓存特征 CSV 加载：\(csv)")
                    allRows = try loadFeaturesCSV(from: csv)
                } else {
                    guard !cli.manifestPath.isEmpty else { printUsage(); return }
                    let allSamples = try ManifestLoader.load(from: cli.manifestPath)
                    let opts = buildOptions(for: .tuned, cli: cli)
                    print("提取特征用于训练：样本数=\(allSamples.count)...")
                    let analyses = await analyzeSamplesConcurrently(allSamples, options: opts, concurrency: cli.concurrency)
                    if let csv = cli.csvPath {
                        let splits = ManifestLoader.splitBySourceId(allSamples)
                        var splitMap: [String: DatasetSplit] = [:]
                        for (sp, list) in splits { for s in list { splitMap[s.sourceImageId] = sp } }
                        try exportFeaturesCSV(samples: allSamples, analyses: analyses, splitMap: splitMap, to: csv)
                    }
                    allRows = zip(allSamples, analyses).compactMap { sample, ana in
                        guard !ana.isFailed else { return nil }
                        let feats = FocusClassifier.extractFeatures(from: ana, auxiliary: ana.auxiliaryMetrics).values
                        return FeatureRow(sample: sample, features: feats, rawScore: ana.rawScore, failed: false)
                    }
                }

                let splits = ManifestLoader.splitBySourceId(allRows.map(\.sample))
                let trainIds = Set((splits[.train] ?? []).map(\.sourceImageId))
                let valIds = Set((splits[.val] ?? []).map(\.sourceImageId))
                let testIds = Set((splits[.test] ?? []).map(\.sourceImageId))

                let trainRows = allRows.filter { trainIds.contains($0.sample.sourceImageId) }
                let valRows = allRows.filter { valIds.contains($0.sample.sourceImageId) }
                let testRows = allRows.filter { testIds.contains($0.sample.sourceImageId) }

                print("严格按原图 ID 零泄漏划分：train=\(trainRows.count) (\(trainIds.count) 原图) | val=\(valRows.count) (\(valIds.count) 原图) | test=\(testRows.count) (\(testIds.count) 原图)")

                let lrParams = FocusModelTrainer.trainLogisticRegression(trainRows: trainRows, valRows: valRows)
                let gbdtParams = FocusModelTrainer.trainGBDT(trainRows: trainRows, valRows: valRows)

                func evalParams(_ name: String, _ params: FocusClassifierParameters, on rows: [FeatureRow]) -> (auc: Double, realAUC: Double?, eval: [EvaluatedSample]) {
                    let evaluated: [EvaluatedSample] = rows.map { row in
                        let fv = FocusFeatureVector(values: row.features)
                        let p = FocusClassifier.predictProbability(features: fv, parameters: params)
                        let rank = FocusClassifier.computeRankingScore(probability: p, effectiveSharpness: row.rawScore, features: fv)
                        return EvaluatedSample(sample: row.sample, score: p, rankingScore: rank, predictedSharpAtDefault: p >= 0.50, failed: false)
                    }
                    let auc = BenchmarkMetrics.rocAUC(scores: evaluated.map(\.score), labels: evaluated.map(\.sample.isSharp)) ?? 0.5
                    let realEval = evaluated.filter { $0.sample.isRealData }
                    let realAUC = BenchmarkMetrics.rocAUC(scores: realEval.map(\.score), labels: realEval.map(\.sample.isSharp))
                    return (auc, realAUC, evaluated)
                }

                let lrVal = evalParams("LR-val", lrParams, on: valRows)
                let gbdtVal = evalParams("GBDT-val", gbdtParams, on: valRows)
                let lrTest = evalParams("LR-test", lrParams, on: testRows)
                let gbdtTest = evalParams("GBDT-test", gbdtParams, on: testRows)

                print(String(format: "[验证集] LR: AUC=%.4f (Real=%.4f) | GBDT(%d树): AUC=%.4f (Real=%.4f)",
                             lrVal.auc, lrVal.realAUC ?? -1, gbdtParams.gbdtTrees.count, gbdtVal.auc, gbdtVal.realAUC ?? -1))
                print(String(format: "[测试集] LR: AUC=%.4f (Real=%.4f) | GBDT(%d树): AUC=%.4f (Real=%.4f)",
                             lrTest.auc, lrTest.realAUC ?? -1, gbdtParams.gbdtTrees.count, gbdtTest.auc, gbdtTest.realAUC ?? -1))

                if cli.compareCreateML {
                    FocusModelTrainer.runCreateMLComparison(trainRows: trainRows, testRows: testRows)
                }

                let chosenParams: FocusClassifierParameters
                let chosenName: String
                let chosenTestEval: [EvaluatedSample]
                switch cli.modelChoice.lowercased() {
                case "lr":
                    chosenParams = lrParams; chosenName = "LogisticRegression"; chosenTestEval = lrTest.eval
                case "gbdt":
                    chosenParams = gbdtParams; chosenName = "GBDT"; chosenTestEval = gbdtTest.eval
                default:
                    let lrScore = 0.5 * lrVal.auc + 0.5 * (lrVal.realAUC ?? lrVal.auc)
                    let gbdtScore = 0.5 * gbdtVal.auc + 0.5 * (gbdtVal.realAUC ?? gbdtVal.auc)
                    if gbdtScore >= lrScore + 0.005 {
                        chosenParams = gbdtParams; chosenName = "GBDT"; chosenTestEval = gbdtTest.eval
                    } else {
                        chosenParams = lrParams; chosenName = "LogisticRegression"; chosenTestEval = lrTest.eval
                    }
                }

                print("选用模型：\(chosenName)（验证集选型，未触碰测试集）")
                BenchmarkMetrics.printDetailedReport(title: "测试集 - LogisticRegression", evaluated: lrTest.eval, fixedThreshold: 0.50)
                BenchmarkMetrics.printDetailedReport(title: "测试集 - GBDT(\(gbdtParams.gbdtTrees.count)树)", evaluated: gbdtTest.eval, fixedThreshold: 0.50)

                if let errPath = cli.errorsPath {
                    try exportErrorsCSV(evaluated: chosenTestEval, threshold: 0.50, to: errPath)
                }

                if let swiftOut = cli.writeSwiftPath {
                    let src = FocusModelTrainer.generateSwiftModelSource(parameters: chosenParams)
                    let outURL = URL(fileURLWithPath: (swiftOut as NSString).expandingTildeInPath)
                    try src.write(to: outURL, atomically: true, encoding: .utf8)
                    print("嵌入式模型源码已写入：\(outURL.path)")
                }

            case "train-user":
                guard !cli.folderPath.isEmpty, !cli.marksPath.isEmpty else {
                    print("用法：focuscull-bench train-user --folder <照片目录> --marks <marks.json> [--write-swift Sources/FocusCullCore/FocusClassifierModel.swift]")
                    return
                }
                let samples = try ManifestLoader.loadFromUserMarks(folderPath: cli.folderPath, marksPath: cli.marksPath)
                guard samples.count >= 20 else {
                    print("有效标注样本不足（当前 \(samples.count) 张，建议至少标注 20 张以上，推荐 100–200 张含留用 P 与剔除 X）。")
                    return
                }
                let opts = buildOptions(for: .tuned, cli: cli)
                let analyses = await analyzeSamplesConcurrently(samples, options: opts, concurrency: cli.concurrency)
                let rows: [FeatureRow] = zip(samples, analyses).compactMap { s, a in
                    guard !a.isFailed else { return nil }
                    let f = FocusClassifier.extractFeatures(from: a, auxiliary: a.auxiliaryMetrics).values
                    return FeatureRow(sample: s, features: f, rawScore: a.rawScore, failed: false)
                }
                let splits = ManifestLoader.splitBySourceId(rows.map(\.sample), trainRatio: 0.70, valRatio: 0.15)
                let trainIds = Set((splits[.train] ?? []).map(\.sourceImageId))
                let valIds = Set((splits[.val] ?? []).map(\.sourceImageId))
                let testIds = Set((splits[.test] ?? []).map(\.sourceImageId))
                let trainRows = rows.filter { trainIds.contains($0.sample.sourceImageId) }
                let valRows = rows.filter { valIds.contains($0.sample.sourceImageId) }
                let testRows = rows.filter { testIds.contains($0.sample.sourceImageId) }

                let params = FocusModelTrainer.trainLogisticRegression(trainRows: trainRows, valRows: valRows, version: "user-calibrated-lr")
                let testEval: [EvaluatedSample] = testRows.map { r in
                    let fv = FocusFeatureVector(values: r.features)
                    let p = FocusClassifier.predictProbability(features: fv, parameters: params)
                    return EvaluatedSample(sample: r.sample, score: p, rankingScore: p, predictedSharpAtDefault: p >= 0.50, failed: false)
                }
                BenchmarkMetrics.printDetailedReport(title: "用户自标注留出测试集", evaluated: testEval, fixedThreshold: 0.50)

                if let swiftOut = cli.writeSwiftPath {
                    let src = FocusModelTrainer.generateSwiftModelSource(parameters: params)
                    try src.write(to: URL(fileURLWithPath: (swiftOut as NSString).expandingTildeInPath), atomically: true, encoding: .utf8)
                    print("用户定制模型已写入：\(swiftOut)，请重新运行 ./scripts/build_app.sh 构建。")
                }

            case "compare":
                guard !cli.manifestPath.isEmpty else { printUsage(); return }
                let allSamples = try ManifestLoader.load(from: cli.manifestPath)
                let targetSplit = cli.splitFilter == "all" ? "test" : cli.splitFilter
                let samples = filterSplit(allSamples, splitName: targetSplit)
                print("三阶段同集对比（split=\(targetSplit)，共 \(samples.count) 张）：")

                for mode in [BenchMode.baseline, .tuned, .classifier] {
                    let opts = buildOptions(for: mode, cli: cli)
                    let analyses = await analyzeSamplesConcurrently(samples, options: opts, concurrency: cli.concurrency)
                    let (evaluated, threshold) = evaluateMode(samples: samples, analyses: analyses, mode: mode)
                    BenchmarkMetrics.printDetailedReport(title: "\(mode.rawValue) (\(targetSplit))", evaluated: evaluated, fixedThreshold: threshold)
                    if mode == .classifier, let errPath = cli.errorsPath {
                        try exportErrorsCSV(evaluated: evaluated, threshold: threshold, to: errPath)
                    }
                }

            default:
                printUsage()
            }
        } catch {
            fputs("执行失败：\(error.localizedDescription)\n", stderr)
            exit(1)
        }
    }
}
