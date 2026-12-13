import CoreGraphics
import Foundation

// MARK: - 归一化合焦框（左上角原点，0...1）

public struct FocusRect: Hashable, Sendable, Codable {
    public let x: Double
    public let y: Double
    public let width: Double
    public let height: Double

    public init(x: Double, y: Double, width: Double, height: Double) {
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }

    public var minX: Double { x }
    public var minY: Double { y }
    public var maxX: Double { x + width }
    public var maxY: Double { y + height }
    public var midX: Double { x + width * 0.5 }
    public var midY: Double { y + height * 0.5 }
    public var area: Double { max(0, width) * max(0, height) }

    /// 限制在 [0, 1] 画幅内（对 NaN/Inf 安全回退为 0）
    public func clamped() -> FocusRect {
        let safeX = x.isFinite ? x : 0.0
        let safeY = y.isFinite ? y : 0.0
        let safeW = width.isFinite ? width : 0.0
        let safeH = height.isFinite ? height : 0.0
        let clampedX = min(max(0.0, safeX), 1.0)
        let clampedY = min(max(0.0, safeY), 1.0)
        let clampedMaxX = min(max(clampedX, safeX + safeW), 1.0)
        let clampedMaxY = min(max(clampedY, safeY + safeH), 1.0)
        return FocusRect(
            x: clampedX,
            y: clampedY,
            width: max(0.0, clampedMaxX - clampedX),
            height: max(0.0, clampedMaxY - clampedY)
        )
    }

    /// 将 Vision 左下角坐标系矩形转换为左上角坐标系
    public static func fromVisionBoundingBox(_ rect: CGRect) -> FocusRect {
        FocusRect(
            x: Double(rect.origin.x),
            y: Double(1.0 - rect.origin.y - rect.size.height),
            width: Double(rect.size.width),
            height: Double(rect.size.height)
        ).clamped()
    }

    /// 判断点是否落在矩形内
    public func contains(x px: Double, y py: Double) -> Bool {
        px >= minX && px <= maxX && py >= minY && py <= maxY
    }

    /// 判断是否与另一个矩形相交
    public func intersects(_ other: FocusRect) -> Bool {
        minX < other.maxX && maxX > other.minX && minY < other.maxY && maxY > other.minY
    }
}

// MARK: - 局部清晰度块采样

public struct FocusBlockSample: Hashable, Sendable, Codable {
    public let rect: FocusRect
    public let energy: Double
    public let directional: Double

    public init(rect: FocusRect, energy: Double, directional: Double) {
        self.rect = rect
        self.energy = energy
        self.directional = directional
    }
}

// MARK: - 计算后端

public enum FocusBackend: String, Sendable, Codable {
    case metal
    case cpu
    case failed

    public var displayName: String {
        switch self {
        case .metal: return "Metal GPU"
        case .cpu: return "CPU"
        case .failed: return "失败"
        }
    }
}

// MARK: - AI 主体分类

public enum PhotoSubject: String, CaseIterable, Hashable, Sendable, Codable, Identifiable {
    case airplane
    case bird
    case animal
    case person
    case car
    case bicycle
    case motorcycle
    case other
    case unknown

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .airplane: return "飞机"
        case .bird: return "鸟类"
        case .animal: return "动物"
        case .person: return "人物"
        case .car: return "汽车"
        case .bicycle: return "自行车"
        case .motorcycle: return "摩托车"
        case .other: return "其他"
        case .unknown: return "未识别"
        }
    }

    public var sfSymbol: String {
        switch self {
        case .airplane: return "airplane"
        case .bird: return "bird"
        case .animal: return "pawprint"
        case .person: return "person"
        case .car: return "car"
        case .bicycle: return "bicycle"
        case .motorcycle: return "motorcycle"
        case .other: return "square.grid.2x2"
        case .unknown: return "questionmark.circle"
        }
    }

    /// 主界面 AI 主体筛选条展示的类别（不含 unknown，unknown 归入“其他”或单独展示）
    public static let filterableCases: [PhotoSubject] = [
        .airplane, .bird, .animal, .person, .car, .bicycle, .motorcycle, .other
    ]
}

// MARK: - 主体预测结果

public struct SubjectPrediction: Hashable, Sendable, Codable {
    public let subject: PhotoSubject
    public let confidence: Double
    public let identifier: String

    public init(subject: PhotoSubject, confidence: Double, identifier: String) {
        self.subject = subject
        self.confidence = confidence
        self.identifier = identifier
    }
}

// MARK: - 照片格式类别

public enum PhotoFormatKind: String, CaseIterable, Hashable, Sendable, Codable {
    case hifHeic
    case jpeg
    case raw
    case otherStandard

    public var displayName: String {
        switch self {
        case .hifHeic: return "HIF·HEIC"
        case .jpeg: return "JPEG"
        case .raw: return "RAW"
        case .otherStandard: return "其他图片"
        }
    }
}

// MARK: - 单张照片分析结果

public struct PhotoAnalysis: Identifiable, Hashable, Sendable {
    public var id: URL { url }

    public let url: URL
    public let fileName: String
    public let fileSize: Int64
    public let captureDate: Date?
    public let pixelWidth: Int
    public let pixelHeight: Int
    public var rawScore: Double
    public var isotropicScore: Double
    public var directionalScore: Double
    public let backend: FocusBackend
    public var focusRect: FocusRect?
    public var subject: SubjectPrediction?
    public let analyzedWidth: Int
    public let analyzedHeight: Int
    public var focusBlocks: [FocusBlockSample]
    public let errorMessage: String?

    /// 辅助缓存：全局原始分与主体候选框，支持调整主体权重/方向权重时无需重新解码
    public var globalRawScore: Double
    public var subjectRect: FocusRect?

    /// 轻量分类器输出的合焦概率（0.0...1.0）；未运行分类器或分析失败时为 nil
    public var focusProbability: Double?

    /// 连拍组内最佳帧推荐排序分（越大越清晰合焦；分析失败时为 -1）
    public var rankingScore: Double

    /// 主体框局部清晰度与背景清晰度缓存（无主体框时为 nil）
    public var subjectSharpness: Double?
    public var backgroundSharpness: Double?

    /// 多尺度锐度、全角度各向同性与显著性前景掩膜辅助统计（供轻量分类器与缓存重算复用）
    public var auxiliaryMetrics: FocusAuxiliaryMetrics?

    public init(
        url: URL,
        fileName: String,
        fileSize: Int64,
        captureDate: Date?,
        pixelWidth: Int,
        pixelHeight: Int,
        rawScore: Double,
        isotropicScore: Double,
        directionalScore: Double,
        backend: FocusBackend,
        focusRect: FocusRect?,
        subject: SubjectPrediction?,
        analyzedWidth: Int,
        analyzedHeight: Int,
        focusBlocks: [FocusBlockSample],
        errorMessage: String?,
        globalRawScore: Double? = nil,
        subjectRect: FocusRect? = nil,
        focusProbability: Double? = nil,
        rankingScore: Double? = nil,
        subjectSharpness: Double? = nil,
        backgroundSharpness: Double? = nil,
        auxiliaryMetrics: FocusAuxiliaryMetrics? = nil
    ) {
        self.url = url
        self.fileName = fileName
        self.fileSize = fileSize
        self.captureDate = captureDate
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
        self.rawScore = rawScore
        self.isotropicScore = isotropicScore
        self.directionalScore = directionalScore
        self.backend = backend
        self.focusRect = focusRect
        self.subject = subject
        self.analyzedWidth = analyzedWidth
        self.analyzedHeight = analyzedHeight
        self.focusBlocks = focusBlocks
        self.errorMessage = errorMessage
        self.globalRawScore = globalRawScore ?? rawScore
        self.subjectRect = subjectRect
        self.focusProbability = focusProbability
        let failed = (backend == .failed || errorMessage != nil)
        self.rankingScore = rankingScore ?? (failed ? -1.0 : rawScore)
        self.subjectSharpness = subjectSharpness
        self.backgroundSharpness = backgroundSharpness
        self.auxiliaryMetrics = auxiliaryMetrics
    }

    public var isFailed: Bool {
        backend == .failed || errorMessage != nil
    }

    public var formatKind: PhotoFormatKind {
        PhotoScanner.formatKind(for: url)
    }
}

// MARK: - 分析器选项

public struct FocusAnalyzerOptions: Hashable, Sendable, Codable {
    public var analysisMaxPixel: Int
    public var blockSize: Int
    public var blockStride: Int
    public var topFraction: Double
    public var directionalWeight: Double
    public var edgeTrim: Double
    public var useMetal: Bool
    public var enableSubjectDetection: Bool
    public var subjectFocusWeight: Double
    public var useClassifier: Bool
    public var legacyBaselineMode: Bool

    /// v1.6 原始未调参基线配置（供 focuscull-bench 精确复现基线成绩）
    public static let v16Baseline = FocusAnalyzerOptions(
        analysisMaxPixel: 1100,
        blockSize: 32,
        blockStride: 24,
        topFraction: 0.02,
        directionalWeight: 0.45,
        edgeTrim: 0,
        useMetal: true,
        enableSubjectDetection: true,
        subjectFocusWeight: 0.65,
        useClassifier: false,
        legacyBaselineMode: true
    )

    public init(
        analysisMaxPixel: Int = 1100,
        blockSize: Int = 32,
        blockStride: Int = 24,
        topFraction: Double = 0.02,
        directionalWeight: Double = 0.80,
        edgeTrim: Double = 0.05,
        useMetal: Bool = true,
        enableSubjectDetection: Bool = true,
        subjectFocusWeight: Double = 0.80,
        useClassifier: Bool = true,
        legacyBaselineMode: Bool = false
    ) {
        self.analysisMaxPixel = max(320, analysisMaxPixel)
        self.blockSize = max(8, blockSize)
        self.blockStride = max(4, blockStride)
        self.topFraction = min(max(0.005, topFraction), 0.25)
        self.directionalWeight = min(max(0.0, directionalWeight), 1.0)
        self.edgeTrim = min(max(0.0, edgeTrim), 0.25)
        self.useMetal = useMetal
        self.enableSubjectDetection = enableSubjectDetection
        self.subjectFocusWeight = min(max(0.0, subjectFocusWeight), 1.0)
        self.useClassifier = useClassifier
        self.legacyBaselineMode = legacyBaselineMode
    }
}
