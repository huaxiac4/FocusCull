import FocusCullCore
import Foundation

// MARK: - focuscull-tool 命令行分析工具

struct CLIOptions {
    var folderPath: String = ""
    var recursive: Bool = false
    var maxPixel: Int = 1100
    var useMetal: Bool = true
    var enableVision: Bool = true
    var concurrency: Int = 6
    var maxBlurFraction: Double = 0.45
    var csvOutputPath: String?
}

func printUsage() {
    let text = """
    FocusCull 命令行分析工具 (focuscull-tool)

    用法:
      focuscull-tool <文件夹路径> [选项]

    选项:
      -r, --recursive           包含子文件夹
      --max-pixel <像素>         分析长边尺寸（默认 1100，可选 900/1100/1500）
      --no-metal                禁用 Metal GPU，强制使用 CPU
      --no-vision               禁用 Vision AI 主体识别
      --concurrency <线程数>     并行分析线程数（2-8，默认 6）
      --max-blur <比例>          最多疑似失焦比例（0.10-0.70，默认 0.45）
      --csv <路径>               导出分析报告 CSV（UTF-8 BOM）
      -h, --help                显示帮助信息
    """
    print(text)
}

func parseArgs(_ args: [String]) -> CLIOptions? {
    var opts = CLIOptions()
    var i = 1
    while i < args.count {
        let arg = args[i]
        switch arg {
        case "-h", "--help":
            printUsage()
            return nil
        case "-r", "--recursive":
            opts.recursive = true
        case "--no-metal":
            opts.useMetal = false
        case "--no-vision":
            opts.enableVision = false
        case "--max-pixel":
            i += 1
            if i < args.count, let v = Int(args[i]) { opts.maxPixel = v }
        case "--concurrency":
            i += 1
            if i < args.count, let v = Int(args[i]) { opts.concurrency = min(max(2, v), 8) }
        case "--max-blur":
            i += 1
            if i < args.count, let v = Double(args[i]) { opts.maxBlurFraction = min(max(0.10, v), 0.70) }
        case "--csv":
            i += 1
            if i < args.count { opts.csvOutputPath = args[i] }
        default:
            if !arg.hasPrefix("-"), opts.folderPath.isEmpty {
                opts.folderPath = arg
            }
        }
        i += 1
    }
    if opts.folderPath.isEmpty {
        printUsage()
        return nil
    }
    return opts
}

func csvEscape(_ value: String) -> String {
    if value.contains(",") || value.contains("\"") || value.contains("\n") {
        return "\"\(value.replacingOccurrences(of: "\"", with: "\"\""))\""
    }
    return value
}

@main
struct FocusCullToolMain {
    static func main() async {
        guard let cli = parseArgs(CommandLine.arguments) else {
            return
        }

        let folderURL = URL(fileURLWithPath: (cli.folderPath as NSString).expandingTildeInPath).standardizedFileURL
        let scan = PhotoScanner.scan(folder: folderURL, recursive: cli.recursive)
        print("扫描完成：发现 \(scan.urls.count) 张照片（跳过 \(scan.skippedCount) 个非图片/隐藏项）")
        print("Metal 设备：\(MetalFocusEngine.shared.deviceName) | GPU 启用：\(cli.useMetal ? "是" : "否") | Vision AI：\(cli.enableVision ? "是" : "否")")

        guard !scan.urls.isEmpty else { return }

        let options = FocusAnalyzerOptions(
            analysisMaxPixel: cli.maxPixel,
            useMetal: cli.useMetal,
            enableSubjectDetection: cli.enableVision
        )

        let start = Date()
        let urls = scan.urls
        let maxConc = cli.concurrency

        let results: [PhotoAnalysis] = await withTaskGroup(of: (Int, PhotoAnalysis).self) { group in
            var output = [PhotoAnalysis?](repeating: nil, count: urls.count)
            var nextIdx = 0

            for _ in 0..<min(maxConc, urls.count) {
                let idx = nextIdx
                nextIdx += 1
                let url = urls[idx]
                group.addTask {
                    (idx, FocusAnalyzer.analyze(url: url, options: options))
                }
            }

            for await (idx, analysis) in group {
                output[idx] = analysis
                if nextIdx < urls.count {
                    let next = nextIdx
                    nextIdx += 1
                    let url = urls[next]
                    group.addTask {
                        (next, FocusAnalyzer.analyze(url: url, options: options))
                    }
                }
            }

            return output.compactMap { $0 }
        }

        let elapsed = Date().timeIntervalSince(start)
        let eval = BatchScorer.evaluate(
            analyses: results,
            maxBlurFraction: cli.maxBlurFraction
        )

        let metalCount = results.filter { $0.backend == .metal }.count
        let cpuCount = results.filter { $0.backend == .cpu }.count
        let failCount = results.filter { $0.isFailed }.count
        let blurryCount = results.filter { !$0.isFailed && (eval.normalizedScores[$0.url] ?? 0) < eval.effectiveThreshold }.count
        let sharpCount = results.count - failCount - blurryCount

        print(String(format: "分析完成：耗时 %.2f 秒（%.1f 张/秒）", elapsed, Double(results.count) / max(0.001, elapsed)))
        print("引擎统计：Metal \(metalCount) | CPU \(cpuCount) | 失败 \(failCount)")
        print(String(format: "批次统计：合焦 %d | 疑似失焦 %d | 自动阈值 %.1f | p90 %.1f", sharpCount, blurryCount, eval.effectiveThreshold, eval.p90Reference))
        if eval.isLowSharpnessBatch {
            print("⚠️ 提示：整组清晰度偏低（最大原始分 < 120）")
        }

        if let csvPath = cli.csvOutputPath {
            let dateFormatter = ISO8601DateFormatter()
            var lines: [String] = [
                "文件名,路径,清晰度,原始分数,各向同性,方向平衡,状态,AI主体,置信度,合焦框,像素宽,像素高,文件大小,拍摄时间,分析引擎,错误"
            ]
            for item in results {
                let score = eval.normalizedScores[item.url] ?? 0
                let status = item.isFailed ? "失败" : (score >= eval.effectiveThreshold ? "合焦" : "疑似失焦")
                let rectStr = item.focusRect.map {
                    String(format: "%.3f;%.3f;%.3f;%.3f", $0.x, $0.y, $0.width, $0.height)
                } ?? ""
                let cols: [String] = [
                    item.fileName,
                    item.url.path,
                    String(format: "%.1f", score),
                    String(format: "%.2f", item.rawScore),
                    String(format: "%.2f", item.isotropicScore),
                    String(format: "%.2f", item.directionalScore),
                    status,
                    item.subject?.subject.title ?? "",
                    item.subject.map { String(format: "%.2f", $0.confidence) } ?? "",
                    rectStr,
                    "\(item.pixelWidth)",
                    "\(item.pixelHeight)",
                    "\(item.fileSize)",
                    item.captureDate.map { dateFormatter.string(from: $0) } ?? "",
                    item.backend.displayName,
                    item.errorMessage ?? ""
                ]
                lines.append(cols.map(csvEscape).joined(separator: ","))
            }
            let bom = "\u{FEFF}"
            let content = bom + lines.joined(separator: "\n")
            do {
                try content.write(toFile: csvPath, atomically: true, encoding: .utf8)
                print("CSV 报告已导出：\(csvPath)")
            } catch {
                print("导出 CSV 失败：\(error.localizedDescription)")
            }
        }
    }
}
