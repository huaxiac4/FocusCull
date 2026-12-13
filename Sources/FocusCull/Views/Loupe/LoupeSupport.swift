import AppKit
import FocusCullCore
import ImageIO
import SwiftUI

// MARK: - 检片与比较视图内部通知名约定（与 FocusCullApp 全局快捷键对齐）

/// 跨视图无竞态指令总线（如从网格/检查器直达检片并自动 100% 对焦，无需固定延时）
@MainActor
public enum LoupeCommandBus {
    public static var pendingZoomToFocusURL: URL? = nil
}

enum LoupeNotifications {
    static let zoomToFocusPoint = Notification.Name("focusCull.zoomToFocusPoint")
    static let toggleFocusOverlay = Notification.Name("focusCull.toggleFocusOverlay")
    static let toggleHeatmap = Notification.Name("focusCull.toggleHeatmap")
    static let toggleCompareSync = Notification.Name("focusCull.toggleCompareSync")
    static let didMarkPhoto = Notification.Name("focusCull.didMarkPhoto")
}

// MARK: - 中性暗房画布与语义色（严禁彩色星云光晕，避免干扰色彩判断）

enum LoupePalette {
    /// 纯中性无色偏画布底色（R == G == B）
    static func neutralCanvas(for scheme: ColorScheme, grayLevel: Double? = nil) -> Color {
        if let grayLevel {
            let clamped = min(max(grayLevel, 0.04), 0.95)
            return Color(white: clamped)
        }
        return scheme == .dark ? Color(white: 0.09) : Color(white: 0.90)
    }

    static let sharp = Color(red: 0.20, green: 0.78, blue: 0.49)
    static let soft = Color(red: 0.94, green: 0.64, blue: 0.20)
    static let failed = Color(red: 0.90, green: 0.34, blue: 0.36)
    static let pick = Color(red: 0.22, green: 0.80, blue: 0.50)
    static let reject = Color(red: 0.92, green: 0.36, blue: 0.36)
    static let bestCrown = Color(red: 0.98, green: 0.78, blue: 0.24)
}

// MARK: - Liquid Glass 浮层原语（仅用于浮在照片上的控件，macOS 26+ 原生适配）

struct LoupeGlassGroup<Content: View>: View {
    let spacing: CGFloat
    @ViewBuilder let content: () -> Content

    init(spacing: CGFloat = 8, @ViewBuilder content: @escaping () -> Content) {
        self.spacing = spacing
        self.content = content
    }

    var body: some View {
        #if compiler(>=6.2)
        if #available(macOS 26.0, *) {
            GlassEffectContainer(spacing: spacing) {
                content()
            }
        } else {
            content()
        }
        #else
        content()
        #endif
    }
}

private struct LoupeGlassCapsuleModifier: ViewModifier {
    let tint: Color?
    let interactive: Bool
    @Environment(\.colorScheme) private var colorScheme

    func body(content: Content) -> some View {
        let shape = Capsule(style: .continuous)
        #if compiler(>=6.2)
        if #available(macOS 26.0, *) {
            let base: Glass = tint.map { .regular.tint($0.opacity(0.16)) } ?? .regular
            let glass = interactive ? base.interactive() : base
            content
                .glassEffect(glass, in: shape)
        } else {
            fallback(content: content, shape: shape)
        }
        #else
        fallback(content: content, shape: shape)
        #endif
    }

    @ViewBuilder
    private func fallback(content: Content, shape: Capsule) -> some View {
        content
            .background {
                ZStack {
                    shape.fill(.ultraThinMaterial)
                    if let tint {
                        shape.fill(tint.opacity(colorScheme == .dark ? 0.14 : 0.09))
                    }
                }
            }
            .overlay {
                shape.strokeBorder(
                    Color.white.opacity(colorScheme == .dark ? 0.16 : 0.55),
                    lineWidth: 0.65
                )
            }
            .shadow(color: Color.black.opacity(0.24), radius: 10, x: 0, y: 4)
    }
}

private struct LoupeGlassRoundedModifier: ViewModifier {
    let cornerRadius: CGFloat
    let tint: Color?
    let interactive: Bool
    @Environment(\.colorScheme) private var colorScheme

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        #if compiler(>=6.2)
        if #available(macOS 26.0, *) {
            let base: Glass = tint.map { .regular.tint($0.opacity(0.16)) } ?? .regular
            let glass = interactive ? base.interactive() : base
            content
                .glassEffect(glass, in: shape)
        } else {
            fallback(content: content, shape: shape)
        }
        #else
        fallback(content: content, shape: shape)
        #endif
    }

    @ViewBuilder
    private func fallback(content: Content, shape: RoundedRectangle) -> some View {
        content
            .background {
                ZStack {
                    shape.fill(.ultraThinMaterial)
                    if let tint {
                        shape.fill(tint.opacity(colorScheme == .dark ? 0.14 : 0.09))
                    }
                }
            }
            .overlay {
                shape.strokeBorder(
                    Color.white.opacity(colorScheme == .dark ? 0.16 : 0.55),
                    lineWidth: 0.65
                )
            }
            .shadow(color: Color.black.opacity(0.28), radius: 14, x: 0, y: 6)
    }
}

extension View {
    func loupeGlassCapsule(tint: Color? = nil, interactive: Bool = false) -> some View {
        modifier(LoupeGlassCapsuleModifier(tint: tint, interactive: interactive))
    }

    func loupeGlassPanel(cornerRadius: CGFloat = 14, tint: Color? = nil, interactive: Bool = false) -> some View {
        modifier(LoupeGlassRoundedModifier(cornerRadius: cornerRadius, tint: tint, interactive: interactive))
    }
}

// MARK: - 缩放档位与按原图像素精确换算几何工具

enum LoupeZoomPreset: String, CaseIterable, Identifiable {
    case fit
    case oneHundred
    case twoHundred

    var id: String { rawValue }

    var title: String {
        switch self {
        case .fit: return "适配"
        case .oneHundred: return "100%"
        case .twoHundred: return "200%"
        }
    }
}

enum LoupeViewportMath {
    /// 获取照片原始像素尺寸（严格优先读取原图像素，避免按降采样预览图错误计算 100%）
    static func originalPixelSize(for analysis: PhotoAnalysis, loadedImage: NSImage?) -> CGSize {
        if analysis.pixelWidth > 0, analysis.pixelHeight > 0 {
            return CGSize(width: analysis.pixelWidth, height: analysis.pixelHeight)
        }
        if let img = loadedImage, img.size.width > 0, img.size.height > 0 {
            return img.size
        }
        return CGSize(width: 2000, height: 1333)
    }

    /// 计算在给定视口内居中完整适配（Fit）时的逻辑显示尺寸
    static func fittedSize(imageSize: CGSize, in bounds: CGSize) -> CGSize {
        guard imageSize.width > 0, imageSize.height > 0, bounds.width > 0, bounds.height > 0 else {
            return CGSize(width: max(1, bounds.width), height: max(1, bounds.height))
        }
        let ratio = min(bounds.width / imageSize.width, bounds.height / imageSize.height)
        return CGSize(width: imageSize.width * ratio, height: imageSize.height * ratio)
    }

    /// 将缩放档位换算为相对于 fittedSize 的缩放倍数（100% = 1 原图像素对应 1 物理屏幕像素，Retina 下除以 backingScaleFactor）
    static func scale(
        for preset: LoupeZoomPreset,
        originalPixels: CGSize,
        fitted: CGSize,
        displayScale: CGFloat
    ) -> CGFloat {
        let fitW = max(1.0, fitted.width)
        let origW = max(1.0, originalPixels.width)
        let backing = max(1.0, displayScale)
        let logicalWidthAt100 = origW / backing
        switch preset {
        case .fit:
            return 1.0
        case .oneHundred:
            return max(0.10, logicalWidthAt100 / fitW)
        case .twoHundred:
            return max(0.20, (logicalWidthAt100 * 2.0) / fitW)
        }
    }

    /// Z 键 / 双击切换到 100% 时的目标倍率（按真实物理像素 1:1；若原图物理像素不大于当前视口，回退至 200% 便于局部检视）
    static func interactiveZoomInScale(
        originalPixels: CGSize,
        fitted: CGSize,
        displayScale: CGFloat
    ) -> CGFloat {
        let exact100 = scale(for: .oneHundred, originalPixels: originalPixels, fitted: fitted, displayScale: displayScale)
        if exact100 > 1.03 {
            return exact100
        }
        let exact200 = scale(for: .twoHundred, originalPixels: originalPixels, fitted: fitted, displayScale: displayScale)
        return max(exact200, 1.5)
    }

    static func minScale(originalPixels: CGSize, fitted: CGSize, displayScale: CGFloat) -> CGFloat {
        min(1.0, scale(for: .oneHundred, originalPixels: originalPixels, fitted: fitted, displayScale: displayScale))
    }

    static func maxScale(originalPixels: CGSize, fitted: CGSize, displayScale: CGFloat) -> CGFloat {
        max(12.0, scale(for: .twoHundred, originalPixels: originalPixels, fitted: fitted, displayScale: displayScale) * 2.0)
    }

    static func clampScale(
        _ value: CGFloat,
        originalPixels: CGSize,
        fitted: CGSize,
        displayScale: CGFloat
    ) -> CGFloat {
        let lo = minScale(originalPixels: originalPixels, fitted: fitted, displayScale: displayScale)
        let hi = maxScale(originalPixels: originalPixels, fitted: fitted, displayScale: displayScale)
        return min(max(value, lo), hi)
    }

    /// 当前相对于原图像素的真实物理像素百分比（100 = 1 原图像素对应 1 物理屏幕像素）
    static func pixelPercentage(
        scale: CGFloat,
        originalPixels: CGSize,
        fitted: CGSize,
        displayScale: CGFloat
    ) -> Int {
        guard originalPixels.width > 0, fitted.width > 0 else { return 100 }
        let backing = max(1.0, displayScale)
        let pct = ((fitted.width * scale * backing) / originalPixels.width) * 100.0
        return max(1, Int(pct.rounded()))
    }

    /// 判断当前倍率匹配哪一档预设
    static func activePreset(
        scale: CGFloat,
        originalPixels: CGSize,
        fitted: CGSize,
        displayScale: CGFloat
    ) -> LoupeZoomPreset? {
        let s100 = Self.scale(for: .oneHundred, originalPixels: originalPixels, fitted: fitted, displayScale: displayScale)
        let s200 = Self.scale(for: .twoHundred, originalPixels: originalPixels, fitted: fitted, displayScale: displayScale)
        if abs(scale - 1.0) <= 0.025 && abs(s100 - 1.0) > 0.03 {
            return .fit
        }
        if abs(scale - s100) / max(0.1, s100) <= 0.025 {
            return abs(s100 - 1.0) <= 0.02 ? .fit : .oneHundred
        }
        if abs(scale - s200) / max(0.1, s200) <= 0.025 {
            return .twoHundred
        }
        if abs(scale - 1.0) <= 0.025 {
            return .fit
        }
        return nil
    }

    /// 严格限制平移边界，确保照片边缘不脱离视口产生多余黑边
    static func clampedOffset(_ offset: CGSize, scale: CGFloat, fitted: CGSize, viewport: CGSize) -> CGSize {
        let scaledW = fitted.width * scale
        let scaledH = fitted.height * scale
        let maxX = max(0, (scaledW - viewport.width) * 0.5)
        let maxY = max(0, (scaledH - viewport.height) * 0.5)
        return CGSize(
            width: min(max(offset.width, -maxX), maxX),
            height: min(max(offset.height, -maxY), maxY)
        )
    }

    /// 图像在当前视口坐标系中的实际绘制矩形
    static func imageFrame(scale: CGFloat, offset: CGSize, fitted: CGSize, viewport: CGSize) -> CGRect {
        let drawW = fitted.width * scale
        let drawH = fitted.height * scale
        let originX = (viewport.width - drawW) * 0.5 + offset.width
        let originY = (viewport.height - drawH) * 0.5 + offset.height
        return CGRect(x: originX, y: originY, width: drawW, height: drawH)
    }

    /// 将视口坐标点反算为图像归一化坐标 [0, 1]²
    static func normalizedPoint(
        at viewportPoint: CGPoint,
        scale: CGFloat,
        offset: CGSize,
        fitted: CGSize,
        viewport: CGSize
    ) -> CGPoint {
        let frame = imageFrame(scale: scale, offset: offset, fitted: fitted, viewport: viewport)
        guard frame.width > 0, frame.height > 0 else { return CGPoint(x: 0.5, y: 0.5) }
        let ux = min(max((viewportPoint.x - frame.minX) / frame.width, 0.0), 1.0)
        let uy = min(max((viewportPoint.y - frame.minY) / frame.height, 0.0), 1.0)
        return CGPoint(x: ux, y: uy)
    }

    /// 计算将指定图像归一化点置于视口中心所需的平移偏移（含边界限制）
    static func offsetCentering(
        normalizedPoint: CGPoint,
        scale: CGFloat,
        fitted: CGSize,
        viewport: CGSize
    ) -> CGSize {
        let raw = CGSize(
            width: -(normalizedPoint.x - 0.5) * fitted.width * scale,
            height: -(normalizedPoint.y - 0.5) * fitted.height * scale
        )
        return clampedOffset(raw, scale: scale, fitted: fitted, viewport: viewport)
    }

    /// 计算使指定图像归一化点保持钉在给定视口坐标点（如滚轮缩放时的光标处）所需的偏移
    static func offsetAnchoring(
        normalizedPoint: CGPoint,
        at viewportPoint: CGPoint,
        scale: CGFloat,
        fitted: CGSize,
        viewport: CGSize
    ) -> CGSize {
        let cx = viewport.width * 0.5
        let cy = viewport.height * 0.5
        let raw = CGSize(
            width: (viewportPoint.x - cx) - (normalizedPoint.x - 0.5) * fitted.width * scale,
            height: (viewportPoint.y - cy) - (normalizedPoint.y - 0.5) * fitted.height * scale
        )
        return clampedOffset(raw, scale: scale, fitted: fitted, viewport: viewport)
    }
}

// MARK: - 视口光标移动与滚轮缩放宿主（严格管理 NSEvent 生命周期，绝不拦截键盘）

struct LoupeViewportInteractionMonitor: NSViewRepresentable {
    var onPointerMoved: ((CGPoint) -> Void)?
    var onScrollZoom: ((CGFloat, CGPoint) -> Void)?

    func makeNSView(context: Context) -> LoupeInteractionNSView {
        let view = LoupeInteractionNSView()
        view.onPointerMoved = onPointerMoved
        view.onScrollZoom = onScrollZoom
        return view
    }

    func updateNSView(_ nsView: LoupeInteractionNSView, context: Context) {
        nsView.onPointerMoved = onPointerMoved
        nsView.onScrollZoom = onScrollZoom
    }

    static func dismantleNSView(_ nsView: LoupeInteractionNSView, coordinator: ()) {
        nsView.tearDownMonitor()
    }
}

final class LoupeInteractionNSView: NSView {
    var onPointerMoved: ((CGPoint) -> Void)?
    var onScrollZoom: ((CGFloat, CGPoint) -> Void)?

    private var scrollMonitor: Any?
    private var trackingAreaRef: NSTrackingArea?

    /// 使用左上角原点，与 SwiftUI GeometryReader 视口坐标保持 1:1 对齐
    override var isFlipped: Bool { true }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = trackingAreaRef {
            removeTrackingArea(existing)
        }
        let area = NSTrackingArea(
            rect: .zero,
            options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingAreaRef = area
    }

    override func mouseMoved(with event: NSEvent) {
        super.mouseMoved(with: event)
        let local = convert(event.locationInWindow, from: nil)
        if bounds.contains(local) {
            onPointerMoved?(local)
        }
    }

    override func mouseEntered(with event: NSEvent) {
        super.mouseEntered(with: event)
        let local = convert(event.locationInWindow, from: nil)
        onPointerMoved?(local)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil {
            installMonitorIfNeeded()
        } else {
            tearDownMonitor()
        }
    }

    deinit {
        if let monitor = scrollMonitor {
            NSEvent.removeMonitor(monitor)
        }
    }

    func tearDownMonitor() {
        if let monitor = scrollMonitor {
            NSEvent.removeMonitor(monitor)
            scrollMonitor = nil
        }
    }

    private func installMonitorIfNeeded() {
        guard scrollMonitor == nil else { return }
        scrollMonitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
            guard let self,
                  let window = self.window,
                  event.window === window,
                  window.attachedSheet == nil,
                  !self.isHiddenOrHasHiddenAncestor else {
                return event
            }
            let localPoint = self.convert(event.locationInWindow, from: nil)
            guard self.bounds.contains(localPoint) else {
                return event
            }

            let rawDelta: CGFloat
            if event.hasPreciseScrollingDeltas {
                rawDelta = event.scrollingDeltaY * 0.0085
            } else {
                rawDelta = event.scrollingDeltaY * 0.095
            }

            self.onPointerMoved?(localPoint)
            guard abs(rawDelta) > 0.0002 else {
                return nil
            }
            self.onScrollZoom?(rawDelta, localPoint)
            return nil
        }
    }
}

// MARK: - 轻量拍摄参数单行摘要缓存（快门 · 光圈 · ISO · 焦距）

struct LoupeShootingSummary: Equatable, Sendable {
    var shutter: String?
    var aperture: String?
    var iso: String?
    var focalLength: String?
    var cameraModel: String?
    var lensModel: String?

    var formattedSegments: [String] {
        var items: [String] = []
        if let shutter { items.append(shutter) }
        if let aperture { items.append(aperture) }
        if let iso { items.append("ISO \(iso)") }
        if let focalLength { items.append(focalLength) }
        return items
    }

    var equipmentTooltip: String? {
        let parts = [cameraModel, lensModel].compactMap { $0 }.filter { !$0.isEmpty }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }
}

final class LoupeExifSummaryCache: @unchecked Sendable {
    static let shared = LoupeExifSummaryCache()

    private let lock = NSLock()
    private var storage: [URL: LoupeShootingSummary] = [:]

    private init() {}

    func cached(for url: URL) -> LoupeShootingSummary? {
        let key = url.standardizedFileURL
        return lock.withLock { storage[key] }
    }

    func load(for url: URL) async -> LoupeShootingSummary {
        let key = url.standardizedFileURL
        if let hit = cached(for: key) {
            return hit
        }
        let summary = await Task.detached(priority: .utility) {
            Self.extract(from: key)
        }.value
        lock.withLock {
            if storage.count > 2000 {
                storage.removeAll(keepingCapacity: true)
            }
            storage[key] = summary
        }
        return summary
    }

    private static func extract(from url: URL) -> LoupeShootingSummary {
        var result = LoupeShootingSummary()
        let opts: [CFString: Any] = [kCGImageSourceShouldCache: false]
        guard let src = CGImageSourceCreateWithURL(url as CFURL, opts as CFDictionary),
              let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any] else {
            return result
        }

        let exif = props[kCGImagePropertyExifDictionary] as? [CFString: Any] ?? [:]
        let exifAux = props[kCGImagePropertyExifAuxDictionary] as? [CFString: Any] ?? [:]
        let tiff = props[kCGImagePropertyTIFFDictionary] as? [CFString: Any] ?? [:]

        if let expTime = exif[kCGImagePropertyExifExposureTime] as? Double, expTime > 0 {
            if expTime < 1.0 {
                let denom = max(1, Int((1.0 / expTime).rounded()))
                result.shutter = "1/\(denom)s"
            } else {
                result.shutter = String(format: "%.1fs", expTime)
            }
        }
        if let fNumber = exif[kCGImagePropertyExifFNumber] as? Double, fNumber > 0 {
            result.aperture = String(format: "f/%.1f", fNumber)
        }
        if let isos = exif[kCGImagePropertyExifISOSpeedRatings] as? [Int], let firstISO = isos.first {
            result.iso = "\(firstISO)"
        }
        if let focal = exif[kCGImagePropertyExifFocalLength] as? Double, focal > 0 {
            result.focalLength = String(format: "%.0fmm", focal)
        } else if let focal35 = exif[kCGImagePropertyExifFocalLenIn35mmFilm] as? Double, focal35 > 0 {
            result.focalLength = String(format: "%.0fmm", focal35)
        }
        if let model = tiff[kCGImagePropertyTIFFModel] as? String {
            result.cameraModel = model.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if let lens = (exif[kCGImagePropertyExifLensModel] as? String)
            ?? (exifAux[kCGImagePropertyExifAuxLensModel] as? String) {
            result.lensModel = lens.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return result
    }
}
