#!/usr/bin/env swift
import CoreGraphics
import CoreImage
import Foundation
import ImageIO
import UniformTypeIdentifiers
import Vision

// MARK: - FocusCull 合成连拍组生成器（Swift + CoreImage + Vision 前景遮罩）
// 用法: swift scripts/dataset/generate_synthetics.swift <sharp_inputs.json> <output_synthetics.json>

struct SharpInput: Codable {
    let id: String
    let path: String
    let category: String
    let license: String
    let license_url: String?
    let author: String
    let source_url: String
}

struct SyntheticFrameMeta: Codable {
    let id: String
    let path: String
    let category: String
    let source: String
    let label: String
    let blur_type: String
    let blur_strength: Double
    let burst_id: String
    let burst_rank: Int
    let burst_size: Int
    let frame_index: Int
    let source_image_id: String
    let width: Int
    let height: Int
    let file_bytes: Int
    let exif_datetime: String
    let mask_method: String?
    let license: String
    let license_url: String?
    let author: String
    let source_url: String
}

struct SeededRNG {
    var state: UInt64
    init(seed: UInt64) {
        self.state = seed == 0 ? 0x9E3779B97F4A7C15 : seed
    }
    mutating func nextUInt64() -> UInt64 {
        state = state &* 6364136223846793005 &+ 1442695040888963407
        return state
    }
    mutating func nextDouble() -> Double {
        return Double(nextUInt64() >> 11) / Double(1 << 53)
    }
    mutating func nextRange(_ lo: Double, _ hi: Double) -> Double {
        return lo + (hi - lo) * nextDouble()
    }
}

func stableHash(_ s: String) -> UInt64 {
    var h: UInt64 = 14695981039346656037
    for b in s.utf8 {
        h ^= UInt64(b)
        h = h &* 1099511628211
    }
    return h
}

func decodeUprightImage(at url: URL, maxPixel: Int = 1920) -> CGImage? {
    guard let src = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
    let opts: [CFString: Any] = [
        kCGImageSourceCreateThumbnailFromImageAlways: true,
        kCGImageSourceCreateThumbnailWithTransform: true,
        kCGImageSourceThumbnailMaxPixelSize: maxPixel,
        kCGImageSourceShouldCacheImmediately: true
    ]
    return CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary)
}

func applyDiscBlur(_ input: CIImage, radius: Double) -> CIImage {
    let extent = input.extent
    let clamped = input.clampedToExtent()
    guard let f = CIFilter(name: "CIDiscBlur") else { return input }
    f.setValue(clamped, forKey: kCIInputImageKey)
    f.setValue(radius, forKey: kCIInputRadiusKey)
    return (f.outputImage ?? input).cropped(to: extent)
}

func applyMotionBlur(_ input: CIImage, radius: Double, angle: Double) -> CIImage {
    let extent = input.extent
    let clamped = input.clampedToExtent()
    guard let f = CIFilter(name: "CIMotionBlur") else { return input }
    f.setValue(clamped, forKey: kCIInputImageKey)
    f.setValue(radius, forKey: kCIInputRadiusKey)
    f.setValue(angle, forKey: kCIInputAngleKey)
    return (f.outputImage ?? input).cropped(to: extent)
}

func applyCameraShake(_ input: CIImage, r1: Double, a1: Double, r2: Double, a2: Double) -> CIImage {
    let extent = input.extent
    let p1 = applyMotionBlur(input, radius: r1, angle: a1)
    let p2 = applyMotionBlur(input, radius: r2, angle: a2)
        .transformed(by: CGAffineTransform(translationX: 1.8, y: -1.4))
        .clampedToExtent()
        .cropped(to: extent)
    // 50/50 混合两段小角度轨迹，模拟按快门瞬间的非线性手抖
    guard let blend = CIFilter(name: "CIDissolveTransition") else { return p1 }
    blend.setValue(p1, forKey: kCIInputImageKey)
    blend.setValue(p2, forKey: kCIInputTargetImageKey)
    blend.setValue(0.5, forKey: kCIInputTimeKey)
    return (blend.outputImage ?? p1).cropped(to: extent)
}

func applyHighISOSoft(_ input: CIImage, blurRadius: Double, noiseIntensity: Double) -> CIImage {
    let extent = input.extent
    // 先轻度散焦，再叠加高 ISO 传感器噪点（真实模拟高感失焦：噪点锐利但主体失焦）
    let blurred = applyDiscBlur(input, radius: blurRadius)
    guard let noiseGen = CIFilter(name: "CIRandomGenerator")?.outputImage?.cropped(to: extent) else {
        return blurred
    }
    // 将随机噪点转换为柔化的亮色混合噪声
    let softNoise = noiseGen.applyingFilter("CIGaussianBlur", parameters: [kCIInputRadiusKey: 0.45]).cropped(to: extent)
    let scaledNoise = softNoise.applyingFilter("CIColorMatrix", parameters: [
        "inputRVector": CIVector(x: noiseIntensity, y: 0, z: 0, w: 0),
        "inputGVector": CIVector(x: 0, y: noiseIntensity, z: 0, w: 0),
        "inputBVector": CIVector(x: 0, y: 0, z: noiseIntensity, w: 0),
        "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 1),
        "inputBiasVector": CIVector(x: 0.5 - noiseIntensity * 0.5, y: 0.5 - noiseIntensity * 0.5, z: 0.5 - noiseIntensity * 0.5, w: 0)
    ])
    guard let overlay = CIFilter(name: "CIOverlayBlendMode") else { return blurred }
    overlay.setValue(scaledNoise, forKey: kCIInputImageKey)
    overlay.setValue(blurred, forKey: kCIInputBackgroundImageKey)
    return (overlay.outputImage ?? blurred).cropped(to: extent)
}

func generateForegroundMaskCIImage(cgImage: CGImage) -> (CIImage, String) {
    let w = cgImage.width
    let h = cgImage.height
    let extent = CGRect(x: 0, y: 0, width: w, height: h)

    // 1. 优先使用 macOS 14+ Vision 前景实例遮罩（VNGenerateForegroundInstanceMaskRequest）
    if #available(macOS 14.0, *) {
        let req = VNGenerateForegroundInstanceMaskRequest()
        let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
        if (try? handler.perform([req])) != nil,
           let obs = req.results?.first,
           !obs.allInstances.isEmpty,
           let maskPB = try? obs.generateScaledMaskForImage(forInstances: obs.allInstances, from: handler) {
            // 检查有效前景占比（兼容 OneComponent32Float 与 OneComponent8）
            CVPixelBufferLockBaseAddress(maskPB, .readOnly)
            let mw = CVPixelBufferGetWidth(maskPB)
            let mh = CVPixelBufferGetHeight(maskPB)
            let bpr = CVPixelBufferGetBytesPerRow(maskPB)
            let fmt = CVPixelBufferGetPixelFormatType(maskPB)
            let isFloat = (fmt == kCVPixelFormatType_OneComponent32Float)
            var fgPixels = 0
            if let base = CVPixelBufferGetBaseAddress(maskPB) {
                let step = max(1, min(mw, mh) / 128)
                var sampled = 0
                var y = 0
                while y < mh {
                    let rowBase = base.advanced(by: y * bpr)
                    var x = 0
                    if isFloat {
                        let fptr = rowBase.assumingMemoryBound(to: Float32.self)
                        while x < mw {
                            if fptr[x] > 0.5 { fgPixels += 1 }
                            sampled += 1
                            x += step
                        }
                    } else {
                        let uptr = rowBase.assumingMemoryBound(to: UInt8.self)
                        while x < mw {
                            if uptr[x] > 127 { fgPixels += 1 }
                            sampled += 1
                            x += step
                        }
                    }
                    y += step
                }
                CVPixelBufferUnlockBaseAddress(maskPB, .readOnly)
                let cov = sampled > 0 ? Double(fgPixels) / Double(sampled) : 0.0
                if cov >= 0.015 && cov <= 0.90 {
                    var maskCI = CIImage(cvPixelBuffer: maskPB)
                    if maskCI.extent.width != extent.width || maskCI.extent.height != extent.height {
                        let sx = extent.width / max(1, maskCI.extent.width)
                        let sy = extent.height / max(1, maskCI.extent.height)
                        maskCI = maskCI.transformed(by: CGAffineTransform(scaleX: sx, y: sy))
                    }
                    // 略微膨胀并羽化边缘，确保主体轮廓完全柔和且过渡自然
                    let dilated = maskCI.clampedToExtent()
                        .applyingFilter("CIMorphologyMaximum", parameters: [kCIInputRadiusKey: 3.0])
                        .applyingFilter("CIGaussianBlur", parameters: [kCIInputRadiusKey: 5.0])
                        .cropped(to: extent)
                    return (dilated, "vision_fg_mask")
                }
            } else {
                CVPixelBufferUnlockBaseAddress(maskPB, .readOnly)
            }
        }
    }

    // 2. 兜底：使用 Vision 注意力显著性框生成羽化椭圆遮罩
    var salBox = CGRect(x: 0.25, y: 0.25, width: 0.5, height: 0.5)
    let salReq = VNGenerateAttentionBasedSaliencyImageRequest()
    let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
    if (try? handler.perform([salReq])) != nil,
       let obs = salReq.results?.first,
       let firstObj = obs.salientObjects?.first {
        salBox = firstObj.boundingBox
    }

    let cs = CGColorSpaceCreateDeviceGray()
    if let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w, space: cs, bitmapInfo: CGImageAlphaInfo.none.rawValue) {
        ctx.setFillColor(gray: 0.0, alpha: 1.0)
        ctx.fill(extent)
        ctx.setFillColor(gray: 1.0, alpha: 1.0)
        let ellipseRect = CGRect(
            x: salBox.origin.x * CGFloat(w),
            y: salBox.origin.y * CGFloat(h),
            width: salBox.size.width * CGFloat(w),
            height: salBox.size.height * CGFloat(h)
        ).insetBy(dx: -CGFloat(w) * 0.02, dy: -CGFloat(h) * 0.02)
        ctx.fillEllipse(in: ellipseRect)
        if let maskCG = ctx.makeImage() {
            let maskCI = CIImage(cgImage: maskCG)
                .clampedToExtent()
                .applyingFilter("CIGaussianBlur", parameters: [kCIInputRadiusKey: 18.0])
                .cropped(to: extent)
            return (maskCI, "saliency_fallback")
        }
    }

    return (CIImage(color: .white).cropped(to: extent), "full_fallback")
}

func applySubjectSoftBgSharp(_ input: CIImage, cgImage: CGImage, blurRadius: Double, motionRadius: Double, angle: Double) -> (CIImage, String) {
    let extent = input.extent
    let (maskCI, method) = generateForegroundMaskCIImage(cgImage: cgImage)
    let softFg = applyMotionBlur(applyDiscBlur(input, radius: blurRadius), radius: motionRadius, angle: angle)
    guard let blend = CIFilter(name: "CIBlendWithMask") else {
        return (softFg, method)
    }
    blend.setValue(softFg, forKey: kCIInputImageKey)
    blend.setValue(input, forKey: kCIInputBackgroundImageKey)
    blend.setValue(maskCI, forKey: kCIInputMaskImageKey)
    return ((blend.outputImage ?? softFg).cropped(to: extent), method)
}

func saveJPEGWithExif(
    ciImage: CIImage,
    context: CIContext,
    to url: URL,
    exifDateBase: String,
    subsec: String,
    quality: Double = 0.82
) -> Int? {
    guard let cgOut = context.createCGImage(ciImage, from: ciImage.extent) else { return nil }
    try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    guard let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil) else {
        return nil
    }
    let props: [CFString: Any] = [
        kCGImageDestinationLossyCompressionQuality: quality,
        kCGImagePropertyExifDictionary: [
            kCGImagePropertyExifDateTimeOriginal: exifDateBase,
            kCGImagePropertyExifSubsecTimeOriginal: subsec,
            kCGImagePropertyExifDateTimeDigitized: exifDateBase,
            kCGImagePropertyExifSubsecTimeDigitized: subsec
        ],
        kCGImagePropertyTIFFDictionary: [
            kCGImagePropertyTIFFDateTime: exifDateBase,
            kCGImagePropertyTIFFSoftware: "FocusCull Synthetic Burst Generator 1.0"
        ]
    ]
    CGImageDestinationAddImage(dest, cgOut, props as CFDictionary)
    guard CGImageDestinationFinalize(dest) else { return nil }
    let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
    return (attrs?[.size] as? NSNumber)?.intValue ?? 0
}

func formatBurstBaseDate(burstIndex: Int) -> String {
    // 起始时间 2026-05-01 06:00:00，每组连拍间隔 60 秒，确保组间绝不被误合并
    var comps = DateComponents()
    comps.calendar = Calendar(identifier: .gregorian)
    comps.timeZone = TimeZone(secondsFromGMT: 0)
    comps.year = 2026
    comps.month = 5
    comps.day = 1
    comps.hour = 6
    comps.minute = 0
    comps.second = 0
    let start = comps.date ?? Date(timeIntervalSince1970: 1777615200)
    let dt = start.addingTimeInterval(Double(burstIndex) * 60.0)
    let fmt = DateFormatter()
    fmt.locale = Locale(identifier: "en_US_POSIX")
    fmt.timeZone = TimeZone(secondsFromGMT: 0)
    fmt.dateFormat = "yyyy:MM:dd HH:mm:ss"
    return fmt.string(from: dt)
}

// MARK: - 主流程

guard CommandLine.arguments.count >= 3 else {
    fputs("Usage: swift generate_synthetics.swift <sharp_inputs.json> <output_synthetics.json>\n", stderr)
    exit(1)
}

let repoRoot = URL(fileURLWithPath: "/Users/lee/.gemini/antigravity/scratch/FocusCull")
let inURL = URL(fileURLWithPath: CommandLine.arguments[1])
let outURL = URL(fileURLWithPath: CommandLine.arguments[2])

let inputs = try JSONDecoder().decode([SharpInput].self, from: Data(contentsOf: inURL))

// 加载已生成的增量缓存，避免重复渲染
var existingBySource: [String: [SyntheticFrameMeta]] = [:]
if let prevData = try? Data(contentsOf: outURL),
   let prevList = try? JSONDecoder().decode([SyntheticFrameMeta].self, from: prevData) {
    for item in prevList {
        existingBySource[item.source_image_id, default: []].append(item)
    }
}

let lock = NSLock()
var allFrames: [SyntheticFrameMeta] = []
var processedCount = 0
var skippedCount = 0
let sem = DispatchSemaphore(value: 4)
let group = DispatchGroup()
let queue = DispatchQueue(label: "focuscull.synth", attributes: .concurrent)

for (idx, item) in inputs.enumerated() {
    // 若已完整生成 8 帧且磁盘文件均存在，直接复用
    if let prevFrames = existingBySource[item.id], prevFrames.count == 8 {
        let allExist = prevFrames.allSatisfy {
            FileManager.default.fileExists(atPath: URL(fileURLWithPath: $0.path, relativeTo: repoRoot).path)
        }
        if allExist {
            lock.lock()
            allFrames.append(contentsOf: prevFrames)
            skippedCount += 1
            processedCount += 1
            lock.unlock()
            continue
        }
    }

    sem.wait()
    group.enter()
    queue.async {
        defer {
            sem.signal()
            group.leave()
        }
        autoreleasepool {
            let srcURL = URL(fileURLWithPath: item.path, relativeTo: repoRoot)
            guard let cg = decodeUprightImage(at: srcURL, maxPixel: 1920) else {
                fputs("Failed to decode \(item.path)\n", stderr)
                return
            }
            let ciContext = CIContext(options: [.useSoftwareRenderer: false])
            let baseCI = CIImage(cgImage: cg)
            let w = cg.width
            let h = cg.height
            let scale = Double(max(w, h)) / 1920.0
            var rng = SeededRNG(seed: stableHash(item.id))

            struct VariantSpec {
                let blurType: String
                let label: String
                let strength: Double
                let rank: Int
                let image: CIImage
                let maskMethod: String?
            }

            let ang1 = rng.nextRange(0.0, Double.pi)
            let ang2 = rng.nextRange(0.0, Double.pi)
            let shakeAng = rng.nextRange(0.0, Double.pi)

            let (subjSoftImg, maskMethod) = applySubjectSoftBgSharp(
                baseCI,
                cgImage: cg,
                blurRadius: rng.nextRange(7.8, 10.2) * scale,
                motionRadius: rng.nextRange(2.0, 3.2) * scale,
                angle: ang2
            )

            var variants: [VariantSpec] = [
                VariantSpec(
                    blurType: "none", label: "sharp", strength: 0.0, rank: 1,
                    image: baseCI, maskMethod: nil
                ),
                VariantSpec(
                    blurType: "defocus_light", label: "soft", strength: 0.25, rank: 2,
                    image: applyDiscBlur(baseCI, radius: rng.nextRange(2.5, 3.3) * scale), maskMethod: nil
                ),
                VariantSpec(
                    blurType: "high_iso_soft", label: "soft", strength: 0.35, rank: 3,
                    image: applyHighISOSoft(baseCI, blurRadius: rng.nextRange(3.2, 4.2) * scale, noiseIntensity: rng.nextRange(0.14, 0.20)),
                    maskMethod: nil
                ),
                VariantSpec(
                    blurType: "camera_shake", label: "soft", strength: 0.45, rank: 4,
                    image: applyCameraShake(baseCI, r1: rng.nextRange(4.8, 6.2) * scale, a1: shakeAng, r2: rng.nextRange(3.2, 4.4) * scale, a2: shakeAng + 0.42),
                    maskMethod: nil
                ),
                VariantSpec(
                    blurType: "subject_soft_bg_sharp", label: "soft", strength: 0.60, rank: 5,
                    image: subjSoftImg, maskMethod: maskMethod
                ),
                VariantSpec(
                    blurType: "defocus_medium", label: "soft", strength: 0.65, rank: 6,
                    image: applyDiscBlur(baseCI, radius: rng.nextRange(6.8, 8.4) * scale), maskMethod: nil
                ),
                VariantSpec(
                    blurType: "motion_blur", label: "soft", strength: 0.80, rank: 7,
                    image: applyMotionBlur(baseCI, radius: rng.nextRange(11.5, 16.5) * scale, angle: ang1),
                    maskMethod: nil
                ),
                VariantSpec(
                    blurType: "defocus_heavy", label: "soft", strength: 1.00, rank: 8,
                    image: applyDiscBlur(baseCI, radius: rng.nextRange(14.5, 18.0) * scale), maskMethod: nil
                )
            ]

            // Fisher-Yates 确定性打乱帧顺序
            for i in stride(from: variants.count - 1, through: 1, by: -1) {
                let j = Int(rng.nextUInt64() % UInt64(i + 1))
                variants.swapAt(i, j)
            }

            let burstId = "syn_\(item.id)"
            let dateBase = formatBurstBaseDate(burstIndex: idx)
            var burstFrames: [SyntheticFrameMeta] = []

            for (fIdx, v) in variants.enumerated() {
                let frameNo = fIdx + 1
                let subsec = String(format: "%03d", fIdx * 100) // 0.0s, 0.1s, ..., 0.7s
                let frameId = String(format: "%@_f%02d", burstId, frameNo)
                let relPath = "datasets/synthetic/\(item.category)/\(frameId).jpg"
                let absURL = URL(fileURLWithPath: relPath, relativeTo: repoRoot)

                if let bytes = saveJPEGWithExif(
                    ciImage: v.image,
                    context: ciContext,
                    to: absURL,
                    exifDateBase: dateBase,
                    subsec: subsec,
                    quality: 0.82
                ) {
                    burstFrames.append(SyntheticFrameMeta(
                        id: frameId,
                        path: relPath,
                        category: item.category,
                        source: "synthetic",
                        label: v.label,
                        blur_type: v.blurType,
                        blur_strength: v.strength,
                        burst_id: burstId,
                        burst_rank: v.rank,
                        burst_size: variants.count,
                        frame_index: frameNo,
                        source_image_id: item.id,
                        width: w,
                        height: h,
                        file_bytes: bytes,
                        exif_datetime: "\(dateBase).\(subsec)",
                        mask_method: v.maskMethod,
                        license: item.license,
                        license_url: item.license_url,
                        author: item.author,
                        source_url: item.source_url
                    ))
                }
            }

            lock.lock()
            allFrames.append(contentsOf: burstFrames)
            processedCount += 1
            if processedCount % 15 == 0 || processedCount == inputs.count {
                print("[\(processedCount)/\(inputs.count)] Synthesized bursts (reused=\(skippedCount), frames=\(allFrames.count))")
                fflush(stdout)
            }
            lock.unlock()
        }
    }
}

group.wait()

allFrames.sort { $0.id < $1.id }
let encoder = JSONEncoder()
encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
try encoder.encode(allFrames).write(to: outURL)
print("Done! Total synthetic frames: \(allFrames.count) -> \(outURL.path)")
