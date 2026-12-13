import CoreGraphics
import FocusCullCore
import Foundation
import ImageIO
import UniformTypeIdentifiers
import XCTest

final class FocusCullCoreTests: XCTestCase {

    // 1. FocusBlockScoring.combined / directional 计算
    func testCombinedAndDirectionalCalculation() {
        let combined = FocusBlockScoring.combined(varianceX: 100.0, varianceY: 400.0)
        XCTAssertEqual(combined, 500.0, accuracy: 1e-6)

        let directional = FocusBlockScoring.directional(varianceX: 100.0, varianceY: 400.0)
        XCTAssertEqual(directional, 200.0, accuracy: 1e-6)

        // 负值保护
        XCTAssertEqual(FocusBlockScoring.combined(varianceX: -5, varianceY: 10), 10.0, accuracy: 1e-6)
        XCTAssertEqual(FocusBlockScoring.directional(varianceX: -5, varianceY: 10), 0.0, accuracy: 1e-6)
    }

    // 2. 方向模糊惩罚：各向同性清晰块得分应明显高于相同总能量但单向模糊的块
    func testDirectionalBlurPenalty() {
        // 总能量均为 1000
        let isotropicScore = FocusBlockScoring.blendedScore(
            isotropicPeak: FocusBlockScoring.combined(varianceX: 500, varianceY: 500),
            directionalPeak: FocusBlockScoring.directional(varianceX: 500, varianceY: 500),
            directionalWeight: 0.45
        )
        // 单向运动模糊：水平清晰 990，垂直拖影 10
        let motionBlurScore = FocusBlockScoring.blendedScore(
            isotropicPeak: FocusBlockScoring.combined(varianceX: 990, varianceY: 10),
            directionalPeak: FocusBlockScoring.directional(varianceX: 990, varianceY: 10),
            directionalWeight: 0.45
        )
        XCTAssertGreaterThan(isotropicScore, motionBlurScore * 1.2)
    }

    // 3. focusRect 定位：应精确包围高能量局部区域
    func testFocusRectLocalization() {
        var blocks: [FocusBlockSample] = []
        // 10x10 网格，在 (0.6, 0.3) 附近放置高清晰度块
        for row in 0..<10 {
            for col in 0..<10 {
                let rect = FocusRect(x: Double(col) * 0.1, y: Double(row) * 0.1, width: 0.1, height: 0.1)
                let isHot = (col == 6 || col == 7) && (row == 3 || row == 4)
                let energy = isHot ? 1000.0 : 20.0
                blocks.append(FocusBlockSample(rect: rect, energy: energy, directional: energy * 0.5))
            }
        }

        let focusRect = FocusBlockScoring.computeFocusRect(from: blocks, imageWidth: 1000, imageHeight: 800)
        XCTAssertNotNil(focusRect)
        if let r = focusRect {
            XCTAssertGreaterThanOrEqual(r.x, 0.0)
            XCTAssertGreaterThanOrEqual(r.y, 0.0)
            XCTAssertLessThanOrEqual(r.maxX, 1.0)
            XCTAssertLessThanOrEqual(r.maxY, 1.0)
            XCTAssertTrue(r.contains(x: 0.7, y: 0.4))
            XCTAssertLessThan(r.width, 0.6)
            XCTAssertLessThan(r.height, 0.6)
        }
    }

    // 4. focusRect 防全屏框收缩机制
    func testFocusRectPreventsFullscreenBox() {
        var blocks: [FocusBlockSample] = []
        // 全图均匀高纹理（常见于整面砖墙或密集草地），测试是否触发 >78% 紧凑收缩
        for row in 0..<10 {
            for col in 0..<10 {
                let rect = FocusRect(x: Double(col) * 0.1, y: Double(row) * 0.1, width: 0.1, height: 0.1)
                let energy = (row == 5 && col == 5) ? 1000.0 : 950.0
                blocks.append(FocusBlockSample(rect: rect, energy: energy, directional: energy * 0.5))
            }
        }

        let focusRect = FocusBlockScoring.computeFocusRect(from: blocks, imageWidth: 1000, imageHeight: 1000)
        XCTAssertNotNil(focusRect)
        if let r = focusRect {
            XCTAssertLessThanOrEqual(r.width, 0.78)
            XCTAssertLessThanOrEqual(r.height, 0.78)
            XCTAssertTrue(r.contains(x: 0.55, y: 0.55))
        }
    }

    // 5. 主体区域重评分：背景锐利但主体失焦时，主体加权应显著拉低总分
    func testSubjectRegionRescoring() {
        var blocks: [FocusBlockSample] = []
        for row in 0..<10 {
            for col in 0..<10 {
                let rect = FocusRect(x: Double(col) * 0.1, y: Double(row) * 0.1, width: 0.1, height: 0.1)
                // 主体在中央 (0.3...0.7, 0.3...0.7) 但严重失焦，背景角落非常锐利
                let isSubject = (3...6).contains(col) && (3...6).contains(row)
                let energy = isSubject ? 50.0 : 1200.0
                blocks.append(FocusBlockSample(rect: rect, energy: energy, directional: energy * 0.5))
            }
        }

        let subjectBox = FocusRect(x: 0.3, y: 0.3, width: 0.4, height: 0.4)
        let (_, _, globalScore) = FocusBlockScoring.scoreBlocks(blocks, topFraction: 0.05, directionalWeight: 0.45)
        let rescored = FocusBlockScoring.rescoreInRegion(
            region: subjectBox,
            blocks: blocks,
            topFraction: 0.05,
            directionalWeight: 0.45
        )
        XCTAssertNotNil(rescored)
        let blended = FocusBlockScoring.blendGlobalAndSubject(
            globalScore: globalScore,
            subjectScore: rescored?.score,
            subjectWeight: 0.65
        )
        XCTAssertLessThan(blended, globalScore * 0.5)
    }

    // 6. 主体框不足 3 个块时应回退（返回 nil）
    func testSubjectRescoringRequiresAtLeastThreeBlocks() {
        let blocks = [
            FocusBlockSample(rect: FocusRect(x: 0.1, y: 0.1, width: 0.1, height: 0.1), energy: 100, directional: 50),
            FocusBlockSample(rect: FocusRect(x: 0.8, y: 0.8, width: 0.1, height: 0.1), energy: 200, directional: 100)
        ]
        let tinySubject = FocusRect(x: 0.1, y: 0.1, width: 0.08, height: 0.08)
        XCTAssertNil(FocusBlockScoring.rescoreInRegion(region: tinySubject, blocks: blocks))
    }

    // 7. 批量 p90 归一化（含单张边界）
    func testBatchP90Normalization() {
        let rawScores = [100.0, 200.0, 300.0, 400.0, 500.0, 600.0, 700.0, 800.0, 900.0, 1000.0]
        let (norm, p90, maxRaw) = BatchScorer.normalize(rawScores: rawScores)
        XCTAssertEqual(maxRaw, 1000.0, accuracy: 1e-6)
        XCTAssertEqual(p90, 910.0, accuracy: 1e-6)
        XCTAssertEqual(norm.last!, 100.0, accuracy: 1e-6)
        XCTAssertEqual(norm.first!, 100.0 * 100.0 / 910.0, accuracy: 1e-4)

        // 单张照片也可正常归一化为 100
        let (singleNorm, singleP90, _) = BatchScorer.normalize(rawScores: [350.0])
        XCTAssertEqual(singleP90, 350.0, accuracy: 1e-6)
        XCTAssertEqual(singleNorm, [100.0])
    }

    // 8. 双峰 gap 自动阈值检测
    func testBimodalGapAutoThreshold() {
        // 明显双峰：失焦组 15..25，合焦组 75..95，最大 gap = 50 >= 24
        let scores = [15.0, 18.0, 22.0, 25.0, 75.0, 82.0, 88.0, 95.0]
        let threshold = BatchScorer.computeBaseAutoThreshold(normalizedScores: scores)
        XCTAssertEqual(threshold, 50.0, accuracy: 1e-6)

        // 偏低双峰：失焦 8..16，合焦 58..85，最大 gap = 42，中点 = 37
        let lowBimodal = [8.0, 12.0, 16.0, 58.0, 72.0, 85.0]
        let lowThreshold = BatchScorer.computeBaseAutoThreshold(normalizedScores: lowBimodal)
        XCTAssertEqual(lowThreshold, 37.0, accuracy: 1e-6)

        // 单峰连续分布无大 gap -> 回退 50
        let unimodal = [45.0, 50.0, 55.0, 60.0, 65.0, 70.0]
        XCTAssertEqual(BatchScorer.computeBaseAutoThreshold(normalizedScores: unimodal), 50.0, accuracy: 1e-6)
    }

    // 9. 自动阈值上限（最多疑似失焦比例）
    func testMaxBlurFractionCap() {
        // 10 张照片，7 张在 20..40，3 张在 80..100，若不设上限 baseAutoThreshold 会把 70% 标为失焦
        let scores = [20.0, 22.0, 25.0, 28.0, 30.0, 35.0, 38.0, 82.0, 90.0, 100.0]
        let base = BatchScorer.computeBaseAutoThreshold(normalizedScores: scores)
        XCTAssertGreaterThan(base, 50.0)

        let capped = BatchScorer.applyMaxBlurCap(
            baseAutoThreshold: base,
            normalizedScores: scores,
            maxBlurFraction: 0.45
        )
        XCTAssertLessThan(capped, base)
        let blurryCount = scores.filter { $0 < capped }.count
        XCTAssertLessThanOrEqual(Double(blurryCount) / Double(scores.count), 0.5)
    }

    // 10. 灵敏度偏移与整组清晰度偏低提示
    func testSensitivityBiasAndLowSharpnessDetection() {
        let lowAnalyses = [
            makeDummyAnalysis(name: "a.jpg", raw: 40),
            makeDummyAnalysis(name: "b.jpg", raw: 95)
        ]
        let balanced = BatchScorer.evaluate(analyses: lowAnalyses, sensitivity: .balanced)
        let relaxed = BatchScorer.evaluate(analyses: lowAnalyses, sensitivity: .relaxed)
        let strict = BatchScorer.evaluate(analyses: lowAnalyses, sensitivity: .strict)

        XCTAssertTrue(balanced.isLowSharpnessBatch)
        XCTAssertEqual(relaxed.effectiveThreshold, max(0, balanced.cappedAutoThreshold - 8.0), accuracy: 1e-6)
        XCTAssertEqual(strict.effectiveThreshold, min(100, balanced.cappedAutoThreshold + 8.0), accuracy: 1e-6)
    }

    // 11. 格式识别：HIF / HEIC / RAW / JPEG / 未知非图片
    func testFormatRecognition() throws {
        XCTAssertEqual(PhotoScanner.formatKind(for: URL(fileURLWithPath: "/tmp/IMG_001.HIF")), .hifHeic)
        XCTAssertEqual(PhotoScanner.formatKind(for: URL(fileURLWithPath: "/tmp/IMG_002.heic")), .hifHeic)
        XCTAssertEqual(PhotoScanner.formatKind(for: URL(fileURLWithPath: "/tmp/IMG_003.CR3")), .raw)
        XCTAssertEqual(PhotoScanner.formatKind(for: URL(fileURLWithPath: "/tmp/IMG_004.ARW")), .raw)
        XCTAssertEqual(PhotoScanner.formatKind(for: URL(fileURLWithPath: "/tmp/IMG_005.NEF")), .raw)
        XCTAssertEqual(PhotoScanner.formatKind(for: URL(fileURLWithPath: "/tmp/IMG_006.jpg")), .jpeg)
        XCTAssertTrue(PhotoScanner.isRAW(URL(fileURLWithPath: "/tmp/shot.RAF")))
        XCTAssertFalse(PhotoScanner.isRAW(URL(fileURLWithPath: "/tmp/shot.HIF")))

        // 测试未知扩展名但内容为合法 PNG 时通过 ImageIO 兜底识别
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("FocusCullScanTest_\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let customExtURL = tempDir.appendingPathComponent("camera_sample.newcam")
        try writeSyntheticCheckerboardPNG(to: customExtURL, width: 128, height: 128, sharp: true)

        let textURL = tempDir.appendingPathComponent("readme.txt")
        try "hello".write(to: textURL, atomically: true, encoding: .utf8)

        let scan = PhotoScanner.scan(folder: tempDir, recursive: false)
        XCTAssertEqual(scan.urls.count, 1)
        XCTAssertEqual(scan.urls.first?.lastPathComponent, "camera_sample.newcam")
        XCTAssertEqual(scan.skippedCount, 1)
    }

    // 12. Metal 与 CPU 回退数学一致性测试
    func testMetalAndCPUConsistency() {
        let w = 256
        let h = 192
        var pixels = [UInt8](repeating: 0, count: w * h)
        for y in 0..<h {
            for x in 0..<w {
                let checker = ((x / 4) + (y / 4)) % 2 == 0 ? 220 : 35
                pixels[y * w + x] = UInt8(checker)
            }
        }

        let blurred = FocusBlockScoring.binomialBlur3x3(pixels: pixels, width: w, height: h)
        let cpuBlocks = FocusBlockScoring.computeBlockVariancesCPU(
            blurred: blurred,
            width: w,
            height: h,
            blockSize: 32,
            blockStride: 24
        )

        if MetalFocusEngine.shared.isAvailable,
           let metalBlocks = MetalFocusEngine.shared.computeBlockVariances(
               pixels: pixels,
               width: w,
               height: h,
               blockSize: 32,
               blockStride: 24
           ) {
            XCTAssertEqual(cpuBlocks.count, metalBlocks.count)
            for (c, m) in zip(cpuBlocks, metalBlocks) {
                XCTAssertEqual(c.x, m.x)
                XCTAssertEqual(c.y, m.y)
                XCTAssertEqual(c.varX, m.varX, accuracy: max(0.5, c.varX * 0.005))
                XCTAssertEqual(c.varY, m.varY, accuracy: max(0.5, c.varY * 0.005))
            }
        }
    }

    // 13. Vision 主体标签映射规则
    func testVisionSubjectMapping() {
        XCTAssertEqual(VisionSubjectAnalyzer.mapIdentifierToSubject("airliner"), .airplane)
        XCTAssertEqual(VisionSubjectAnalyzer.mapIdentifierToSubject("fighter_jet"), .airplane)
        XCTAssertEqual(VisionSubjectAnalyzer.mapIdentifierToSubject("bald_eagle"), .bird)
        XCTAssertEqual(VisionSubjectAnalyzer.mapIdentifierToSubject("kingfisher"), .bird)
        XCTAssertEqual(VisionSubjectAnalyzer.mapIdentifierToSubject("golden_retriever_dog"), .animal)
        XCTAssertEqual(VisionSubjectAnalyzer.mapIdentifierToSubject("motorcycle"), .motorcycle)
        XCTAssertEqual(VisionSubjectAnalyzer.mapIdentifierToSubject("mountain_bike"), .bicycle)
        XCTAssertEqual(VisionSubjectAnalyzer.mapIdentifierToSubject("race_car"), .car)
        XCTAssertEqual(VisionSubjectAnalyzer.mapIdentifierToSubject("portrait"), .person)
        XCTAssertNil(VisionSubjectAnalyzer.mapIdentifierToSubject("cloud"))
    }

    // 14. 端到端图像分析：清晰图应显著高于模糊图，且单张损坏图返回 errorMessage 不崩溃
    func testEndToEndSharpVsBlurryAndCorruptedFallback() throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("FocusCullE2E_\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let sharpURL = tempDir.appendingPathComponent("sharp.png")
        let blurryURL = tempDir.appendingPathComponent("blurry.png")
        let brokenURL = tempDir.appendingPathComponent("broken.jpg")

        try writeSyntheticCheckerboardPNG(to: sharpURL, width: 320, height: 240, sharp: true)
        try writeSyntheticCheckerboardPNG(to: blurryURL, width: 320, height: 240, sharp: false)
        try Data("not-a-valid-jpeg".utf8).write(to: brokenURL)

        let opts = FocusAnalyzerOptions(useMetal: true, enableSubjectDetection: false)
        let sharpRes = FocusAnalyzer.analyze(url: sharpURL, options: opts)
        let blurryRes = FocusAnalyzer.analyze(url: blurryURL, options: opts)
        let brokenRes = FocusAnalyzer.analyze(url: brokenURL, options: opts)

        XCTAssertFalse(sharpRes.isFailed)
        XCTAssertFalse(blurryRes.isFailed)
        XCTAssertTrue(brokenRes.isFailed)
        XCTAssertNotNil(brokenRes.errorMessage)
        XCTAssertGreaterThan(sharpRes.rawScore, blurryRes.rawScore * 5.0)
        XCTAssertNotNil(sharpRes.focusRect)
    }

    // 15. 大范围注意力框（>30%）收紧到局部最清晰块
    func testTightenLargeAttentionRegion() {
        var blocks: [FocusBlockSample] = []
        for row in 0..<10 {
            for col in 0..<10 {
                let rect = FocusRect(x: Double(col) * 0.1, y: Double(row) * 0.1, width: 0.1, height: 0.1)
                let isBird = (col == 4 && row == 4)
                let energy = isBird ? 1500.0 : 10.0
                blocks.append(FocusBlockSample(rect: rect, energy: energy, directional: energy * 0.5))
            }
        }
        let skyAttention = FocusRect(x: 0.05, y: 0.05, width: 0.85, height: 0.85)
        XCTAssertGreaterThan(skyAttention.area, 0.30)

        let tightened = VisionSubjectAnalyzer.tightenLargeRegion(
            skyAttention,
            blocks: blocks,
            imageWidth: 1000,
            imageHeight: 1000
        )
        XCTAssertNotNil(tightened)
        if let t = tightened {
            XCTAssertLessThan(t.area, 0.30)
            XCTAssertTrue(t.contains(x: 0.45, y: 0.45))
        }
    }

    // 16. recomputeFromCachedBlocks：调整 subjectFocusWeight 和 directionalWeight 瞬时重算
    func testRecomputeFromCachedBlocksWeights() {
        var blocks: [FocusBlockSample] = []
        for row in 0..<10 {
            for col in 0..<10 {
                let rect = FocusRect(x: Double(col) * 0.1, y: Double(row) * 0.1, width: 0.1, height: 0.1)
                let isSubject = (3...6).contains(col) && (3...6).contains(row)
                // 主体区域较糊但各向同性，背景很锐利但有单向运动模糊（directional 很低）
                let energy = isSubject ? 200.0 : 1000.0
                let directional = isSubject ? 100.0 : 50.0
                blocks.append(FocusBlockSample(rect: rect, energy: energy, directional: directional))
            }
        }
        let subjectRect = FocusRect(x: 0.3, y: 0.3, width: 0.4, height: 0.4)
        let baseAnalysis = PhotoAnalysis(
            url: URL(fileURLWithPath: "/tmp/cached_test.jpg"),
            fileName: "cached_test.jpg",
            fileSize: 2048,
            captureDate: nil,
            pixelWidth: 1000,
            pixelHeight: 800,
            rawScore: 500,
            isotropicScore: 500,
            directionalScore: 100,
            backend: .cpu,
            focusRect: subjectRect,
            subject: SubjectPrediction(subject: .bird, confidence: 0.9, identifier: "eagle"),
            analyzedWidth: 1000,
            analyzedHeight: 800,
            focusBlocks: blocks,
            errorMessage: nil,
            globalRawScore: 800,
            subjectRect: subjectRect
        )

        // 提高 subjectFocusWeight：因为主体比背景模糊，总分应下降
        let lowSubjWeight = FocusAnalyzer.recomputeFromCachedBlocks(
            baseAnalysis,
            options: FocusAnalyzerOptions(directionalWeight: 0.45, enableSubjectDetection: true, subjectFocusWeight: 0.1)
        )
        let highSubjWeight = FocusAnalyzer.recomputeFromCachedBlocks(
            baseAnalysis,
            options: FocusAnalyzerOptions(directionalWeight: 0.45, enableSubjectDetection: true, subjectFocusWeight: 0.9)
        )
        XCTAssertLessThan(highSubjWeight.rawScore, lowSubjWeight.rawScore)

        // 提高 directionalWeight：背景存在严重单向模糊，directionalWeight 越高，全局分越低
        let noDirPenalty = FocusAnalyzer.recomputeFromCachedBlocks(
            baseAnalysis,
            options: FocusAnalyzerOptions(directionalWeight: 0.0, enableSubjectDetection: false)
        )
        let fullDirPenalty = FocusAnalyzer.recomputeFromCachedBlocks(
            baseAnalysis,
            options: FocusAnalyzerOptions(directionalWeight: 1.0, enableSubjectDetection: false)
        )
        XCTAssertGreaterThan(noDirPenalty.rawScore, fullDirPenalty.rawScore * 5.0)
        XCTAssertEqual(noDirPenalty.rawScore, 1000.0, accuracy: 1e-6)
        XCTAssertEqual(fullDirPenalty.rawScore, 50.0, accuracy: 1e-6)
    }

    // 17. BatchScorer.evaluate：空批次、全失败批次、全 0 分批次安全测试
    func testBatchScorerEmptyAllFailedAndAllZeroBatches() {
        // 空批次
        let emptyAuto = BatchScorer.evaluate(analyses: [], sensitivity: .relaxed, isAutoThreshold: true)
        XCTAssertTrue(emptyAuto.normalizedScores.isEmpty)
        XCTAssertEqual(emptyAuto.p90Reference, 0.0, accuracy: 1e-6)
        XCTAssertEqual(emptyAuto.maxRawScore, 0.0, accuracy: 1e-6)
        XCTAssertFalse(emptyAuto.isLowSharpnessBatch)
        XCTAssertEqual(emptyAuto.effectiveThreshold, 42.0, accuracy: 1e-6)

        // 全失败批次
        let failedItems = [
            PhotoAnalysis(
                url: URL(fileURLWithPath: "/tmp/bad1.jpg"),
                fileName: "bad1.jpg",
                fileSize: 0,
                captureDate: nil,
                pixelWidth: 0,
                pixelHeight: 0,
                rawScore: 0,
                isotropicScore: 0,
                directionalScore: 0,
                backend: .failed,
                focusRect: nil,
                subject: nil,
                analyzedWidth: 0,
                analyzedHeight: 0,
                focusBlocks: [],
                errorMessage: "无法解码"
            ),
            PhotoAnalysis(
                url: URL(fileURLWithPath: "/tmp/bad2.jpg"),
                fileName: "bad2.jpg",
                fileSize: 0,
                captureDate: nil,
                pixelWidth: 0,
                pixelHeight: 0,
                rawScore: 0,
                isotropicScore: 0,
                directionalScore: 0,
                backend: .failed,
                focusRect: nil,
                subject: nil,
                analyzedWidth: 0,
                analyzedHeight: 0,
                focusBlocks: [],
                errorMessage: "无法打开"
            )
        ]
        let allFailed = BatchScorer.evaluate(analyses: failedItems, isAutoThreshold: false, manualThreshold: 63.0)
        XCTAssertTrue(allFailed.normalizedScores.isEmpty)
        XCTAssertEqual(allFailed.effectiveThreshold, 63.0, accuracy: 1e-6)
        XCTAssertFalse(allFailed.isLowSharpnessBatch)

        // 全 0 分批次
        let zeroItems = [
            makeDummyAnalysis(name: "z1.jpg", raw: 0),
            makeDummyAnalysis(name: "z2.jpg", raw: 0),
            makeDummyAnalysis(name: "z3.jpg", raw: 0)
        ]
        let allZero = BatchScorer.evaluate(analyses: zeroItems, sensitivity: .balanced, isAutoThreshold: true)
        XCTAssertTrue(allZero.isLowSharpnessBatch)
        XCTAssertEqual(allZero.p90Reference, 0.0, accuracy: 1e-6)
        XCTAssertEqual(allZero.normalizedScores.count, 3)
        for score in allZero.normalizedScores.values {
            XCTAssertEqual(score, 0.0, accuracy: 1e-6)
            XCTAssertFalse(score.isNaN)
        }
    }

    // 18. 手动阈值不被 maxBlurFraction 和 sensitivity 覆盖
    func testManualThresholdNotOverriddenByMaxBlurFraction() {
        // 大量低分照片，自动模式会被 maxBlurFraction=0.20 压低阈值
        let items = [
            makeDummyAnalysis(name: "p1.jpg", raw: 100),
            makeDummyAnalysis(name: "p2.jpg", raw: 110),
            makeDummyAnalysis(name: "p3.jpg", raw: 120),
            makeDummyAnalysis(name: "p4.jpg", raw: 130),
            makeDummyAnalysis(name: "p5.jpg", raw: 140),
            makeDummyAnalysis(name: "p6.jpg", raw: 150),
            makeDummyAnalysis(name: "p7.jpg", raw: 900),
            makeDummyAnalysis(name: "p8.jpg", raw: 950)
        ]
        let autoRes = BatchScorer.evaluate(
            analyses: items,
            maxBlurFraction: 0.20,
            sensitivity: .strict,
            isAutoThreshold: true,
            manualThreshold: 72.0
        )
        let manualRes = BatchScorer.evaluate(
            analyses: items,
            maxBlurFraction: 0.20,
            sensitivity: .strict,
            isAutoThreshold: false,
            manualThreshold: 72.0
        )
        XCTAssertLessThan(autoRes.cappedAutoThreshold, 30.0)
        XCTAssertEqual(manualRes.effectiveThreshold, 72.0, accuracy: 1e-6)
    }

    // 19. PhotoScanner：递归扫描、去重（standardizedFileURL）、隐藏文件跳过与自然排序
    func testPhotoScannerRecursiveDedupHiddenAndNaturalSort() throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("FocusCullScannerTest_\(UUID().uuidString)")
        let subDir = tempDir.appendingPathComponent("Nested")
        try FileManager.default.createDirectory(at: subDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let img10 = tempDir.appendingPathComponent("IMG_10.jpg")
        let img2 = tempDir.appendingPathComponent("IMG_2.jpg")
        let img1Nested = subDir.appendingPathComponent("IMG_1.jpg")
        let hiddenFile = tempDir.appendingPathComponent(".hidden_photo.jpg")

        try Data([0xFF, 0xD8, 0xFF]).write(to: img10)
        try Data([0xFF, 0xD8, 0xFF]).write(to: img2)
        try Data([0xFF, 0xD8, 0xFF]).write(to: img1Nested)
        try Data([0xFF, 0xD8, 0xFF]).write(to: hiddenFile)

        // 非递归：仅扫描顶层，跳过隐藏文件，且 IMG_2.jpg 在 IMG_10.jpg 之前
        let flatResult = PhotoScanner.scan(folder: tempDir, recursive: false)
        XCTAssertEqual(flatResult.urls.map(\.lastPathComponent), ["IMG_2.jpg", "IMG_10.jpg"])

        // 递归 + 重复路径（含 .. 未规范化路径）去重 + 显式传入隐藏文件也跳过
        let redundantImg2 = tempDir.appendingPathComponent("Nested/../IMG_2.jpg")
        let recursiveResult = PhotoScanner.scan(
            inputs: [tempDir, redundantImg2, hiddenFile],
            recursive: true
        )
        XCTAssertEqual(
            recursiveResult.urls.map(\.lastPathComponent),
            ["IMG_1.jpg", "IMG_2.jpg", "IMG_10.jpg"]
        )
    }

    // 20. 竖图（高 > 宽）及多长宽比下 focusRect 定位、边界与防 NaN 测试
    func testFocusRectPortraitAndAspectRatiosAndNaNSafety() {
        let aspectCases: [(w: Int, h: Int)] = [
            (1000, 1500), // 2:3 竖图
            (900, 1600),  // 9:16 竖图
            (1600, 900),  // 16:9 横图
            (1500, 1000), // 3:2 横图
            (1000, 1000), // 1:1 方图
            (40, 40)      // 极小图
        ]

        for (w, h) in aspectCases {
            var blocks: [FocusBlockSample] = []
            for row in 0..<10 {
                for col in 0..<10 {
                    let rect = FocusRect(x: Double(col) * 0.1, y: Double(row) * 0.1, width: 0.1, height: 0.1)
                    // 靠近右上角边缘放高能量区，检验边界 clamp
                    let isHot = (col == 8 || col == 9) && (row == 1 || row == 2)
                    let energy = isHot ? 1200.0 : 15.0
                    blocks.append(FocusBlockSample(rect: rect, energy: energy, directional: energy * 0.45))
                }
            }
            // 故意混入一个 NaN 块，验证绝不崩溃也不产生 NaN
            blocks.append(FocusBlockSample(
                rect: FocusRect(x: .nan, y: 0.5, width: 0.1, height: 0.1),
                energy: .nan,
                directional: .nan
            ))

            let rect = FocusBlockScoring.computeFocusRect(from: blocks, imageWidth: w, imageHeight: h)
            XCTAssertNotNil(rect, "Failed for \(w)x\(h)")
            if let r = rect {
                XCTAssertTrue(r.x.isFinite && r.y.isFinite && r.width.isFinite && r.height.isFinite)
                XCTAssertGreaterThanOrEqual(r.x, 0.0)
                XCTAssertGreaterThanOrEqual(r.y, 0.0)
                XCTAssertLessThanOrEqual(r.maxX, 1.0 + 1e-9)
                XCTAssertLessThanOrEqual(r.maxY, 1.0 + 1e-9)
                XCTAssertLessThanOrEqual(r.width, 0.78 + 1e-9)
                XCTAssertLessThanOrEqual(r.height, 0.78 + 1e-9)
                XCTAssertTrue(r.contains(x: 0.85, y: 0.15), "Portrait/aspect \(w)x\(h) should cover hot spot")
            }
        }
    }

    // 21. EXIF 信息读取与 EXIF Orientation 旋转解码测试
    func testReadExifSectionsAndOrientationDecode() throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("FocusCullExifTest_\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let jpegURL = tempDir.appendingPathComponent("exif_sample.jpg")
        // 生成一张 240x160 横图，写入 EXIF Orientation = 6（顺时针 90° -> 解码后应为 160x240 竖图）
        let width = 240
        let height = 160
        let pixels = [UInt8](repeating: 140, count: width * height)
        let colorSpace = CGColorSpaceCreateDeviceGray()
        guard let provider = CGDataProvider(data: Data(pixels) as CFData),
              let cgImage = CGImage(
                  width: width,
                  height: height,
                  bitsPerComponent: 8,
                  bitsPerPixel: 8,
                  bytesPerRow: width,
                  space: colorSpace,
                  bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue),
                  provider: provider,
                  decode: nil,
                  shouldInterpolate: false,
                  intent: .defaultIntent
              ),
              let dest = CGImageDestinationCreateWithURL(jpegURL as CFURL, UTType.jpeg.identifier as CFString, 1, nil) else {
            XCTFail("无法创建测试 JPEG")
            return
        }

        let props: [CFString: Any] = [
            kCGImagePropertyOrientation: 6,
            kCGImagePropertyTIFFDictionary: [
                kCGImagePropertyTIFFMake: "Sony",
                kCGImagePropertyTIFFModel: "ILCE-7M4"
            ],
            kCGImagePropertyExifDictionary: [
                kCGImagePropertyExifLensModel: "FE 70-200mm F2.8 GM OSS II",
                kCGImagePropertyExifFocalLength: 200.0,
                kCGImagePropertyExifFNumber: 2.8,
                kCGImagePropertyExifExposureTime: 0.001,
                kCGImagePropertyExifISOSpeedRatings: [800],
                kCGImagePropertyExifDateTimeOriginal: "2026:05:01 10:30:00"
            ]
        ]
        CGImageDestinationAddImage(dest, cgImage, props as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(dest))

        // 验证 EXIF 分组读取
        let sections = ImageDecoder.readExifSections(url: jpegURL, includeFull: true)
        let sectionTitles = Set(sections.map(\.title))
        XCTAssertTrue(sectionTitles.contains("文件"))
        XCTAssertTrue(sectionTitles.contains("相机"))
        XCTAssertTrue(sectionTitles.contains("镜头"))
        XCTAssertTrue(sectionTitles.contains("曝光"))

        let allFields = sections.flatMap(\.fields)
        XCTAssertTrue(allFields.contains { $0.label == "机身型号" && $0.value == "ILCE-7M4" })
        XCTAssertTrue(allFields.contains { $0.label == "光圈" && $0.value == "f/2.8" })
        XCTAssertTrue(allFields.contains { $0.label == "快门速度" && $0.value == "1/1000 s" })
        XCTAssertTrue(allFields.contains { $0.label == "ISO" && $0.value == "800" })

        // 验证 EXIF Orientation=6 解码后宽高互换为竖图 160x240
        let decoded = try ImageDecoder.decodeForAnalysis(url: jpegURL, maxPixel: 1100)
        XCTAssertEqual(decoded.pixelWidth, 160)
        XCTAssertEqual(decoded.pixelHeight, 240)
        XCTAssertEqual(decoded.cgImage.width, 160)
        XCTAssertEqual(decoded.cgImage.height, 240)
        XCTAssertNotNil(decoded.captureDate)
    }

    // 22. Metal 与 CPU 极端边界一致性（40x40 极小图、非 32 倍数尺寸、全黑/全白单色图）
    func testMetalAndCPUEdgeCases() {
        let cases: [(name: String, w: Int, h: Int, fill: (Int, Int) -> UInt8)] = [
            ("tiny40x40", 40, 40, { x, y in ((x + y) % 2 == 0) ? 255 : 0 }),
            ("nonMultiple73x59", 73, 59, { x, y in UInt8(((x * 7 + y * 13) % 256)) }),
            ("solidBlack", 96, 96, { _, _ in 0 }),
            ("solidWhite", 96, 96, { _, _ in 255 })
        ]

        for c in cases {
            var pixels = [UInt8](repeating: 0, count: c.w * c.h)
            for y in 0..<c.h {
                for x in 0..<c.w {
                    pixels[y * c.w + x] = c.fill(x, y)
                }
            }
            let blurred = FocusBlockScoring.binomialBlur3x3(pixels: pixels, width: c.w, height: c.h)
            let cpuBlocks = FocusBlockScoring.computeBlockVariancesCPU(
                blurred: blurred,
                width: c.w,
                height: c.h,
                blockSize: 32,
                blockStride: 24
            )
            XCTAssertFalse(cpuBlocks.isEmpty, c.name)

            if c.name == "solidBlack" || c.name == "solidWhite" {
                for b in cpuBlocks {
                    XCTAssertEqual(b.varX, 0.0, accuracy: 1e-6)
                    XCTAssertEqual(b.varY, 0.0, accuracy: 1e-6)
                }
            }

            if MetalFocusEngine.shared.isAvailable,
               let metalBlocks = MetalFocusEngine.shared.computeBlockVariances(
                   pixels: pixels,
                   width: c.w,
                   height: c.h,
                   blockSize: 32,
                   blockStride: 24
               ) {
                XCTAssertEqual(cpuBlocks.count, metalBlocks.count, c.name)
                for (cb, mb) in zip(cpuBlocks, metalBlocks) {
                    XCTAssertEqual(cb.x, mb.x, c.name)
                    XCTAssertEqual(cb.y, mb.y, c.name)
                    XCTAssertEqual(cb.varX, mb.varX, accuracy: max(0.5, cb.varX * 0.005), c.name)
                    XCTAssertEqual(cb.varY, mb.varY, accuracy: max(0.5, cb.varY * 0.005), c.name)
                }
            }
        }
    }

    // 23. Vision 标签映射防短词子串误判测试
    func testVisionSubjectMappingNoFalseSubstrings() {
        XCTAssertNil(VisionSubjectAnalyzer.mapIdentifierToSubject("carpet"))
        XCTAssertNil(VisionSubjectAnalyzer.mapIdentifierToSubject("planet"))
        XCTAssertNil(VisionSubjectAnalyzer.mapIdentifierToSubject("cathedral"))
        XCTAssertNil(VisionSubjectAnalyzer.mapIdentifierToSubject("bush"))
        XCTAssertNil(VisionSubjectAnalyzer.mapIdentifierToSubject("canvas"))
        XCTAssertEqual(VisionSubjectAnalyzer.mapIdentifierToSubject("sports-car"), .car)
        XCTAssertEqual(VisionSubjectAnalyzer.mapIdentifierToSubject("birds"), .bird)
    }

    // 24. 轻量分类器特征提取、逻辑回归与 GBDT 推理及概率范围校验
    func testFocusClassifierFeatureExtractionAndModels() {
        var sharpBlocks: [FocusBlockSample] = []
        var softBlocks: [FocusBlockSample] = []
        for row in 0..<10 {
            for col in 0..<10 {
                let rect = FocusRect(x: Double(col) * 0.1, y: Double(row) * 0.1, width: 0.1, height: 0.1)
                let isCenter = (3...6).contains(col) && (3...6).contains(row)
                let sharpE = isCenter ? 1400.0 : 12.0
                sharpBlocks.append(FocusBlockSample(rect: rect, energy: sharpE, directional: sharpE * 0.48))
                let softE = isCenter ? 18.0 : 12.0
                softBlocks.append(FocusBlockSample(rect: rect, energy: softE, directional: softE * 0.42))
            }
        }
        let subjectBox = FocusRect(x: 0.3, y: 0.3, width: 0.4, height: 0.4)
        let sharpAnalysis = PhotoAnalysis(
            url: URL(fileURLWithPath: "/tmp/clf_sharp.jpg"),
            fileName: "clf_sharp.jpg",
            fileSize: 4096,
            captureDate: nil,
            pixelWidth: 2000,
            pixelHeight: 1333,
            rawScore: 1200,
            isotropicScore: 1400,
            directionalScore: 672,
            backend: .cpu,
            focusRect: subjectBox,
            subject: SubjectPrediction(subject: .bird, confidence: 0.92, identifier: "eagle"),
            analyzedWidth: 1100,
            analyzedHeight: 733,
            focusBlocks: sharpBlocks,
            errorMessage: nil,
            globalRawScore: 1200,
            subjectRect: subjectBox,
            subjectSharpness: 1350,
            backgroundSharpness: 12
        )
        let softAnalysis = PhotoAnalysis(
            url: URL(fileURLWithPath: "/tmp/clf_soft.jpg"),
            fileName: "clf_soft.jpg",
            fileSize: 4096,
            captureDate: nil,
            pixelWidth: 2000,
            pixelHeight: 1333,
            rawScore: 16,
            isotropicScore: 18,
            directionalScore: 7.5,
            backend: .cpu,
            focusRect: subjectBox,
            subject: SubjectPrediction(subject: .bird, confidence: 0.70, identifier: "bird"),
            analyzedWidth: 1100,
            analyzedHeight: 733,
            focusBlocks: softBlocks,
            errorMessage: nil,
            globalRawScore: 16,
            subjectRect: subjectBox,
            subjectSharpness: 16,
            backgroundSharpness: 12
        )

        let fSharp = FocusClassifier.extractFeatures(from: sharpAnalysis)
        let fSoft = FocusClassifier.extractFeatures(from: softAnalysis)
        XCTAssertEqual(fSharp.values.count, FocusFeatureVector.count)
        XCTAssertEqual(fSoft.values.count, FocusFeatureVector.count)
        XCTAssertTrue(fSharp.values.allSatisfy(\.isFinite))
        XCTAssertTrue(fSoft.values.allSatisfy(\.isFinite))

        let pSharp = FocusClassifier.predictProbability(features: fSharp)
        let pSoft = FocusClassifier.predictProbability(features: fSoft)
        XCTAssertGreaterThanOrEqual(pSharp, 0.0)
        XCTAssertLessThanOrEqual(pSharp, 1.0)
        XCTAssertGreaterThanOrEqual(pSoft, 0.0)
        XCTAssertLessThanOrEqual(pSoft, 1.0)
        XCTAssertGreaterThan(pSharp, pSoft)

        // 验证 GBDT 树推理路径
        let toyGBDT = FocusClassifierParameters(
            version: "test-gbdt",
            kind: .gbdt,
            featureNames: FocusClassifierModel.featureNames,
            featureMeans: Array(repeating: 0, count: FocusFeatureVector.count),
            featureStds: Array(repeating: 1, count: FocusFeatureVector.count),
            linearWeights: Array(repeating: 0, count: FocusFeatureVector.count),
            linearBias: 0,
            gbdtBaseScore: 0.0,
            gbdtLearningRate: 1.0,
            gbdtTrees: [[
                FocusTreeNode(featureIndex: 1, threshold: 4.0, left: 1, right: 2, leafValue: 0),
                FocusTreeNode(featureIndex: -1, threshold: 0, left: -1, right: -1, leafValue: -2.0),
                FocusTreeNode(featureIndex: -1, threshold: 0, left: -1, right: -1, leafValue: 2.0)
            ]]
        )
        XCTAssertGreaterThan(FocusClassifier.predictProbability(features: fSharp, parameters: toyGBDT), 0.8)
        XCTAssertLessThan(FocusClassifier.predictProbability(features: fSoft, parameters: toyGBDT), 0.2)
    }

    // 25. BatchScorer 优先概率模式与旧版 p90 归一化模式兼容性测试
    func testBatchScorerProbabilityModeAndLegacyFallback() {
        var a = makeDummyAnalysis(name: "sharp.jpg", raw: 200)
        a.focusProbability = 0.88
        var b = makeDummyAnalysis(name: "soft.jpg", raw: 900) // 背景很锐但主体失焦
        b.focusProbability = 0.14

        // 概率模式：优先按 focusProbability * 100 评分，不受 rawScore p90 误导
        let probRes = BatchScorer.evaluate(analyses: [a, b], sensitivity: .balanced, isAutoThreshold: true)
        XCTAssertEqual(probRes.normalizedScores[a.url] ?? -1, 88.0, accuracy: 1e-4)
        XCTAssertEqual(probRes.normalizedScores[b.url] ?? -1, 14.0, accuracy: 1e-4)
        XCTAssertEqual(probRes.effectiveThreshold, 50.0, accuracy: 1e-6)

        // 灵敏度偏移仍然生效
        let strictRes = BatchScorer.evaluate(analyses: [a, b], sensitivity: .strict, isAutoThreshold: true)
        XCTAssertEqual(strictRes.effectiveThreshold, 58.0, accuracy: 1e-6)

        // preferProbability = false 时退回传统 p90 归一化
        let legacyRes = BatchScorer.evaluate(analyses: [a, b], preferProbability: false)
        XCTAssertGreaterThan(legacyRes.normalizedScores[b.url] ?? 0, legacyRes.normalizedScores[a.url] ?? 100)
    }

    // 26. 对角线（45°）运动模糊各向同性检测与主体失焦 rankingScore 排序测试
    func testDiagonalMotionBlurAndRankingScore() {
        let w = 128, h = 128
        var isoPixels = [UInt8](repeating: 0, count: w * h)
        var diagStreak = [UInt8](repeating: 0, count: w * h)
        for y in 0..<h {
            for x in 0..<w {
                isoPixels[y * w + x] = ((x / 3 + y / 3) % 2 == 0) ? 230 : 25
                // 沿 45° (x - y = const) 的纯条纹：模拟严重 45° 运动模糊
                diagStreak[y * w + x] = (((x - y + 256) / 3) % 2 == 0) ? 230 : 25
            }
        }
        let sampleBlock = [FocusBlockSample(rect: FocusRect(x: 0.2, y: 0.2, width: 0.6, height: 0.6), energy: 1000, directional: 500)]
        let isoStats = FocusClassifier.computeMultiScaleAndDiagonalStats(pixels: isoPixels, width: w, height: h, blocks: sampleBlock, subjectRect: nil)
        let streakStats = FocusClassifier.computeMultiScaleAndDiagonalStats(pixels: diagStreak, width: w, height: h, blocks: sampleBlock, subjectRect: nil)
        XCTAssertGreaterThan(isoStats.globalDiagIso, streakStats.globalDiagIso + 0.3)

        // rankingScore 在合焦概率高且清晰度高时排在前面，防止背景锐利但主体失焦的帧排第一
        let dummyFeatures = FocusFeatureVector(values: Array(repeating: 5.0, count: FocusFeatureVector.count))
        let rankSharp = FocusClassifier.computeRankingScore(probability: 0.90, effectiveSharpness: 800, features: dummyFeatures)
        let rankMissedSubject = FocusClassifier.computeRankingScore(probability: 0.12, effectiveSharpness: 2000, features: dummyFeatures)
        XCTAssertGreaterThan(rankSharp, rankMissedSubject)
    }

    // 27. 追焦横移对比指数、远摄小目标(<3块)平滑退化与高 ISO MAD 噪点估计边界测试
    func testPanningContrastSmallTargetSmoothnessAndMADNoise() {
        // 1) 追焦横移好片（主体各向同性高，背景强水平拉丝）vs 追焦失手糊片
        var panGoodBlocks: [FocusBlockSample] = []
        var panBadBlocks: [FocusBlockSample] = []
        for row in 0..<10 {
            for col in 0..<10 {
                let rect = FocusRect(x: Double(col) * 0.1, y: Double(row) * 0.1, width: 0.1, height: 0.1)
                let isSubj = (3...6).contains(col) && (3...5).contains(row)
                if isSubj {
                    panGoodBlocks.append(FocusBlockSample(rect: rect, energy: 620, directional: 309))
                    panBadBlocks.append(FocusBlockSample(rect: rect, energy: 430, directional: 70))
                } else {
                    // 背景单向拉丝：energy=865, directional=112 -> isotropy ≈ 0.26
                    panGoodBlocks.append(FocusBlockSample(rect: rect, energy: 865, directional: 112))
                    panBadBlocks.append(FocusBlockSample(rect: rect, energy: 865, directional: 112))
                }
            }
        }
        let sRect = FocusRect(x: 0.3, y: 0.3, width: 0.4, height: 0.3)
        let panGood = PhotoAnalysis(
            url: URL(fileURLWithPath: "/tmp/pan_good.jpg"), fileName: "pan_good.jpg", fileSize: 1024,
            captureDate: nil, pixelWidth: 1100, pixelHeight: 733, rawScore: 600, isotropicScore: 620,
            directionalScore: 309, backend: .cpu, focusRect: sRect,
            subject: SubjectPrediction(subject: .airplane, confidence: 0.9, identifier: "jet"),
            analyzedWidth: 1100, analyzedHeight: 733, focusBlocks: panGoodBlocks, errorMessage: nil,
            globalRawScore: 600, subjectRect: sRect
        )
        let panBad = PhotoAnalysis(
            url: URL(fileURLWithPath: "/tmp/pan_bad.jpg"), fileName: "pan_bad.jpg", fileSize: 1024,
            captureDate: nil, pixelWidth: 1100, pixelHeight: 733, rawScore: 400, isotropicScore: 430,
            directionalScore: 70, backend: .cpu, focusRect: sRect,
            subject: SubjectPrediction(subject: .airplane, confidence: 0.9, identifier: "jet"),
            analyzedWidth: 1100, analyzedHeight: 733, focusBlocks: panBadBlocks, errorMessage: nil,
            globalRawScore: 400, subjectRect: sRect
        )
        let fGood = FocusClassifier.extractFeatures(from: panGood)
        let fBad = FocusClassifier.extractFeatures(from: panBad)
        // 索引 22 为 panning_contrast_index
        XCTAssertGreaterThan(fGood.values[22], 0.55)
        XCTAssertLessThan(fBad.values[22], 0.20)

        // 2) 小目标 <3 块退化边界平滑性（覆盖 3 块 vs 仅覆盖 2 块不产生断崖）
        var skyBlocks: [FocusBlockSample] = []
        for row in 0..<10 {
            for col in 0..<10 {
                let rect = FocusRect(x: Double(col) * 0.1, y: Double(row) * 0.1, width: 0.1, height: 0.1)
                let isBird = (row == 4 && (col == 4 || col == 5)) || (row == 5 && col == 4)
                skyBlocks.append(FocusBlockSample(rect: rect, energy: isBird ? 500 : 5, directional: isBird ? 240 : 2))
            }
        }
        let rect3 = FocusRect(x: 0.39, y: 0.39, width: 0.22, height: 0.22) // 含 4 块
        let rect2 = FocusRect(x: 0.40, y: 0.40, width: 0.18, height: 0.12) // 仅含 2 块
        let a3 = PhotoAnalysis(
            url: URL(fileURLWithPath: "/tmp/small3.jpg"), fileName: "small3.jpg", fileSize: 1024,
            captureDate: nil, pixelWidth: 1100, pixelHeight: 733, rawScore: 300, isotropicScore: 500,
            directionalScore: 240, backend: .cpu, focusRect: rect3, subject: nil,
            analyzedWidth: 1100, analyzedHeight: 733, focusBlocks: skyBlocks, errorMessage: nil,
            globalRawScore: 300, subjectRect: rect3
        )
        let a2 = PhotoAnalysis(
            url: URL(fileURLWithPath: "/tmp/small2.jpg"), fileName: "small2.jpg", fileSize: 1024,
            captureDate: nil, pixelWidth: 1100, pixelHeight: 733, rawScore: 300, isotropicScore: 500,
            directionalScore: 240, backend: .cpu, focusRect: rect2, subject: nil,
            analyzedWidth: 1100, analyzedHeight: 733, focusBlocks: skyBlocks, errorMessage: nil,
            globalRawScore: 300, subjectRect: rect2
        )
        let f3 = FocusClassifier.extractFeatures(from: a3)
        let f2 = FocusClassifier.extractFeatures(from: a2)
        // 索引 15 为 log_subject_core_sharpness，不应断崖跳变
        XCTAssertLessThan(abs(f3.values[15] - f2.values[15]), 0.35)

        // 3) Immerkaer MAD 噪点估计：高 ISO 强随机噪点图应明显高于干净平滑图
        let w = 128, h = 128
        let cleanPixels = [UInt8](repeating: 128, count: w * h)
        var noisyPixels = [UInt8](repeating: 128, count: w * h)
        var state: UInt64 = 42
        for i in 0..<(w * h) {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            let jitter = Int((state >> 33) % 41) - 20
            noisyPixels[i] = UInt8(min(255, max(0, 128 + jitter)))
        }
        let blk = [FocusBlockSample(rect: FocusRect(x: 0.2, y: 0.2, width: 0.6, height: 0.6), energy: 100, directional: 50)]
        let cleanStats = FocusClassifier.computeMultiScaleAndDiagonalStats(pixels: cleanPixels, width: w, height: h, blocks: blk, subjectRect: nil)
        let noisyStats = FocusClassifier.computeMultiScaleAndDiagonalStats(pixels: noisyPixels, width: w, height: h, blocks: blk, subjectRect: nil)
        XCTAssertGreaterThan(noisyStats.madNoiseSigma, cleanStats.madNoiseSigma + 5.0)
    }

    // MARK: - 测试辅助

    private func makeDummyAnalysis(name: String, raw: Double) -> PhotoAnalysis {
        PhotoAnalysis(
            url: URL(fileURLWithPath: "/tmp/\(name)"),
            fileName: name,
            fileSize: 1024,
            captureDate: nil,
            pixelWidth: 1000,
            pixelHeight: 800,
            rawScore: raw,
            isotropicScore: raw,
            directionalScore: raw * 0.5,
            backend: .cpu,
            focusRect: nil,
            subject: nil,
            analyzedWidth: 1000,
            analyzedHeight: 800,
            focusBlocks: [],
            errorMessage: nil
        )
    }

    private func writeSyntheticCheckerboardPNG(to url: URL, width: Int, height: Int, sharp: Bool) throws {
        var pixels = [UInt8](repeating: 128, count: width * height)
        for y in 0..<height {
            for x in 0..<width {
                if sharp {
                    // 高频精细纹理集中在画面中央区域
                    if x > width / 4 && x < width * 3 / 4 && y > height / 4 && y < height * 3 / 4 {
                        pixels[y * width + x] = ((x / 3 + y / 3) % 2 == 0) ? 245 : 15
                    } else {
                        pixels[y * width + x] = 120
                    }
                } else {
                    // 平滑低频渐变，模拟严重失焦
                    let v = 128.0 + 25.0 * sin(Double(x) * 0.03) * cos(Double(y) * 0.03)
                    pixels[y * width + x] = UInt8(min(255, max(0, Int(v))))
                }
            }
        }

        let colorSpace = CGColorSpaceCreateDeviceGray()
        let data = Data(pixels)
        guard let provider = CGDataProvider(data: data as CFData),
              let cgImage = CGImage(
                  width: width,
                  height: height,
                  bitsPerComponent: 8,
                  bitsPerPixel: 8,
                  bytesPerRow: width,
                  space: colorSpace,
                  bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue),
                  provider: provider,
                  decode: nil,
                  shouldInterpolate: false,
                  intent: .defaultIntent
              ),
              let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else {
            throw NSError(domain: "FocusCullTest", code: 1)
        }
        CGImageDestinationAddImage(dest, cgImage, nil)
        XCTAssertTrue(CGImageDestinationFinalize(dest))
    }
}
