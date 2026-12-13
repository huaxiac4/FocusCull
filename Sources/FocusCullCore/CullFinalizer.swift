import Foundation

// MARK: - 收尾处理器配置与逐项结果

public struct CullFinalizerOptions: Hashable, Sendable, Codable {
    public var rejectedFolderName: String
    public var includeCompanionFiles: Bool
    public var includeXMPSidecar: Bool

    public init(
        rejectedFolderName: String = "_Rejected",
        includeCompanionFiles: Bool = true,
        includeXMPSidecar: Bool = true
    ) {
        let trimmed = rejectedFolderName.trimmingCharacters(in: .whitespacesAndNewlines)
        self.rejectedFolderName = trimmed.isEmpty ? "_Rejected" : trimmed
        self.includeCompanionFiles = includeCompanionFiles
        self.includeXMPSidecar = includeXMPSidecar
    }
}

public struct CullFileOperationItem: Identifiable, Hashable, Sendable {
    public var id: String {
        "\(action.rawValue)::\(sourceURL.path)->\(destinationURL?.path ?? "")"
    }

    public let sourceURL: URL
    public let destinationURL: URL?
    public let action: CullFinalizeAction
    public let isCompanion: Bool
    public let succeeded: Bool
    public let errorMessage: String?

    public var fileName: String { sourceURL.lastPathComponent }

    public init(
        sourceURL: URL,
        destinationURL: URL?,
        action: CullFinalizeAction,
        isCompanion: Bool,
        succeeded: Bool,
        errorMessage: String? = nil
    ) {
        self.sourceURL = sourceURL
        self.destinationURL = destinationURL
        self.action = action
        self.isCompanion = isCompanion
        self.succeeded = succeeded
        self.errorMessage = errorMessage
    }
}

public struct CullFinalizeReport: Hashable, Sendable {
    public let action: CullFinalizeAction
    public let items: [CullFileOperationItem]
    public let rejectedFolderURL: URL?

    public init(
        action: CullFinalizeAction,
        items: [CullFileOperationItem],
        rejectedFolderURL: URL? = nil
    ) {
        self.action = action
        self.items = items
        self.rejectedFolderURL = rejectedFolderURL
    }

    public var succeededItems: [CullFileOperationItem] {
        items.filter(\.succeeded)
    }

    public var failedItems: [CullFileOperationItem] {
        items.filter { !$0.succeeded }
    }

    public var succeededPrimaryURLs: Set<URL> {
        Set(items.filter { $0.succeeded && !$0.isCompanion }.map { $0.sourceURL.standardizedFileURL })
    }

    public var succeededPrimaryCount: Int {
        items.filter { $0.succeeded && !$0.isCompanion }.count
    }

    public var succeededCompanionCount: Int {
        items.filter { $0.succeeded && $0.isCompanion }.count
    }

    public var succeededCount: Int {
        succeededItems.count
    }

    public var failedCount: Int {
        failedItems.count
    }

    public var isAllSucceeded: Bool {
        failedItems.isEmpty
    }
}

// MARK: - 选片收尾执行器（_Rejected 移动 / 废纸篓 / 标准 XMP 合并写入）

public enum CullFinalizer {
    private static let xmpNamespaceURI = "http://ns.adobe.com/xap/1.0/"
    private static let rdfNamespaceURI = "http://www.w3.org/1999/02/22-rdf-syntax-ns#"
    private static let xmpMetaNamespaceURI = "adobe:ns:meta/"

    /// 执行收尾操作并返回逐文件结果清单
    /// - Parameters:
    ///   - action: 收尾动作（移到 _Rejected / 移到废纸篓 / 仅写 XMP）
    ///   - marks: 当前标记字典（key 为照片 URL）
    ///   - candidateURLs: 当前批次的所有照片 URL（保持稳定顺序；为空时回退使用 marks.keys）
    ///   - rootFolder: 当前打开的根文件夹（用于确定默认 _Rejected 目录汇报路径）
    ///   - options: 伴随文件与 XMP 选项
    ///   - progress: 进度回调 `(done, total, currentURL)`
    public static func execute(
        action: CullFinalizeAction,
        marks: [URL: CullMark],
        candidateURLs: [URL] = [],
        rootFolder: URL? = nil,
        options: CullFinalizerOptions = CullFinalizerOptions(),
        progress: (@Sendable (Int, Int, URL) -> Void)? = nil
    ) -> CullFinalizeReport {
        var normalizedMarks: [URL: CullMark] = [:]
        normalizedMarks.reserveCapacity(marks.count)
        for (url, mark) in marks {
            normalizedMarks[url.standardizedFileURL] = mark
        }

        let orderedCandidates: [URL] = {
            if !candidateURLs.isEmpty {
                var seen = Set<URL>()
                return candidateURLs.map(\.standardizedFileURL).filter { seen.insert($0).inserted }
            }
            return normalizedMarks.keys.sorted {
                $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending
            }
        }()

        switch action {
        case .moveToRejectedFolder:
            return executeMoveOrTrash(
                moveToTrash: false,
                marks: normalizedMarks,
                orderedCandidates: orderedCandidates,
                rootFolder: rootFolder,
                options: options,
                progress: progress
            )
        case .moveToTrash:
            return executeMoveOrTrash(
                moveToTrash: true,
                marks: normalizedMarks,
                orderedCandidates: orderedCandidates,
                rootFolder: rootFolder,
                options: options,
                progress: progress
            )
        case .writeXMPOnly:
            return executeWriteXMP(
                marks: normalizedMarks,
                orderedCandidates: orderedCandidates,
                progress: progress
            )
        }
    }

    // MARK: - XMP 读写与合并

    /// 解析或决定某张照片对应的 .xmp 旁注路径：
    /// 若已存在同名大小写变体（如 `DSC_0001.XMP` 或 `DSC_0001.ARW.xmp`）优先复用已有文件，否则创建 `<basename>.xmp`。
    public static func resolveXMPSidecarURL(for photoURL: URL) -> URL {
        let standardized = photoURL.standardizedFileURL
        let dir = standardized.deletingLastPathComponent()
        let baseStem = standardized.deletingPathExtension().lastPathComponent
        let fullName = standardized.lastPathComponent
        let fm = FileManager.default

        if let siblings = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) {
            let targetBaseLower = (baseStem + ".xmp").lowercased()
            let targetFullLower = (fullName + ".xmp").lowercased()
            if let existingBase = siblings.first(where: { $0.lastPathComponent.lowercased() == targetBaseLower }) {
                return existingBase.standardizedFileURL
            }
            if let existingFull = siblings.first(where: { $0.lastPathComponent.lowercased() == targetFullLower }) {
                return existingFull.standardizedFileURL
            }
        }

        return dir.appendingPathComponent("\(baseStem).xmp", isDirectory: false).standardizedFileURL
    }

    /// 将单张照片的 `CullMark` 写入/合并到指定 `.xmp` 文件（保留已有其它字段与节点）
    public static func writeOrMergeXMP(mark: CullMark, to xmpURL: URL) throws {
        let fm = FileManager.default
        let existingData: Data? = fm.fileExists(atPath: xmpURL.path) ? (try Data(contentsOf: xmpURL)) : nil
        let mergedXMLData = try buildMergedXMPData(mark: mark, existingData: existingData)
        try mergedXMLData.write(to: xmpURL, options: .atomic)
    }

    /// 生成合并后的 XMP XML 数据（纯内存方法，方便测试验证）
    public static func buildMergedXMPData(mark: CullMark, existingData: Data?) throws -> Data {
        let ratingValue: Int = (mark.flag == .reject) ? -1 : min(max(0, mark.rating), 5)
        let labelValue: String? = mark.color.xmpLabel

        let doc: XMLDocument
        if let existingData, !existingData.isEmpty {
            doc = try XMLDocument(data: existingData, options: [.nodePreserveNamespaceOrder, .nodePreserveAttributeOrder])
        } else {
            doc = makeFreshXMPDocument()
        }

        let descriptionElement = ensureRDFDescriptionElement(in: doc)
        ensureNamespace(prefix: "xmp", uri: xmpNamespaceURI, on: descriptionElement)

        // 清理可能存在的子节点形式 <xmp:Rating> / <xmp:Label>，统一以标准属性形式写回，避免重复冲突
        removeChildElements(localName: "Rating", inRDFRootOf: doc)
        removeChildElements(localName: "Label", inRDFRootOf: doc)

        setOrReplaceAttribute(name: "xmp:Rating", localName: "Rating", value: "\(ratingValue)", on: descriptionElement)

        if let labelValue {
            setOrReplaceAttribute(name: "xmp:Label", localName: "Label", value: labelValue, on: descriptionElement)
        } else {
            removeAttribute(localName: "Label", on: descriptionElement)
        }

        doc.characterEncoding = "UTF-8"
        let xmlString = doc.xmlString(options: [.nodePrettyPrint])
        guard let outData = xmlString.data(using: .utf8) else {
            throw NSError(
                domain: "FocusCull.CullFinalizer",
                code: -2,
                userInfo: [NSLocalizedDescriptionKey: "无法编码 UTF-8 XMP 内容"]
            )
        }
        return outData
    }

    // MARK: - 伴随文件发现（RAW+JPEG 同名图像 + .xmp）

    /// 查找同目录下同文件名前缀（stem）的伴随文件（如 RAW 对应的 JPG/HIF，以及 .xmp）
    public static func findCompanionURLs(
        for primaryURL: URL,
        includeCompanionPhotos: Bool,
        includeXMPSidecar: Bool,
        marks: [URL: CullMark] = [:]
    ) -> [URL] {
        guard includeCompanionPhotos || includeXMPSidecar else { return [] }

        let standardized = primaryURL.standardizedFileURL
        let dir = standardized.deletingLastPathComponent()
        let stemLower = standardized.deletingPathExtension().lastPathComponent.lowercased()
        let fullLower = standardized.lastPathComponent.lowercased()
        let fm = FileManager.default

        guard let siblings = try? fm.contentsOfDirectory(
            at: dir,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }

        var companions: [URL] = []
        for candidate in siblings {
            let stdCandidate = candidate.standardizedFileURL
            if stdCandidate == standardized { continue }
            if (try? stdCandidate.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true {
                continue
            }

            let extLower = stdCandidate.pathExtension.lowercased()
            let candidateNameLower = stdCandidate.lastPathComponent.lowercased()
            let candidateStemLower = stdCandidate.deletingPathExtension().lastPathComponent.lowercased()

            if extLower == "xmp" {
                guard includeXMPSidecar else { continue }
                // 匹配 `<stem>.xmp` 或 `<filename>.xmp`（如 `DSC_0001.xmp` 或 `DSC_0001.ARW.xmp`）
                if candidateStemLower == stemLower || candidateNameLower == "\(fullLower).xmp" {
                    companions.append(stdCandidate)
                }
            } else if includeCompanionPhotos {
                guard candidateStemLower == stemLower else { continue }
                guard PhotoScanner.supportedExtensions.contains(extLower) else { continue }
                // 若用户显式将同名伴随图（例如单独把 JPG）标为留用，不强制拖走该留用文件
                if marks[stdCandidate]?.flag == .pick {
                    continue
                }
                companions.append(stdCandidate)
            }
        }

        companions.sort {
            $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending
        }
        return companions
    }

    // MARK: - 内部实现：移动至 _Rejected 或废纸篓

    private static func executeMoveOrTrash(
        moveToTrash: Bool,
        marks: [URL: CullMark],
        orderedCandidates: [URL],
        rootFolder: URL?,
        options: CullFinalizerOptions,
        progress: (@Sendable (Int, Int, URL) -> Void)?
    ) -> CullFinalizeReport {
        let action: CullFinalizeAction = moveToTrash ? .moveToTrash : .moveToRejectedFolder
        let rejectedPrimaries = orderedCandidates.filter { marks[$0]?.flag == .reject }
        guard !rejectedPrimaries.isEmpty else {
            let defaultRejDir = moveToTrash ? nil : rootFolder?.standardizedFileURL.appendingPathComponent(options.rejectedFolderName, isDirectory: true)
            return CullFinalizeReport(action: action, items: [], rejectedFolderURL: defaultRejDir)
        }

        let rejectedPrimarySet = Set(rejectedPrimaries)
        let fm = FileManager.default
        var processedSources = Set<URL>()
        var results: [CullFileOperationItem] = []
        var firstRejectedDir: URL? = nil

        let total = rejectedPrimaries.count
        for (index, primaryURL) in rejectedPrimaries.enumerated() {
            if processedSources.contains(primaryURL) {
                progress?(index + 1, total, primaryURL)
                continue
            }

            let companions = findCompanionURLs(
                for: primaryURL,
                includeCompanionPhotos: options.includeCompanionFiles,
                includeXMPSidecar: options.includeXMPSidecar,
                marks: marks
            ).filter { !processedSources.contains($0) }

            let bundle: [(url: URL, isCompanion: Bool)] = [(primaryURL, false)] + companions.map { url in
                // 若伴随图像本身也在主批次且被标为 reject，则作为主项统计而非纯附属项
                let isComp = !rejectedPrimarySet.contains(url)
                return (url, isComp)
            }

            if moveToTrash {
                for entry in bundle {
                    processedSources.insert(entry.url)
                    do {
                        var resulting: NSURL?
                        try fm.trashItem(at: entry.url, resultingItemURL: &resulting)
                        results.append(CullFileOperationItem(
                            sourceURL: entry.url,
                            destinationURL: (resulting as URL?)?.standardizedFileURL,
                            action: .moveToTrash,
                            isCompanion: entry.isCompanion,
                            succeeded: true
                        ))
                    } catch {
                        results.append(CullFileOperationItem(
                            sourceURL: entry.url,
                            destinationURL: nil,
                            action: .moveToTrash,
                            isCompanion: entry.isCompanion,
                            succeeded: false,
                            errorMessage: error.localizedDescription
                        ))
                    }
                }
            } else {
                let targetDir = rejectedDirectory(for: primaryURL, rootFolder: rootFolder, folderName: options.rejectedFolderName)
                if firstRejectedDir == nil {
                    firstRejectedDir = targetDir
                }

                do {
                    try fm.createDirectory(at: targetDir, withIntermediateDirectories: true)
                } catch {
                    for entry in bundle {
                        processedSources.insert(entry.url)
                        results.append(CullFileOperationItem(
                            sourceURL: entry.url,
                            destinationURL: nil,
                            action: .moveToRejectedFolder,
                            isCompanion: entry.isCompanion,
                            succeeded: false,
                            errorMessage: "无法创建 \(options.rejectedFolderName) 文件夹：\(error.localizedDescription)"
                        ))
                    }
                    progress?(index + 1, total, primaryURL)
                    continue
                }

                let destinations = allocateNonCollidingDestinations(
                    for: bundle.map(\.url),
                    in: targetDir,
                    fileManager: fm
                )

                for (entry, destURL) in zip(bundle, destinations) {
                    processedSources.insert(entry.url)
                    do {
                        try fm.moveItem(at: entry.url, to: destURL)
                        results.append(CullFileOperationItem(
                            sourceURL: entry.url,
                            destinationURL: destURL,
                            action: .moveToRejectedFolder,
                            isCompanion: entry.isCompanion,
                            succeeded: true
                        ))
                    } catch {
                        results.append(CullFileOperationItem(
                            sourceURL: entry.url,
                            destinationURL: destURL,
                            action: .moveToRejectedFolder,
                            isCompanion: entry.isCompanion,
                            succeeded: false,
                            errorMessage: error.localizedDescription
                        ))
                    }
                }
            }

            progress?(index + 1, total, primaryURL)
        }

        return CullFinalizeReport(
            action: action,
            items: results,
            rejectedFolderURL: firstRejectedDir
        )
    }

    private static func rejectedDirectory(for photoURL: URL, rootFolder: URL?, folderName: String) -> URL {
        let parent = photoURL.standardizedFileURL.deletingLastPathComponent()
        if let root = rootFolder?.standardizedFileURL {
            let rootPath = root.path
            let parentPath = parent.path
            if parentPath == rootPath {
                return root.appendingPathComponent(folderName, isDirectory: true)
            }
        }
        return parent.appendingPathComponent(folderName, isDirectory: true)
    }

    /// 为同一张照片及其伴随文件分配一致的防重名后缀（例如 `DSC_0001_2.ARW`、`DSC_0001_2.JPG`、`DSC_0001_2.xmp`）
    private static func allocateNonCollidingDestinations(
        for sourceURLs: [URL],
        in targetDirectory: URL,
        fileManager: FileManager
    ) -> [URL] {
        guard let primary = sourceURLs.first else { return [] }
        let baseStem = primary.deletingPathExtension().lastPathComponent

        func candidateURLs(suffixIndex: Int) -> [URL] {
            let suffix = suffixIndex == 1 ? "" : "_\(suffixIndex)"
            return sourceURLs.map { src in
                let name = src.lastPathComponent
                let ext = src.pathExtension
                let stem = src.deletingPathExtension().lastPathComponent
                // 处理类似 `DSC_0001.ARW.xmp` 的双扩展名旁注文件
                if ext.lowercased() == "xmp",
                   stem.lowercased().hasPrefix(baseStem.lowercased() + ".") {
                    let midExt = String(stem.dropFirst(baseStem.count + 1))
                    return targetDirectory.appendingPathComponent("\(baseStem)\(suffix).\(midExt).\(ext)")
                } else if !ext.isEmpty {
                    return targetDirectory.appendingPathComponent("\(stem)\(suffix).\(ext)")
                } else {
                    return targetDirectory.appendingPathComponent("\(name)\(suffix)")
                }
            }
        }

        var attempt = 1
        while attempt < 10_000 {
            let candidates = candidateURLs(suffixIndex: attempt)
            let hasCollision = candidates.contains { fileManager.fileExists(atPath: $0.path) }
            if !hasCollision {
                return candidates.map(\.standardizedFileURL)
            }
            attempt += 1
        }

        let fallbackUUID = UUID().uuidString.prefix(6)
        return sourceURLs.map { src in
            let ext = src.pathExtension
            let stem = src.deletingPathExtension().lastPathComponent
            let fileName = ext.isEmpty ? "\(stem)_\(fallbackUUID)" : "\(stem)_\(fallbackUUID).\(ext)"
            return targetDirectory.appendingPathComponent(fileName).standardizedFileURL
        }
    }

    // MARK: - 内部实现：仅写入 XMP

    /// 合并共享同一 `.xmp` 旁注文件的多张同名伴随图（如 RAW+JPEG）的标记：
    /// - 留废优先级：`.pick` > `.reject` > `.none`（显式留用不被剔除或未标覆盖）
    /// - 星级优先级：取最高非零星级（非零星级不被 0 覆盖）
    /// - 色标优先级：非 `.none` 优先，RAW 优先于同目录其他格式
    public static func mergeMarksForSharedXMP(_ entries: [(url: URL, mark: CullMark)]) -> CullMark {
        guard let first = entries.first else { return .unmarked }
        if entries.count == 1 { return first.mark }

        // RAW 优先排前，其余保持原顺序
        let prioritized = entries.sorted { lhs, rhs in
            let lRaw = PhotoScanner.isRAW(lhs.url)
            let rRaw = PhotoScanner.isRAW(rhs.url)
            if lRaw != rRaw { return lRaw }
            return false
        }

        let mergedFlag: PickFlag = {
            if prioritized.contains(where: { $0.mark.flag == .pick }) {
                return .pick
            }
            if prioritized.contains(where: { $0.mark.flag == .reject }) {
                return .reject
            }
            return .none
        }()

        let mergedRating = prioritized.map(\.mark.rating).max() ?? 0
        let mergedColor = prioritized.first(where: { $0.mark.color != .none })?.mark.color ?? .none

        return CullMark(flag: mergedFlag, rating: mergedRating, color: mergedColor)
    }

    private static func executeWriteXMP(
        marks: [URL: CullMark],
        orderedCandidates: [URL],
        progress: (@Sendable (Int, Int, URL) -> Void)?
    ) -> CullFinalizeReport {
        // 对所有有非空标记的照片写入/合并 .xmp
        let targets = orderedCandidates.filter { url in
            guard let mark = marks[url] else { return false }
            return !mark.isEmpty
        }

        guard !targets.isEmpty else {
            return CullFinalizeReport(action: .writeXMPOnly, items: [], rejectedFolderURL: nil)
        }

        // 按解析出的 `.xmp` 路径分组，保证同名 RAW+JPEG 共用 `<stem>.xmp` 时按优先级合并后再单次写入
        var orderedXMPURLs: [URL] = []
        var entriesByXMP: [URL: [(url: URL, mark: CullMark)]] = [:]

        for photoURL in targets {
            guard let mark = marks[photoURL] else { continue }
            let xmpURL = resolveXMPSidecarURL(for: photoURL)
            if entriesByXMP[xmpURL] == nil {
                orderedXMPURLs.append(xmpURL)
            }
            entriesByXMP[xmpURL, default: []].append((photoURL, mark))
        }

        var results: [CullFileOperationItem] = []
        results.reserveCapacity(targets.count)
        let total = targets.count
        var completed = 0

        for xmpURL in orderedXMPURLs {
            guard let groupEntries = entriesByXMP[xmpURL], !groupEntries.isEmpty else { continue }
            let effectiveMark = mergeMarksForSharedXMP(groupEntries)

            do {
                try writeOrMergeXMP(mark: effectiveMark, to: xmpURL)
                for entry in groupEntries {
                    results.append(CullFileOperationItem(
                        sourceURL: entry.url,
                        destinationURL: xmpURL,
                        action: .writeXMPOnly,
                        isCompanion: false,
                        succeeded: true
                    ))
                    completed += 1
                    progress?(completed, total, entry.url)
                }
            } catch {
                for entry in groupEntries {
                    results.append(CullFileOperationItem(
                        sourceURL: entry.url,
                        destinationURL: xmpURL,
                        action: .writeXMPOnly,
                        isCompanion: false,
                        succeeded: false,
                        errorMessage: error.localizedDescription
                    ))
                    completed += 1
                    progress?(completed, total, entry.url)
                }
            }
        }

        return CullFinalizeReport(action: .writeXMPOnly, items: results, rejectedFolderURL: nil)
    }

    // MARK: - XML DOM 辅助

    private static func makeFreshXMPDocument() -> XMLDocument {
        let xmpmeta = XMLElement(name: "x:xmpmeta")
        if let ns = XMLNode.namespace(withName: "x", stringValue: xmpMetaNamespaceURI) as? XMLNode {
            xmpmeta.addNamespace(ns)
        }
        if let tk = XMLNode.attribute(withName: "x:xmptk", stringValue: "FocusCull") as? XMLNode {
            xmpmeta.addAttribute(tk)
        }

        let rdf = XMLElement(name: "rdf:RDF")
        if let rdfNS = XMLNode.namespace(withName: "rdf", stringValue: rdfNamespaceURI) as? XMLNode {
            rdf.addNamespace(rdfNS)
        }

        let desc = XMLElement(name: "rdf:Description")
        if let about = XMLNode.attribute(withName: "rdf:about", stringValue: "") as? XMLNode {
            desc.addAttribute(about)
        }
        if let xmpNS = XMLNode.namespace(withName: "xmp", stringValue: xmpNamespaceURI) as? XMLNode {
            desc.addNamespace(xmpNS)
        }

        rdf.addChild(desc)
        xmpmeta.addChild(rdf)
        return XMLDocument(rootElement: xmpmeta)
    }

    private static func ensureRDFDescriptionElement(in doc: XMLDocument) -> XMLElement {
        guard let root = doc.rootElement() else {
            let fresh = makeFreshXMPDocument()
            let freshRoot = fresh.rootElement()!
            freshRoot.detach()
            doc.setRootElement(freshRoot)
            return ensureRDFDescriptionElement(in: doc)
        }

        let rdfElement: XMLElement = {
            if root.localName == "RDF" || root.name == "rdf:RDF" {
                return root
            }
            if let found = findFirstElement(localName: "RDF", in: root) {
                return found
            }
            let created = XMLElement(name: "rdf:RDF")
            if let ns = XMLNode.namespace(withName: "rdf", stringValue: rdfNamespaceURI) as? XMLNode {
                created.addNamespace(ns)
            }
            root.addChild(created)
            return created
        }()

        let descriptions = (rdfElement.children ?? []).compactMap { $0 as? XMLElement }.filter {
            $0.localName == "Description" || $0.name == "rdf:Description"
        }

        if let preferred = descriptions.first(where: { elem in
            let hasXMPNS = (elem.namespaces ?? []).contains { $0.stringValue == xmpNamespaceURI || $0.name == "xmp" }
            let hasXMPAttr = (elem.attributes ?? []).contains { ($0.name ?? "").hasPrefix("xmp:") }
            return hasXMPNS || hasXMPAttr
        }) ?? descriptions.first {
            return preferred
        }

        let createdDesc = XMLElement(name: "rdf:Description")
        if let about = XMLNode.attribute(withName: "rdf:about", stringValue: "") as? XMLNode {
            createdDesc.addAttribute(about)
        }
        rdfElement.addChild(createdDesc)
        return createdDesc
    }

    private static func findFirstElement(localName: String, in parent: XMLElement) -> XMLElement? {
        for child in parent.children ?? [] {
            guard let elem = child as? XMLElement else { continue }
            if elem.localName == localName || elem.name?.hasSuffix(":\(localName)") == true || elem.name == localName {
                return elem
            }
            if let nested = findFirstElement(localName: localName, in: elem) {
                return nested
            }
        }
        return nil
    }

    private static func ensureNamespace(prefix: String, uri: String, on element: XMLElement) {
        var cursor: XMLElement? = element
        while let current = cursor {
            if let namespaces = current.namespaces,
               namespaces.contains(where: { $0.name == prefix || $0.stringValue == uri }) {
                return
            }
            cursor = current.parent as? XMLElement
        }
        if let ns = XMLNode.namespace(withName: prefix, stringValue: uri) as? XMLNode {
            element.addNamespace(ns)
        }
    }

    private static func removeChildElements(localName: String, inRDFRootOf doc: XMLDocument) {
        guard let root = doc.rootElement() else { return }
        removeChildElementsRecursively(localName: localName, in: root)
    }

    private static func removeChildElementsRecursively(localName: String, in element: XMLElement) {
        let children = element.children ?? []
        for idx in stride(from: children.count - 1, through: 0, by: -1) {
            guard let childElem = children[idx] as? XMLElement else { continue }
            let matchesName = childElem.localName == localName
                || childElem.name == "xmp:\(localName)"
            let isXMPOrUnqualified = childElem.uri == nil
                || childElem.uri == xmpNamespaceURI
                || (childElem.name?.hasPrefix("xmp:") == true)
            if matchesName && isXMPOrUnqualified {
                element.removeChild(at: idx)
            } else {
                removeChildElementsRecursively(localName: localName, in: childElem)
            }
        }
    }

    private static func setOrReplaceAttribute(
        name: String,
        localName: String,
        value: String,
        on element: XMLElement
    ) {
        removeAttribute(localName: localName, on: element)
        if let attr = XMLNode.attribute(withName: name, stringValue: value) as? XMLNode {
            element.addAttribute(attr)
        }
    }

    private static func removeAttribute(localName: String, on element: XMLElement) {
        let attrs = element.attributes ?? []
        for attr in attrs {
            let attrName = attr.name ?? ""
            if attrName == "xmp:\(localName)" || attr.localName == localName && (attr.uri == xmpNamespaceURI || attrName.hasPrefix("xmp:")) {
                element.removeAttribute(forName: attrName)
            }
        }
    }
}
