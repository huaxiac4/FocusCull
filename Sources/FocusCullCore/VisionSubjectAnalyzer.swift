import CoreGraphics
import CoreVideo
import Foundation
import Vision

// MARK: - Vision + Apple Neural Engine 主体识别与候选框精选

public struct VisionSubjectResult: Sendable {
    public let prediction: SubjectPrediction
    public let preferredRect: FocusRect?
    public let isFacePreferred: Bool
    public let saliencyForegroundEnergy: Double?
    public let saliencyBackgroundEnergy: Double?

    public init(
        prediction: SubjectPrediction,
        preferredRect: FocusRect?,
        isFacePreferred: Bool,
        saliencyForegroundEnergy: Double? = nil,
        saliencyBackgroundEnergy: Double? = nil
    ) {
        self.prediction = prediction
        self.preferredRect = preferredRect
        self.isFacePreferred = isFacePreferred
        self.saliencyForegroundEnergy = saliencyForegroundEnergy
        self.saliencyBackgroundEnergy = saliencyBackgroundEnergy
    }
}

public enum VisionSubjectAnalyzer {
    // 过于泛化的标签，除非没有更具体标签否则跳过
    private static let genericIdentifiers: Set<String> = [
        "animal", "vehicle", "machine", "object", "structure", "outdoor", "indoor",
        "sky", "cloud", "nature", "landscape", "scenery", "background", "text",
        "plant", "tree", "water", "building", "transport", "transportation",
        "mammal", "vertebrate", "wildlife", "creature", "organism", "living_thing"
    ]

    private static let airplaneKeywords: [String] = [
        "airplane", "aircraft", "airliner", "warplane", "plane", "jet",
        "bomber", "fighter", "helicopter", "glider", "biplane", "rocket",
        "aviation", "propeller", "airship", "seaplane", "drone", "uav", "stealth"
    ]

    private static let birdKeywords: [String] = [
        "bird", "eagle", "hawk", "kite", "vulture", "owl", "falcon", "heron",
        "crane", "gull", "seagull", "duck", "swan", "parrot", "kingfisher",
        "sparrow", "penguin", "pigeon", "dove", "crow", "raven", "robin",
        "hummingbird", "flamingo", "pelican", "albatross", "stork", "woodpecker",
        "finch", "osprey", "goose", "waterfowl", "songbird", "raptor", "jay", "magpie"
    ]

    private static let animalKeywords: [String] = [
        "dog", "cat", "horse", "cow", "sheep", "elephant", "bear", "tiger",
        "lion", "fox", "wolf", "deer", "rabbit", "whale", "dolphin", "monkey",
        "ape", "gorilla", "zebra", "giraffe", "panda", "leopard", "cheetah",
        "jaguar", "kangaroo", "koala", "squirrel", "otter", "seal", "turtle",
        "lizard", "frog", "snake", "butterfly", "insect", "bee", "dragonfly",
        "pet", "canine", "feline", "bovine", "equine", "primate", "rodent",
        "antelope", "buffalo", "bison", "moose", "elk", "camel", "goat", "pig"
    ]

    private static let personKeywords: [String] = [
        "person", "people", "human", "man", "woman", "child", "boy", "girl",
        "face", "portrait", "athlete", "runner", "player", "crowd", "pedestrian",
        "skier", "swimmer", "dancer", "singer", "bride", "groom", "baby", "toddler"
    ]

    private static let motorcycleKeywords: [String] = [
        "motorcycle", "motorbike", "moped", "scooter", "motor_scooter",
        "motor scooter", "harley", "chopper", "superbike", "dirt_bike", "dirt bike"
    ]

    private static let bicycleKeywords: [String] = [
        "bicycle", "bike", "mountain_bike", "mountain bike", "tandem",
        "unicycle", "cyclist", "biking", "cycling", "bmx"
    ]

    private static let carKeywords: [String] = [
        "car", "automobile", "taxi", "jeep", "truck", "bus", "van",
        "race_car", "race car", "sports_car", "sports car", "sedan", "suv",
        "coupe", "convertible", "pickup", "limousine", "minivan", "cab",
        "ambulance", "fire_engine", "police_car", "wagon", "hatchback", "formula"
    ]

    /// 将 Vision 分类标签映射到 PhotoSubject
    public static func mapIdentifierToSubject(_ rawIdentifier: String) -> PhotoSubject? {
        let lower = rawIdentifier
            .lowercased()
            .replacingOccurrences(of: "-", with: "_")
            .replacingOccurrences(of: " ", with: "_")
        let tokens = Set(lower.split { $0 == "_" || $0 == "," }.map(String.init))

        func matches(_ keywords: [String]) -> Bool {
            for rawKw in keywords {
                let kw = rawKw.replacingOccurrences(of: " ", with: "_")
                if lower == kw {
                    return true
                }
                if kw.contains("_") {
                    if lower.contains(kw) {
                        return true
                    }
                } else if tokens.contains(kw) || tokens.contains(kw + "s") || tokens.contains(kw + "es") {
                    return true
                }
            }
            return false
        }

        // 先匹配更具体的类别（注意 motorcycle 优先于 bicycle/car，避免 bike 歧义）
        if matches(airplaneKeywords) { return .airplane }
        if matches(birdKeywords) { return .bird }
        if matches(motorcycleKeywords) { return .motorcycle }
        if matches(bicycleKeywords) { return .bicycle }
        if matches(carKeywords) { return .car }
        if matches(animalKeywords) { return .animal }
        if matches(personKeywords) { return .person }
        return nil
    }

    /// 在共享的解码 CGImage 上执行 Vision 主体分类、检测与显著性分析，并用局部焦点块筛选最合焦的主体框
    public static func analyze(
        cgImage: CGImage,
        focusBlocks: [FocusBlockSample],
        options: FocusAnalyzerOptions
    ) -> VisionSubjectResult? {
        let classifyReq = VNClassifyImageRequest()
        let faceReq = VNDetectFaceRectanglesRequest()
        let humanReq = VNDetectHumanRectanglesRequest()
        humanReq.upperBodyOnly = false
        let animalReq = VNRecognizeAnimalsRequest()
        let objectnessReq = VNGenerateObjectnessBasedSaliencyImageRequest()
        let attentionReq = VNGenerateAttentionBasedSaliencyImageRequest()

        let handler = VNImageRequestHandler(cgImage: cgImage, orientation: .up, options: [:])
        do {
            try handler.perform([classifyReq, faceReq, humanReq, animalReq, objectnessReq, attentionReq])
        } catch {
            // 如果某些请求在特定系统或图像上失败，尝试仅运行基础分类与人脸检测
            do {
                try handler.perform([classifyReq, faceReq])
            } catch {
                return nil
            }
        }

        // 1. 提取分类观测
        let classifications = (classifyReq.results ?? []).sorted { $0.confidence > $1.confidence }

        // 2. 提取人脸框
        let faceRects: [FocusRect] = (faceReq.results ?? [])
            .map { FocusRect.fromVisionBoundingBox($0.boundingBox) }
            .filter { $0.area > 0.001 }

        // 3. 提取人体框
        let humanRects: [FocusRect] = (humanReq.results ?? [])
            .map { FocusRect.fromVisionBoundingBox($0.boundingBox) }
            .filter { $0.area > 0.004 }

        // 4. 提取动物框与标签
        var animalRects: [FocusRect] = []
        var animalLabels: [(String, Double)] = []
        for obs in animalReq.results ?? [] {
            let rect = FocusRect.fromVisionBoundingBox(obs.boundingBox)
            if rect.area > 0.002 {
                animalRects.append(rect)
            }
            for label in obs.labels {
                animalLabels.append((label.identifier, Double(label.confidence)))
            }
        }

        // 5. 提取显著物体框、像素级显著性掩膜与注意力框
        var objectnessRects: [FocusRect] = []
        var saliencyFG: Double?
        var saliencyBG: Double?
        if let obs = objectnessReq.results?.first {
            if let objects = obs.salientObjects {
                objectnessRects = objects
                    .map { FocusRect.fromVisionBoundingBox($0.boundingBox) }
                    .filter { $0.area > 0.004 }
            }
            let maskEnergies = extractSaliencyMaskEnergies(
                observation: obs,
                salientRects: objectnessRects,
                blocks: focusBlocks
            )
            saliencyFG = maskEnergies.foreground
            saliencyBG = maskEnergies.background
        }

        var attentionRects: [FocusRect] = []
        if let obs = attentionReq.results?.first, let objects = obs.salientObjects {
            attentionRects = objects
                .map { FocusRect.fromVisionBoundingBox($0.boundingBox) }
                .filter { $0.area > 0.004 }
        }

        // --- 规则判定主体类别 ---
        let prominentFaces = faceRects.filter { $0.area >= 0.02 }
        var chosenPrediction = classifySubject(
            classifications: classifications,
            animalLabels: animalLabels,
            hasProminentFace: !prominentFaces.isEmpty,
            hasHumans: !humanRects.isEmpty
        )

        // 人脸面积 >= 2% 时优先判定为人物
        if !prominentFaces.isEmpty {
            let bestFaceConf = max(0.85, chosenPrediction.subject == .person ? chosenPrediction.confidence : 0.88)
            chosenPrediction = SubjectPrediction(subject: .person, confidence: bestFaceConf, identifier: "face")
        }

        // --- 候选框筛选与局部焦点块重评分 ---
        let imageW = max(1, cgImage.width)
        let imageH = max(1, cgImage.height)

        // 人脸优先（当检测到显著人脸或判定为人物且有人脸框时）
        if !faceRects.isEmpty && (chosenPrediction.subject == .person || !prominentFaces.isEmpty) {
            let candidates = prominentFaces.isEmpty ? faceRects : prominentFaces
            if let bestFace = pickSharpestCandidate(
                from: candidates,
                blocks: focusBlocks,
                imageWidth: imageW,
                imageHeight: imageH,
                options: options,
                tightenLargeAttention: false
            ) {
                return VisionSubjectResult(
                    prediction: chosenPrediction,
                    preferredRect: bestFace,
                    isFacePreferred: true,
                    saliencyForegroundEnergy: saliencyFG,
                    saliencyBackgroundEnergy: saliencyBG
                )
            }
        }

        if options.legacyBaselineMode {
            // v1.6 基线原始行为：混合 objectness 与 attention 框并选最锐候选框
            var candidates: [FocusRect] = []
            switch chosenPrediction.subject {
            case .person:
                candidates.append(contentsOf: faceRects)
                candidates.append(contentsOf: humanRects)
            case .animal:
                candidates.append(contentsOf: animalRects)
                candidates.append(contentsOf: objectnessRects)
            default:
                candidates.append(contentsOf: objectnessRects)
                candidates.append(contentsOf: animalRects)
            }
            candidates.append(contentsOf: attentionRects)

            let normalizedCandidates: [FocusRect] = candidates.compactMap { rect in
                if rect.area > 0.30 {
                    return tightenLargeRegion(rect, blocks: focusBlocks, imageWidth: imageW, imageHeight: imageH)
                }
                return rect
            }

            let bestRect = pickSharpestCandidate(
                from: normalizedCandidates,
                blocks: focusBlocks,
                imageWidth: imageW,
                imageHeight: imageH,
                options: options,
                tightenLargeAttention: false
            )

            return VisionSubjectResult(
                prediction: chosenPrediction,
                preferredRect: bestRect,
                isFacePreferred: false,
                saliencyForegroundEnergy: saliencyFG,
                saliencyBackgroundEnergy: saliencyBG
            )
        }

        // 改进主体候选框策略：分层优先选择实体检测框（face / animal / human / objectness），
        // 避免在「主体失焦、背景锐利」时被 attentionRects 或大框收紧跳到锐利背景树枝上。
        var primaryCandidates: [FocusRect] = []
        switch chosenPrediction.subject {
        case .person:
            primaryCandidates.append(contentsOf: faceRects)
            primaryCandidates.append(contentsOf: humanRects)
            if primaryCandidates.isEmpty {
                primaryCandidates.append(contentsOf: objectnessRects)
            }
        case .animal, .bird:
            if !animalRects.isEmpty {
                primaryCandidates.append(contentsOf: animalRects)
            }
            if primaryCandidates.isEmpty {
                primaryCandidates.append(contentsOf: objectnessRects)
            }
        default:
            primaryCandidates.append(contentsOf: objectnessRects)
            if primaryCandidates.isEmpty {
                primaryCandidates.append(contentsOf: animalRects)
            }
        }

        let bestRect: FocusRect?
        if !primaryCandidates.isEmpty {
            // 仅对面积 > 65% 的近全屏泛化框做适度收紧，保留真实大主体框以准确测量失焦主体
            let adjusted = primaryCandidates.map { rect -> FocusRect in
                if rect.area > 0.65 {
                    return tightenLargeRegion(rect, blocks: focusBlocks, imageWidth: imageW, imageHeight: imageH) ?? rect
                }
                return rect
            }
            bestRect = pickSharpestCandidate(
                from: adjusted,
                blocks: focusBlocks,
                imageWidth: imageW,
                imageHeight: imageH,
                options: options,
                tightenLargeAttention: false
            )
        } else {
            // 仅当实体检测与 objectness 均未检出候选框时，回退使用 attention 显著框
            let fallbackAttention = attentionRects.compactMap { rect -> FocusRect? in
                if rect.area > 0.30 {
                    return tightenLargeRegion(rect, blocks: focusBlocks, imageWidth: imageW, imageHeight: imageH)
                }
                return rect
            }
            bestRect = pickSharpestCandidate(
                from: fallbackAttention,
                blocks: focusBlocks,
                imageWidth: imageW,
                imageHeight: imageH,
                options: options,
                tightenLargeAttention: false
            )
        }

        return VisionSubjectResult(
            prediction: chosenPrediction,
            preferredRect: bestRect,
            isFacePreferred: false,
            saliencyForegroundEnergy: saliencyFG,
            saliencyBackgroundEnergy: saliencyBG
        )
    }

    // MARK: - 分类决策

    private static func classifySubject(
        classifications: [VNClassificationObservation],
        animalLabels: [(String, Double)],
        hasProminentFace: Bool,
        hasHumans: Bool
    ) -> SubjectPrediction {
        let minConfidence = 0.22
        let specificThreshold = 0.25

        var specificMatch: SubjectPrediction?
        var personMatch: SubjectPrediction?
        var fallbackOther: SubjectPrediction?

        // 先检查 VNRecognizeAnimalsRequest 的高置信度结果
        if let topAnimal = animalLabels.max(by: { $0.1 < $1.1 }), topAnimal.1 >= 0.45 {
            let mapped = mapIdentifierToSubject(topAnimal.0) ?? .animal
            specificMatch = SubjectPrediction(subject: mapped, confidence: topAnimal.1, identifier: topAnimal.0)
        }

        for obs in classifications.prefix(15) {
            let conf = Double(obs.confidence)
            if conf < minConfidence { break }
            let idNormalized = obs.identifier
                .lowercased()
                .replacingOccurrences(of: "-", with: "_")
                .replacingOccurrences(of: " ", with: "_")

            // 跳过过于泛化的标签
            if genericIdentifiers.contains(idNormalized) {
                continue
            }

            if let mapped = mapIdentifierToSubject(obs.identifier) {
                if mapped == .person {
                    if personMatch == nil {
                        personMatch = SubjectPrediction(subject: .person, confidence: conf, identifier: obs.identifier)
                    }
                } else if conf >= specificThreshold {
                    // 具体类别优先于泛化的 people 标签
                    if specificMatch == nil || conf > specificMatch!.confidence + 0.08 {
                        specificMatch = SubjectPrediction(subject: mapped, confidence: conf, identifier: obs.identifier)
                    }
                }
            } else if fallbackOther == nil && conf >= 0.35 {
                fallbackOther = SubjectPrediction(subject: .other, confidence: conf, identifier: obs.identifier)
            }
        }

        if hasProminentFace {
            return SubjectPrediction(
                subject: .person,
                confidence: max(0.85, personMatch?.confidence ?? 0.85),
                identifier: "face"
            )
        }

        if let specificMatch {
            return specificMatch
        }

        if let personMatch, personMatch.confidence >= 0.30 || hasHumans {
            return personMatch
        }

        if hasHumans {
            return SubjectPrediction(subject: .person, confidence: 0.60, identifier: "human")
        }

        if let fallbackOther {
            return fallbackOther
        }

        return SubjectPrediction(subject: .unknown, confidence: 0.0, identifier: "")
    }

    // MARK: - 候选框清晰度择优与大框收紧

    /// 用局部焦点块对候选框逐一重评分，选出真正合焦的主体框
    private static func pickSharpestCandidate(
        from candidates: [FocusRect],
        blocks: [FocusBlockSample],
        imageWidth: Int,
        imageHeight: Int,
        options: FocusAnalyzerOptions,
        tightenLargeAttention: Bool
    ) -> FocusRect? {
        guard !candidates.isEmpty else { return nil }
        guard !blocks.isEmpty else { return candidates.first }

        var bestRect: FocusRect?
        var bestScore: Double = -1

        for rawRect in candidates {
            let rect = (tightenLargeAttention && rawRect.area > 0.30)
                ? (tightenLargeRegion(rawRect, blocks: blocks, imageWidth: imageWidth, imageHeight: imageHeight) ?? rawRect)
                : rawRect

            if let rescored = FocusBlockScoring.rescoreInRegion(
                region: rect,
                blocks: blocks,
                topFraction: options.topFraction,
                directionalWeight: options.directionalWeight
            ) {
                if rescored.score > bestScore {
                    bestScore = rescored.score
                    bestRect = rect
                }
            } else {
                // 若候选框太小不足 3 块，取与该框相交的最强单块混合得分（与 rescoreInRegion 同量纲）
                let overlapping = blocks.filter { rect.intersects($0.rect) }
                let localPeak = overlapping.map {
                    FocusBlockScoring.blendedScore(
                        isotropicPeak: $0.energy,
                        directionalPeak: $0.directional,
                        directionalWeight: options.directionalWeight
                    )
                }.max() ?? 0
                if localPeak > bestScore {
                    bestScore = localPeak
                    bestRect = rect
                }
            }
        }

        return bestRect ?? candidates.first
    }

    /// 将面积 > 30% 的大范围注意力/显著性框收紧到该框内最清晰的局部块区域
    public static func tightenLargeRegion(
        _ region: FocusRect,
        blocks: [FocusBlockSample],
        imageWidth: Int,
        imageHeight: Int
    ) -> FocusRect? {
        let inside = blocks.filter {
            region.contains(x: $0.rect.midX, y: $0.rect.midY)
        }
        guard !inside.isEmpty else { return nil }
        return FocusBlockScoring.computeFocusRect(
            from: inside,
            imageWidth: imageWidth,
            imageHeight: imageHeight
        )
    }

    /// 从 VNSaliencyImageObservation 像素级显著性图（Float32 68x68）提取前景核心块与背景块清晰度，
    /// 彻底规避矩形边界框四角混入高频背景树枝导致的“主体糊背景清”漏判
    private static func extractSaliencyMaskEnergies(
        observation: VNSaliencyImageObservation,
        salientRects: [FocusRect],
        blocks: [FocusBlockSample]
    ) -> (foreground: Double?, background: Double?) {
        guard !blocks.isEmpty else { return (nil, nil) }
        let pb = observation.pixelBuffer
        guard CVPixelBufferGetPixelFormatType(pb) == kCVPixelFormatType_OneComponent32Float else {
            return (nil, nil)
        }

        CVPixelBufferLockBaseAddress(pb, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }

        let w = CVPixelBufferGetWidth(pb)
        let h = CVPixelBufferGetHeight(pb)
        let bytesPerRow = CVPixelBufferGetBytesPerRow(pb)
        guard w > 0, h > 0, let baseAddr = CVPixelBufferGetBaseAddress(pb) else {
            return (nil, nil)
        }

        func readSaliency(normX: Double, normY: Double, flipY: Bool) -> Double {
            let cx = min(w - 1, max(0, Int(normX * Double(w))))
            let yCoord = flipY ? (1.0 - normY) : normY
            let cy = min(h - 1, max(0, Int(yCoord * Double(h))))
            let rowPtr = baseAddr.advanced(by: cy * bytesPerRow).assumingMemoryBound(to: Float.self)
            let v = Double(rowPtr[cx])
            return v.isFinite ? min(1.0, max(0.0, v)) : 0.0
        }

        // 自动校验 CVPixelBuffer 行方向与左上角归一化坐标 FocusRect 是否一致
        var useFlipY = false
        if let firstRect = salientRects.first, abs(firstRect.midY - 0.5) > 0.08 {
            let directVal = readSaliency(normX: firstRect.midX, normY: firstRect.midY, flipY: false)
            let flippedVal = readSaliency(normX: firstRect.midX, normY: firstRect.midY, flipY: true)
            if flippedVal > directVal + 0.05 {
                useFlipY = true
            }
        }

        var maxSal: Double = 0
        var blockSal: [(energy: Double, sal: Double)] = []
        blockSal.reserveCapacity(blocks.count)

        for b in blocks where b.energy.isFinite {
            let s = readSaliency(normX: b.rect.midX, normY: b.rect.midY, flipY: useFlipY)
            if s > maxSal { maxSal = s }
            blockSal.append((max(0.0, b.energy), s))
        }

        guard maxSal > 0.05 else { return (nil, nil) }

        let fgThreshold = max(0.20, maxSal * 0.45)
        let bgThreshold = min(0.12, maxSal * 0.18)

        let fgEnergies = blockSal.filter { $0.sal >= fgThreshold }.map(\.energy).sorted(by: >)
        let bgEnergies = blockSal.filter { $0.sal <= bgThreshold }.map(\.energy).sorted(by: >)

        var fgScore: Double?
        if !fgEnergies.isEmpty {
            // 取前景核心块前 20% 均值：既能捕捉合焦主体的眼睛/羽毛细节，又不会被个别边缘像素污染
            let k = max(1, Int(ceil(Double(fgEnergies.count) * 0.20)))
            fgScore = fgEnergies.prefix(k).reduce(0.0, +) / Double(k)
        }

        var bgScore: Double?
        if !bgEnergies.isEmpty {
            let k = max(1, Int(ceil(Double(bgEnergies.count) * 0.05)))
            bgScore = bgEnergies.prefix(k).reduce(0.0, +) / Double(k)
        }

        return (fgScore, bgScore)
    }
}
