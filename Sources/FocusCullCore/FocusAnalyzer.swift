import Foundation

// MARK: - 单张照片合焦分析器（解码 + Metal/CPU + Vision + 主体区域重评分）

public enum FocusAnalyzer {
    /// 分析单张照片，绝不抛出未捕获异常；失败时返回带 errorMessage 的 PhotoAnalysis
    public static func analyze(
        url: URL,
        options: FocusAnalyzerOptions = FocusAnalyzerOptions()
    ) -> PhotoAnalysis {
        let standardized = url.standardizedFileURL
        let fileName = standardized.lastPathComponent
        let fileSize = (try? standardized.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init) ?? 0

        do {
            // 1. 单次解码，共享给清晰度分析与 Vision 主体识别
            let decoded = try ImageDecoder.decodeForAnalysis(url: standardized, maxPixel: options.analysisMaxPixel)
            guard let gray = ImageDecoder.makeGrayscaleBuffer(from: decoded.cgImage) else {
                return failedAnalysis(
                    url: standardized,
                    fileName: fileName,
                    fileSize: decoded.fileSize,
                    captureDate: decoded.captureDate,
                    pixelWidth: decoded.pixelWidth,
                    pixelHeight: decoded.pixelHeight,
                    message: "灰度转换失败"
                )
            }

            // 2. 清晰度分块计算（优先 Metal GPU，不可用或失败时回退 CPU）
            let backend: FocusBackend
            let rawBlocks: [(x: Int, y: Int, w: Int, h: Int, varX: Double, varY: Double)]

            if options.useMetal,
               let metalBlocks = MetalFocusEngine.shared.computeBlockVariances(
                   pixels: gray.pixels,
                   width: gray.width,
                   height: gray.height,
                   blockSize: options.blockSize,
                   blockStride: options.blockStride
               ) {
                backend = .metal
                rawBlocks = metalBlocks
            } else {
                backend = .cpu
                let blurred = FocusBlockScoring.binomialBlur3x3(
                    pixels: gray.pixels,
                    width: gray.width,
                    height: gray.height
                )
                rawBlocks = FocusBlockScoring.computeBlockVariancesCPU(
                    blurred: blurred,
                    width: gray.width,
                    height: gray.height,
                    blockSize: options.blockSize,
                    blockStride: options.blockStride
                )
            }

            // 3. 全局清晰度汇总与局部合焦框
            let summary = FocusBlockScoring.summarize(
                rawBlocks: rawBlocks,
                imageWidth: gray.width,
                imageHeight: gray.height,
                options: options
            )

            var finalRawScore = summary.rawScore
            var finalIsoScore = summary.isotropicScore
            var finalDirScore = summary.directionalScore
            var finalFocusRect = summary.focusRect
            var subjectPrediction: SubjectPrediction?
            var detectedSubjectRect: FocusRect?
            var subjectSharpness: Double?
            var backgroundSharpness: Double?
            var saliencyFG: Double?
            var saliencyBG: Double?

            // 4. Vision 主体识别 + 主体区域重评分（共享 decoded.cgImage，无重复解码）
            if options.enableSubjectDetection {
                if let visionResult = VisionSubjectAnalyzer.analyze(
                    cgImage: decoded.cgImage,
                    focusBlocks: summary.blocks,
                    options: options
                ) {
                    subjectPrediction = visionResult.prediction
                    detectedSubjectRect = visionResult.preferredRect
                    saliencyFG = visionResult.saliencyForegroundEnergy
                    saliencyBG = visionResult.saliencyBackgroundEnergy

                    if let subjectRect = visionResult.preferredRect,
                       let rescored = FocusBlockScoring.rescoreInRegion(
                           region: subjectRect,
                           blocks: summary.blocks,
                           topFraction: options.topFraction,
                           directionalWeight: options.directionalWeight
                       ) {
                        subjectSharpness = rescored.score
                        let outside = summary.blocks.filter { !subjectRect.intersects($0.rect) }
                        if !outside.isEmpty {
                            let bgRes = FocusBlockScoring.scoreBlocks(
                                outside,
                                topFraction: max(0.05, options.topFraction),
                                directionalWeight: options.directionalWeight
                            )
                            backgroundSharpness = bgRes.blended
                        } else {
                            backgroundSharpness = saliencyBG
                        }

                        finalRawScore = FocusBlockScoring.blendGlobalAndSubject(
                            globalScore: summary.rawScore,
                            subjectScore: rescored.score,
                            subjectWeight: options.subjectFocusWeight
                        )
                        finalIsoScore = FocusBlockScoring.blendGlobalAndSubject(
                            globalScore: summary.isotropicScore,
                            subjectScore: rescored.isotropicPeak,
                            subjectWeight: options.subjectFocusWeight
                        )
                        finalDirScore = FocusBlockScoring.blendGlobalAndSubject(
                            globalScore: summary.directionalScore,
                            subjectScore: rescored.directionalPeak,
                            subjectWeight: options.subjectFocusWeight
                        )

                        // 人脸优先显示人脸合焦框；其他主体若清晰度足够则收紧到主体内的合焦块
                        if visionResult.isFacePreferred {
                            finalFocusRect = subjectRect
                        } else if let tightened = FocusBlockScoring.computeFocusRect(
                            from: rescored.matchingBlocks,
                            imageWidth: gray.width,
                            imageHeight: gray.height
                        ) {
                            finalFocusRect = tightened
                        }
                    } else if visionResult.isFacePreferred, let faceRect = visionResult.preferredRect {
                        finalFocusRect = faceRect
                    }
                }
            }

            // 5. 多尺度锐度与全向各向同性辅助统计 + 嵌入式轻量合焦分类器
            var auxiliaryMetrics: FocusAuxiliaryMetrics?
            var focusProbability: Double?
            var rankingScore = finalRawScore

            if !options.legacyBaselineMode {
                let detail = FocusClassifier.computeMultiScaleAndDiagonalStats(
                    pixels: gray.pixels,
                    width: gray.width,
                    height: gray.height,
                    blocks: summary.blocks,
                    subjectRect: detectedSubjectRect
                )
                auxiliaryMetrics = FocusAuxiliaryMetrics(
                    globalMediumGradient: detail.globalMedGrad,
                    globalDiagonalIsotropy: detail.globalDiagIso,
                    globalIntensityStd: detail.intensityStd,
                    madNoiseSigma: detail.madNoiseSigma,
                    saliencyForegroundEnergy: saliencyFG,
                    saliencyBackgroundEnergy: saliencyBG,
                    subjectMediumGradient: detail.subjectMedGrad,
                    subjectMinIsotropy: detail.subjectMinIso,
                    rawGlobalFocusRect: summary.focusRect
                )
            }

            var analysis = PhotoAnalysis(
                url: standardized,
                fileName: fileName,
                fileSize: decoded.fileSize,
                captureDate: decoded.captureDate,
                pixelWidth: decoded.pixelWidth,
                pixelHeight: decoded.pixelHeight,
                rawScore: finalRawScore,
                isotropicScore: finalIsoScore,
                directionalScore: finalDirScore,
                backend: backend,
                focusRect: finalFocusRect,
                subject: subjectPrediction,
                analyzedWidth: gray.width,
                analyzedHeight: gray.height,
                focusBlocks: summary.blocks,
                errorMessage: nil,
                globalRawScore: summary.rawScore,
                subjectRect: detectedSubjectRect,
                focusProbability: nil,
                rankingScore: rankingScore,
                subjectSharpness: subjectSharpness,
                backgroundSharpness: backgroundSharpness,
                auxiliaryMetrics: auxiliaryMetrics
            )

            if options.useClassifier && !options.legacyBaselineMode {
                let features = FocusClassifier.extractFeatures(from: analysis, auxiliary: auxiliaryMetrics)
                let prob = FocusClassifier.predictProbability(features: features)
                focusProbability = prob
                rankingScore = FocusClassifier.computeRankingScore(
                    probability: prob,
                    effectiveSharpness: finalRawScore,
                    features: features
                )
                analysis.focusProbability = focusProbability
                analysis.rankingScore = rankingScore
            }

            return analysis
        } catch {
            return failedAnalysis(
                url: standardized,
                fileName: fileName,
                fileSize: fileSize,
                captureDate: nil,
                pixelWidth: 0,
                pixelHeight: 0,
                message: error.localizedDescription
            )
        }
    }

    /// 当用户仅修改评分权重参数（方向模糊权重、峰值比例、边缘裁剪、主体权重）时，
    /// 直接复用已有 focusBlocks 快速重算，无需重新解码图像
    public static func recomputeFromCachedBlocks(
        _ analysis: PhotoAnalysis,
        options: FocusAnalyzerOptions
    ) -> PhotoAnalysis {
        guard !analysis.isFailed, !analysis.focusBlocks.isEmpty else {
            return analysis
        }

        let trim = min(max(0.0, options.edgeTrim), 0.25)
        let activeBlocks: [FocusBlockSample]
        if trim > 0 {
            let filtered = analysis.focusBlocks.filter { b in
                b.rect.midX >= trim && b.rect.midX <= (1.0 - trim) &&
                b.rect.midY >= trim && b.rect.midY <= (1.0 - trim)
            }
            activeBlocks = filtered.isEmpty ? analysis.focusBlocks : filtered
        } else {
            activeBlocks = analysis.focusBlocks
        }

        let (globalIso, globalDir, globalScore) = FocusBlockScoring.scoreBlocks(
            activeBlocks,
            topFraction: options.topFraction,
            directionalWeight: options.directionalWeight
        )

        var updated = analysis
        updated.globalRawScore = globalScore
        updated.isotropicScore = globalIso
        updated.directionalScore = globalDir
        updated.rawScore = globalScore
        updated.subjectSharpness = nil
        updated.backgroundSharpness = nil

        if options.enableSubjectDetection,
           let subjectRect = analysis.subjectRect,
           let rescored = FocusBlockScoring.rescoreInRegion(
               region: subjectRect,
               blocks: analysis.focusBlocks,
               topFraction: options.topFraction,
               directionalWeight: options.directionalWeight
           ) {
            updated.subjectSharpness = rescored.score
            let outside = analysis.focusBlocks.filter { !subjectRect.intersects($0.rect) }
            if !outside.isEmpty {
                updated.backgroundSharpness = FocusBlockScoring.scoreBlocks(
                    outside,
                    topFraction: max(0.05, options.topFraction),
                    directionalWeight: options.directionalWeight
                ).blended
            }
            updated.rawScore = FocusBlockScoring.blendGlobalAndSubject(
                globalScore: globalScore,
                subjectScore: rescored.score,
                subjectWeight: options.subjectFocusWeight
            )
            updated.isotropicScore = FocusBlockScoring.blendGlobalAndSubject(
                globalScore: globalIso,
                subjectScore: rescored.isotropicPeak,
                subjectWeight: options.subjectFocusWeight
            )
            updated.directionalScore = FocusBlockScoring.blendGlobalAndSubject(
                globalScore: globalDir,
                subjectScore: rescored.directionalPeak,
                subjectWeight: options.subjectFocusWeight
            )
        }

        if options.useClassifier && !options.legacyBaselineMode {
            let features = FocusClassifier.extractFeatures(from: updated, auxiliary: updated.auxiliaryMetrics)
            let prob = FocusClassifier.predictProbability(features: features)
            updated.focusProbability = prob
            updated.rankingScore = FocusClassifier.computeRankingScore(
                probability: prob,
                effectiveSharpness: updated.rawScore,
                features: features
            )
        } else {
            updated.focusProbability = nil
            updated.rankingScore = updated.rawScore
        }

        return updated
    }

    private static func failedAnalysis(
        url: URL,
        fileName: String,
        fileSize: Int64,
        captureDate: Date?,
        pixelWidth: Int,
        pixelHeight: Int,
        message: String
    ) -> PhotoAnalysis {
        PhotoAnalysis(
            url: url,
            fileName: fileName,
            fileSize: fileSize,
            captureDate: captureDate,
            pixelWidth: pixelWidth,
            pixelHeight: pixelHeight,
            rawScore: 0,
            isotropicScore: 0,
            directionalScore: 0,
            backend: .failed,
            focusRect: nil,
            subject: nil,
            analyzedWidth: 0,
            analyzedHeight: 0,
            focusBlocks: [],
            errorMessage: message
        )
    }
}
