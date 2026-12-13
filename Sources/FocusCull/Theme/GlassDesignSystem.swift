import FocusCullCore
import SwiftUI

// MARK: - 语义状态与色标调色盘（克制光学语义，不随强调色变化）

public enum FocusSemanticColors {
    /// AI 清晰合焦：克制翠绿
    public static let sharp = Color(red: 0.20, green: 0.76, blue: 0.48)
    /// AI 存疑 / 疑似失焦：温润琥珀
    public static let soft = Color(red: 0.93, green: 0.63, blue: 0.20)
    public static let blurry = soft
    /// 无法解码分析：柔和绯红
    public static let failed = Color(red: 0.88, green: 0.33, blue: 0.35)

    /// 选片旗标：留用（亮白/翠绿）与剔除（暗珊瑚红）
    public static let pick = Color(red: 0.24, green: 0.80, blue: 0.54)
    public static let reject = Color(red: 0.92, green: 0.36, blue: 0.36)
    /// 最佳帧金标与星级色
    public static let starGold = Color(red: 0.96, green: 0.76, blue: 0.24)

    /// 专业选片五色标（参考 Photo Mechanic / Lightroom 标准色标）
    public static let labelRed = Color(red: 0.92, green: 0.32, blue: 0.32)
    public static let labelYellow = Color(red: 0.94, green: 0.76, blue: 0.22)
    public static let labelGreen = Color(red: 0.26, green: 0.78, blue: 0.44)
    public static let labelBlue = Color(red: 0.28, green: 0.58, blue: 0.96)
    public static let labelPurple = Color(red: 0.68, green: 0.42, blue: 0.92)
}

public extension ColorLabel {
    /// 色标对应的展示颜色（无色标返回 nil）
    var displayColor: Color? {
        switch self {
        case .none: return nil
        case .red: return FocusSemanticColors.labelRed
        case .yellow: return FocusSemanticColors.labelYellow
        case .green: return FocusSemanticColors.labelGreen
        case .blue: return FocusSemanticColors.labelBlue
        case .purple: return FocusSemanticColors.labelPurple
        }
    }
}

public extension PickFlag {
    var smallIconKind: FlagSmallIcon.Kind {
        switch self {
        case .none: return .none
        case .pick: return .pick
        case .reject: return .reject
        }
    }
}

// MARK: - 中性画布背景（零色偏、零星云光晕，避免干扰摄影师色彩与曝光判断）

public enum NeutralBackdropPreset: String, CaseIterable, Identifiable, Codable, Sendable {
    case pitchDark = "pitchDark"     // 纯暗黑 (8%)
    case darkroom = "darkroom"       // 暗房深灰 (12.5%，默认)
    case neutral18 = "neutral18"     // 标准中性灰 (18%)
    case midGray = "midGray"         // 中灰 (26%)

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .pitchDark: return "纯黑 (8%)"
        case .darkroom: return "暗房深灰 (12%)"
        case .neutral18: return "18% 中性灰"
        case .midGray: return "中灰 (26%)"
        }
    }

    public func color(for scheme: ColorScheme) -> Color {
        if scheme == .light {
            switch self {
            case .pitchDark: return Color(white: 0.82)
            case .darkroom: return Color(white: 0.88)
            case .neutral18: return Color(white: 0.92)
            case .midGray: return Color(white: 0.95)
            }
        }
        switch self {
        case .pitchDark: return Color(white: 0.075)
        case .darkroom: return Color(white: 0.125)
        case .neutral18: return Color(white: 0.18)
        case .midGray: return Color(white: 0.26)
        }
    }
}

/// 纯净无色偏画布背景（绝对不含任何彩色渐变或光晕）
public struct NeutralCanvasBackground: View {
    private let customWhiteLevel: Double?
    private let preset: NeutralBackdropPreset

    @Environment(\.colorScheme) private var colorScheme

    public init(preset: NeutralBackdropPreset = .darkroom) {
        self.preset = preset
        self.customWhiteLevel = nil
    }

    public init(whiteLevel: Double) {
        self.preset = .darkroom
        self.customWhiteLevel = min(max(whiteLevel, 0.04), 0.96)
    }

    public var body: some View {
        Group {
            if let customWhiteLevel {
                let effective = colorScheme == .light
                    ? max(0.75, 1.0 - customWhiteLevel * 0.5)
                    : customWhiteLevel
                Color(white: effective)
            } else {
                preset.color(for: colorScheme)
            }
        }
        .ignoresSafeArea()
    }
}

/// 兼容过渡别名（供尚未移除的旧视图编译过渡，同样输出纯中性背景，无任何光晕）
public struct AmbientThemeBackground: View {
    public init(theme: AppTheme) {}

    public var body: some View {
        NeutralCanvasBackground(preset: .darkroom)
    }
}

// MARK: - Liquid Glass 容器与浮层原语（仅用于浮在照片/内容之上的工具条、状态栏、HUD 与弹出面板）

/// 将同一工具栏/浮动条内的多个玻璃元素包裹在 macOS 26+ GlassEffectContainer 中
public struct GlassBarContainer<Content: View>: View {
    private let spacing: CGFloat?
    private let content: Content

    public init(spacing: CGFloat? = 10, @ViewBuilder content: () -> Content) {
        self.spacing = spacing
        self.content = content()
    }

    public var body: some View {
        #if compiler(>=6.2)
        if #available(macOS 26.0, *) {
            GlassEffectContainer(spacing: spacing) {
                content
            }
        } else {
            content
        }
        #else
        content
        #endif
    }
}

/// 浮动玻璃面板修饰器（macOS 26+ 使用原生 .glassEffect，旧版回退 .ultraThinMaterial + 极细描边）
public struct GlassPanelModifier: ViewModifier {
    let cornerRadius: CGFloat
    let tint: Color?
    let interactive: Bool

    @Environment(\.colorScheme) private var colorScheme

    public init(cornerRadius: CGFloat = 14, tint: Color? = nil, interactive: Bool = false) {
        self.cornerRadius = cornerRadius
        self.tint = tint
        self.interactive = interactive
    }

    public func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        #if compiler(>=6.2)
        if #available(macOS 26.0, *) {
            let baseGlass: Glass = tint.map { .regular.tint($0.opacity(0.12)) } ?? .regular
            let glassStyle = interactive ? baseGlass.interactive() : baseGlass
            content
                .glassEffect(glassStyle, in: shape)
        } else {
            fallbackSurface(content: content, shape: shape)
        }
        #else
        fallbackSurface(content: content, shape: shape)
        #endif
    }

    @ViewBuilder
    private func fallbackSurface(content: Content, shape: RoundedRectangle) -> some View {
        content
            .background {
                ZStack {
                    shape.fill(.ultraThinMaterial)
                    if let tint {
                        shape.fill(tint.opacity(colorScheme == .dark ? 0.08 : 0.05))
                    }
                }
            }
            .overlay(
                shape.strokeBorder(
                    Color.white.opacity(colorScheme == .dark ? 0.14 : 0.45),
                    lineWidth: 0.65
                )
            )
            .shadow(
                color: Color.black.opacity(colorScheme == .dark ? 0.28 : 0.08),
                radius: 10,
                x: 0,
                y: 4
            )
    }
}

/// 浮动玻璃胶囊工具条修饰器（适用于底部状态栏、打标 HUD、Toast 胶囊）
public struct GlassCapsuleModifier: ViewModifier {
    let tint: Color?
    let interactive: Bool

    @Environment(\.colorScheme) private var colorScheme

    public init(tint: Color? = nil, interactive: Bool = false) {
        self.tint = tint
        self.interactive = interactive
    }

    public func body(content: Content) -> some View {
        let shape = Capsule(style: .continuous)
        #if compiler(>=6.2)
        if #available(macOS 26.0, *) {
            let baseGlass: Glass = tint.map { .regular.tint($0.opacity(0.14)) } ?? .regular
            let glassStyle = interactive ? baseGlass.interactive() : baseGlass
            content
                .glassEffect(glassStyle, in: shape)
        } else {
            fallbackCapsule(content: content, shape: shape)
        }
        #else
        fallbackCapsule(content: content, shape: shape)
        #endif
    }

    @ViewBuilder
    private func fallbackCapsule(content: Content, shape: Capsule) -> some View {
        content
            .background {
                ZStack {
                    shape.fill(.ultraThinMaterial)
                    if let tint {
                        shape.fill(tint.opacity(colorScheme == .dark ? 0.10 : 0.06))
                    }
                }
            }
            .overlay(
                shape.strokeBorder(
                    Color.white.opacity(colorScheme == .dark ? 0.16 : 0.50),
                    lineWidth: 0.65
                )
            )
            .shadow(
                color: Color.black.opacity(colorScheme == .dark ? 0.24 : 0.06),
                radius: 8,
                x: 0,
                y: 3
            )
    }
}

public extension View {
    /// 浮动玻璃面板（工具面板、弹出收尾面板、浮层卡片）
    func glassPanel(cornerRadius: CGFloat = 14, tint: Color? = nil, interactive: Bool = false) -> some View {
        modifier(GlassPanelModifier(cornerRadius: cornerRadius, tint: tint, interactive: interactive))
    }

    /// 浮动玻璃胶囊（状态条、HUD、Toast）
    func glassToolbarCapsule(tint: Color? = nil, interactive: Bool = false) -> some View {
        modifier(GlassCapsuleModifier(tint: tint, interactive: interactive))
    }

    /// 原生 Liquid Glass 按钮样式（macOS 26+ 使用 .glass / .glassProminent，旧系统回退 .bordered / .borderedProminent）
    @ViewBuilder
    func adaptiveGlassButtonStyle(prominent: Bool = false) -> some View {
        #if compiler(>=6.2)
        if #available(macOS 26.0, *) {
            if prominent {
                self.buttonStyle(.glassProminent)
            } else {
                self.buttonStyle(.glass)
            }
        } else {
            if prominent {
                self.buttonStyle(.borderedProminent)
            } else {
                self.buttonStyle(.bordered)
            }
        }
        #else
        if prominent {
            self.buttonStyle(.borderedProminent)
        } else {
            self.buttonStyle(.bordered)
        }
        #endif
    }

    // 兼容现有及同伴调用的方法名
    func liquidGlassSurface(cornerRadius: CGFloat = 14, tint: Color? = nil, interactive: Bool = false) -> some View {
        glassPanel(cornerRadius: cornerRadius, tint: tint, interactive: interactive)
    }

    func geminiGlassPill(tint: Color? = nil, interactive: Bool = false) -> some View {
        glassToolbarCapsule(tint: tint, interactive: interactive)
    }

    func geminiFloatingDock(cornerRadius: CGFloat = 18, tint: Color? = nil) -> some View {
        glassPanel(cornerRadius: cornerRadius, tint: tint, interactive: false)
    }
}

// MARK: - 极细分隔线

public struct HairlineDivider: View {
    let axis: Axis
    let opacity: Double

    @Environment(\.colorScheme) private var colorScheme

    public init(axis: Axis = .horizontal, opacity: Double = 1.0) {
        self.axis = axis
        self.opacity = opacity
    }

    public var body: some View {
        let baseOpacity = colorScheme == .dark ? 0.12 : 0.10
        Rectangle()
            .fill(Color.primary.opacity(baseOpacity * opacity))
            .frame(
                width: axis == .vertical ? 1 : nil,
                height: axis == .horizontal ? 1 : nil
            )
    }
}

public typealias GeminiHairlineDivider = HairlineDivider

// MARK: - 克制选片状态微图标原语（专用于网格缩略图、胶片条与检查器，拒绝大徽章）

/// 留用旗 / 剔除叉 小图标（用于网格角标、胶片条、列表状态）
public struct FlagSmallIcon: View {
    public enum Kind {
        case none
        case pick
        case reject
    }

    let kind: Kind
    let size: CGFloat

    public init(kind: Kind, size: CGFloat = 10.5) {
        self.kind = kind
        self.size = size
    }

    public var body: some View {
        switch kind {
        case .none:
            EmptyView()
        case .pick:
            Image(systemName: "flag.fill")
                .font(.system(size: size, weight: .bold))
                .foregroundStyle(.white)
                .padding(3.5)
                .background(FocusSemanticColors.pick.opacity(0.90), in: Circle())
                .shadow(color: .black.opacity(0.35), radius: 1.5, y: 0.5)
                .accessibilityLabel("留用")
        case .reject:
            Image(systemName: "xmark")
                .font(.system(size: max(8.5, size - 1), weight: .heavy))
                .foregroundStyle(.white)
                .padding(3.5)
                .background(FocusSemanticColors.reject.opacity(0.90), in: Circle())
                .shadow(color: .black.opacity(0.35), radius: 1.5, y: 0.5)
                .accessibilityLabel("剔除")
        }
    }
}

/// 紧凑星级小图标组（1–5 星，0 星不显示）
public struct CompactStarsIndicator: View {
    let rating: Int
    let size: CGFloat

    public init(rating: Int, size: CGFloat = 8.5) {
        self.rating = min(max(rating, 0), 5)
        self.size = size
    }

    public var body: some View {
        if rating > 0 {
            HStack(spacing: 1.5) {
                ForEach(0..<rating, id: \.self) { _ in
                    Image(systemName: "star.fill")
                        .font(.system(size: size, weight: .semibold))
                        .foregroundStyle(FocusSemanticColors.starGold)
                }
            }
            .shadow(color: .black.opacity(0.55), radius: 1, y: 0.5)
            .accessibilityLabel("\(rating) 星")
        }
    }
}

/// 可交互星级选择器（用于左侧筛选栏与右侧检查器）
public struct StarRatingSelector: View {
    @Binding var rating: Int
    let starSize: CGFloat
    let allowZeroReset: Bool

    public init(rating: Binding<Int>, starSize: CGFloat = 12, allowZeroReset: Bool = true) {
        self._rating = rating
        self.starSize = starSize
        self.allowZeroReset = allowZeroReset
    }

    public var body: some View {
        HStack(spacing: 4) {
            ForEach(1...5, id: \.self) { index in
                Button {
                    if allowZeroReset && rating == index {
                        rating = 0
                    } else {
                        rating = index
                    }
                } label: {
                    Image(systemName: index <= rating ? "star.fill" : "star")
                        .font(.system(size: starSize, weight: .semibold))
                        .foregroundStyle(index <= rating ? FocusSemanticColors.starGold : Color.secondary.opacity(0.55))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(rating == index && allowZeroReset ? "清除星级 (0)" : "\(index) 星 (\(index))")
            }
        }
    }
}

/// 色标小圆点（无色标时不显示）
public struct ColorLabelSmallDot: View {
    let color: Color?
    let diameter: CGFloat

    public init(color: Color?, diameter: CGFloat = 7.5) {
        self.color = color
        self.diameter = diameter
    }

    public var body: some View {
        if let color {
            Circle()
                .fill(color)
                .frame(width: diameter, height: diameter)
                .overlay(
                    Circle()
                        .strokeBorder(Color.white.opacity(0.75), lineWidth: 0.8)
                )
                .shadow(color: .black.opacity(0.4), radius: 1, y: 0.5)
        }
    }
}

/// 合焦状态小圆点（清晰绿 / 存疑琥珀 / 无法分析红）
public struct FocusStateSmallDot: View {
    public enum State {
        case sharp
        case soft
        case failed
    }

    let state: State
    let diameter: CGFloat

    public init(state: State, diameter: CGFloat = 6.5) {
        self.state = state
        self.diameter = diameter
    }

    public init(isFailed: Bool, isSharp: Bool, diameter: CGFloat = 6.5) {
        if isFailed {
            self.state = .failed
        } else {
            self.state = isSharp ? .sharp : .soft
        }
        self.diameter = diameter
    }

    private var dotColor: Color {
        switch state {
        case .sharp: return FocusSemanticColors.sharp
        case .soft: return FocusSemanticColors.soft
        case .failed: return FocusSemanticColors.failed
        }
    }

    public var body: some View {
        Circle()
            .fill(dotColor)
            .frame(width: diameter, height: diameter)
            .overlay(
                Circle()
                    .strokeBorder(Color.black.opacity(0.55), lineWidth: 0.8)
            )
    }
}

/// 连拍组层叠角标（例如 "×8"，点击可展开/收起连拍组）
public struct BurstStackBadge: View {
    let count: Int
    let isExpanded: Bool

    public init(count: Int, isExpanded: Bool = false) {
        self.count = count
        self.isExpanded = isExpanded
    }

    public var body: some View {
        HStack(spacing: 3) {
            Image(systemName: isExpanded ? "square.stack.3d.down.right.fill" : "square.stack.fill")
                .font(.system(size: 9.5, weight: .semibold))
            Text("×\(count)")
                .font(.system(size: 10.5, weight: .bold).monospacedDigit())
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 6)
        .padding(.vertical, 2.5)
        .background(Color.black.opacity(0.68), in: Capsule())
        .overlay(
            Capsule()
                .strokeBorder(Color.white.opacity(0.24), lineWidth: 0.6)
        )
        .accessibilityLabel("连拍组共 \(count) 张")
    }
}

/// 组内推荐最佳帧微标（克制小皇冠/星标）
public struct BestInBurstMicroIcon: View {
    public init() {}

    public var body: some View {
        Image(systemName: "crown.fill")
            .font(.system(size: 9, weight: .bold))
            .foregroundStyle(FocusSemanticColors.starGold)
            .padding(3.5)
            .background(Color.black.opacity(0.62), in: Circle())
            .help("组内 AI 推荐最佳合焦帧")
            .accessibilityLabel("组内最佳帧")
    }
}

// MARK: - 简洁光学标志与辅助微标签

public struct FocusCullLogoView: View {
    let theme: AppTheme
    let size: CGFloat

    public init(theme: AppTheme, size: CGFloat = 28) {
        self.theme = theme
        self.size = size
    }

    public var body: some View {
        let shape = RoundedRectangle(cornerRadius: size * 0.25, style: .continuous)
        ZStack {
            shape
                .fill(Color(white: 0.18))
                .frame(width: size, height: size)
                .overlay(
                    shape.strokeBorder(theme.accentColor.opacity(0.65), lineWidth: max(0.8, size * 0.035))
                )

            Image(systemName: "camera.aperture")
                .font(.system(size: size * 0.52, weight: .medium))
                .foregroundStyle(theme.accentColor)
        }
        .frame(width: size, height: size)
    }
}

/// 极简技术标签（供设置页/扫描状态标识 Metal 或 Vision，去掉浮夸星辉）
public struct GeminiSparkleBadge: View {
    let title: String
    let systemImage: String
    let tint: Color?
    let compact: Bool

    public init(
        _ title: String,
        systemImage: String = "cpu",
        tint: Color? = nil,
        compact: Bool = false
    ) {
        self.title = title
        self.systemImage = systemImage
        self.tint = tint
        self.compact = compact
    }

    public var body: some View {
        let effectiveTint = tint ?? Color.accentColor
        HStack(spacing: compact ? 3 : 4) {
            Image(systemName: systemImage)
                .font(.system(size: compact ? 9 : 10, weight: .semibold))
                .foregroundStyle(effectiveTint)
            Text(title)
                .font(.system(size: compact ? 10 : 11, weight: .medium))
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .padding(.horizontal, compact ? 6 : 8)
        .padding(.vertical, compact ? 2 : 3)
        .background(Color.primary.opacity(0.06), in: Capsule())
    }
}
