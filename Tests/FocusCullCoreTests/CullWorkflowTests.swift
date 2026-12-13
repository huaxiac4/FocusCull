import FocusCullCore
import Foundation
import XCTest

final class CullWorkflowTests: XCTestCase {

    // MARK: - 辅助构造方法

    private func makeAnalysis(
        url: URL,
        captureDate: Date? = nil,
        rawScore: Double = 100.0,
        failed: Bool = false
    ) -> PhotoAnalysis {
        PhotoAnalysis(
            url: url,
            fileName: url.lastPathComponent,
            fileSize: 1024,
            captureDate: captureDate,
            pixelWidth: 4000,
            pixelHeight: 3000,
            rawScore: failed ? 0 : rawScore,
            isotropicScore: failed ? 0 : rawScore,
            directionalScore: failed ? 0 : rawScore * 0.8,
            backend: failed ? .failed : .cpu,
            focusRect: failed ? nil : FocusRect(x: 0.3, y: 0.3, width: 0.2, height: 0.2),
            subject: nil,
            analyzedWidth: 1100,
            analyzedHeight: 825,
            focusBlocks: [],
            errorMessage: failed ? "模拟解码失败" : nil
        )
    }

    private func makeTempDirectory(name: String = UUID().uuidString) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("FocusCullTests-\(name)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: dir)
        }
        return dir
    }

    // MARK: - 1. CullMark / PickFlag / ColorLabel 基础与兼容解码

    func testCullMarkClampingAndCodableDefaults() throws {
        let clampedHigh = CullMark(flag: .pick, rating: 9, color: .green)
        XCTAssertEqual(clampedHigh.rating, 5)
        XCTAssertFalse(clampedHigh.isEmpty)

        let clampedLow = CullMark(flag: .none, rating: -3, color: .none)
        XCTAssertEqual(clampedLow.rating, 0)
        XCTAssertTrue(clampedLow.isEmpty)

        XCTAssertEqual(ColorLabel.fromShortcutDigit(6), .red)
        XCTAssertEqual(ColorLabel.fromShortcutDigit(7), .yellow)
        XCTAssertEqual(ColorLabel.fromShortcutDigit(8), .green)
        XCTAssertEqual(ColorLabel.fromShortcutDigit(9), .blue)
        XCTAssertNil(ColorLabel.fromShortcutDigit(5))
        XCTAssertEqual(ColorLabel.purple.xmpLabel, "Purple")
        XCTAssertNil(ColorLabel.none.xmpLabel)

        // 缺字段 JSON 向后兼容解码
        let partialJSON = Data(#"{"flag":"pick"}"#.utf8)
        let decoded = try JSONDecoder().decode(CullMark.self, from: partialJSON)
        XCTAssertEqual(decoded.flag, .pick)
        XCTAssertEqual(decoded.rating, 0)
        XCTAssertEqual(decoded.color, .none)
    }

    // MARK: - 2. BurstGrouper 按拍摄时间归组与最佳帧选择

    func testBurstGroupingByTimestampAndBestFrame() {
        let base = Date(timeIntervalSince1970: 1_700_000_000)
        let dir = URL(fileURLWithPath: "/tmp/burst-time")

        let a1 = makeAnalysis(url: dir.appendingPathComponent("DSC_0001.ARW"), captureDate: base.addingTimeInterval(0.0), rawScore: 180)
        let a2 = makeAnalysis(url: dir.appendingPathComponent("DSC_0002.ARW"), captureDate: base.addingTimeInterval(0.25), rawScore: 420)
        let a3 = makeAnalysis(url: dir.appendingPathComponent("DSC_0003.ARW"), captureDate: base.addingTimeInterval(0.55), rawScore: 310)
        // 独立单张（与前后间隔均 > 0.7s）
        let solo = makeAnalysis(url: dir.appendingPathComponent("DSC_0004.ARW"), captureDate: base.addingTimeInterval(5.0), rawScore: 500)
        // 第二组连拍（其中一张解码失败，即便放在前面也不应成为最佳帧）
        let b1 = makeAnalysis(url: dir.appendingPathComponent("DSC_0005.ARW"), captureDate: base.addingTimeInterval(12.0), rawScore: 999, failed: true)
        let b2 = makeAnalysis(url: dir.appendingPathComponent("DSC_0006.ARW"), captureDate: base.addingTimeInterval(12.4), rawScore: 260)

        // 故意乱序输入，验证按拍摄时间排序并归组
        let groups = BurstGrouper.group([b2, a3, solo, a1, b1, a2], maxGap: 0.7)
        XCTAssertEqual(groups.count, 2)

        XCTAssertEqual(groups[0].urls, [a1.url.standardizedFileURL, a2.url.standardizedFileURL, a3.url.standardizedFileURL])
        XCTAssertEqual(groups[0].bestURL, a2.url.standardizedFileURL)

        XCTAssertEqual(groups[1].urls, [b1.url.standardizedFileURL, b2.url.standardizedFileURL])
        XCTAssertEqual(groups[1].bestURL, b2.url.standardizedFileURL)

        // 更严格的时间阈值 0.28s：a1(0.0) 与 a2(0.25) 在一组，a3(0.55) 间隔 0.30s 被拆出
        let tightGroups = BurstGrouper.group([a1, a2, a3], maxGap: 0.28)
        XCTAssertEqual(tightGroups.count, 1)
        XCTAssertEqual(tightGroups[0].urls.count, 2)
        XCTAssertEqual(tightGroups[0].bestURL, a2.url.standardizedFileURL)
    }

    func testBurstGroupingPrefersPhotoAnalysisRankingScore() {
        let base = Date(timeIntervalSince1970: 1_700_001_000)
        let dir = URL(fileURLWithPath: "/tmp/burst-rank")

        // frame1 rawScore 更高（例如背景纹理强），但分类器 rankingScore 更低；
        // frame2 rawScore 略低，但分类器 rankingScore 更高 -> 应推荐 frame2
        var f1 = makeAnalysis(url: dir.appendingPathComponent("DSC_0101.ARW"), captureDate: base, rawScore: 600)
        f1.rankingScore = 0.25
        f1.focusProbability = 0.22

        var f2 = makeAnalysis(url: dir.appendingPathComponent("DSC_0102.ARW"), captureDate: base.addingTimeInterval(0.15), rawScore: 420)
        f2.rankingScore = 0.91
        f2.focusProbability = 0.91

        let groups = BurstGrouper.group([f1, f2], maxGap: 0.7)
        XCTAssertEqual(groups.count, 1)
        XCTAssertEqual(groups[0].bestURL, f2.url.standardizedFileURL)
    }

    // MARK: - 3. BurstGrouper 无拍摄时间按文件名序号兜底归组

    func testBurstGroupingByFilenameSequenceFallback() {
        let dirA = URL(fileURLWithPath: "/tmp/burst-name-a")
        let dirB = URL(fileURLWithPath: "/tmp/burst-name-b")

        let f10 = makeAnalysis(url: dirA.appendingPathComponent("DSC_0010.ARW"), captureDate: nil, rawScore: 150)
        let f11 = makeAnalysis(url: dirA.appendingPathComponent("DSC_0011.ARW"), captureDate: nil, rawScore: 390)
        let f12 = makeAnalysis(url: dirA.appendingPathComponent("DSC_0012.ARW"), captureDate: nil, rawScore: 220)
        // 不同前缀不应并入
        let img13 = makeAnalysis(url: dirA.appendingPathComponent("IMG_0013.ARW"), captureDate: nil, rawScore: 400)
        // 序号跳跃不应并入
        let f25 = makeAnalysis(url: dirA.appendingPathComponent("DSC_0025.ARW"), captureDate: nil, rawScore: 200)
        // 不同目录不应并入
        let otherDir11 = makeAnalysis(url: dirB.appendingPathComponent("DSC_0011.ARW"), captureDate: nil, rawScore: 200)
        // RAW + JPEG 同号 + 连续号
        let pair30Raw = makeAnalysis(url: dirA.appendingPathComponent("DSC_0030.ARW"), captureDate: nil, rawScore: 280)
        let pair30Jpg = makeAnalysis(url: dirA.appendingPathComponent("DSC_0030.JPG"), captureDate: nil, rawScore: 320)
        let pair31Raw = makeAnalysis(url: dirA.appendingPathComponent("DSC_0031.ARW"), captureDate: nil, rawScore: 450)

        let groups = BurstGrouper.group([f12, img13, f10, f25, otherDir11, f11, pair31Raw, pair30Raw, pair30Jpg])
        XCTAssertEqual(groups.count, 2)

        XCTAssertEqual(groups[0].urls, [f10.url.standardizedFileURL, f11.url.standardizedFileURL, f12.url.standardizedFileURL])
        XCTAssertEqual(groups[0].bestURL, f11.url.standardizedFileURL)

        XCTAssertEqual(groups[1].urls.count, 3)
        XCTAssertEqual(groups[1].bestURL, pair31Raw.url.standardizedFileURL)
    }

    // MARK: - 4. CullFinalizer 移动到 _Rejected（含重名冲突与 RAW+JPEG+XMP 伴随文件）

    func testFinalizeMoveToRejectedWithCompanionsAndCollision() throws {
        let dir = try makeTempDirectory(name: "rejected-move")
        let fm = FileManager.default

        let raw1 = dir.appendingPathComponent("DSC_1001.ARW")
        let jpg1 = dir.appendingPathComponent("DSC_1001.JPG")
        let xmp1 = dir.appendingPathComponent("DSC_1001.xmp")
        let keep2 = dir.appendingPathComponent("DSC_1002.ARW")

        try Data("raw-1".utf8).write(to: raw1)
        try Data("jpg-1".utf8).write(to: jpg1)
        try Data("<x:xmpmeta/>".utf8).write(to: xmp1)
        try Data("raw-2".utf8).write(to: keep2)

        // 预先在 _Rejected 中制造同名冲突文件
        let rejectedDir = dir.appendingPathComponent("_Rejected", isDirectory: true)
        try fm.createDirectory(at: rejectedDir, withIntermediateDirectories: true)
        let existingCollision = rejectedDir.appendingPathComponent("DSC_1001.ARW")
        try Data("old-existing".utf8).write(to: existingCollision)

        let marks: [URL: CullMark] = [
            raw1: CullMark(flag: .reject),
            keep2: CullMark(flag: .pick, rating: 5)
        ]

        let report = CullFinalizer.execute(
            action: .moveToRejectedFolder,
            marks: marks,
            candidateURLs: [raw1, keep2],
            rootFolder: dir,
            options: CullFinalizerOptions(includeCompanionFiles: true, includeXMPSidecar: true)
        )

        XCTAssertTrue(report.isAllSucceeded)
        XCTAssertEqual(report.succeededPrimaryCount, 1)
        XCTAssertEqual(report.succeededCompanionCount, 2)
        XCTAssertEqual(report.rejectedFolderURL?.standardizedFileURL, rejectedDir.standardizedFileURL)

        // 原目录中剔除文件及伴随文件已移走，留用文件完好
        XCTAssertFalse(fm.fileExists(atPath: raw1.path))
        XCTAssertFalse(fm.fileExists(atPath: jpg1.path))
        XCTAssertFalse(fm.fileExists(atPath: xmp1.path))
        XCTAssertTrue(fm.fileExists(atPath: keep2.path))

        // 原有冲突文件未被覆盖
        XCTAssertEqual(try String(contentsOf: existingCollision, encoding: .utf8), "old-existing")

        // 新移入的 RAW/JPG/XMP 使用一致的 _2 防重名后缀
        let movedRaw = rejectedDir.appendingPathComponent("DSC_1001_2.ARW")
        let movedJpg = rejectedDir.appendingPathComponent("DSC_1001_2.JPG")
        let movedXmp = rejectedDir.appendingPathComponent("DSC_1001_2.xmp")
        XCTAssertTrue(fm.fileExists(atPath: movedRaw.path))
        XCTAssertTrue(fm.fileExists(atPath: movedJpg.path))
        XCTAssertTrue(fm.fileExists(atPath: movedXmp.path))
        XCTAssertEqual(try String(contentsOf: movedRaw, encoding: .utf8), "raw-1")
    }

    func testFinalizeRespectsPickedCompanionAndDuplicateRejectionEntries() throws {
        let dir = try makeTempDirectory(name: "companion-rules")
        let fm = FileManager.default

        // 场景 A：ARW 剔除，但同名 JPG 被用户显式标为留用 -> 不得拖走 JPG
        let rawA = dir.appendingPathComponent("A_001.ARW")
        let jpgA = dir.appendingPathComponent("A_001.JPG")
        let xmpA = dir.appendingPathComponent("A_001.xmp")
        try Data("a-raw".utf8).write(to: rawA)
        try Data("a-jpg".utf8).write(to: jpgA)
        try Data("a-xmp".utf8).write(to: xmpA)

        // 场景 B：ARW 和 JPG 同时都在 marks 中标为剔除 -> 不应重复移动导致报错
        let rawB = dir.appendingPathComponent("B_002.ARW")
        let jpgB = dir.appendingPathComponent("B_002.JPG")
        try Data("b-raw".utf8).write(to: rawB)
        try Data("b-jpg".utf8).write(to: jpgB)

        let marks: [URL: CullMark] = [
            rawA: CullMark(flag: .reject),
            jpgA: CullMark(flag: .pick),
            rawB: CullMark(flag: .reject),
            jpgB: CullMark(flag: .reject)
        ]

        let report = CullFinalizer.execute(
            action: .moveToRejectedFolder,
            marks: marks,
            candidateURLs: [rawA, jpgA, rawB, jpgB],
            rootFolder: dir,
            options: CullFinalizerOptions(includeCompanionFiles: true, includeXMPSidecar: false)
        )

        XCTAssertTrue(report.isAllSucceeded)
        XCTAssertFalse(fm.fileExists(atPath: rawA.path))
        XCTAssertTrue(fm.fileExists(atPath: jpgA.path))
        XCTAssertTrue(fm.fileExists(atPath: xmpA.path)) // includeXMPSidecar = false 时保留 .xmp
        XCTAssertFalse(fm.fileExists(atPath: rawB.path))
        XCTAssertFalse(fm.fileExists(atPath: jpgB.path))
    }

    // MARK: - 5. CullFinalizer XMP 写入与无损合并

    func testFinalizeWriteXMPCreatesNewAndMergesExistingPreservingFields() throws {
        let dir = try makeTempDirectory(name: "xmp-merge")

        let photo1 = dir.appendingPathComponent("BIRD_001.ARW")
        let photo2 = dir.appendingPathComponent("BIRD_002.ARW")
        let photo3 = dir.appendingPathComponent("BIRD_003.ARW")
        try Data("p1".utf8).write(to: photo1)
        try Data("p2".utf8).write(to: photo2)
        try Data("p3".utf8).write(to: photo3)

        // 为 photo2 预先准备一个 Lightroom 风格的已有 .xmp（含调色参数与关键词）
        let existingXMP2 = dir.appendingPathComponent("BIRD_002.xmp")
        let lrXMP = """
        <x:xmpmeta xmlns:x="adobe:ns:meta/" x:xmptk="Adobe XMP Core">
         <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
          <rdf:Description rdf:about=""
            xmlns:xmp="http://ns.adobe.com/xap/1.0/"
            xmlns:crs="http://ns.adobe.com/camera-raw-settings/1.0/"
            xmlns:dc="http://purl.org/dc/elements/1.1/"
            xmp:Rating="2"
            xmp:Label="Yellow"
            crs:Exposure2012="+0.75">
           <dc:subject>
            <rdf:Bag>
             <rdf:li>Kingfisher</rdf:li>
            </rdf:Bag>
           </dc:subject>
          </rdf:Description>
         </rdf:RDF>
        </x:xmpmeta>
        """
        try Data(lrXMP.utf8).write(to: existingXMP2)

        // 为 photo3 预先准备一个子节点形式的 .xmp（ExifTool 风格）
        let existingXMP3 = dir.appendingPathComponent("BIRD_003.xmp")
        let elemXMP = """
        <x:xmpmeta xmlns:x="adobe:ns:meta/">
         <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
          <rdf:Description rdf:about="" xmlns:xmp="http://ns.adobe.com/xap/1.0/" xmlns:photoshop="http://ns.adobe.com/photoshop/1.0/">
           <xmp:Rating>4</xmp:Rating>
           <xmp:Label>Red</xmp:Label>
           <photoshop:City>Hangzhou</photoshop:City>
          </rdf:Description>
         </rdf:RDF>
        </x:xmpmeta>
        """
        try Data(elemXMP.utf8).write(to: existingXMP3)

        let marks: [URL: CullMark] = [
            photo1: CullMark(flag: .reject, rating: 3, color: .red),
            photo2: CullMark(flag: .pick, rating: 5, color: .blue),
            photo3: CullMark(flag: .pick, rating: 4, color: .none)
        ]

        let report = CullFinalizer.execute(
            action: .writeXMPOnly,
            marks: marks,
            candidateURLs: [photo1, photo2, photo3],
            rootFolder: dir
        )

        XCTAssertTrue(report.isAllSucceeded)
        XCTAssertEqual(report.succeededCount, 3)

        // 1. 剔除照片写入 Rating="-1" 与 Label="Red"
        let xmp1Content = try String(contentsOf: dir.appendingPathComponent("BIRD_001.xmp"), encoding: .utf8)
        XCTAssertTrue(xmp1Content.contains(#"xmp:Rating="-1""#))
        XCTAssertTrue(xmp1Content.contains(#"xmp:Label="Red""#))

        // 2. 合并 Lightroom XMP：更新 Rating=5 & Label=Blue，同时保留 crs:Exposure2012 和 Kingfisher 关键词
        let xmp2Content = try String(contentsOf: existingXMP2, encoding: .utf8)
        XCTAssertTrue(xmp2Content.contains(#"xmp:Rating="5""#))
        XCTAssertTrue(xmp2Content.contains(#"xmp:Label="Blue""#))
        XCTAssertTrue(xmp2Content.contains(#"crs:Exposure2012="+0.75""#))
        XCTAssertTrue(xmp2Content.contains("Kingfisher"))

        // 3. 合并子节点形式 XMP：移除旧 <xmp:Rating>/<xmp:Label> 子节点，清除色标，保留 photoshop:City
        let xmp3Content = try String(contentsOf: existingXMP3, encoding: .utf8)
        XCTAssertTrue(xmp3Content.contains(#"xmp:Rating="4""#))
        XCTAssertFalse(xmp3Content.contains("<xmp:Rating>"))
        XCTAssertFalse(xmp3Content.contains("xmp:Label"))
        XCTAssertTrue(xmp3Content.contains("Hangzhou"))
    }

    func testFinalizeWriteXMPSharedSidecarMergesByPriority() throws {
        let dir = try makeTempDirectory(name: "xmp-shared-priority")

        // RAW+JPEG 共用同名 .xmp：ARW 标为留用 5 星绿色，JPG 标为剔除 0 星无色标
        // 即使 JPG 排在后面也不应覆盖 ARW 的留用/5星/绿色
        let raw1 = dir.appendingPathComponent("PAIR_001.ARW")
        let jpg1 = dir.appendingPathComponent("PAIR_001.JPG")
        try Data("r1".utf8).write(to: raw1)
        try Data("j1".utf8).write(to: jpg1)

        // 另一对：ARW 仅标蓝色（未标留废），JPG 标为剔除 -> 合并结果应为 Rating="-1" 且保留 Label="Blue"
        let raw2 = dir.appendingPathComponent("PAIR_002.ARW")
        let jpg2 = dir.appendingPathComponent("PAIR_002.JPG")
        try Data("r2".utf8).write(to: raw2)
        try Data("j2".utf8).write(to: jpg2)

        let marks: [URL: CullMark] = [
            raw1: CullMark(flag: .pick, rating: 5, color: .green),
            jpg1: CullMark(flag: .reject, rating: 0, color: .none),
            raw2: CullMark(flag: .none, rating: 0, color: .blue),
            jpg2: CullMark(flag: .reject, rating: 0, color: .none)
        ]

        let report = CullFinalizer.execute(
            action: .writeXMPOnly,
            marks: marks,
            candidateURLs: [raw1, jpg1, raw2, jpg2],
            rootFolder: dir
        )

        XCTAssertTrue(report.isAllSucceeded)
        XCTAssertEqual(report.succeededCount, 4)

        let xmp1 = try String(contentsOf: dir.appendingPathComponent("PAIR_001.xmp"), encoding: .utf8)
        XCTAssertTrue(xmp1.contains(#"xmp:Rating="5""#))
        XCTAssertTrue(xmp1.contains(#"xmp:Label="Green""#))

        let xmp2 = try String(contentsOf: dir.appendingPathComponent("PAIR_002.xmp"), encoding: .utf8)
        XCTAssertTrue(xmp2.contains(#"xmp:Rating="-1""#))
        XCTAssertTrue(xmp2.contains(#"xmp:Label="Blue""#))
    }

    // MARK: - 6. 逐文件失败报告与废纸篓移动

    func testFinalizeFailureReportingAndTrash() throws {
        let dir = try makeTempDirectory(name: "trash-and-fail")
        let existing = dir.appendingPathComponent("REAL_001.JPG")
        let missing = dir.appendingPathComponent("MISSING_999.JPG")
        try Data("img".utf8).write(to: existing)

        let marks: [URL: CullMark] = [
            existing: CullMark(flag: .reject),
            missing: CullMark(flag: .reject)
        ]

        let report = CullFinalizer.execute(
            action: .moveToTrash,
            marks: marks,
            candidateURLs: [existing, missing],
            rootFolder: dir
        )

        XCTAssertFalse(report.isAllSucceeded)
        XCTAssertEqual(report.succeededCount, 1)
        XCTAssertEqual(report.failedCount, 1)
        XCTAssertEqual(report.failedItems.first?.sourceURL.standardizedFileURL, missing.standardizedFileURL)
        XCTAssertNotNil(report.failedItems.first?.errorMessage)
        XCTAssertFalse(FileManager.default.fileExists(atPath: existing.path))
    }

    // MARK: - 7. CullMarksStore 按文件夹路径哈希持久化往返

    func testCullMarksStoreRoundTripAndCleanup() throws {
        let storeRoot = try makeTempDirectory(name: "marks-store")
        let shootFolder = try makeTempDirectory(name: "shoot-folder")

        let u1 = shootFolder.appendingPathComponent("DSC_0001.ARW").standardizedFileURL
        let u2 = shootFolder.appendingPathComponent("Sub/DSC_0002.ARW").standardizedFileURL

        let originalMarks: [URL: CullMark] = [
            u1: CullMark(flag: .pick, rating: 5, color: .green),
            u2: CullMark(flag: .reject, rating: 1, color: .red)
        ]
        let originalViewed: Set<URL> = [u1, u2]

        let saved = CullMarksStore.save(
            marks: originalMarks,
            viewedURLs: originalViewed,
            for: shootFolder,
            baseDirectory: storeRoot
        )
        XCTAssertTrue(saved)

        let jsonURL = CullMarksStore.storageFileURL(for: shootFolder, baseDirectory: storeRoot)
        XCTAssertTrue(FileManager.default.fileExists(atPath: jsonURL.path))
        XCTAssertEqual(jsonURL.deletingPathExtension().lastPathComponent.count, 32)

        let restored = CullMarksStore.load(for: shootFolder, baseDirectory: storeRoot)
        XCTAssertEqual(restored.marks, originalMarks)
        XCTAssertEqual(restored.viewedURLs, originalViewed)

        // 清空保存应删除冗余 JSON 文件
        XCTAssertTrue(CullMarksStore.save(marks: [:], viewedURLs: [], for: shootFolder, baseDirectory: storeRoot))
        XCTAssertFalse(FileManager.default.fileExists(atPath: jsonURL.path))
    }
}
