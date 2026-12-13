import FocusCullCore
import Foundation
import SwiftUI

// MARK: - App 层照片条目

public struct PhotoItem: Identifiable, Hashable, Sendable {
    public var id: URL { analysis.url }
    public let analysis: PhotoAnalysis
    public var score: Double      // 0...100
    public var isSharp: Bool
    /// 分类器合焦概率（0...1）；若当前模型未提供则为 nil
    public var sharpProbability: Double?

    public init(
        analysis: PhotoAnalysis,
        score: Double,
        isSharp: Bool,
        sharpProbability: Double? = nil
    ) {
        self.analysis = analysis
        self.score = score
        self.isSharp = isSharp
        self.sharpProbability = sharpProbability
    }

    public var url: URL { analysis.url }
    public var fileName: String { analysis.fileName }
    public var isFailed: Bool { analysis.isFailed }
}

// MARK: - 应用运行阶段

public enum AppPhase: Equatable {
    case empty
    case scanning(done: Int, total: Int)
    case ready
}

// MARK: - 选片视图模式

public enum ViewMode: String, CaseIterable, Identifiable, Codable, Sendable {
    case grid
    case loupe
    case compare

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .grid: return "网格"
        case .loupe: return "检片"
        case .compare: return "比较"
        }
    }

    public var sfSymbol: String {
        switch self {
        case .grid: return "square.grid.3x2"
        case .loupe: return "photo"
        case .compare: return "rectangle.split.2x1"
        }
    }
}

// MARK: - 选片导航方向

public enum CullNavigationDirection: String, CaseIterable, Hashable, Sendable {
    case next
    case previous
    case nextBurst
    case previousBurst
    case first
    case last
}

// MARK: - 选片筛选（留用 / 剔除 / 未标）

public enum FlagFilterMode: String, CaseIterable, Identifiable, Hashable, Sendable {
    case all
    case unmarked
    case picks
    case rejects

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .all: return "全部"
        case .unmarked: return "未标"
        case .picks: return "留用"
        case .rejects: return "剔除"
        }
    }

    public var sfSymbol: String {
        switch self {
        case .all: return "photo.stack"
        case .unmarked: return "circle.dashed"
        case .picks: return "flag.fill"
        case .rejects: return "xmark.circle.fill"
        }
    }
}

// MARK: - AI 合焦筛选

public enum AIFilterMode: String, CaseIterable, Identifiable, Hashable, Sendable {
    case all
    case sharp
    case soft
    case failed

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .all: return "全部"
        case .sharp: return "清晰"
        case .soft: return "存疑"
        case .failed: return "无法分析"
        }
    }

    public var sfSymbol: String {
        switch self {
        case .all: return "sparkles"
        case .sharp: return "checkmark.circle.fill"
        case .soft: return "exclamationmark.triangle.fill"
        case .failed: return "xmark.octagon.fill"
        }
    }
}

// MARK: - 兼容旧版筛选与排序枚举

public enum FocusFilterMode: String, CaseIterable, Identifiable {
    case all
    case blurry
    case sharp

    public var id: String { rawValue }
    public var title: String {
        switch self {
        case .all: return "全部"
        case .blurry: return "疑似失焦"
        case .sharp: return "合焦"
        }
    }
}

public enum FormatFilterMode: String, CaseIterable, Identifiable {
    case all
    case hifHeic
    case jpeg
    case raw

    public var id: String { rawValue }
    public var title: String {
        switch self {
        case .all: return "全部格式"
        case .hifHeic: return "HIF·HEIC"
        case .jpeg: return "JPEG"
        case .raw: return "RAW"
        }
    }
}

public enum PhotoSortOrder: String, CaseIterable, Identifiable {
    case fileName
    case captureDate
    case scoreHigh
    case scoreLow

    public var id: String { rawValue }
    public var title: String {
        switch self {
        case .fileName: return "按文件名"
        case .captureDate: return "按拍摄时间"
        case .scoreHigh: return "清晰度从高到低"
        case .scoreLow: return "清晰度从低到高"
        }
    }
}

// MARK: - 中性看片背景灰度档位

public enum BackdropGrayLevel: String, CaseIterable, Identifiable, Codable, Hashable, Sendable {
    case pitchBlack
    case deepGray
    case midDarkGray
    case neutralGray

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .pitchBlack: return "纯黑 (5%)"
        case .deepGray: return "深灰 (11%)"
        case .midDarkGray: return "暗灰 (16%)"
        case .neutralGray: return "中性灰 (22%)"
        }
    }

    public var brightness: Double {
        switch self {
        case .pitchBlack: return 0.05
        case .deepGray: return 0.11
        case .midDarkGray: return 0.16
        case .neutralGray: return 0.22
        }
    }

    public var canvasColor: Color {
        Color(white: brightness)
    }
}

// MARK: - ColorLabel SwiftUI 颜色映射

public extension ColorLabel {
    var swiftUIColor: Color {
        switch self {
        case .none: return .clear
        case .red: return Color(red: 0.90, green: 0.29, blue: 0.30)
        case .yellow: return Color(red: 0.94, green: 0.74, blue: 0.22)
        case .green: return Color(red: 0.24, green: 0.76, blue: 0.48)
        case .blue: return Color(red: 0.26, green: 0.56, blue: 0.94)
        case .purple: return Color(red: 0.68, green: 0.42, blue: 0.90)
        }
    }
}

// MARK: - 分析精度预设

public enum AnalysisPrecision: Int, CaseIterable, Identifiable, Codable {
    case fast = 900
    case standard = 1100
    case fine = 1500

    public var id: Int { rawValue }
    public var title: String {
        switch self {
        case .fast: return "快速 (900px)"
        case .standard: return "标准 (1100px)"
        case .fine: return "精细 (1500px)"
        }
    }
}

// MARK: - 强调色主题与外观

public enum AppTheme: String, CaseIterable, Identifiable, Codable {
    case focusCull
    case adobe
    case finalCutPro
    case daVinci

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .focusCull: return "FocusCull 薄荷"
        case .adobe: return "Adobe 蓝"
        case .finalCutPro: return "Final Cut Pro 紫红"
        case .daVinci: return "DaVinci 橙"
        }
    }

    public var subtitle: String {
        switch self {
        case .focusCull: return "清透光学薄荷强调色，默认主题"
        case .adobe: return "克制暗房蓝调强调色"
        case .finalCutPro: return "柔和兰紫强调色"
        case .daVinci: return "温润胶片琥珀强调色"
        }
    }

    public var accentColor: Color {
        switch self {
        case .focusCull: return Color(red: 0.22, green: 0.72, blue: 0.64)
        case .adobe: return Color(red: 0.24, green: 0.52, blue: 0.90)
        case .finalCutPro: return Color(red: 0.76, green: 0.34, blue: 0.66)
        case .daVinci: return Color(red: 0.86, green: 0.52, blue: 0.28)
        }
    }

    public var secondaryGlow: Color {
        switch self {
        case .focusCull: return Color(red: 0.36, green: 0.48, blue: 0.88)
        case .adobe: return Color(red: 0.42, green: 0.42, blue: 0.86)
        case .finalCutPro: return Color(red: 0.48, green: 0.34, blue: 0.84)
        case .daVinci: return Color(red: 0.78, green: 0.36, blue: 0.40)
        }
    }

    public var tertiaryGlow: Color {
        switch self {
        case .focusCull: return Color(red: 0.54, green: 0.44, blue: 0.86)
        case .adobe: return Color(red: 0.26, green: 0.66, blue: 0.86)
        case .finalCutPro: return Color(red: 0.84, green: 0.48, blue: 0.62)
        case .daVinci: return Color(red: 0.88, green: 0.66, blue: 0.38)
        }
    }

    public var logoGradient: LinearGradient {
        LinearGradient(
            colors: [accentColor, secondaryGlow, tertiaryGlow],
            startPoint: .topLeading,
            endPoint: .bottomTrailing
        )
    }

    public var geminiAccentGradient: LinearGradient {
        LinearGradient(
            colors: [accentColor, secondaryGlow],
            startPoint: .leading,
            endPoint: .trailing
        )
    }

    public var previewColors: [Color] {
        [accentColor, secondaryGlow, tertiaryGlow]
    }
}

public enum AppearanceMode: String, CaseIterable, Identifiable, Codable {
    case system
    case light
    case dark

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .system: return "跟随系统"
        case .light: return "浅色"
        case .dark: return "深色"
        }
    }

    public var colorScheme: ColorScheme? {
        switch self {
        case .system: return nil
        case .light: return .light
        case .dark: return .dark
        }
    }
}

// MARK: - 操作记录

public enum OperationLogCategory: String, Codable, CaseIterable {
    case load = "载入分析"
    case append = "追加照片"
    case mark = "选片标记"
    case finalize = "收尾处理"
    case delete = "删除文件"
    case theme = "主题外观"
    case settings = "分析设置"
    case export = "数据导出"
}

public struct OperationLogEntry: Identifiable, Codable, Hashable {
    public let id: UUID
    public let timestamp: Date
    public let category: OperationLogCategory
    public let action: String
    public let detail: String

    public init(
        id: UUID = UUID(),
        timestamp: Date = Date(),
        category: OperationLogCategory,
        action: String,
        detail: String
    ) {
        self.id = id
        self.timestamp = timestamp
        self.category = category
        self.action = action
        self.detail = detail
    }

    enum CodingKeys: String, CodingKey {
        case id, timestamp, category, action, detail
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try container.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        self.timestamp = try container.decodeIfPresent(Date.self, forKey: .timestamp) ?? Date()
        self.category = (try? container.decodeIfPresent(OperationLogCategory.self, forKey: .category)) ?? .settings
        self.action = try container.decodeIfPresent(String.self, forKey: .action) ?? ""
        self.detail = try container.decodeIfPresent(String.self, forKey: .detail) ?? ""
    }
}

// MARK: - Toast 提示（支持可选快捷操作回调，如撤销）

public struct ToastMessage: Identifiable, Equatable {
    public let id = UUID()
    public let text: String
    public let icon: String
    public let tint: Color
    public let actionTitle: String?
    public let onAction: (@MainActor () -> Void)?

    public init(
        text: String,
        icon: String = "info.circle.fill",
        tint: Color = .accentColor,
        actionTitle: String? = nil,
        onAction: (@MainActor () -> Void)? = nil
    ) {
        self.text = text
        self.icon = icon
        self.tint = tint
        self.actionTitle = actionTitle
        self.onAction = onAction
    }

    public static func == (lhs: ToastMessage, rhs: ToastMessage) -> Bool {
        lhs.id == rhs.id
            && lhs.text == rhs.text
            && lhs.icon == rhs.icon
            && lhs.actionTitle == rhs.actionTitle
    }
}

// MARK: - 持久化设置模型（显式 decodeIfPresent 兼容旧版存档）

public struct AppSettings: Codable, Equatable {
    // 通用
    public var includeSubfolders: Bool = false
    public var autoSelectBlurryAfterScan: Bool = false
    public var confirmBeforeTrash: Bool = true
    public var restoreLastFolderOnLaunch: Bool = true
    public var lastFolderPath: String = ""

    // 选片工作流（第二轮新增）
    public var autoAdvanceAfterMark: Bool = true
    public var burstMaxGap: Double = 0.7
    public var defaultFinalizeAction: CullFinalizeAction = .moveToRejectedFolder
    public var moveCompanionFiles: Bool = true
    public var moveXMPSidecars: Bool = true

    // 分析
    public var useMetal: Bool = true
    public var enableSubjectDetection: Bool = true
    public var precision: AnalysisPrecision = .standard
    public var subjectFocusWeight: Double = 0.65
    public var directionalWeight: Double = 0.45
    public var topFraction: Double = 0.02
    public var edgeTrim: Double = 0.0
    public var sensitivity: SensitivityPreset = .balanced
    public var maxBlurFraction: Double = 0.45
    public var concurrency: Int = 6

    // 浏览与看片画布
    public var hoverScale: Double = 1.06
    public var thumbnailWidth: Double = 220
    public var showFullExif: Bool = true
    public var defaultShowFocusRect: Bool = true
    public var showSharpnessScore: Bool = true
    public var showSubjectBadge: Bool = true
    public var showDimensionsAndSize: Bool = true
    public var backdropGray: BackdropGrayLevel = .deepGray

    // 外观（默认深色暗房界面）
    public var theme: AppTheme = .focusCull
    public var appearance: AppearanceMode = .dark

    public init() {}

    enum CodingKeys: String, CodingKey {
        case includeSubfolders
        case autoSelectBlurryAfterScan
        case confirmBeforeTrash
        case restoreLastFolderOnLaunch
        case lastFolderPath
        case autoAdvanceAfterMark
        case burstMaxGap
        case defaultFinalizeAction
        case moveCompanionFiles
        case moveXMPSidecars
        case useMetal
        case enableSubjectDetection
        case precision
        case subjectFocusWeight
        case directionalWeight
        case topFraction
        case edgeTrim
        case sensitivity
        case maxBlurFraction
        case concurrency
        case hoverScale
        case thumbnailWidth
        case showFullExif
        case defaultShowFocusRect
        case showSharpnessScore
        case showSubjectBadge
        case showDimensionsAndSize
        case backdropGray
        case theme
        case appearance
    }

    public init(from decoder: Decoder) throws {
        let defaults = AppSettings()
        let c = try decoder.container(keyedBy: CodingKeys.self)

        self.includeSubfolders = try c.decodeIfPresent(Bool.self, forKey: .includeSubfolders) ?? defaults.includeSubfolders
        self.autoSelectBlurryAfterScan = try c.decodeIfPresent(Bool.self, forKey: .autoSelectBlurryAfterScan) ?? defaults.autoSelectBlurryAfterScan
        self.confirmBeforeTrash = try c.decodeIfPresent(Bool.self, forKey: .confirmBeforeTrash) ?? defaults.confirmBeforeTrash
        self.restoreLastFolderOnLaunch = try c.decodeIfPresent(Bool.self, forKey: .restoreLastFolderOnLaunch) ?? defaults.restoreLastFolderOnLaunch
        self.lastFolderPath = try c.decodeIfPresent(String.self, forKey: .lastFolderPath) ?? defaults.lastFolderPath

        self.autoAdvanceAfterMark = try c.decodeIfPresent(Bool.self, forKey: .autoAdvanceAfterMark) ?? defaults.autoAdvanceAfterMark
        let rawGap = try c.decodeIfPresent(Double.self, forKey: .burstMaxGap) ?? defaults.burstMaxGap
        self.burstMaxGap = min(max(0.1, rawGap.isFinite ? rawGap : defaults.burstMaxGap), 10.0)
        self.defaultFinalizeAction = (try? c.decodeIfPresent(CullFinalizeAction.self, forKey: .defaultFinalizeAction)) ?? defaults.defaultFinalizeAction
        self.moveCompanionFiles = try c.decodeIfPresent(Bool.self, forKey: .moveCompanionFiles) ?? defaults.moveCompanionFiles
        self.moveXMPSidecars = try c.decodeIfPresent(Bool.self, forKey: .moveXMPSidecars) ?? defaults.moveXMPSidecars

        self.useMetal = try c.decodeIfPresent(Bool.self, forKey: .useMetal) ?? defaults.useMetal
        self.enableSubjectDetection = try c.decodeIfPresent(Bool.self, forKey: .enableSubjectDetection) ?? defaults.enableSubjectDetection
        self.precision = (try? c.decodeIfPresent(AnalysisPrecision.self, forKey: .precision)) ?? defaults.precision
        self.subjectFocusWeight = try c.decodeIfPresent(Double.self, forKey: .subjectFocusWeight) ?? defaults.subjectFocusWeight
        self.directionalWeight = try c.decodeIfPresent(Double.self, forKey: .directionalWeight) ?? defaults.directionalWeight
        self.topFraction = try c.decodeIfPresent(Double.self, forKey: .topFraction) ?? defaults.topFraction
        self.edgeTrim = try c.decodeIfPresent(Double.self, forKey: .edgeTrim) ?? defaults.edgeTrim
        self.sensitivity = (try? c.decodeIfPresent(SensitivityPreset.self, forKey: .sensitivity)) ?? defaults.sensitivity
        self.maxBlurFraction = try c.decodeIfPresent(Double.self, forKey: .maxBlurFraction) ?? defaults.maxBlurFraction
        self.concurrency = try c.decodeIfPresent(Int.self, forKey: .concurrency) ?? defaults.concurrency

        self.hoverScale = try c.decodeIfPresent(Double.self, forKey: .hoverScale) ?? defaults.hoverScale
        self.thumbnailWidth = try c.decodeIfPresent(Double.self, forKey: .thumbnailWidth) ?? defaults.thumbnailWidth
        self.showFullExif = try c.decodeIfPresent(Bool.self, forKey: .showFullExif) ?? defaults.showFullExif
        self.defaultShowFocusRect = try c.decodeIfPresent(Bool.self, forKey: .defaultShowFocusRect) ?? defaults.defaultShowFocusRect
        self.showSharpnessScore = try c.decodeIfPresent(Bool.self, forKey: .showSharpnessScore) ?? defaults.showSharpnessScore
        self.showSubjectBadge = try c.decodeIfPresent(Bool.self, forKey: .showSubjectBadge) ?? defaults.showSubjectBadge
        self.showDimensionsAndSize = try c.decodeIfPresent(Bool.self, forKey: .showDimensionsAndSize) ?? defaults.showDimensionsAndSize
        self.backdropGray = (try? c.decodeIfPresent(BackdropGrayLevel.self, forKey: .backdropGray)) ?? defaults.backdropGray

        self.theme = (try? c.decodeIfPresent(AppTheme.self, forKey: .theme)) ?? defaults.theme
        self.appearance = (try? c.decodeIfPresent(AppearanceMode.self, forKey: .appearance)) ?? defaults.appearance
    }

    public var analyzerOptions: FocusAnalyzerOptions {
        FocusAnalyzerOptions(
            analysisMaxPixel: precision.rawValue,
            blockSize: 32,
            blockStride: 24,
            topFraction: topFraction,
            directionalWeight: directionalWeight,
            edgeTrim: edgeTrim,
            useMetal: useMetal,
            enableSubjectDetection: enableSubjectDetection,
            subjectFocusWeight: subjectFocusWeight
        )
    }

    public var finalizerOptions: CullFinalizerOptions {
        CullFinalizerOptions(
            rejectedFolderName: "_Rejected",
            includeCompanionFiles: moveCompanionFiles,
            includeXMPSidecar: moveXMPSidecars
        )
    }

    public mutating func resetAnalysisDefaults() {
        useMetal = true
        enableSubjectDetection = true
        precision = .standard
        subjectFocusWeight = 0.65
        directionalWeight = 0.45
        topFraction = 0.02
        edgeTrim = 0.0
        sensitivity = .balanced
        maxBlurFraction = 0.45
        concurrency = 6
        burstMaxGap = 0.7
    }

    public mutating func resetAllDefaults() {
        let savedFolder = lastFolderPath
        self = AppSettings()
        self.lastFolderPath = savedFolder
    }
}
