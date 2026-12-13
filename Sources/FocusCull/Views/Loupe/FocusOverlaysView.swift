import AppKit
import CoreGraphics
import FocusCullCore
import SwiftUI

// MARK: - 细线光学取景器合焦框叠加（屏幕空间矢量绘制，任意倍率保持 1pt 锐利线条）

struct LoupeFocusRectOverlay: View {
    let focusRect: FocusRect?
    let subjectRect: FocusRect?
    let imageFrame: CGRect
    let isSharp: Bool
    let isFailed: Bool
    var compactLabel: Bool = false

    private var reticleColor: Color {
        if isFailed { return LoupePalette.failed }
        return isSharp ? LoupePalette.sharp : LoupePalette.soft
    }

    var body: some View {
        ZStack(alignment: .topLeading) {
            // 若存在明显大于合焦框的 AI 主体框，以极淡细虚线勾勒主体轮廓参考
            if let subjectRect {
                let sub = mappedRect(for: subjectRect)
                if sub.width >= 20, sub.height >= 20, shouldShowSecondarySubject(sub) {
                    RoundedRectangle(cornerRadius: 4, style: .continuous)
                        .stroke(
                            Color.white.opacity(0.32),
                            style: StrokeStyle(lineWidth: 0.8, dash: [4, 4])
                        )
                        .frame(width: sub.width, height: sub.height)
                        .position(x: sub.midX, y: sub.midY)
                }
            }

            // 主合焦框（相机光学对焦窗风格：细内框 + 四角 L 角标 + 中心十字微准星）
            if let focusRect {
                let box = mappedRect(for: focusRect)
                let cornerLen = max(5, min(14, min(box.width, box.height) * 0.28))
                let tagInside = box.minY < max(24, imageFrame.minY + 22)

                ZStack(alignment: .topLeading) {
                    // 1pt 细线内框 + 极克制阴影保证亮背景可见
                    Rectangle()
                        .strokeBorder(Color.black.opacity(0.45), lineWidth: 1.6)
                        .frame(width: box.width, height: box.height)

                    Rectangle()
                        .strokeBorder(reticleColor.opacity(0.72), lineWidth: 0.85)
                        .frame(width: box.width, height: box.height)

                    // 四角取景器加粗 L 角标
                    ViewfinderCornerShape(cornerLength: cornerLen)
                        .stroke(
                            reticleColor,
                            style: StrokeStyle(lineWidth: 1.8, lineCap: .square, lineJoin: .miter)
                        )
                        .shadow(color: Color.black.opacity(0.55), radius: 1.5, x: 0, y: 0)
                        .frame(width: box.width, height: box.height)

                    // 中心微准星
                    if min(box.width, box.height) >= 34 {
                        ZStack {
                            Rectangle()
                                .fill(reticleColor.opacity(0.75))
                                .frame(width: 7, height: 1)
                            Rectangle()
                                .fill(reticleColor.opacity(0.75))
                                .frame(width: 1, height: 7)
                        }
                        .shadow(color: Color.black.opacity(0.5), radius: 1, x: 0, y: 0)
                        .position(x: box.width * 0.5, y: box.height * 0.5)
                    }

                    // 极简角标文字
                    if !compactLabel || min(box.width, box.height) >= 42 {
                        HStack(spacing: 3.5) {
                            Circle()
                                .fill(reticleColor)
                                .frame(width: 4.5, height: 4.5)
                            Text(isFailed ? "失败" : (isSharp ? "AF 合焦" : "AF 存疑"))
                                .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                                .foregroundStyle(.white)
                        }
                        .padding(.horizontal, 5.5)
                        .padding(.vertical, 2)
                        .background(
                            RoundedRectangle(cornerRadius: 4, style: .continuous)
                                .fill(Color.black.opacity(0.68))
                                .overlay(
                                    RoundedRectangle(cornerRadius: 4, style: .continuous)
                                        .strokeBorder(reticleColor.opacity(0.65), lineWidth: 0.65)
                                )
                        )
                        .offset(x: tagInside ? 4 : 0, y: tagInside ? 4 : -20)
                    }
                }
                .frame(width: box.width, height: box.height, alignment: .topLeading)
                .position(x: box.midX, y: box.midY)
            }
        }
        .allowsHitTesting(false)
    }

    private func mappedRect(for norm: FocusRect) -> CGRect {
        let c = norm.clamped()
        let x = imageFrame.minX + CGFloat(c.x) * imageFrame.width
        let y = imageFrame.minY + CGFloat(c.y) * imageFrame.height
        let w = max(14, CGFloat(c.width) * imageFrame.width)
        let h = max(14, CGFloat(c.height) * imageFrame.height)
        return CGRect(x: x, y: y, width: w, height: h)
    }

    private func shouldShowSecondarySubject(_ subBox: CGRect) -> Bool {
        guard let focusRect else { return true }
        let fBox = mappedRect(for: focusRect)
        let areaRatio = (subBox.width * subBox.height) / max(1, fBox.width * fBox.height)
        return areaRatio > 1.55 || hypot(subBox.midX - fBox.midX, subBox.midY - fBox.midY) > 18
    }
}

private struct ViewfinderCornerShape: Shape {
    let cornerLength: CGFloat

    func path(in rect: CGRect) -> Path {
        let l = max(4, min(cornerLength, min(rect.width, rect.height) * 0.42))
        var p = Path()

        p.move(to: CGPoint(x: rect.minX, y: rect.minY + l))
        p.addLine(to: CGPoint(x: rect.minX, y: rect.minY))
        p.addLine(to: CGPoint(x: rect.minX + l, y: rect.minY))

        p.move(to: CGPoint(x: rect.maxX - l, y: rect.minY))
        p.addLine(to: CGPoint(x: rect.maxX, y: rect.minY))
        p.addLine(to: CGPoint(x: rect.maxX, y: rect.minY + l))

        p.move(to: CGPoint(x: rect.minX, y: rect.maxY - l))
        p.addLine(to: CGPoint(x: rect.minX, y: rect.maxY))
        p.addLine(to: CGPoint(x: rect.minX + l, y: rect.maxY))

        p.move(to: CGPoint(x: rect.maxX - l, y: rect.maxY))
        p.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY))
        p.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY - l))

        return p
    }
}

// MARK: - 合焦能量热力图叠加（将 PhotoAnalysis.focusBlocks 栅格化为平滑 GPU 纹理，120Hz 缩放零开销）

struct LoupeFocusHeatmapOverlay: View {
    let url: URL
    let blocks: [FocusBlockSample]
    let imageFrame: CGRect

    @State private var heatmapImage: CGImage?

    var body: some View {
        ZStack(alignment: .topLeading) {
            if let heatmapImage, imageFrame.width > 1, imageFrame.height > 1 {
                Image(decorative: heatmapImage, scale: 1.0, orientation: .up)
                    .resizable()
                    .interpolation(.high)
                    .frame(width: imageFrame.width, height: imageFrame.height)
                    .position(x: imageFrame.midX, y: imageFrame.midY)
                    .allowsHitTesting(false)
            }
        }
        .task(id: url) {
            heatmapImage = await LoupeHeatmapCache.shared.heatmap(for: url, blocks: blocks)
        }
    }
}

final class LoupeHeatmapCache: @unchecked Sendable {
    static let shared = LoupeHeatmapCache()

    private let lock = NSLock()
    private var cache: [URL: CGImage] = [:]

    private init() {}

    func heatmap(for url: URL, blocks: [FocusBlockSample]) async -> CGImage? {
        guard !blocks.isEmpty else { return nil }
        let key = url.standardizedFileURL
        if let existing = lock.withLock({ cache[key] }) {
            return existing
        }

        let generated = await Task.detached(priority: .userInitiated) {
            Self.renderHeatmapCGImage(blocks: blocks)
        }.value

        if let generated {
            lock.withLock {
                if cache.count > 96 {
                    cache.removeAll(keepingCapacity: true)
                }
                cache[key] = generated
            }
        }
        return generated
    }

    private static func renderHeatmapCGImage(blocks: [FocusBlockSample]) -> CGImage? {
        guard !blocks.isEmpty else { return nil }

        // 计算每块的混合清晰度能量（兼顾各向同性与抗运动模糊方向性）
        let scores: [Double] = blocks.map { sample in
            FocusBlockScoring.blendedScore(
                isotropicPeak: sample.energy,
                directionalPeak: sample.directional,
                directionalWeight: 0.45
            )
        }

        let sorted = scores.filter { $0.isFinite && $0 > 0 }.sorted()
        guard let peakScore = sorted.isEmpty ? nil : sorted[min(sorted.count - 1, Int(Double(sorted.count) * 0.985))],
              peakScore > 1e-6 else {
            return nil
        }

        let gridW = 168
        let gridH = 112
        var accumEnergy = [Double](repeating: 0, count: gridW * gridH)
        var accumWeight = [Double](repeating: 0, count: gridW * gridH)

        for (idx, block) in blocks.enumerated() {
            let val = min(max(scores[idx] / peakScore, 0.0), 1.0)
            guard val > 0.04 else { continue }
            let r = block.rect.clamped()
            let x0 = max(0, Int(floor(r.minX * Double(gridW))))
            let x1 = min(gridW - 1, Int(ceil(r.maxX * Double(gridW))))
            let y0 = max(0, Int(floor(r.minY * Double(gridH))))
            let y1 = min(gridH - 1, Int(ceil(r.maxY * Double(gridH))))
            guard x0 <= x1, y0 <= y1 else { continue }

            let cx = (r.minX + r.maxX) * 0.5 * Double(gridW)
            let cy = (r.minY + r.maxY) * 0.5 * Double(gridH)
            let halfW = max(1.0, (r.width * Double(gridW)) * 0.6)
            let halfH = max(1.0, (r.height * Double(gridH)) * 0.6)

            for gy in y0...y1 {
                let dy = (Double(gy) + 0.5 - cy) / halfH
                let rowOffset = gy * gridW
                for gx in x0...x1 {
                    let dx = (Double(gx) + 0.5 - cx) / halfW
                    let dist2 = dx * dx + dy * dy
                    let weight = max(0.15, exp(-dist2 * 1.15))
                    accumEnergy[rowOffset + gx] += val * weight
                    accumWeight[rowOffset + gx] += weight
                }
            }
        }

        // 3×3 轻度平滑使块间过渡自然无锯齿
        var normalizedField = [Double](repeating: 0, count: gridW * gridH)
        for i in 0..<(gridW * gridH) where accumWeight[i] > 1e-6 {
            normalizedField[i] = min(1.0, accumEnergy[i] / accumWeight[i])
        }

        var smoothed = normalizedField
        for y in 1..<(gridH - 1) {
            for x in 1..<(gridW - 1) {
                let sum =
                    normalizedField[(y - 1) * gridW + (x - 1)] + 2 * normalizedField[(y - 1) * gridW + x] + normalizedField[(y - 1) * gridW + (x + 1)] +
                    2 * normalizedField[y * gridW + (x - 1)] + 4 * normalizedField[y * gridW + x] + 2 * normalizedField[y * gridW + (x + 1)] +
                    normalizedField[(y + 1) * gridW + (x - 1)] + 2 * normalizedField[(y + 1) * gridW + x] + normalizedField[(y + 1) * gridW + (x + 1)]
                smoothed[y * gridW + x] = sum / 16.0
            }
        }

        // 映射为预乘 RGBA 热力光谱（低能量完全透明保留纯净天空/水面，中高能量青绿→琥珀→品红高光）
        var pixels = [UInt8](repeating: 0, count: gridW * gridH * 4)
        let floorThreshold = 0.10
        for i in 0..<(gridW * gridH) {
            let raw = smoothed[i]
            guard raw > floorThreshold else { continue }
            let t = min(1.0, (raw - floorThreshold) / (1.0 - floorThreshold))
            let (r, g, b, a) = thermalColorRGBA(t)
            let base = i * 4
            // CGImageAlphaInfo.premultipliedLast 需预乘 alpha
            pixels[base] = UInt8((r * a * 255.0).rounded())
            pixels[base + 1] = UInt8((g * a * 255.0).rounded())
            pixels[base + 2] = UInt8((b * a * 255.0).rounded())
            pixels[base + 3] = UInt8((a * 255.0).rounded())
        }

        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        guard let provider = CGDataProvider(data: Data(pixels) as CFData) else { return nil }
        return CGImage(
            width: gridW,
            height: gridH,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: gridW * 4,
            space: colorSpace,
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
            provider: provider,
            decode: nil,
            shouldInterpolate: true,
            intent: .defaultIntent
        )
    }

    /// 光学对焦热力色谱：冷青(低) -> 翠绿(中) -> 金黄(高) -> 珊瑚红(峰值焦点)
    private static func thermalColorRGBA(_ t: Double) -> (Double, Double, Double, Double) {
        let clamped = min(max(t, 0.0), 1.0)
        let alpha = 0.08 + 0.48 * pow(clamped, 0.85)
        if clamped < 0.35 {
            let u = clamped / 0.35
            return (0.05 * (1 - u) + 0.14 * u, 0.62 * (1 - u) + 0.86 * u, 0.95 * (1 - u) + 0.52 * u, alpha)
        } else if clamped < 0.72 {
            let u = (clamped - 0.35) / 0.37
            return (0.14 * (1 - u) + 0.98 * u, 0.86 * (1 - u) + 0.78 * u, 0.52 * (1 - u) + 0.14 * u, alpha)
        } else {
            let u = (clamped - 0.72) / 0.28
            return (0.98 * (1 - u) + 1.00 * u, 0.78 * (1 - u) + 0.24 * u, 0.14 * (1 - u) + 0.22 * u, alpha)
        }
    }
}
