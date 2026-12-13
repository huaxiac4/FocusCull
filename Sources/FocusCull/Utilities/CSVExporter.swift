import FocusCullCore
import Foundation

// MARK: - UTF-8 BOM CSV 导出器（分析与选片报告 & 操作记录）

public enum CSVExporter {
    private static let utf8BOM = "\u{FEFF}"

    private static func escape(_ value: String) -> String {
        if value.contains(",") || value.contains("\"") || value.contains("\n") || value.contains("\r") {
            return "\"\(value.replacingOccurrences(of: "\"", with: "\"\""))\""
        }
        return value
    }

    /// 导出分析报告 CSV（兼容旧签名，默认空标记与空连拍组）
    public static func makeAnalysisReportCSV(items: [PhotoItem]) -> String {
        makeAnalysisReportCSV(items: items, marks: [:], bursts: [])
    }

    /// 导出完整选片与合焦分析报告 CSV（含 标记 / 星级 / 色标 / 连拍组 列）
    public static func makeAnalysisReportCSV(
        items: [PhotoItem],
        marks: [URL: CullMark],
        bursts: [BurstGroup]
    ) -> String {
        let dateFormatter = DateFormatter()
        dateFormatter.locale = Locale(identifier: "en_US_POSIX")
        dateFormatter.dateFormat = "yyyy-MM-dd HH:mm:ss"

        // 建立 URL -> 连拍组标签映射（如 `B001 (最佳)` / `B001`）
        var burstLabelMap: [URL: String] = [:]
        for (idx, group) in bursts.enumerated() {
            let groupCode = String(format: "B%03d", idx + 1)
            let best = group.bestURL?.standardizedFileURL
            for url in group.urls {
                let std = url.standardizedFileURL
                if best == std {
                    burstLabelMap[std] = "\(groupCode) (最佳)"
                } else {
                    burstLabelMap[std] = groupCode
                }
            }
        }

        var lines: [String] = [
            "文件名,路径,标记,星级,色标,连拍组,清晰度,原始分数,各向同性,方向平衡,状态,AI主体,置信度,合焦框,像素宽,像素高,文件大小,拍摄时间,分析引擎,错误"
        ]

        for item in items {
            let a = item.analysis
            let stdURL = a.url.standardizedFileURL
            let mark = marks[stdURL] ?? .unmarked
            let status = a.isFailed ? "无法分析" : (item.isSharp ? "合焦" : "疑似失焦")
            let rectStr = a.focusRect.map {
                String(format: "%.3f;%.3f;%.3f;%.3f", $0.x, $0.y, $0.width, $0.height)
            } ?? ""
            let burstText = burstLabelMap[stdURL] ?? ""

            let cols: [String] = [
                a.fileName,
                a.url.path,
                mark.flag.title,
                "\(mark.rating)",
                mark.color == .none ? "" : mark.color.title,
                burstText,
                a.isFailed ? "" : String(format: "%.1f", item.score),
                a.isFailed ? "" : String(format: "%.2f", a.rawScore),
                a.isFailed ? "" : String(format: "%.2f", a.isotropicScore),
                a.isFailed ? "" : String(format: "%.2f", a.directionalScore),
                status,
                a.subject?.subject.title ?? "",
                a.subject.map { String(format: "%.2f", $0.confidence) } ?? "",
                rectStr,
                "\(a.pixelWidth)",
                "\(a.pixelHeight)",
                "\(a.fileSize)",
                a.captureDate.map { dateFormatter.string(from: $0) } ?? "",
                a.backend.displayName,
                a.errorMessage ?? ""
            ]
            lines.append(cols.map(escape).joined(separator: ","))
        }

        return utf8BOM + lines.joined(separator: "\n")
    }

    /// 导出操作记录 CSV
    public static func makeOperationLogsCSV(logs: [OperationLogEntry]) -> String {
        let dateFormatter = DateFormatter()
        dateFormatter.locale = Locale(identifier: "en_US_POSIX")
        dateFormatter.dateFormat = "yyyy-MM-dd HH:mm:ss"

        var lines: [String] = ["时间,类型,操作,详情"]
        for entry in logs {
            let cols = [
                dateFormatter.string(from: entry.timestamp),
                entry.category.rawValue,
                entry.action,
                entry.detail
            ]
            lines.append(cols.map(escape).joined(separator: ","))
        }
        return utf8BOM + lines.joined(separator: "\n")
    }
}
