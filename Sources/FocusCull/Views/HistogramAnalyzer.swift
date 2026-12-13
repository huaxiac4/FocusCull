import AppKit
import CoreGraphics
import FocusCullCore
import Foundation
import SwiftUI

// MARK: - 图像直方图数据与异步采样缓存（RGB + 亮度，后台线程计算，零阻塞）

public struct PhotoHistogramData: Sendable, Equatable {
    public let red: [Double]
    public let green: [Double]
    public let blue: [Double]
    public let luma: [Double]
    public let shadowClipped: Bool
    public let highlightClipped: Bool

    public init(
        red: [Double],
        green: [Double],
        blue: [Double],
        luma: [Double],
        shadowClipped: Bool,
        highlightClipped: Bool
    ) {
        self.red = red
        self.green = green
        self.blue = blue
        self.luma = luma
        self.shadowClipped = shadowClipped
        self.highlightClipped = highlightClipped
    }
}

public final class HistogramCache: @unchecked Sendable {
    public static let shared = HistogramCache()

    private final class Box {
        let data: PhotoHistogramData
        init(_ data: PhotoHistogramData) { self.data = data }
    }

    private let cache = NSCache<NSString, Box>()

    private init() {
        cache.countLimit = 400
    }

    public func cached(for url: URL) -> PhotoHistogramData? {
        cache.object(forKey: url.standardizedFileURL.path as NSString)?.data
    }

    public func computeHistogram(for url: URL, binCount: Int = 96) async -> PhotoHistogramData? {
        let standardized = url.standardizedFileURL
        let key = standardized.path as NSString
        if let hit = cache.object(forKey: key) {
            return hit.data
        }

        guard let thumb = await ThumbnailCache.shared.loadThumbnail(for: standardized, maxPixel: 320) else {
            return nil
        }

        let computed = await Task.detached(priority: .utility) { () -> PhotoHistogramData? in
            var rect = CGRect(origin: .zero, size: thumb.size)
            guard let cgImage = thumb.cgImage(forProposedRect: &rect, context: nil, hints: nil) else {
                return nil
            }
            return Self.extractBins(from: cgImage, binCount: binCount)
        }.value

        if let computed {
            cache.setObject(Box(computed), forKey: key)
        }
        return computed
    }

    private static func extractBins(from cgImage: CGImage, binCount: Int) -> PhotoHistogramData? {
        let sampleW = min(cgImage.width, 256)
        let sampleH = min(cgImage.height, 256)
        guard sampleW > 0, sampleH > 0, binCount >= 16 else { return nil }

        let bytesPerRow = sampleW * 4
        var pixels = [UInt8](repeating: 0, count: sampleH * bytesPerRow)
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()

        let drawn = pixels.withUnsafeMutableBytes { rawBuffer -> Bool in
            guard let baseAddress = rawBuffer.baseAddress,
                  let ctx = CGContext(
                      data: baseAddress,
                      width: sampleW,
                      height: sampleH,
                      bitsPerComponent: 8,
                      bytesPerRow: bytesPerRow,
                      space: colorSpace,
                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                  ) else {
                return false
            }
            ctx.interpolationQuality = .low
            ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: sampleW, height: sampleH))
            return true
        }
        guard drawn else { return nil }

        var rCounts = [Int](repeating: 0, count: binCount)
        var gCounts = [Int](repeating: 0, count: binCount)
        var bCounts = [Int](repeating: 0, count: binCount)
        var yCounts = [Int](repeating: 0, count: binCount)

        var darkPixels = 0
        var brightPixels = 0
        let totalPixels = sampleW * sampleH
        let scale = Double(binCount - 1) / 255.0

        for idx in stride(from: 0, to: pixels.count, by: 4) {
            let r = Int(pixels[idx])
            let g = Int(pixels[idx + 1])
            let b = Int(pixels[idx + 2])

            let rBin = min(binCount - 1, Int(Double(r) * scale))
            let gBin = min(binCount - 1, Int(Double(g) * scale))
            let bBin = min(binCount - 1, Int(Double(b) * scale))

            let lumaVal = 0.2126 * Double(r) + 0.7152 * Double(g) + 0.0722 * Double(b)
            let yBin = min(binCount - 1, max(0, Int(lumaVal * scale)))

            rCounts[rBin] += 1
            gCounts[gBin] += 1
            bCounts[bBin] += 1
            yCounts[yBin] += 1

            if r <= 2 && g <= 2 && b <= 2 { darkPixels += 1 }
            if r >= 253 || g >= 253 || b >= 253 { brightPixels += 1 }
        }

        // 采用 99% 分位数归一化，避免单极值尖峰把其余曲线压平
        let allValues = (rCounts + gCounts + bCounts + yCounts).sorted()
        let p99Index = min(allValues.count - 1, Int(Double(allValues.count) * 0.985))
        let normDenom = Double(max(1, allValues[max(0, p99Index)]))

        func normalize(_ arr: [Int]) -> [Double] {
            arr.map { min(1.0, Double($0) / normDenom) }
        }

        return PhotoHistogramData(
            red: normalize(rCounts),
            green: normalize(gCounts),
            blue: normalize(bCounts),
            luma: normalize(yCounts),
            shadowClipped: Double(darkPixels) / Double(max(1, totalPixels)) > 0.015,
            highlightClipped: Double(brightPixels) / Double(max(1, totalPixels)) > 0.01
        )
    }
}

// MARK: - RGB + 亮度直方图绘制组件

public struct PhotoHistogramCanvasView: View {
    let data: PhotoHistogramData?

    public init(data: PhotoHistogramData?) {
        self.data = data
    }

    public var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Color.black.opacity(0.32))

            if let data {
                Canvas { context, size in
                    // 四等分曝光参考线
                    for step in 1...3 {
                        let x = size.width * CGFloat(step) / 4.0
                        var gridPath = Path()
                        gridPath.move(to: CGPoint(x: x, y: 0))
                        gridPath.addLine(to: CGPoint(x: x, y: size.height))
                        context.stroke(gridPath, with: .color(.white.opacity(0.07)), lineWidth: 0.5)
                    }

                    drawChannel(context: &context, size: size, bins: data.red, fill: Color(red: 0.95, green: 0.30, blue: 0.32).opacity(0.28), stroke: Color(red: 0.95, green: 0.35, blue: 0.36).opacity(0.65))
                    drawChannel(context: &context, size: size, bins: data.green, fill: Color(red: 0.25, green: 0.85, blue: 0.45).opacity(0.24), stroke: Color(red: 0.30, green: 0.88, blue: 0.50).opacity(0.62))
                    drawChannel(context: &context, size: size, bins: data.blue, fill: Color(red: 0.30, green: 0.58, blue: 0.98).opacity(0.28), stroke: Color(red: 0.38, green: 0.65, blue: 1.0).opacity(0.68))
                    drawChannel(context: &context, size: size, bins: data.luma, fill: Color.white.opacity(0.14), stroke: Color.white.opacity(0.82))
                }
                .padding(.horizontal, 4)
                .padding(.top, 6)
                .padding(.bottom, 2)

                // 死黑 / 过曝溢出三角微标
                VStack {
                    HStack {
                        Circle()
                            .fill(data.shadowClipped ? FocusSemanticColors.labelBlue : Color.white.opacity(0.14))
                            .frame(width: 6, height: 6)
                            .help(data.shadowClipped ? "暗部存在死黑溢出" : "暗部正常")
                        Spacer()
                        Circle()
                            .fill(data.highlightClipped ? FocusSemanticColors.failed : Color.white.opacity(0.14))
                            .frame(width: 6, height: 6)
                            .help(data.highlightClipped ? "高光存在过曝溢出" : "高光正常")
                    }
                    .padding(.horizontal, 6)
                    .padding(.top, 5)
                    Spacer()
                }
            } else {
                ProgressView()
                    .controlSize(.small)
            }
        }
        .frame(height: 84)
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(Color.white.opacity(0.08), lineWidth: 0.6)
        )
    }

    private func drawChannel(
        context: inout GraphicsContext,
        size: CGSize,
        bins: [Double],
        fill: Color,
        stroke: Color
    ) {
        guard bins.count >= 2 else { return }
        let count = bins.count
        var linePath = Path()
        var areaPath = Path()

        areaPath.move(to: CGPoint(x: 0, y: size.height))
        for (i, v) in bins.enumerated() {
            let x = size.width * CGFloat(i) / CGFloat(count - 1)
            let y = size.height * (1.0 - CGFloat(min(max(v, 0), 1)) * 0.92)
            let pt = CGPoint(x: x, y: y)
            if i == 0 {
                linePath.move(to: pt)
            } else {
                linePath.addLine(to: pt)
            }
            areaPath.addLine(to: pt)
        }
        areaPath.addLine(to: CGPoint(x: size.width, y: size.height))
        areaPath.closeSubpath()

        context.fill(areaPath, with: .color(fill))
        context.stroke(linePath, with: .color(stroke), lineWidth: 1.0)
    }
}

// MARK: - 合焦框局部 100% 裁切预览缩略窗（供右侧检查器快速审看鸟眼/机头细节）

public struct FocusRegionCropPreview: View {
    let url: URL
    let focusRect: FocusRect?
    let isSharp: Bool
    let isFailed: Bool
    let onTapZoomToFocus: () -> Void

    @State private var croppedImage: NSImage?
    @State private var innerBoxInCrop: CGRect?
    @State private var isHovered: Bool = false

    public init(
        url: URL,
        focusRect: FocusRect?,
        isSharp: Bool,
        isFailed: Bool,
        onTapZoomToFocus: @escaping () -> Void
    ) {
        self.url = url
        self.focusRect = focusRect
        self.isSharp = isSharp
        self.isFailed = isFailed
        self.onTapZoomToFocus = onTapZoomToFocus
    }

    public var body: some View {
        Button(action: onTapZoomToFocus) {
            ZStack {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(Color.black.opacity(0.38))

                if let croppedImage {
                    GeometryReader { geo in
                        ZStack {
                            Image(nsImage: croppedImage)
                                .resizable()
                                .scaledToFill()
                                .frame(width: geo.size.width, height: geo.size.height)
                                .clipped()

                            // 绘制合焦框在局部裁切窗内的细线瞄准框
                            if let box = innerBoxInCrop {
                                let rectW = max(16, geo.size.width * box.width)
                                let rectH = max(16, geo.size.height * box.height)
                                let centerX = geo.size.width * box.midX
                                let centerY = geo.size.height * box.midY
                                RoundedRectangle(cornerRadius: 3, style: .continuous)
                                    .strokeBorder(
                                        isFailed ? FocusSemanticColors.failed : (isSharp ? FocusSemanticColors.sharp : FocusSemanticColors.soft),
                                        lineWidth: 1.2
                                    )
                                    .frame(width: rectW, height: rectH)
                                    .position(x: centerX, y: centerY)
                            }
                        }
                    }
                } else if isFailed {
                    Text("无法提取局部画面")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                } else {
                    ProgressView()
                        .controlSize(.small)
                }

                // 右下角提示点击可进入 100% 合焦点检片
                VStack {
                    Spacer()
                    HStack {
                        if focusRect == nil && !isFailed {
                            Text("画面中心局部")
                                .font(.system(size: 9.5, weight: .medium))
                                .foregroundStyle(.white.opacity(0.8))
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(Color.black.opacity(0.55), in: Capsule())
                        }
                        Spacer()
                        HStack(spacing: 3) {
                            Image(systemName: "plus.magnifyingglass")
                                .font(.system(size: 9.5, weight: .semibold))
                            Text("100% 检片 (Z)")
                                .font(.system(size: 9.5, weight: .medium))
                        }
                        .foregroundStyle(.white)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2.5)
                        .background(Color.black.opacity(isHovered ? 0.78 : 0.56), in: Capsule())
                    }
                    .padding(6)
                }
            }
            .frame(height: 124)
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(Color.white.opacity(isHovered ? 0.28 : 0.10), lineWidth: 0.8)
            )
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .help("点击进入检片视图并放大到合焦点 100% (Z)")
        .task(id: url) {
            await loadCrop(for: url, rect: focusRect)
        }
    }

    private func loadCrop(for targetURL: URL, rect: FocusRect?) async {
        guard !isFailed else {
            croppedImage = nil
            innerBoxInCrop = nil
            return
        }
        // 先用高清预览裁切以保证鸟眼细节锐利，失败时回退缩略图
        let sourceImage: NSImage?
        if let full = await ThumbnailCache.shared.loadFullPreview(for: targetURL, maxPixel: 1800) {
            sourceImage = full
        } else {
            sourceImage = await ThumbnailCache.shared.loadThumbnail(for: targetURL, maxPixel: 560)
        }
        guard !Task.isCancelled, let sourceImage else { return }

        let result = await Task.detached(priority: .userInitiated) { () -> (NSImage, CGRect?)? in
            var proposed = CGRect(origin: .zero, size: sourceImage.size)
            guard let cg = sourceImage.cgImage(forProposedRect: &proposed, context: nil, hints: nil) else {
                return nil
            }
            let imgW = Double(cg.width)
            let imgH = Double(cg.height)
            guard imgW > 8, imgH > 8 else { return nil }

            let target = (rect?.clamped()) ?? FocusRect(x: 0.35, y: 0.35, width: 0.30, height: 0.30)
            // 给合焦框留出上下文视野（最小视窗占短边 28%，宽高比约 16:10）
            let aspect = 1.6
            var winW = max(target.width * 1.85, 0.26)
            var winH = max(target.height * 1.85, 0.20)
            if (winW * imgW) / max(1.0, winH * imgH) < aspect {
                winW = min(1.0, (winH * imgH * aspect) / imgW)
            } else {
                winH = min(1.0, (winW * imgW / aspect) / imgH)
            }
            winW = min(1.0, winW)
            winH = min(1.0, winH)

            let originX = min(max(0.0, target.midX - winW * 0.5), 1.0 - winW)
            let originY = min(max(0.0, target.midY - winH * 0.5), 1.0 - winH)

            let pixelRect = CGRect(
                x: floor(originX * imgW),
                y: floor(originY * imgH),
                width: max(8.0, ceil(winW * imgW)),
                height: max(8.0, ceil(winH * imgH))
            ).intersection(CGRect(x: 0, y: 0, width: imgW, height: imgH))

            guard let croppedCG = cg.cropping(to: pixelRect) else { return nil }
            let outImg = NSImage(cgImage: croppedCG, size: NSSize(width: croppedCG.width, height: croppedCG.height))

            let relBox: CGRect? = rect != nil ? CGRect(
                x: (target.x - originX) / max(0.001, winW),
                y: (target.y - originY) / max(0.001, winH),
                width: target.width / max(0.001, winW),
                height: target.height / max(0.001, winH)
            ) : nil
            return (outImg, relBox)
        }.value

        guard !Task.isCancelled, let result else { return }
        self.croppedImage = result.0
        self.innerBoxInCrop = result.1
    }
}
