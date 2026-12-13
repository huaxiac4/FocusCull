#!/usr/bin/env swift
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

// MARK: - FocusCull macOS 应用图标生成脚本
// 绘制高质感深翠薄荷渐变底 + 光学光圈叶片 + 细腻合焦角标，并生成 Resources/AppIcon.icns

let fileManager = FileManager.default
let scriptURL = URL(fileURLWithPath: CommandLine.arguments[0]).standardizedFileURL
let projectRoot = scriptURL.deletingLastPathComponent().deletingLastPathComponent()
let resourcesDir = projectRoot.appendingPathComponent("Resources", isDirectory: true)
let icnsOutputURL = resourcesDir.appendingPathComponent("AppIcon.icns")

try fileManager.createDirectory(at: resourcesDir, withIntermediateDirectories: true)

let iconsetURL = resourcesDir.appendingPathComponent("AppIcon.iconset", isDirectory: true)
try? fileManager.removeItem(at: iconsetURL)
try fileManager.createDirectory(at: iconsetURL, withIntermediateDirectories: true)

defer {
    try? fileManager.removeItem(at: iconsetURL)
}

/// 在 1024x1024 逻辑坐标系中绘制完整图标
func drawFocusCullIcon(in ctx: CGContext, size: CGFloat) {
    let scale = size / 1024.0
    ctx.saveGState()
    ctx.scaleBy(x: scale, y: scale)
    ctx.setAllowsAntialiasing(true)
    ctx.setShouldAntialias(true)
    ctx.interpolationQuality = .high

    let colorSpace = CGColorSpaceCreateDeviceRGB()

    // 1. macOS 图标主体区域（标准留白与圆角）
    let inset: CGFloat = 100.0
    let bodyRect = CGRect(x: inset, y: inset, width: 1024.0 - inset * 2, height: 1024.0 - inset * 2)
    let cornerRadius: CGFloat = 186.0
    let bodyPath = CGPath(roundedRect: bodyRect, cornerWidth: cornerRadius, cornerHeight: cornerRadius, transform: nil)

    // 外投影
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -22), blur: 42, color: CGColor(red: 0.02, green: 0.14, blue: 0.12, alpha: 0.42))
    ctx.addPath(bodyPath)
    ctx.setFillColor(CGColor(red: 0.07, green: 0.30, blue: 0.28, alpha: 1.0))
    ctx.fillPath()
    ctx.restoreGState()

    // 裁剪至圆角主体内部
    ctx.saveGState()
    ctx.addPath(bodyPath)
    ctx.clip()

    // 2. 深翠薄荷渐变底色（对角线渐变）
    let bgColors: [CGColor] = [
        CGColor(red: 0.05, green: 0.20, blue: 0.22, alpha: 1.0), // 深翠暗青
        CGColor(red: 0.08, green: 0.44, blue: 0.42, alpha: 1.0), // 翡翠青绿
        CGColor(red: 0.16, green: 0.78, blue: 0.62, alpha: 1.0), // FocusCull 薄荷绿
        CGColor(red: 0.14, green: 0.62, blue: 0.78, alpha: 1.0)  // 清透光学蓝青
    ]
    let bgLocations: [CGFloat] = [0.0, 0.36, 0.76, 1.0]
    if let bgGradient = CGGradient(colorsSpace: colorSpace, colors: bgColors as CFArray, locations: bgLocations) {
        ctx.drawLinearGradient(
            bgGradient,
            start: CGPoint(x: bodyRect.minX, y: bodyRect.maxY),
            end: CGPoint(x: bodyRect.maxX, y: bodyRect.minY),
            options: [.drawsBeforeStartLocation, .drawsAfterEndLocation]
        )
    }

    // 顶部柔和液态玻璃径向高光
    let glowColors: [CGColor] = [
        CGColor(red: 0.62, green: 1.00, blue: 0.88, alpha: 0.34),
        CGColor(red: 0.20, green: 0.86, blue: 0.70, alpha: 0.08),
        CGColor(red: 0.10, green: 0.50, blue: 0.45, alpha: 0.0)
    ]
    if let glowGradient = CGGradient(colorsSpace: colorSpace, colors: glowColors as CFArray, locations: [0.0, 0.5, 1.0]) {
        ctx.drawRadialGradient(
            glowGradient,
            startCenter: CGPoint(x: 340, y: 760),
            startRadius: 20,
            endCenter: CGPoint(x: 420, y: 680),
            endRadius: 480,
            options: []
        )
    }

    // 底部深色沉底 vignette，提升层次感
    let vignetteColors: [CGColor] = [
        CGColor(red: 0.02, green: 0.10, blue: 0.12, alpha: 0.0),
        CGColor(red: 0.02, green: 0.10, blue: 0.12, alpha: 0.36)
    ]
    if let vignetteGradient = CGGradient(colorsSpace: colorSpace, colors: vignetteColors as CFArray, locations: [0.45, 1.0]) {
        ctx.drawRadialGradient(
            vignetteGradient,
            startCenter: CGPoint(x: 512, y: 512),
            startRadius: 120,
            endCenter: CGPoint(x: 512, y: 512),
            endRadius: 560,
            options: [.drawsAfterEndLocation]
        )
    }

    let center = CGPoint(x: 512, y: 512)

    // 3. 精致光学镜头外环（双层细腻玻璃环）
    let outerRingRadius: CGFloat = 258.0
    ctx.saveGState()
    ctx.setStrokeColor(CGColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 0.28))
    ctx.setLineWidth(14.0)
    ctx.addArc(center: center, radius: outerRingRadius, startAngle: 0, endAngle: .pi * 2, clockwise: false)
    ctx.strokePath()

    ctx.setStrokeColor(CGColor(red: 0.72, green: 1.0, blue: 0.90, alpha: 0.45))
    ctx.setLineWidth(4.0)
    ctx.addArc(center: center, radius: outerRingRadius + 16, startAngle: 0, endAngle: .pi * 2, clockwise: false)
    ctx.strokePath()
    ctx.restoreGState()

    // 4. 6 片精致光学光圈叶片
    let bladeCount = 6
    let apertureOuterR: CGFloat = 236.0
    let apertureInnerR: CGFloat = 86.0

    ctx.saveGState()
    ctx.addArc(center: center, radius: apertureOuterR, startAngle: 0, endAngle: .pi * 2, clockwise: false)
    ctx.clip()

    for i in 0..<bladeCount {
        let baseAngle = CGFloat(i) * (.pi * 2.0 / CGFloat(bladeCount)) + (.pi / 6.0)
        ctx.saveGState()
        ctx.translateBy(x: center.x, y: center.y)
        ctx.rotate(by: baseAngle)

        // 单片光圈几何路径（略带弧度与叶片间隙）
        let bladePath = CGMutablePath()
        bladePath.move(to: CGPoint(x: apertureInnerR * 0.85, y: 12))
        bladePath.addLine(to: CGPoint(x: apertureOuterR + 24, y: 12))
        bladePath.addLine(to: CGPoint(x: apertureOuterR + 24, y: 190))
        bladePath.addQuadCurve(
            to: CGPoint(x: -18, y: apertureInnerR * 1.12),
            control: CGPoint(x: 118, y: 162)
        )
        bladePath.closeSubpath()

        // 叶片半透明玻璃渐变
        let alphaBoost: CGFloat = (i % 2 == 0) ? 0.92 : 0.82
        let bladeColors: [CGColor] = [
            CGColor(red: 0.95, green: 1.00, blue: 0.98, alpha: alphaBoost),
            CGColor(red: 0.76, green: 0.96, blue: 0.90, alpha: alphaBoost * 0.86)
        ]
        ctx.saveGState()
        ctx.addPath(bladePath)
        ctx.clip()
        if let bladeGrad = CGGradient(colorsSpace: colorSpace, colors: bladeColors as CFArray, locations: [0.0, 1.0]) {
            ctx.drawLinearGradient(
                bladeGrad,
                start: CGPoint(x: 0, y: 160),
                end: CGPoint(x: apertureOuterR, y: 0),
                options: [.drawsBeforeStartLocation, .drawsAfterEndLocation]
            )
        }
        ctx.restoreGState()

        // 叶片刃口高光描边
        ctx.addPath(bladePath)
        ctx.setStrokeColor(CGColor(red: 0.05, green: 0.28, blue: 0.26, alpha: 0.32))
        ctx.setLineWidth(8.0)
        ctx.strokePath()

        ctx.restoreGState()
    }
    ctx.restoreGState()

    // 5. 中心合焦光核（微弱光学镀膜反射）
    let coreColors: [CGColor] = [
        CGColor(red: 0.45, green: 1.00, blue: 0.84, alpha: 0.65),
        CGColor(red: 0.14, green: 0.74, blue: 0.62, alpha: 0.22),
        CGColor(red: 0.06, green: 0.30, blue: 0.30, alpha: 0.0)
    ]
    if let coreGrad = CGGradient(colorsSpace: colorSpace, colors: coreColors as CFArray, locations: [0.0, 0.55, 1.0]) {
        ctx.drawRadialGradient(
            coreGrad,
            startCenter: CGPoint(x: 500, y: 526),
            startRadius: 4,
            endCenter: center,
            endRadius: 82,
            options: []
        )
    }

    // 中心合焦圆点
    ctx.saveGState()
    ctx.setFillColor(CGColor(red: 0.96, green: 1.0, blue: 0.98, alpha: 0.95))
    ctx.setShadow(offset: .zero, blur: 16, color: CGColor(red: 0.45, green: 1.0, blue: 0.84, alpha: 0.85))
    ctx.addArc(center: center, radius: 18, startAngle: 0, endAngle: .pi * 2, clockwise: false)
    ctx.fillPath()
    ctx.restoreGState()

    // 6. 四角细腻相机合焦角标（L 形圆角括号）
    let bracketOffset: CGFloat = 292.0
    let bracketArm: CGFloat = 76.0
    let bracketRadius: CGFloat = 22.0

    ctx.saveGState()
    ctx.setStrokeColor(CGColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 0.92))
    ctx.setLineWidth(18.0)
    ctx.setLineCap(.round)
    ctx.setLineJoin(.round)
    ctx.setShadow(offset: .zero, blur: 18, color: CGColor(red: 0.40, green: 1.0, blue: 0.82, alpha: 0.50))

    let corners: [(CGFloat, CGFloat)] = [(-1, 1), (1, 1), (1, -1), (-1, -1)]
    for (sx, sy) in corners {
        let cx = center.x + sx * bracketOffset
        let cy = center.y + sy * bracketOffset
        let p = CGMutablePath()
        p.move(to: CGPoint(x: cx - sx * bracketArm, y: cy))
        p.addArc(
            tangent1End: CGPoint(x: cx, y: cy),
            tangent2End: CGPoint(x: cx, y: cy - sy * bracketArm),
            radius: bracketRadius
        )
        p.addLine(to: CGPoint(x: cx, y: cy - sy * bracketArm))
        ctx.addPath(p)
        ctx.strokePath()
    }
    ctx.restoreGState()

    // 7. 主体内侧液态玻璃高光描边
    ctx.saveGState()
    ctx.addPath(bodyPath)
    ctx.setStrokeColor(CGColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 0.35))
    ctx.setLineWidth(10.0)
    ctx.strokePath()
    ctx.restoreGState()

    ctx.restoreGState() // 解除圆角裁剪
    ctx.restoreGState() // 解除缩放
}

func renderPNG(pixelSize: Int, to url: URL) throws {
    let colorSpace = CGColorSpaceCreateDeviceRGB()
    let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue
    guard let cgContext = CGContext(
        data: nil,
        width: pixelSize,
        height: pixelSize,
        bitsPerComponent: 8,
        bytesPerRow: 0,
        space: colorSpace,
        bitmapInfo: bitmapInfo
    ) else {
        throw NSError(domain: "FocusCullIcon", code: 1, userInfo: [NSLocalizedDescriptionKey: "无法创建位图上下文"])
    }

    cgContext.clear(CGRect(x: 0, y: 0, width: pixelSize, height: pixelSize))
    drawFocusCullIcon(in: cgContext, size: CGFloat(pixelSize))

    guard let cgImage = cgContext.makeImage() else {
        throw NSError(domain: "FocusCullIcon", code: 2, userInfo: [NSLocalizedDescriptionKey: "无法生成位图图像"])
    }

    guard let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else {
        throw NSError(domain: "FocusCullIcon", code: 3, userInfo: [NSLocalizedDescriptionKey: "无法创建 PNG 写入目标"])
    }
    CGImageDestinationAddImage(dest, cgImage, nil)
    guard CGImageDestinationFinalize(dest) else {
        throw NSError(domain: "FocusCullIcon", code: 4, userInfo: [NSLocalizedDescriptionKey: "PNG 写入失败"])
    }
}

let iconSpecs: [(String, Int)] = [
    ("icon_16x16.png", 16),
    ("icon_16x16@2x.png", 32),
    ("icon_32x32.png", 32),
    ("icon_32x32@2x.png", 64),
    ("icon_128x128.png", 128),
    ("icon_128x128@2x.png", 256),
    ("icon_256x256.png", 256),
    ("icon_256x256@2x.png", 512),
    ("icon_512x512.png", 512),
    ("icon_512x512@2x.png", 1024)
]

for (fileName, px) in iconSpecs {
    try renderPNG(pixelSize: px, to: iconsetURL.appendingPathComponent(fileName))
}

let process = Process()
process.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
process.arguments = ["-c", "icns", iconsetURL.path, "-o", icnsOutputURL.path]

let pipe = Pipe()
process.standardError = pipe
try process.run()
process.waitUntilExit()

if process.terminationStatus != 0 {
    let errData = pipe.fileHandleForReading.readDataToEndOfFile()
    let errStr = String(data: errData, encoding: .utf8) ?? "未知错误"
    fputs("iconutil 执行失败：\(errStr)\n", stderr)
    exit(process.terminationStatus)
}

print("已生成应用图标：\(icnsOutputURL.path)")
