#!/usr/bin/env swift
import CoreGraphics
import Foundation
import ImageIO
import Vision

// MARK: - 数据集批量视觉与清晰度初筛工具（Apple Vision + 前景局部梯度能量）
// 用法: swift scripts/dataset/qc_vision.swift <input_candidates.json> <output_qc.json>

struct CandidateItem: Codable {
    let id: String
    let path: String
    let expectedCategory: String   // bird | wildlife | aircraft | other
    let expectedLabel: String      // sharp | soft
    let source: String             // commons_sharp | commons_blur | academic
    let title: String?
    let seedCategory: String?
}

struct QCResultItem: Codable {
    let id: String
    let path: String
    let width: Int
    let height: Int
    let topIdentifiers: [String]
    let matchedCategory: String
    let isNonPhotoArtifact: Bool
    let foregroundCoverage: Double
    let globalSharpnessP95: Double
    let subjectSharpnessP95: Double
    let subjectSharpnessP80: Double
    let passed: Bool
    let rejectReason: String?
}

let repoRoot = URL(fileURLWithPath: "/Users/lee/.gemini/antigravity/scratch/FocusCull")

let nonPhotoKeywords: Set<String> = [
    "diagram", "map", "chart", "text", "document", "illustration", "drawing",
    "painting", "cartoon", "comic", "screenshot", "poster", "sign", "symbol",
    "logo", "stamp", "coin", "skeleton", "skull", "fossil", "bone"
]

let birdKeywords: [String] = [
    "bird", "eagle", "hawk", "kite", "vulture", "owl", "falcon", "heron",
    "crane", "gull", "seagull", "duck", "swan", "parrot", "kingfisher",
    "sparrow", "penguin", "pigeon", "dove", "crow", "raven", "robin",
    "hummingbird", "flamingo", "pelican", "albatross", "stork", "woodpecker",
    "finch", "osprey", "goose", "waterfowl", "songbird", "raptor", "jay",
    "magpie", "beak", "feather", "wing", "plumage", "passerine", "wader",
    "sandpiper", "plover", "tern", "cormorant", "grebe", "puffin", "toucan",
    "hornbill", "bee_eater", "warbler", "thrush", "starling", "swallow", "swift"
]

let aircraftKeywords: [String] = [
    "airplane", "aircraft", "airliner", "warplane", "plane", "jet",
    "bomber", "fighter", "helicopter", "glider", "biplane", "rocket",
    "aviation", "propeller", "airship", "seaplane", "drone", "uav",
    "stealth", "cockpit", "fuselage", "rotorcraft", "monoplane", "airbus", "boeing"
]

let wildlifeKeywords: [String] = [
    "animal", "mammal", "wildlife", "vertebrate", "carnivore", "herbivore",
    "dog", "cat", "horse", "cow", "sheep", "elephant", "bear", "tiger",
    "lion", "fox", "wolf", "deer", "rabbit", "hare", "whale", "dolphin", "monkey",
    "ape", "gorilla", "chimpanzee", "orangutan", "lemur", "zebra", "giraffe",
    "panda", "leopard", "cheetah", "jaguar", "lynx", "cougar", "puma",
    "kangaroo", "wallaby", "koala", "squirrel", "marmot", "chipmunk", "beaver",
    "otter", "seal", "sea_lion", "walrus", "turtle", "tortoise", "crocodile",
    "alligator", "lizard", "iguana", "gecko", "chameleon", "frog", "toad",
    "snake", "butterfly", "moth", "insect", "bee", "wasp", "dragonfly", "beetle",
    "antelope", "gazelle", "impala", "buffalo", "bison", "moose", "elk", "reindeer",
    "camel", "llama", "goat", "ibex", "pig", "boar", "warthog", "rhino", "rhinoceros",
    "hippo", "hippopotamus", "badger", "weasel", "stoat", "raccoon", "red_panda",
    "hedgehog", "bat", "sloth", "armadillo", "meerkat", "mongoose", "hyena"
]

func containsKeyword(_ labels: [(String, Float)], keywords: [String], minConf: Float = 0.04) -> Bool {
    for (rawId, conf) in labels where conf >= minConf {
        let lower = rawId.lowercased().replacingOccurrences(of: "-", with: "_").replacingOccurrences(of: " ", with: "_")
        let tokens = Set(lower.split(separator: "_").map(String.init))
        for kw in keywords {
            if lower == kw || lower.contains(kw) || tokens.contains(kw) || tokens.contains(kw + "s") {
                return true
            }
        }
    }
    return false
}

func decodeCGImage(at url: URL, maxPixel: Int = 1200) -> (CGImage, Int, Int)? {
    guard let src = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
    let props = (CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any]) ?? [:]
    let origW = (props[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue ?? 0
    let origH = (props[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue ?? 0
    let opts: [CFString: Any] = [
        kCGImageSourceCreateThumbnailFromImageAlways: true,
        kCGImageSourceCreateThumbnailWithTransform: true,
        kCGImageSourceThumbnailMaxPixelSize: maxPixel,
        kCGImageSourceShouldCacheImmediately: true
    ]
    guard let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) else { return nil }
    return (cg, origW > 0 ? origW : cg.width, origH > 0 ? origH : cg.height)
}

/// 计算全局和前景遮罩区域的 16x16 块二阶导数（Laplacian）能量分位数
func computeSharpnessMetrics(cgImage: CGImage, maskBuffer: CVPixelBuffer?) -> (globalP95: Double, subjP95: Double, subjP80: Double, fgCoverage: Double) {
    let w = cgImage.width
    let h = cgImage.height
    guard w >= 64, h >= 64 else { return (0, 0, 0, 0) }

    var gray = [UInt8](repeating: 0, count: w * h)
    let cs = CGColorSpaceCreateDeviceGray()
    guard let ctx = CGContext(
        data: &gray,
        width: w,
        height: h,
        bitsPerComponent: 8,
        bytesPerRow: w,
        space: cs,
        bitmapInfo: CGImageAlphaInfo.none.rawValue
    ) else {
        return (0, 0, 0, 0)
    }
    ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: w, height: h))

    // 提取前景 mask（如果可用，兼容 OneComponent32Float 与 OneComponent8）
    var maskGrid: [Bool]? = nil
    var fgCount = 0
    if let pb = maskBuffer {
        CVPixelBufferLockBaseAddress(pb, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
        let mw = CVPixelBufferGetWidth(pb)
        let mh = CVPixelBufferGetHeight(pb)
        let bpr = CVPixelBufferGetBytesPerRow(pb)
        let fmt = CVPixelBufferGetPixelFormatType(pb)
        if let base = CVPixelBufferGetBaseAddress(pb) {
            var grid = [Bool](repeating: false, count: w * h)
            let isFloat = (fmt == kCVPixelFormatType_OneComponent32Float)
            for y in 0..<h {
                let my = min(mh - 1, y * mh / h)
                let rowBase = base.advanced(by: my * bpr)
                if isFloat {
                    let fptr = rowBase.assumingMemoryBound(to: Float32.self)
                    for x in 0..<w {
                        let mx = min(mw - 1, x * mw / w)
                        if fptr[mx] > 0.5 {
                            grid[y * w + x] = true
                            fgCount += 1
                        }
                    }
                } else {
                    let uptr = rowBase.assumingMemoryBound(to: UInt8.self)
                    for x in 0..<w {
                        let mx = min(mw - 1, x * mw / w)
                        if uptr[mx] > 127 {
                            grid[y * w + x] = true
                            fgCount += 1
                        }
                    }
                }
            }
            let cov = Double(fgCount) / Double(w * h)
            if cov >= 0.015 && cov <= 0.92 {
                maskGrid = grid
            }
        }
    }

    let block = 16
    let stride = 12
    var allEnergies: [Double] = []
    var subjEnergies: [Double] = []

    var by = 2
    while by + block < h - 2 {
        var bx = 2
        while bx + block < w - 2 {
            var sumSq: Double = 0
            var sumVal: Double = 0
            var fgInBlock = 0
            let count = Double(block * block)

            for y in by..<(by + block) {
                let rowOff = y * w
                for x in bx..<(bx + block) {
                    let idx = rowOff + x
                    // 3x3 平滑中心近似 + 二阶拉普拉斯算子，抑制单像素噪点
                    let c = Double(gray[idx]) * 4.0
                    let lap = c - Double(gray[idx - 1]) - Double(gray[idx + 1]) - Double(gray[idx - w]) - Double(gray[idx + w])
                    sumVal += lap
                    sumSq += lap * lap
                    if let mg = maskGrid, mg[idx] {
                        fgInBlock += 1
                    }
                }
            }
            let mean = sumVal / count
            let variance = max(0.0, sumSq / count - mean * mean)
            allEnergies.append(variance)

            if maskGrid != nil {
                if Double(fgInBlock) / count >= 0.35 {
                    subjEnergies.append(variance)
                }
            } else {
                // 若无前景 mask，取中心 60% 区域作为主体近似区
                let cx = Double(bx + block / 2) / Double(w)
                let cy = Double(by + block / 2) / Double(h)
                if cx >= 0.2 && cx <= 0.8 && cy >= 0.2 && cy <= 0.8 {
                    subjEnergies.append(variance)
                }
            }
            bx += stride
        }
        by += stride
    }

    func percentile(_ arr: [Double], _ p: Double) -> Double {
        guard !arr.isEmpty else { return 0 }
        let sorted = arr.sorted()
        let idx = min(sorted.count - 1, max(0, Int(Double(sorted.count - 1) * p)))
        return sorted[idx]
    }

    let g95 = percentile(allEnergies, 0.95)
    let useSubj = subjEnergies.isEmpty ? allEnergies : subjEnergies
    let s95 = percentile(useSubj, 0.95)
    let s80 = percentile(useSubj, 0.80)
    let cov = maskGrid != nil ? Double(fgCount) / Double(w * h) : 0.0
    return (g95, s95, s80, cov)
}

func evaluateCandidate(_ item: CandidateItem) -> QCResultItem {
    let url = URL(fileURLWithPath: item.path, relativeTo: repoRoot)
    guard let (cg, origW, origH) = decodeCGImage(at: url, maxPixel: 1024) else {
        return QCResultItem(
            id: item.id, path: item.path, width: 0, height: 0,
            topIdentifiers: [], matchedCategory: "invalid", isNonPhotoArtifact: true,
            foregroundCoverage: 0, globalSharpnessP95: 0, subjectSharpnessP95: 0, subjectSharpnessP80: 0,
            passed: false, rejectReason: "decode_failed"
        )
    }

    let maxDim = max(origW, origH)
    let minDim = min(origW, origH)
    if item.expectedLabel == "sharp" && (maxDim < 1000 || minDim < 500) {
        return QCResultItem(
            id: item.id, path: item.path, width: origW, height: origH,
            topIdentifiers: [], matchedCategory: "low_res", isNonPhotoArtifact: false,
            foregroundCoverage: 0, globalSharpnessP95: 0, subjectSharpnessP95: 0, subjectSharpnessP80: 0,
            passed: false, rejectReason: "resolution_too_low(\(origW)x\(origH))"
        )
    }
    if maxDim < 450 || minDim < 280 {
        return QCResultItem(
            id: item.id, path: item.path, width: origW, height: origH,
            topIdentifiers: [], matchedCategory: "low_res", isNonPhotoArtifact: false,
            foregroundCoverage: 0, globalSharpnessP95: 0, subjectSharpnessP95: 0, subjectSharpnessP80: 0,
            passed: false, rejectReason: "resolution_too_low(\(origW)x\(origH))"
        )
    }

    let classifyReq = VNClassifyImageRequest()
    let animalReq = VNRecognizeAnimalsRequest()
    var maskBuffer: CVPixelBuffer? = nil

    if #available(macOS 14.0, *) {
        let fgReq = VNGenerateForegroundInstanceMaskRequest()
        let handler = VNImageRequestHandler(cgImage: cg, options: [:])
        try? handler.perform([classifyReq, animalReq, fgReq])
        if let obs = fgReq.results?.first {
            maskBuffer = try? obs.generateScaledMaskForImage(forInstances: obs.allInstances, from: handler)
        }
    } else {
        let handler = VNImageRequestHandler(cgImage: cg, options: [:])
        try? handler.perform([classifyReq, animalReq])
    }

    let observations = (classifyReq.results ?? []).filter { $0.confidence >= 0.03 }
    let pairs: [(String, Float)] = observations.map { ($0.identifier, $0.confidence) }
    let topIds = observations.prefix(8).map { String(format: "%@:%.2f", $0.identifier, $0.confidence) }

    // 检查是否为插画/地图/骨骼标本/文字截图
    var isArtifact = false
    for (ident, conf) in pairs.prefix(5) where conf >= 0.32 {
        let lower = ident.lowercased()
        for bad in nonPhotoKeywords {
            if lower == bad || lower.contains(bad + "_") || lower.contains("_" + bad) {
                isArtifact = true
                break
            }
        }
    }

    let hasAnimalBox = !(animalReq.results ?? []).isEmpty
    let isBird = containsKeyword(pairs, keywords: birdKeywords, minConf: 0.05)
    let isAircraft = containsKeyword(pairs, keywords: aircraftKeywords, minConf: 0.05)
    let isWildlife = hasAnimalBox || containsKeyword(pairs, keywords: wildlifeKeywords, minConf: 0.05)

    var detectedCat = "other"
    if item.expectedCategory == "bird" && isBird {
        detectedCat = "bird"
    } else if item.expectedCategory == "aircraft" && isAircraft {
        detectedCat = "aircraft"
    } else if item.expectedCategory == "wildlife" && (isWildlife && !isBird) {
        detectedCat = "wildlife"
    } else if isBird {
        detectedCat = "bird"
    } else if isAircraft {
        detectedCat = "aircraft"
    } else if isWildlife {
        detectedCat = "wildlife"
    }

    let metrics = computeSharpnessMetrics(cgImage: cg, maskBuffer: maskBuffer)

    var passed = true
    var reason: String? = nil

    if isArtifact {
        passed = false
        reason = "non_photo_artifact(\(topIds.prefix(3).joined(separator: ",")))"
    } else if item.expectedLabel == "sharp" {
        // 清晰正样本：核验类别匹配 + 主体清晰度达标
        if item.expectedCategory != "other" && detectedCat != item.expectedCategory {
            passed = false
            reason = "category_mismatch(expected=\(item.expectedCategory),detected=\(detectedCat),top=\(topIds.prefix(3).joined(separator: ",")))"
        } else if metrics.subjP95 < 85.0 && metrics.globalP95 < 110.0 {
            passed = false
            reason = String(format: "sharp_sample_too_soft(subjP95=%.1f,globP95=%.1f)", metrics.subjP95, metrics.globalP95)
        }
    } else if item.expectedLabel == "soft" {
        // 真实模糊负样本：
        // - Erroneous focus adjustment / Out of focus 本身是人工标注的“跑焦/主体失焦背景可能锐利”真实样本，不做背景清晰度误杀；
        // - 其余 Motion blur 分类仅在“前景遮罩明确命中且主体极锐利”时剔除（防追焦摇拍清晰杰作混入负样本）。
        let seedLower = (item.seedCategory ?? "").lowercased()
        let isHumanVerifiedOOF = seedLower.contains("erroneous focus") || seedLower.contains("out of focus")
        if !isHumanVerifiedOOF && metrics.fgCoverage >= 0.05 && metrics.subjP95 > 1200.0 && metrics.subjP80 > 450.0 {
            passed = false
            reason = String(format: "blur_sample_appears_sharp(subjP95=%.1f,subjP80=%.1f)", metrics.subjP95, metrics.subjP80)
        }
    }

    return QCResultItem(
        id: item.id,
        path: item.path,
        width: origW,
        height: origH,
        topIdentifiers: topIds,
        matchedCategory: detectedCat,
        isNonPhotoArtifact: isArtifact,
        foregroundCoverage: metrics.fgCoverage,
        globalSharpnessP95: metrics.globalP95,
        subjectSharpnessP95: metrics.subjP95,
        subjectSharpnessP80: metrics.subjP80,
        passed: passed,
        rejectReason: reason
    )
}

guard CommandLine.arguments.count >= 3 else {
    fputs("Usage: swift qc_vision.swift <candidates.json> <qc_results.json>\n", stderr)
    exit(1)
}

let inURL = URL(fileURLWithPath: CommandLine.arguments[1])
let outURL = URL(fileURLWithPath: CommandLine.arguments[2])

let data = try Data(contentsOf: inURL)
let candidates = try JSONDecoder().decode([CandidateItem].self, from: data)

var results: [QCResultItem] = []
results.reserveCapacity(candidates.count)

for (idx, item) in candidates.enumerated() {
    autoreleasepool {
        let r = evaluateCandidate(item)
        results.append(r)
        if (idx + 1) % 25 == 0 || idx + 1 == candidates.count {
            let passedCount = results.filter { $0.passed }.count
            print("[\(idx + 1)/\(candidates.count)] QC processed, passed=\(passedCount), rejected=\(results.count - passedCount)")
            fflush(stdout)
        }
    }
}

let encoder = JSONEncoder()
encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
let outData = try encoder.encode(results)
try outData.write(to: outURL)
print("Saved QC report to \(outURL.path)")
