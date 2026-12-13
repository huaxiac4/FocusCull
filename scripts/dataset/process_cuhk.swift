#!/usr/bin/env swift
import CoreGraphics
import Foundation
import ImageIO
import Vision

// MARK: - CUHK Blur Detection Dataset 筛选与主体级标注脚本
// 结合 CUHK 像素级 GT 模糊掩码与 Apple Vision 前景实例遮罩，挑出无歧义的：
// 1. 主体确实模糊的真实失焦/运动模糊样本（label = "soft"）
// 2. 主体清晰、背景真实光学虚化（浅景深）的困难正样本（label = "sharp"）

struct AcademicMetaItem: Codable {
    let id: String
    let path: String
    let category: String
    let source: String
    let label: String
    let blur_type: String
    let blur_strength: Double?
    let source_image_id: String
    let width: Int
    let height: Int
    let mask_method: String
    let subject_blur_ratio: Double
    let global_blur_ratio: Double
    let license: String
    let license_url: String
    let author: String
    let source_url: String
}

let birdKw = ["bird", "eagle", "hawk", "duck", "swan", "owl", "gull", "parrot", "pigeon", "heron", "flamingo", "sparrow"]
let aircraftKw = ["airplane", "aircraft", "plane", "jet", "helicopter", "airliner", "aviation"]
let wildlifeKw = ["animal", "mammal", "dog", "cat", "horse", "deer", "bear", "lion", "tiger", "fox", "squirrel", "monkey", "butterfly", "insect", "elephant", "giraffe", "zebra", "cow", "sheep"]

func detectCategory(cgImage: CGImage) -> String {
    let req = VNClassifyImageRequest()
    let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
    try? handler.perform([req])
    let obs = (req.results ?? []).filter { $0.confidence >= 0.08 }
    for o in obs {
        let l = o.identifier.lowercased()
        if birdKw.contains(where: { l.contains($0) }) { return "bird" }
        if aircraftKw.contains(where: { l.contains($0) }) { return "aircraft" }
        if wildlifeKw.contains(where: { l.contains($0) }) { return "wildlife" }
    }
    return "other"
}

func decodeCG(_ url: URL, maxPixel: Int = 1024) -> (CGImage, Int, Int)? {
    guard let src = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
    let props = (CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any]) ?? [:]
    let ow = (props[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue ?? 0
    let oh = (props[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue ?? 0
    let opts: [CFString: Any] = [
        kCGImageSourceCreateThumbnailFromImageAlways: true,
        kCGImageSourceCreateThumbnailWithTransform: true,
        kCGImageSourceThumbnailMaxPixelSize: maxPixel,
        kCGImageSourceShouldCacheImmediately: true
    ]
    guard let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) else { return nil }
    return (cg, ow > 0 ? ow : cg.width, oh > 0 ? oh : cg.height)
}

func loadMaskGray(_ url: URL, targetW: Int, targetH: Int) -> [UInt8]? {
    guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
          let cg = CGImageSourceCreateImageAtIndex(src, 0, nil) else { return nil }
    var buf = [UInt8](repeating: 0, count: targetW * targetH)
    let cs = CGColorSpaceCreateDeviceGray()
    guard let ctx = CGContext(
        data: &buf, width: targetW, height: targetH,
        bitsPerComponent: 8, bytesPerRow: targetW,
        space: cs, bitmapInfo: CGImageAlphaInfo.none.rawValue
    ) else { return nil }
    ctx.draw(cg, in: CGRect(x: 0, y: 0, width: targetW, height: targetH))
    return buf
}

let repoRoot = URL(fileURLWithPath: "/Users/lee/.gemini/antigravity/scratch/FocusCull")
let imgRoot = repoRoot.appendingPathComponent("datasets/academic/cuhk_raw/BlurDatasetImage")
let gtRoot = repoRoot.appendingPathComponent("datasets/academic/cuhk_raw/BlurDatasetGT")
let outImgDir = repoRoot.appendingPathComponent("datasets/academic/cuhk")
let outMetaURL = repoRoot.appendingPathComponent("datasets/metadata/academic_meta.json")

try? FileManager.default.createDirectory(at: outImgDir, withIntermediateDirectories: true)

// 收集所有图片和 GT 掩码（按去扩展名后的 basename 匹配）
func findFiles(in dir: URL, exts: Set<String>) -> [String: URL] {
    var map: [String: URL] = [:]
    guard let e = FileManager.default.enumerator(at: dir, includingPropertiesForKeys: nil) else { return map }
    for case let u as URL in e {
        if exts.contains(u.pathExtension.lowercased()) {
            let stem = u.deletingPathExtension().lastPathComponent
            if !stem.hasPrefix("._") {
                map[stem] = u
            }
        }
    }
    return map
}

let images = findFiles(in: imgRoot, exts: ["jpg", "jpeg"])
let gts = findFiles(in: gtRoot, exts: ["png", "bmp", "jpg"])
let commonStems = Set(images.keys).intersection(Set(gts.keys)).sorted()
print("Found \(commonStems.count) paired CUHK images + GT masks")

struct ScoredCUHK {
    let stem: String
    let srcURL: URL
    let width: Int
    let height: Int
    let label: String
    let blurType: String
    let subjBlurRatio: Double
    let globalBlurRatio: Double
    let category: String
    let maskMethod: String
}

var softCandidates: [ScoredCUHK] = []
var sharpCandidates: [ScoredCUHK] = []

for (i, stem) in commonStems.enumerated() {
    autoreleasepool {
        guard let imgURL = images[stem], let gtURL = gts[stem],
              let (cg, origW, origH) = decodeCG(imgURL, maxPixel: 640),
              max(origW, origH) >= 480 else { return }

        let w = cg.width
        let h = cg.height
        guard let gtGray = loadMaskGray(gtURL, targetW: w, targetH: h) else { return }

        // CUHK GT 掩码约定：白色(>127) = 模糊区域，黑色(<=127) = 清晰区域
        var totalBlurred = 0
        for px in gtGray where px > 127 { totalBlurred += 1 }
        let globalBlurRatio = Double(totalBlurred) / Double(w * h)

        var subjBlurRatio = globalBlurRatio
        var maskMethod = "global_gt"

        if #available(macOS 14.0, *) {
            let fgReq = VNGenerateForegroundInstanceMaskRequest()
            let handler = VNImageRequestHandler(cgImage: cg, options: [:])
            if (try? handler.perform([fgReq])) != nil,
               let obs = fgReq.results?.first,
               !obs.allInstances.isEmpty,
               let pb = try? obs.generateScaledMaskForImage(forInstances: obs.allInstances, from: handler) {
                CVPixelBufferLockBaseAddress(pb, .readOnly)
                let mw = CVPixelBufferGetWidth(pb)
                let mh = CVPixelBufferGetHeight(pb)
                let bpr = CVPixelBufferGetBytesPerRow(pb)
                let fmt = CVPixelBufferGetPixelFormatType(pb)
                let isFloat = (fmt == kCVPixelFormatType_OneComponent32Float)
                var fgTotal = 0
                var fgBlur = 0
                if let base = CVPixelBufferGetBaseAddress(pb) {
                    for y in 0..<h {
                        let my = min(mh - 1, y * mh / h)
                        let rowBase = base.advanced(by: my * bpr)
                        let gtRow = y * w
                        if isFloat {
                            let fptr = rowBase.assumingMemoryBound(to: Float32.self)
                            for x in 0..<w {
                                let mx = min(mw - 1, x * mw / w)
                                if fptr[mx] > 0.5 {
                                    fgTotal += 1
                                    if gtGray[gtRow + x] > 127 { fgBlur += 1 }
                                }
                            }
                        } else {
                            let uptr = rowBase.assumingMemoryBound(to: UInt8.self)
                            for x in 0..<w {
                                let mx = min(mw - 1, x * mw / w)
                                if uptr[mx] > 127 {
                                    fgTotal += 1
                                    if gtGray[gtRow + x] > 127 { fgBlur += 1 }
                                }
                            }
                        }
                    }
                }
                CVPixelBufferUnlockBaseAddress(pb, .readOnly)
                let fgCov = Double(fgTotal) / Double(w * h)
                if fgCov >= 0.012 && fgCov <= 0.85 {
                    subjBlurRatio = Double(fgBlur) / Double(fgTotal)
                    maskMethod = "cuhk_gt_x_vision_fg"
                }
            }
        }

        let isMotion = stem.lowercased().contains("motion")
        let blurType = isMotion ? "real_motion" : "real_defocus"

        // 严格要求必须命中 Vision 前景遮罩，避免把“小清晰主体+大虚化背景”误标为 soft！
        if maskMethod == "cuhk_gt_x_vision_fg" && subjBlurRatio >= 0.85 {
            let cat = detectCategory(cgImage: cg)
            softCandidates.append(ScoredCUHK(
                stem: stem, srcURL: imgURL, width: origW, height: origH,
                label: "soft", blurType: blurType,
                subjBlurRatio: subjBlurRatio, globalBlurRatio: globalBlurRatio,
                category: cat, maskMethod: maskMethod
            ))
        } else if maskMethod == "cuhk_gt_x_vision_fg" && subjBlurRatio <= 0.05 && globalBlurRatio >= 0.30 {
            let cat = detectCategory(cgImage: cg)
            sharpCandidates.append(ScoredCUHK(
                stem: stem, srcURL: imgURL, width: origW, height: origH,
                label: "sharp", blurType: "none",
                subjBlurRatio: subjBlurRatio, globalBlurRatio: globalBlurRatio,
                category: cat, maskMethod: maskMethod
            ))
        }

        if (i + 1) % 200 == 0 || i + 1 == commonStems.count {
            print("[\(i + 1)/\(commonStems.count)] CUHK scanned: soft=\(softCandidates.count), sharp_bokeh=\(sharpCandidates.count)")
            fflush(stdout)
        }
    }
}

// 优先保留包含鸟/动物/飞机的样本，其次按主体模糊/清晰确信度排序，各取最多 120 / 80 张
func sortPriority(_ arr: [ScoredCUHK], preferHighBlur: Bool) -> [ScoredCUHK] {
    arr.sorted { a, b in
        let aPrio = (a.category != "other") ? 1 : 0
        let bPrio = (b.category != "other") ? 1 : 0
        if aPrio != bPrio { return aPrio > bPrio }
        return preferHighBlur ? (a.subjBlurRatio > b.subjBlurRatio) : (a.subjBlurRatio < b.subjBlurRatio)
    }
}

let selected = Array(sortPriority(softCandidates, preferHighBlur: true).prefix(120))
    + Array(sortPriority(sharpCandidates, preferHighBlur: false).prefix(80))

var metaOut: [AcademicMetaItem] = []
for item in selected {
    let itemId = "cuhk_\(item.stem)"
    let relPath = "datasets/academic/cuhk/\(itemId).jpg"
    let dstURL = repoRoot.appendingPathComponent(relPath)
    if !FileManager.default.fileExists(atPath: dstURL.path) {
        try? FileManager.default.copyItem(at: item.srcURL, to: dstURL)
    }
    metaOut.append(AcademicMetaItem(
        id: itemId,
        path: relPath,
        category: item.category,
        source: "academic",
        label: item.label,
        blur_type: item.blurType,
        blur_strength: item.label == "sharp" ? 0.0 : item.subjBlurRatio,
        source_image_id: itemId,
        width: item.width,
        height: item.height,
        mask_method: item.maskMethod,
        subject_blur_ratio: item.subjBlurRatio,
        global_blur_ratio: item.globalBlurRatio,
        license: "Academic research (CUHK Blur Detection Dataset, CVPR 2014)",
        license_url: "http://www.cse.cuhk.edu.hk/~leojia/projects/dblurdetect/",
        author: "Jianping Shi, Li Xu, Jiaya Jia (CUHK)",
        source_url: "http://www.cse.cuhk.edu.hk/~leojia/projects/dblurdetect/"
    ))
}

let enc = JSONEncoder()
enc.outputFormatting = [.prettyPrinted, .sortedKeys]
try enc.encode(metaOut).write(to: outMetaURL)
print("Curated \(metaOut.count) CUHK samples (soft=\(metaOut.filter{$0.label == "soft"}.count), sharp_bokeh=\(metaOut.filter{$0.label == "sharp"}.count)) -> \(outMetaURL.path)")
