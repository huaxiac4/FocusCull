import AppKit
import FocusCullCore
import Foundation
import SwiftUI
import UniformTypeIdentifiers

// MARK: - 应用核心状态管理

@MainActor
public final class AppModel: ObservableObject {
    public typealias NavigationDirection = CullNavigationDirection

    // 内部语义提示色（避免强耦合 Theme 文件，保证状态层独立编译）
    private static let sharpTint = Color(red: 0.18, green: 0.74, blue: 0.48)
    private static let softTint = Color(red: 0.92, green: 0.62, blue: 0.18)
    private static let failedTint = Color(red: 0.88, green: 0.32, blue: 0.34)

    // MARK: - 批次与照片数据

    @Published public var photos: [PhotoItem] = []
    @Published public var folderURL: URL?
    @Published public var phase: AppPhase = .empty

    // MARK: - 选片标记、连拍组与视图模式

    @Published public var marks: [URL: CullMark] = [:]
    @Published public var bursts: [BurstGroup] = []
    @Published public var expandedBurstIDs: Set<String> = []

    @Published public var viewMode: ViewMode = .grid {
        didSet {
            guard oldValue != viewMode else { return }
            handleViewModeChanged(from: oldValue, to: viewMode)
        }
    }

    @Published public var currentURL: URL? = nil {
        didSet {
            if let url = currentURL?.standardizedFileURL {
                if url != currentURL {
                    currentURL = url
                    return
                }
                recordViewed(url)
            }
        }
    }

    @Published public var compareURLs: [URL] = [] {
        didSet {
            for url in compareURLs {
                recordViewed(url)
            }
        }
    }

    /// 供检片视图在加载/布局就绪后消费的「定位到合焦框 100%」待执行目标（避免硬编码延时竞态）
    @Published public var pendingZoomToFocusURL: URL? = nil

    @Published public private(set) var viewedURLs: Set<URL> = []

    @Published public var autoAdvanceAfterMark: Bool = true {
        didSet {
            guard !isSyncingSettings else { return }
            if settings.autoAdvanceAfterMark != autoAdvanceAfterMark {
                isSyncingSettings = true
                settings.autoAdvanceAfterMark = autoAdvanceAfterMark
                isSyncingSettings = false
            }
        }
    }

    // MARK: - 撤销 / 重做状态

    @Published public private(set) var canUndo: Bool = false
    @Published public private(set) var canRedo: Bool = false
    @Published public private(set) var undoActionTitle: String? = nil
    @Published public private(set) var redoActionTitle: String? = nil

    // MARK: - 筛选与排序

    @Published public var flagFilter: FlagFilterMode = .all
    @Published public var minRating: Int = 0
    @Published public var colorFilter: ColorLabel? = nil

    @Published public var aiFilter: AIFilterMode = .all {
        didSet {
            guard !isSyncingFilter else { return }
            isSyncingFilter = true
            switch aiFilter {
            case .all, .failed: filter = .all
            case .sharp: filter = .sharp
            case .soft: filter = .blurry
            }
            isSyncingFilter = false
        }
    }

    /// 兼容旧版视图的合焦筛选属性（与 `aiFilter` 双向同步）
    @Published public var filter: FocusFilterMode = .all {
        didSet {
            guard !isSyncingFilter else { return }
            isSyncingFilter = true
            switch filter {
            case .all: aiFilter = .all
            case .sharp: aiFilter = .sharp
            case .blurry: aiFilter = .soft
            }
            isSyncingFilter = false
        }
    }

    @Published public var subjectFilter: PhotoSubject? = nil
    @Published public var formatFilter: FormatFilterMode = .all
    @Published public var burstsCollapsed: Bool = false
    @Published public var sortOrder: PhotoSortOrder = .captureDate

    // MARK: - 阈值与归一化状态

    @Published public var threshold: Double = 50.0
    @Published public var autoThreshold: Double = 50.0
    @Published public var isAutoThreshold: Bool = true
    @Published public var isLowSharpnessBatch: Bool = false

    // MARK: - 选中与兼容预览状态

    @Published public var selectedURLs: Set<URL> = []
    @Published public var previewURL: URL? = nil

    // MARK: - 收尾流程状态

    @Published public var showingFinalizeSheet: Bool = false
    @Published public var isFinalizing: Bool = false
    @Published public var finalizeProgress: (done: Int, total: Int)? = nil
    @Published public var lastFinalizeReport: CullFinalizeReport? = nil

    // MARK: - 反馈与弹窗

    @Published public var toast: ToastMessage? = nil
    @Published public var alertTitle: String = ""
    @Published public var alertMessage: String = ""
    @Published public var showingAlert: Bool = false

    // MARK: - 统计与进度

    @Published public var analyzedDuration: TimeInterval = 0
    @Published public var metalCount: Int = 0
    @Published public var cpuCount: Int = 0
    @Published public var failedCount: Int = 0
    @Published public var appendProgress: (done: Int, total: Int)? = nil

    // MARK: - 设置与操作记录

    @Published public var settings: AppSettings {
        didSet {
            saveSettings()
            if !isSyncingSettings && oldValue.autoAdvanceAfterMark != settings.autoAdvanceAfterMark {
                isSyncingSettings = true
                autoAdvanceAfterMark = settings.autoAdvanceAfterMark
                isSyncingSettings = false
            }
            if abs(oldValue.burstMaxGap - settings.burstMaxGap) > 1e-6 {
                recomputeBursts()
            }
            if oldValue.theme != settings.theme {
                appendLog(.theme, action: "切换强调色主题", detail: settings.theme.title)
            } else if oldValue.appearance != settings.appearance {
                appendLog(.theme, action: "切换外观模式", detail: settings.appearance.title)
            }
        }
    }
    @Published public var operationLogs: [OperationLogEntry] = []

    // 显式删除确认对话框状态（仅菜单栏显式触发）
    @Published public var pendingTrashURLs: [URL] = []
    @Published public var showingTrashConfirm: Bool = false
    @Published public var pendingPermanentDeleteURLs: [URL] = []
    @Published public var showingPermanentDeleteConfirm: Bool = false

    // MARK: - 内部任务与索引缓存

    private struct MarkUndoEntry {
        let title: String
        let previousMarks: [URL: CullMark]
        let updatedMarks: [URL: CullMark]
        let previousCurrentURL: URL?
    }

    private var scanTask: Task<Void, Never>?
    private var toastTask: Task<Void, Never>?
    private var marksSaveTask: Task<Void, Never>?
    private var rawAnalyses: [PhotoAnalysis] = []
    private var photoIndexByURL: [URL: PhotoItem] = [:]
    private var burstByURL: [URL: BurstGroup] = [:]
    private var undoStack: [MarkUndoEntry] = []
    private var redoStack: [MarkUndoEntry] = []
    private var isSyncingSettings: Bool = false
    private var isSyncingFilter: Bool = false

    private static let settingsKey = "FocusCull.AppSettings.v1"
    private static let maxLogCount = 800
    private static let maxUndoDepth = 200

    public init() {
        let loadedSettings = Self.loadSettings()
        self.settings = loadedSettings
        self.autoAdvanceAfterMark = loadedSettings.autoAdvanceAfterMark
        self.operationLogs = Self.loadLogs()

        // 应用退出前确保待落盘的选片标记立即写入磁盘
        NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.persistCurrentMarks(immediate: true)
            }
        }

        // 若开启「启动时恢复上次文件夹」且路径仍有效，自动加载
        if loadedSettings.restoreLastFolderOnLaunch, !loadedSettings.lastFolderPath.isEmpty {
            let url = URL(fileURLWithPath: loadedSettings.lastFolderPath)
            var isDir: ObjCBool = false
            if FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue {
                Task { @MainActor in
                    self.loadFolder(url)
                }
            }
        }
    }

    // MARK: - 选片统计（已看 / 总数 / 留用 / 剔除 / 未标）

    public var totalCount: Int {
        photos.count
    }

    public var viewedCount: Int {
        guard !photos.isEmpty else { return 0 }
        let validSet = Set(photos.map(\.url))
        return viewedURLs.intersection(validSet).count
    }

    public var pickCount: Int {
        photos.reduce(0) { acc, item in
            acc + ((marks[item.url]?.flag == .pick) ? 1 : 0)
        }
    }

    public var rejectCount: Int {
        photos.reduce(0) { acc, item in
            acc + ((marks[item.url]?.flag == .reject) ? 1 : 0)
        }
    }

    public var unmarkedCount: Int {
        photos.reduce(0) { acc, item in
            acc + (((marks[item.url]?.flag ?? PickFlag.none) == PickFlag.none) ? 1 : 0)
        }
    }

    public var flagCounts: [FlagFilterMode: Int] {
        var picks = 0
        var rejects = 0
        var unmarked = 0
        for item in photos {
            switch marks[item.url]?.flag ?? .none {
            case .pick: picks += 1
            case .reject: rejects += 1
            case .none: unmarked += 1
            }
        }
        return [
            .all: photos.count,
            .unmarked: unmarked,
            .picks: picks,
            .rejects: rejects
        ]
    }

    public var aiCounts: [AIFilterMode: Int] {
        var sharp = 0
        var soft = 0
        var failed = 0
        for item in photos {
            if item.isFailed {
                failed += 1
            } else if item.isSharp {
                sharp += 1
            } else {
                soft += 1
            }
        }
        return [
            .all: photos.count,
            .sharp: sharp,
            .soft: soft,
            .failed: failed
        ]
    }

    public var sharpCount: Int {
        photos.filter { !$0.isFailed && $0.isSharp }.count
    }

    public var blurryCount: Int {
        photos.filter { !$0.isFailed && !$0.isSharp }.count
    }

    public var softCount: Int { blurryCount }

    public var burstCount: Int { bursts.count }

    public var isScanning: Bool {
        if case .scanning = phase { return true }
        return false
    }

    public var hasActiveFilters: Bool {
        flagFilter != .all
            || minRating > 0
            || colorFilter != nil
            || aiFilter != .all
            || subjectFilter != nil
            || formatFilter != .all
    }

    public func resetFilters() {
        flagFilter = .all
        minRating = 0
        colorFilter = nil
        aiFilter = .all
        subjectFilter = nil
        formatFilter = .all
    }

    /// 各类 AI 主体数量统计
    public var subjectCounts: [PhotoSubject: Int] {
        var counts: [PhotoSubject: Int] = [:]
        for item in photos where !item.isFailed {
            let sub = item.analysis.subject?.subject ?? .unknown
            let bucket: PhotoSubject = (sub == .unknown) ? .other : sub
            counts[bucket, default: 0] += 1
        }
        return counts
    }

    /// 各格式数量统计
    public var formatCounts: [FormatFilterMode: Int] {
        var counts: [FormatFilterMode: Int] = [
            .all: photos.count,
            .hifHeic: 0,
            .jpeg: 0,
            .raw: 0
        ]
        for item in photos {
            switch item.analysis.formatKind {
            case .hifHeic: counts[.hifHeic, default: 0] += 1
            case .jpeg: counts[.jpeg, default: 0] += 1
            case .raw: counts[.raw, default: 0] += 1
            case .otherStandard: break
            }
        }
        return counts
    }

    // MARK: - 照片查询与连拍组辅助

    public func photoItem(for url: URL) -> PhotoItem? {
        photoIndexByURL[url.standardizedFileURL]
    }

    public func mark(for url: URL) -> CullMark {
        marks[url.standardizedFileURL] ?? .unmarked
    }

    public func sharpProbability(for url: URL) -> Double? {
        photoIndexByURL[url.standardizedFileURL]?.sharpProbability
    }

    public func burstGroup(for url: URL) -> BurstGroup? {
        burstByURL[url.standardizedFileURL]
    }

    public func isBestInBurst(_ url: URL) -> Bool {
        let std = url.standardizedFileURL
        guard let group = burstByURL[std] else { return false }
        return group.bestURL?.standardizedFileURL == std
    }

    public func burstFrameInfo(
        for url: URL
    ) -> (group: BurstGroup, frameIndex: Int, frameNumber: Int, totalFrames: Int, isBest: Bool)? {
        let std = url.standardizedFileURL
        guard let group = burstByURL[std], let idx = group.index(of: std) else {
            return nil
        }
        return (
            group: group,
            frameIndex: idx,
            frameNumber: idx + 1,
            totalFrames: group.urls.count,
            isBest: group.bestURL?.standardizedFileURL == std
        )
    }

    public func burstPhotos(for burstID: String) -> [PhotoItem] {
        guard let group = bursts.first(where: { $0.id == burstID }) else { return [] }
        return group.urls.compactMap { photoIndexByURL[$0.standardizedFileURL] }
    }

    public func isBurstExpanded(_ burstID: String) -> Bool {
        !burstsCollapsed || expandedBurstIDs.contains(burstID)
    }

    public func toggleBurstExpanded(_ burstID: String) {
        if expandedBurstIDs.contains(burstID) {
            expandedBurstIDs.remove(burstID)
        } else {
            expandedBurstIDs.insert(burstID)
        }
    }

    public func collapseAllBursts() {
        burstsCollapsed = true
        expandedBurstIDs.removeAll()
    }

    public func expandAllBursts() {
        burstsCollapsed = false
        expandedBurstIDs.removeAll()
    }

    // MARK: - 过滤与排序后的照片列表

    /// 过滤并排序后的全量可见照片（未折叠连拍组）
    public var filteredPhotosUncollapsed: [PhotoItem] {
        let base = photos.filter { item in
            let itemMark = marks[item.url] ?? .unmarked

            // 1. 留用/剔除/未标筛选
            switch flagFilter {
            case .all:
                break
            case .unmarked:
                if itemMark.flag != .none { return false }
            case .picks:
                if itemMark.flag != .pick { return false }
            case .rejects:
                if itemMark.flag != .reject { return false }
            }

            // 2. 最低星级筛选
            if minRating > 0 && itemMark.rating < minRating {
                return false
            }

            // 3. 色标筛选
            if let colorFilter, itemMark.color != colorFilter {
                return false
            }

            // 4. AI 合焦建议筛选
            switch aiFilter {
            case .all:
                break
            case .sharp:
                if item.isFailed || !item.isSharp { return false }
            case .soft:
                if item.isFailed || item.isSharp { return false }
            case .failed:
                if !item.isFailed { return false }
            }

            // 5. AI 主体筛选
            if let subjectFilter {
                if item.isFailed { return false }
                let actual = item.analysis.subject?.subject ?? .unknown
                let normalizedActual: PhotoSubject = (actual == .unknown) ? .other : actual
                if normalizedActual != subjectFilter { return false }
            }

            // 6. 格式筛选
            switch formatFilter {
            case .all:
                break
            case .hifHeic:
                if item.analysis.formatKind != .hifHeic { return false }
            case .jpeg:
                if item.analysis.formatKind != .jpeg { return false }
            case .raw:
                if item.analysis.formatKind != .raw { return false }
            }

            return true
        }

        return sortPhotos(base)
    }

    /// 折叠态连拍组的唯一代表帧选取逻辑（供 `filteredPhotos` 与网格视图 `PhotoGridView` 共用，确保 100% 一致）：
    /// 优先返回在当前筛选候选集中的 `bestURL`，否则返回组内 `rankingScore` 最高者（同分取 `rawScore` 更高者）。
    public func collapsedRepresentative(for burst: BurstGroup, in candidates: [PhotoItem]) -> PhotoItem? {
        guard !candidates.isEmpty else { return nil }
        if let best = burst.bestURL?.standardizedFileURL,
           let bestItem = candidates.first(where: { $0.url == best }) {
            return bestItem
        }
        return candidates.max { lhs, rhs in
            if abs(lhs.analysis.rankingScore - rhs.analysis.rankingScore) > 1e-9 {
                return lhs.analysis.rankingScore < rhs.analysis.rankingScore
            }
            return lhs.analysis.rawScore < rhs.analysis.rawScore
        }
    }

    /// 从当前未折叠筛选列表计算指定连拍组的折叠代表帧
    public func collapsedRepresentative(for burst: BurstGroup) -> PhotoItem? {
        let memberSet = Set(burst.urls.map(\.standardizedFileURL))
        let candidates = filteredPhotosUncollapsed.filter { memberSet.contains($0.url) }
        return collapsedRepresentative(for: burst, in: candidates)
    }

    /// 当前界面展示的可见照片列表（当 `burstsCollapsed == true` 时，未单独展开的连拍组折叠为代表帧）
    public var filteredPhotos: [PhotoItem] {
        let uncollapsed = filteredPhotosUncollapsed
        guard burstsCollapsed, !bursts.isEmpty else {
            return uncollapsed
        }

        // 使用统一的 collapsedRepresentative(for:in:) 计算代表帧，消除网格与导航错位
        let uncollapsedByURL = Dictionary(uniqueKeysWithValues: uncollapsed.map { ($0.url, $0) })
        var representativeByBurstID: [String: URL] = [:]

        for group in bursts where !expandedBurstIDs.contains(group.id) {
            let matchingInGroup = group.urls.compactMap { uncollapsedByURL[$0.standardizedFileURL] }
            if let rep = collapsedRepresentative(for: group, in: matchingInGroup) {
                representativeByBurstID[group.id] = rep.url
            }
        }

        var emittedBurstIDs = Set<String>()
        var collapsedList: [PhotoItem] = []
        collapsedList.reserveCapacity(uncollapsed.count)

        for item in uncollapsed {
            guard let group = burstByURL[item.url],
                  !expandedBurstIDs.contains(group.id),
                  let repURL = representativeByBurstID[group.id] else {
                collapsedList.append(item)
                continue
            }
            if emittedBurstIDs.insert(group.id).inserted, let repItem = uncollapsedByURL[repURL] {
                collapsedList.append(repItem)
            }
        }

        return collapsedList
    }

    public var visibleBlurryPhotos: [PhotoItem] {
        filteredPhotos.filter { !$0.isFailed && !$0.isSharp }
    }

    public var visibleSharpPhotos: [PhotoItem] {
        filteredPhotos.filter { !$0.isFailed && $0.isSharp }
    }

    public var visibleFailedPhotos: [PhotoItem] {
        filteredPhotos.filter { $0.isFailed }
    }

    /// 生成 20 个区间的清晰度分布直方图数据
    public func scoreHistogramBins(binCount: Int = 20) -> [Int] {
        var bins = [Int](repeating: 0, count: binCount)
        for item in photos where !item.isFailed {
            let idx = min(binCount - 1, max(0, Int(floor(item.score / 100.0 * Double(binCount)))))
            bins[idx] += 1
        }
        return bins
    }

    // MARK: - 打标系统（支持单张 / 多选 / Undo-Redo / 自动跳下一张）

    public func setFlag(_ flag: PickFlag, for urls: [URL]? = nil, autoAdvance: Bool? = nil) {
        let targets = resolveMarkingTargets(explicitURLs: urls)
        guard !targets.isEmpty else { return }
        applyMarkMutation(
            targets: targets,
            actionTitle: "标记\(flag.title)",
            autoAdvance: autoAdvance
        ) { mark in
            mark.flag = flag
        }
    }

    public func setFlag(_ flag: PickFlag, for url: URL, autoAdvance: Bool? = nil) {
        setFlag(flag, for: [url], autoAdvance: autoAdvance)
    }

    public func toggleFlag(_ flag: PickFlag, for urls: [URL]? = nil, autoAdvance: Bool? = nil) {
        let targets = resolveMarkingTargets(explicitURLs: urls)
        guard !targets.isEmpty else { return }
        let allAlreadyFlagged = targets.allSatisfy { (marks[$0]?.flag ?? .none) == flag }
        let nextFlag: PickFlag = allAlreadyFlagged ? .none : flag
        applyMarkMutation(
            targets: targets,
            actionTitle: nextFlag == .none ? "清除留废标记" : "标记\(nextFlag.title)",
            autoAdvance: autoAdvance
        ) { mark in
            mark.flag = nextFlag
        }
    }

    public func toggleFlag(_ flag: PickFlag, for url: URL, autoAdvance: Bool? = nil) {
        toggleFlag(flag, for: [url], autoAdvance: autoAdvance)
    }

    public func setRating(_ rating: Int, for urls: [URL]? = nil, autoAdvance: Bool? = nil) {
        let clamped = min(max(0, rating), 5)
        let targets = resolveMarkingTargets(explicitURLs: urls)
        guard !targets.isEmpty else { return }
        applyMarkMutation(
            targets: targets,
            actionTitle: clamped == 0 ? "清除星级" : "评 \(clamped) 星",
            autoAdvance: autoAdvance
        ) { mark in
            mark.rating = clamped
        }
    }

    public func setRating(_ rating: Int, for url: URL, autoAdvance: Bool? = nil) {
        setRating(rating, for: [url], autoAdvance: autoAdvance)
    }

    public func setColor(_ color: ColorLabel, for urls: [URL]? = nil, autoAdvance: Bool? = nil) {
        let targets = resolveMarkingTargets(explicitURLs: urls)
        guard !targets.isEmpty else { return }
        applyMarkMutation(
            targets: targets,
            actionTitle: color == .none ? "清除色标" : "色标：\(color.title)",
            autoAdvance: autoAdvance
        ) { mark in
            mark.color = color
        }
    }

    public func setColor(_ color: ColorLabel, for url: URL, autoAdvance: Bool? = nil) {
        setColor(color, for: [url], autoAdvance: autoAdvance)
    }

    public func toggleColor(_ color: ColorLabel, for urls: [URL]? = nil, autoAdvance: Bool? = nil) {
        let targets = resolveMarkingTargets(explicitURLs: urls)
        guard !targets.isEmpty else { return }
        let allSame = targets.allSatisfy { (marks[$0]?.color ?? .none) == color }
        setColor(allSame ? .none : color, for: targets, autoAdvance: autoAdvance)
    }

    public func clearMark(for urls: [URL]? = nil, autoAdvance: Bool? = nil) {
        let targets = resolveMarkingTargets(explicitURLs: urls)
        guard !targets.isEmpty else { return }
        applyMarkMutation(
            targets: targets,
            actionTitle: "清除全部标记",
            autoAdvance: autoAdvance
        ) { mark in
            mark = .unmarked
        }
    }

    /// 比较视图一键「保留最佳，剔除其余」（支持单步撤销）
    @discardableResult
    public func keepBestAndRejectOthers(in urls: [URL]? = nil) -> URL? {
        let rawList = (urls ?? compareURLs).map(\.standardizedFileURL)
        var seen = Set<URL>()
        let targets = rawList.filter { seen.insert($0).inserted && photoIndexByURL[$0] != nil }
        guard targets.count >= 2 else { return targets.first }

        let items = targets.compactMap { photoIndexByURL[$0] }
        let bestItem = items
            .filter { !$0.isFailed }
            .max { lhs, rhs in
                if abs(lhs.analysis.rankingScore - rhs.analysis.rankingScore) > 1e-6 {
                    return lhs.analysis.rankingScore < rhs.analysis.rankingScore
                }
                if abs(lhs.score - rhs.score) > 1e-6 {
                    return lhs.score < rhs.score
                }
                return lhs.analysis.rawScore < rhs.analysis.rawScore
            } ?? items.first

        guard let bestURL = bestItem?.url else { return nil }

        var previous: [URL: CullMark] = [:]
        var updated: [URL: CullMark] = [:]
        for url in targets {
            let old = marks[url] ?? .unmarked
            var new = old
            new.flag = (url == bestURL) ? .pick : .reject
            if old != new {
                previous[url] = old
                updated[url] = new
            }
        }

        guard !updated.isEmpty else { return bestURL }

        commitUndoableMarkChange(
            title: "保留最佳，剔除其余 \(targets.count - 1) 张",
            previous: previous,
            updated: updated
        )
        currentURL = bestURL
        appendLog(
            .mark,
            action: "比较视图保留最佳帧",
            detail: "留用 \(bestURL.lastPathComponent)，剔除其余 \(targets.count - 1) 张"
        )
        showToast(
            "已留用 \(bestURL.lastPathComponent)，剔除其余 \(targets.count - 1) 张",
            icon: "checkmark.seal.fill",
            tint: Self.sharpTint,
            actionTitle: "撤销"
        ) { [weak self] in
            self?.undo()
        }
        return bestURL
    }

    /// 按 AI 建议预标记：将疑似失焦帧与每个连拍组的非最佳帧预标为 `.reject`（可单步撤销）
    @discardableResult
    public func applyAISuggestions(overwriteManualPicks: Bool = false) -> Int {
        guard !photos.isEmpty else { return 0 }

        var candidateRejects = Set<URL>()

        // 1. 疑似失焦帧
        for item in photos where !item.isFailed && !item.isSharp {
            candidateRejects.insert(item.url)
        }

        // 2. 每个多帧连拍组的非最佳帧
        for group in bursts where group.urls.count > 1 {
            guard let best = group.bestURL?.standardizedFileURL else { continue }
            for url in group.urls {
                let std = url.standardizedFileURL
                if std != best {
                    candidateRejects.insert(std)
                }
            }
        }

        var previous: [URL: CullMark] = [:]
        var updated: [URL: CullMark] = [:]

        for url in candidateRejects {
            let old = marks[url] ?? .unmarked
            if !overwriteManualPicks && old.flag == .pick {
                continue
            }
            if old.flag == .reject {
                continue
            }
            var new = old
            new.flag = .reject
            previous[url] = old
            updated[url] = new
        }

        guard !updated.isEmpty else {
            showToast("没有需要新增的 AI 剔除建议", icon: "sparkles", tint: settings.theme.accentColor)
            return 0
        }

        let affectedCount = updated.count
        commitUndoableMarkChange(
            title: "按 AI 建议预标记 \(affectedCount) 张剔除",
            previous: previous,
            updated: updated
        )
        appendLog(
            .mark,
            action: "按 AI 建议预标记",
            detail: "共预标 \(affectedCount) 张为剔除（疑似失焦及连拍非最佳帧）"
        )
        showToast(
            "已按 AI 建议预标记 \(affectedCount) 张剔除",
            icon: "sparkles",
            tint: Self.softTint,
            actionTitle: "撤销"
        ) { [weak self] in
            self?.undo()
        }
        return affectedCount
    }

    public func undo() {
        guard let entry = undoStack.popLast() else { return }
        for (url, oldMark) in entry.previousMarks {
            if oldMark.isEmpty {
                marks.removeValue(forKey: url)
            } else {
                marks[url] = oldMark
            }
        }
        if let prevURL = entry.previousCurrentURL, photoIndexByURL[prevURL] != nil {
            currentURL = prevURL
            selectedURLs = [prevURL]
        }
        redoStack.append(entry)
        syncUndoRedoPublishedState()
        persistCurrentMarks()
        showToast("已撤销：\(entry.title)", icon: "arrow.uturn.backward", tint: settings.theme.accentColor)
    }

    public func redo() {
        guard let entry = redoStack.popLast() else { return }
        for (url, newMark) in entry.updatedMarks {
            if newMark.isEmpty {
                marks.removeValue(forKey: url)
            } else {
                marks[url] = newMark
            }
        }
        undoStack.append(entry)
        syncUndoRedoPublishedState()
        persistCurrentMarks()
        showToast("已重做：\(entry.title)", icon: "arrow.uturn.forward", tint: settings.theme.accentColor)
    }

    // MARK: - 导航与比较视图辅助

    /// 当前视图模式下的导航列表：检片模式始终使用未折叠列表（可逐帧浏览连拍组），网格模式遵循连拍折叠状态
    private var navigationList: [PhotoItem] {
        viewMode == .loupe ? filteredPhotosUncollapsed : filteredPhotos
    }

    public func navigate(_ direction: CullNavigationDirection) {
        let list = navigationList
        guard !list.isEmpty else { return }

        let anchor = (currentURL ?? selectedURLs.first)?.standardizedFileURL
        let targetURL: URL?

        switch direction {
        case .first:
            targetURL = list.first?.url
        case .last:
            targetURL = list.last?.url
        case .next:
            if let anchor, let idx = list.firstIndex(where: { $0.url == anchor }) {
                targetURL = idx + 1 < list.count ? list[idx + 1].url : list[idx].url
            } else {
                targetURL = list.first?.url
            }
        case .previous:
            if let anchor, let idx = list.firstIndex(where: { $0.url == anchor }) {
                targetURL = idx > 0 ? list[idx - 1].url : list[0].url
            } else {
                targetURL = list.last?.url
            }
        case .nextBurst:
            targetURL = resolveAdjacentBurstTarget(from: anchor, forward: true)
        case .previousBurst:
            targetURL = resolveAdjacentBurstTarget(from: anchor, forward: false)
        }

        if let targetURL {
            currentURL = targetURL
            selectedURLs = [targetURL]
            if previewURL != nil {
                previewURL = targetURL
            }
        }
    }

    /// 进入检片视图（可选指定目标照片）
    public func openLoupe(for url: URL? = nil) {
        if let url = url?.standardizedFileURL {
            currentURL = url
            selectedURLs = [url]
        } else if currentURL == nil {
            let fallback = selectedURLs.first ?? filteredPhotos.first?.url
            currentURL = fallback
            if let fallback { selectedURLs = [fallback] }
        }
        viewMode = .loupe
    }

    /// 进入检片视图并请求在视图/图像就绪后定位到合焦框 100%
    public func openLoupeAndZoomToFocus(for url: URL) {
        let std = url.standardizedFileURL
        pendingZoomToFocusURL = std
        openLoupe(for: std)
    }

    /// 供 LoupeView 在目标照片就绪后消费待执行的 100% 定位请求
    @discardableResult
    public func consumePendingZoomToFocus(for url: URL) -> Bool {
        guard let pending = pendingZoomToFocusURL, pending == url.standardizedFileURL else {
            return false
        }
        pendingZoomToFocusURL = nil
        return true
    }

    /// 进入比较视图（若传入 2-4 张则使用；否则自动由多选/当前帧所属连拍组/相邻帧填充）
    public func enterCompare(urls: [URL]? = nil) {
        if let urls {
            setCompareURLs(urls)
        } else {
            populateDefaultCompareURLs(forceRefresh: true)
        }
        viewMode = .compare
    }

    public func toggleCompareMode() {
        if viewMode == .compare {
            viewMode = .grid
        } else {
            enterCompare()
        }
    }

    public func setCompareURLs(_ urls: [URL]) {
        var seen = Set<URL>()
        let valid = urls
            .map(\.standardizedFileURL)
            .filter { seen.insert($0).inserted && photoIndexByURL[$0] != nil }
        compareURLs = Array(valid.prefix(4))
        if let first = compareURLs.first, currentURL == nil || !compareURLs.contains(currentURL!) {
            currentURL = first
        }
    }

    public func addToCompare(_ url: URL) {
        let std = url.standardizedFileURL
        guard photoIndexByURL[std] != nil, !compareURLs.contains(std) else { return }
        if compareURLs.count >= 4 {
            compareURLs.removeLast()
        }
        compareURLs.append(std)
    }

    public func removeFromCompare(_ url: URL) {
        let std = url.standardizedFileURL
        compareURLs.removeAll { $0 == std }
        if currentURL == std {
            currentURL = compareURLs.first
        }
    }

    public func markViewed(_ url: URL) {
        recordViewed(url.standardizedFileURL)
    }

    // MARK: - 选片收尾（_Rejected 移动 / 废纸篓 / 仅写 XMP）

    public func finalizePreviewCount(for action: CullFinalizeAction) -> Int {
        switch action {
        case .moveToRejectedFolder, .moveToTrash:
            return rejectCount
        case .writeXMPOnly:
            return photos.reduce(0) { acc, item in
                acc + ((marks[item.url]?.isEmpty == false) ? 1 : 0)
            }
        }
    }

    public func startFinalize(action: CullFinalizeAction, options: CullFinalizerOptions? = nil) {
        Task { @MainActor in
            _ = await self.finalize(action: action, options: options)
        }
    }

    @discardableResult
    public func finalize(
        action: CullFinalizeAction,
        options: CullFinalizerOptions? = nil
    ) async -> CullFinalizeReport {
        guard !isFinalizing else {
            return lastFinalizeReport ?? CullFinalizeReport(action: action, items: [])
        }

        let effectiveOptions = options ?? settings.finalizerOptions
        let snapshotMarks = marks
        let candidateURLs = photos.map(\.url)
        let root = folderURL

        isFinalizing = true
        finalizeProgress = (0, max(1, finalizePreviewCount(for: action)))

        let onProgress: @Sendable (Int, Int, URL) -> Void = { [weak self] done, total, _ in
            Task { @MainActor [weak self] in
                self?.finalizeProgress = (done, total)
            }
        }

        let report = await Task.detached(priority: .userInitiated) {
            CullFinalizer.execute(
                action: action,
                marks: snapshotMarks,
                candidateURLs: candidateURLs,
                rootFolder: root,
                options: effectiveOptions,
                progress: onProgress
            )
        }.value

        isFinalizing = false
        finalizeProgress = nil
        lastFinalizeReport = report

        // 若是移动文件或废纸篓，同步从当前批次移除已移走的原图
        if action == .moveToRejectedFolder || action == .moveToTrash {
            let movedSet = Set(report.succeededItems.map { $0.sourceURL.standardizedFileURL })
            if !movedSet.isEmpty {
                let oldVisible = navigationList
                let nextCandidate = nextRemainingURL(afterRemoving: movedSet, in: oldVisible)

                rawAnalyses.removeAll { movedSet.contains($0.url.standardizedFileURL) }
                for url in movedSet {
                    marks.removeValue(forKey: url)
                    viewedURLs.remove(url)
                }
                selectedURLs.subtract(movedSet)
                compareURLs.removeAll { movedSet.contains($0) }
                if let curr = currentURL, movedSet.contains(curr) {
                    currentURL = nextCandidate
                }
                if let prev = previewURL, movedSet.contains(prev) {
                    previewURL = nextCandidate
                }

                // 移除文件后清空撤销栈，避免撤销引用已移走的文件
                clearUndoRedo()
                rebuildBatchItems(autoSelectBlurryIfConfigured: false)
                persistCurrentMarks(immediate: true)

                if photos.isEmpty {
                    phase = .empty
                }
            }
        }

        let summaryDetail: String = {
            if report.items.isEmpty {
                return "没有需要处理的照片"
            }
            let compPart = report.succeededCompanionCount > 0 ? "（含 \(report.succeededCompanionCount) 个伴随/旁注文件）" : ""
            if report.isAllSucceeded {
                return "成功处理 \(report.succeededPrimaryCount) 张照片\(compPart)"
            }
            return "成功 \(report.succeededCount) 项\(compPart)，失败 \(report.failedCount) 项"
        }()

        appendLog(.finalize, action: action.title, detail: summaryDetail)
        showToast(
            "\(action.title)：\(summaryDetail)",
            icon: report.isAllSucceeded ? "checkmark.circle.fill" : "exclamationmark.triangle.fill",
            tint: report.isAllSucceeded ? Self.sharpTint : Self.softTint
        )

        return report
    }

    // MARK: - 打开、拖入与追加

    public func openFolderPanel() {
        let panel = NSOpenPanel()
        panel.title = "选择要筛选的照片文件夹"
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK, let url = panel.url {
            loadFolder(url)
        }
    }

    public func openAppendFilesPanel() {
        let panel = NSOpenPanel()
        panel.title = "选择要追加的照片"
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.allowsMultipleSelection = true
        if panel.runModal() == .OK, !panel.urls.isEmpty {
            handleDroppedOrAddedURLs(panel.urls, forceAppend: !photos.isEmpty)
        }
    }

    public func openAppendFolderPanel() {
        let panel = NSOpenPanel()
        panel.title = "选择要追加的照片文件夹"
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = true
        if panel.runModal() == .OK, !panel.urls.isEmpty {
            handleDroppedOrAddedURLs(panel.urls, forceAppend: !photos.isEmpty)
        }
    }

    /// 拖入或从菜单栏/工具栏添加文件或文件夹：空批次新建，已有批次则追加并重算整批
    public func handleDroppedOrAddedURLs(_ urls: [URL], forceAppend: Bool = false) {
        guard !urls.isEmpty else { return }
        let standardized = urls.map(\.standardizedFileURL)

        if !forceAppend && photos.isEmpty && !isScanning {
            if standardized.count == 1 {
                var isDir: ObjCBool = false
                if FileManager.default.fileExists(atPath: standardized[0].path, isDirectory: &isDir), isDir.boolValue {
                    loadFolder(standardized[0])
                    return
                }
            }
            loadInputs(standardized, rootFolder: standardized.first?.deletingLastPathComponent())
        } else {
            appendInputs(standardized)
        }
    }

    /// 加载整个文件夹（替换当前批次）
    public func loadFolder(_ url: URL) {
        let folder = url.standardizedFileURL
        settings.lastFolderPath = folder.path
        loadInputs([folder], rootFolder: folder)
    }

    /// 重新扫描当前批次
    public func rescanCurrentBatch() {
        if let folderURL {
            loadFolder(folderURL)
        } else if !photos.isEmpty {
            let urls = photos.map(\.url)
            loadInputs(urls, rootFolder: nil)
        }
    }

    /// 取消当前扫描
    public func cancelScan() {
        scanTask?.cancel()
        scanTask = nil
        appendProgress = nil
        if photos.isEmpty {
            phase = .empty
        } else {
            phase = .ready
        }
        showToast("已取消扫描", icon: "xmark.circle.fill", tint: Self.softTint)
    }

    private func loadInputs(_ inputs: [URL], rootFolder: URL?) {
        scanTask?.cancel()
        // 切换文件夹前将上一文件夹待防抖落盘的标记立即刷入磁盘
        if marksSaveTask != nil {
            persistCurrentMarks(immediate: true)
        }
        folderURL = rootFolder?.standardizedFileURL
        previewURL = nil
        currentURL = nil
        compareURLs = []
        selectedURLs = []
        expandedBurstIDs = []
        lastFinalizeReport = nil
        resetFilters()
        clearUndoRedo()
        isAutoThreshold = true
        appendProgress = nil

        // 读取该文件夹先前持久化的选片标记与已看状态
        if let root = folderURL {
            let restored = CullMarksStore.load(for: root)
            marks = restored.marks
            viewedURLs = restored.viewedURLs
        } else {
            marks = [:]
            viewedURLs = []
        }

        let recursive = settings.includeSubfolders
        let analyzerOptions = settings.analyzerOptions
        let concurrency = min(max(2, settings.concurrency), 8)

        phase = .scanning(done: 0, total: 0)

        scanTask = Task { [weak self] in
            guard let self else { return }
            let startTime = Date()

            let scanResult = await Task.detached(priority: .userInitiated) {
                PhotoScanner.scan(inputs: inputs, recursive: recursive)
            }.value

            if Task.isCancelled { return }

            // 忽略先前收尾移入 `_Rejected` 子文件夹的照片
            let activeURLs = scanResult.urls.filter { !$0.pathComponents.contains("_Rejected") }

            guard !activeURLs.isEmpty else {
                self.photos = []
                self.rawAnalyses = []
                self.bursts = []
                self.burstByURL = [:]
                self.photoIndexByURL = [:]
                self.phase = .empty
                self.showAlert(
                    title: "未找到支持的照片",
                    message: "所选位置中没有检测到可识别的图片文件（已跳过 \(scanResult.skippedCount) 个非图片或隐藏项）。"
                )
                return
            }

            let total = activeURLs.count
            self.phase = .scanning(done: 0, total: total)

            let analyses = await self.runConcurrentAnalysis(
                urls: activeURLs,
                options: analyzerOptions,
                concurrency: concurrency,
                isAppending: false
            )

            if Task.isCancelled { return }

            let elapsed = Date().timeIntervalSince(startTime)
            self.rawAnalyses = analyses
            self.analyzedDuration = elapsed
            self.rebuildBatchItems(autoSelectBlurryIfConfigured: true)
            self.phase = .ready

            if self.currentURL == nil, let first = self.filteredPhotos.first?.url {
                self.currentURL = first
                if self.selectedURLs.isEmpty {
                    self.selectedURLs = [first]
                }
            }

            let folderName = rootFolder?.lastPathComponent ?? "自定义批次"
            let burstText = self.bursts.isEmpty ? "" : "，识别 \(self.bursts.count) 组连拍"
            self.appendLog(
                .load,
                action: "载入并分析「\(folderName)」",
                detail: String(
                    format: "共 %d 张（合焦 %d / 疑似失焦 %d / 失败 %d）%@，耗时 %.2fs（Metal %d / CPU %d）",
                    self.photos.count, self.sharpCount, self.blurryCount, self.failedCount,
                    burstText, elapsed, self.metalCount, self.cpuCount
                )
            )
            self.showToast(
                String(format: "分析完成：%d 张照片%@（%.1f 秒）", self.photos.count, burstText, elapsed),
                icon: "checkmark.circle.fill",
                tint: Self.sharpTint
            )
        }
    }

    /// 追加照片或文件夹到现有批次，并重新归一化整批
    public func appendInputs(_ inputs: [URL]) {
        guard !isScanning else {
            showToast("正在分析中，请等待当前扫描完成", icon: "hourglass", tint: Self.softTint)
            return
        }

        let recursive = settings.includeSubfolders
        let analyzerOptions = settings.analyzerOptions
        let concurrency = min(max(2, settings.concurrency), 8)
        let existingURLs = Set(rawAnalyses.map(\.url))

        scanTask = Task { [weak self] in
            guard let self else { return }
            let scanResult = await Task.detached(priority: .userInitiated) {
                PhotoScanner.scan(inputs: inputs, recursive: recursive)
            }.value

            if Task.isCancelled { return }

            let newURLs = scanResult.urls.filter {
                !existingURLs.contains($0) && !$0.pathComponents.contains("_Rejected")
            }
            guard !newURLs.isEmpty else {
                self.showToast("没有新的照片可追加（重复文件已自动去重）", icon: "info.circle.fill", tint: self.settings.theme.accentColor)
                return
            }

            self.appendProgress = (0, newURLs.count)
            let startTime = Date()
            let newAnalyses = await self.runConcurrentAnalysis(
                urls: newURLs,
                options: analyzerOptions,
                concurrency: concurrency,
                isAppending: true
            )

            if Task.isCancelled {
                self.appendProgress = nil
                return
            }

            self.appendProgress = nil
            self.rawAnalyses.append(contentsOf: newAnalyses)
            self.analyzedDuration += Date().timeIntervalSince(startTime)
            self.rebuildBatchItems(autoSelectBlurryIfConfigured: false)
            self.phase = .ready

            self.appendLog(
                .append,
                action: "追加 \(newAnalyses.count) 张照片",
                detail: "当前批次共 \(self.photos.count) 张（合焦 \(self.sharpCount) / 疑似失焦 \(self.blurryCount) / 连拍组 \(self.bursts.count)）"
            )
            self.showToast(
                "已追加 \(newAnalyses.count) 张并重新计算整批",
                icon: "plus.circle.fill",
                tint: Self.sharpTint
            )
        }
    }

    /// 并发分析核心：TaskGroup 限制并发数 2~8，后台线程执行，MainActor 实时更新进度
    private func runConcurrentAnalysis(
        urls: [URL],
        options: FocusAnalyzerOptions,
        concurrency: Int,
        isAppending: Bool
    ) async -> [PhotoAnalysis] {
        let total = urls.count
        var ordered = [PhotoAnalysis?](repeating: nil, count: total)
        var completed = 0

        await withTaskGroup(of: (Int, PhotoAnalysis).self) { group in
            var nextIndex = 0

            func enqueueNext() {
                guard nextIndex < total, !Task.isCancelled else { return }
                let idx = nextIndex
                nextIndex += 1
                let url = urls[idx]
                group.addTask(priority: .userInitiated) {
                    let result = FocusAnalyzer.analyze(url: url, options: options)
                    return (idx, result)
                }
            }

            for _ in 0..<min(concurrency, total) {
                enqueueNext()
            }

            for await (idx, analysis) in group {
                if Task.isCancelled { break }
                ordered[idx] = analysis
                completed += 1
                if isAppending {
                    self.appendProgress = (completed, total)
                } else {
                    self.phase = .scanning(done: completed, total: total)
                }
                enqueueNext()
            }
        }

        return ordered.compactMap { $0 }
    }

    // MARK: - 归一化、连拍分组与阈值调节

    public func rebuildBatchItems(autoSelectBlurryIfConfigured: Bool = false) {
        let eval = BatchScorer.evaluate(
            analyses: rawAnalyses,
            maxBlurFraction: settings.maxBlurFraction,
            sensitivity: settings.sensitivity,
            isAutoThreshold: isAutoThreshold,
            manualThreshold: threshold
        )

        self.autoThreshold = min(max(eval.cappedAutoThreshold + settings.sensitivity.bias, 0.0), 100.0)
        if isAutoThreshold {
            self.threshold = eval.effectiveThreshold
        }
        self.isLowSharpnessBatch = eval.isLowSharpnessBatch

        self.metalCount = rawAnalyses.filter { $0.backend == .metal }.count
        self.cpuCount = rawAnalyses.filter { $0.backend == .cpu }.count
        self.failedCount = rawAnalyses.filter { $0.isFailed }.count

        let eff = self.threshold
        let rebuilt: [PhotoItem] = rawAnalyses.map { analysis in
            let score = eval.normalizedScores[analysis.url] ?? 0.0
            let sharp = !analysis.isFailed && score >= eff
            return PhotoItem(
                analysis: analysis,
                score: score,
                isSharp: sharp,
                sharpProbability: analysis.focusProbability
            )
        }
        self.photos = rebuilt
        self.photoIndexByURL = Dictionary(uniqueKeysWithValues: rebuilt.map { ($0.url.standardizedFileURL, $0) })

        recomputeBursts()

        // 保持选中与当前焦点状态与当前存在的照片一致
        let validURLs = Set(rebuilt.map(\.url))
        selectedURLs = selectedURLs.intersection(validURLs)
        compareURLs = compareURLs.filter { validURLs.contains($0) }
        if let curr = currentURL, !validURLs.contains(curr) {
            currentURL = filteredPhotos.first?.url
        }

        if autoSelectBlurryIfConfigured && settings.autoSelectBlurryAfterScan {
            selectedURLs = Set(rebuilt.filter { !$0.isFailed && !$0.isSharp }.map(\.url))
        }
    }

    public func recomputeBursts() {
        let grouped = BurstGrouper.group(rawAnalyses, maxGap: settings.burstMaxGap)
        self.bursts = grouped

        var map: [URL: BurstGroup] = [:]
        for group in grouped {
            for url in group.urls {
                map[url.standardizedFileURL] = group
            }
        }
        self.burstByURL = map

        let validIDs = Set(grouped.map(\.id))
        self.expandedBurstIDs = self.expandedBurstIDs.intersection(validIDs)
    }

    public func setManualThreshold(_ value: Double) {
        isAutoThreshold = false
        threshold = min(max(value, 0.0), 100.0)
        updateSharpFlags()
    }

    public func restoreAutoThreshold() {
        isAutoThreshold = true
        rebuildBatchItems(autoSelectBlurryIfConfigured: false)
    }

    /// 将当前设置页中的分析参数快速应用到当前批次（复用缓存 focusBlocks 瞬时重算）
    public func applyAnalysisSettingsToCurrentBatch() {
        guard !rawAnalyses.isEmpty else { return }
        let options = settings.analyzerOptions
        rawAnalyses = rawAnalyses.map { analysis in
            FocusAnalyzer.recomputeFromCachedBlocks(analysis, options: options)
        }
        rebuildBatchItems(autoSelectBlurryIfConfigured: false)
        appendLog(
            .settings,
            action: "应用分析参数到当前批次",
            detail: String(
                format: "主体权重 %.0f%% / 方向权重 %.0f%% / 灵敏度 %@ / 最多失焦 %.0f%%",
                settings.subjectFocusWeight * 100,
                settings.directionalWeight * 100,
                settings.sensitivity.title,
                settings.maxBlurFraction * 100
            )
        )
        showToast("已按新参数重新计算当前批次", icon: "slider.horizontal.3", tint: settings.theme.accentColor)
    }

    private func updateSharpFlags() {
        let eff = threshold
        let updated = photos.map { item -> PhotoItem in
            var copy = item
            copy.isSharp = !item.isFailed && item.score >= eff
            return copy
        }
        photos = updated
        photoIndexByURL = Dictionary(uniqueKeysWithValues: updated.map { ($0.url.standardizedFileURL, $0) })
    }

    // MARK: - 排序

    private func sortPhotos(_ list: [PhotoItem]) -> [PhotoItem] {
        switch sortOrder {
        case .fileName:
            return list.sorted {
                $0.fileName.localizedStandardCompare($1.fileName) == .orderedAscending
            }
        case .captureDate:
            return list.sorted { lhs, rhs in
                let d1 = lhs.analysis.captureDate ?? .distantFuture
                let d2 = rhs.analysis.captureDate ?? .distantFuture
                if d1 != d2 { return d1 < d2 }
                return lhs.fileName.localizedStandardCompare(rhs.fileName) == .orderedAscending
            }
        case .scoreHigh:
            return list.sorted { lhs, rhs in
                if lhs.isFailed != rhs.isFailed { return !lhs.isFailed }
                if lhs.score != rhs.score { return lhs.score > rhs.score }
                return lhs.fileName.localizedStandardCompare(rhs.fileName) == .orderedAscending
            }
        case .scoreLow:
            return list.sorted { lhs, rhs in
                if lhs.isFailed != rhs.isFailed { return !lhs.isFailed }
                if lhs.score != rhs.score { return lhs.score < rhs.score }
                return lhs.fileName.localizedStandardCompare(rhs.fileName) == .orderedAscending
            }
        }
    }

    // MARK: - 选择操作

    public func toggleSelection(for url: URL) {
        let std = url.standardizedFileURL
        if selectedURLs.contains(std) {
            selectedURLs.remove(std)
        } else {
            selectedURLs.insert(std)
            currentURL = std
        }
    }

    public func selectOnly(_ url: URL) {
        let std = url.standardizedFileURL
        selectedURLs = [std]
        currentURL = std
    }

    public func selectRange(to url: URL) {
        let std = url.standardizedFileURL
        let list = filteredPhotos
        guard let targetIdx = list.firstIndex(where: { $0.url == std }) else {
            selectOnly(std)
            return
        }
        let anchor = (currentURL ?? selectedURLs.first) ?? std
        guard let anchorIdx = list.firstIndex(where: { $0.url == anchor }) else {
            selectOnly(std)
            return
        }
        let range = min(anchorIdx, targetIdx)...max(anchorIdx, targetIdx)
        selectedURLs.formUnion(list[range].map(\.url))
        currentURL = std
    }

    public func selectAllBlurry() {
        let blurryURLs = filteredPhotos.filter { !$0.isFailed && !$0.isSharp }.map(\.url)
        selectedURLs.formUnion(blurryURLs)
        showToast("已选中 \(blurryURLs.count) 张疑似失焦照片", icon: "checkmark.circle", tint: Self.softTint)
    }

    public func selectAllVisible() {
        selectedURLs.formUnion(filteredPhotos.map(\.url))
    }

    public func clearSelection() {
        selectedURLs.removeAll()
    }

    // MARK: - 显式删除与 Finder 操作（保留菜单显式能力，不作为默认剔除途径）

    public func requestTrash(urls: [URL]) {
        guard !urls.isEmpty else { return }
        if settings.confirmBeforeTrash {
            pendingTrashURLs = urls
            showingTrashConfirm = true
        } else {
            executeTrash(urls: urls)
        }
    }

    public func requestTrashSelected() {
        let targets = selectedURLs.isEmpty ? (currentURL.map { [$0] } ?? []) : Array(selectedURLs)
        requestTrash(urls: targets)
    }

    public func requestPermanentDelete(urls: [URL]) {
        guard !urls.isEmpty else { return }
        pendingPermanentDeleteURLs = urls
        showingPermanentDeleteConfirm = true
    }

    public func requestPermanentDeleteSelected() {
        let targets = selectedURLs.isEmpty ? (currentURL.map { [$0] } ?? []) : Array(selectedURLs)
        requestPermanentDelete(urls: targets)
    }

    public func executeTrash(urls: [URL]) {
        performDeletion(urls: urls, permanent: false)
    }

    public func executePermanentDelete(urls: [URL]) {
        performDeletion(urls: urls, permanent: true)
    }

    private func performDeletion(urls: [URL], permanent: Bool) {
        let fm = FileManager.default
        var succeeded = Set<URL>()
        var failures: [(String, String)] = []

        let currentVisible = filteredPhotos
        let deleteSet = Set(urls.map(\.standardizedFileURL))
        let nextCandidate = nextRemainingURL(afterRemoving: deleteSet, in: currentVisible)

        for url in urls {
            let std = url.standardizedFileURL
            do {
                if permanent {
                    try fm.removeItem(at: std)
                } else {
                    var resulting: NSURL?
                    try fm.trashItem(at: std, resultingItemURL: &resulting)
                }
                succeeded.insert(std)
            } catch {
                failures.append((std.lastPathComponent, error.localizedDescription))
            }
        }

        if !succeeded.isEmpty {
            rawAnalyses.removeAll { succeeded.contains($0.url.standardizedFileURL) }
            for url in succeeded {
                marks.removeValue(forKey: url)
                viewedURLs.remove(url)
            }
            selectedURLs.subtract(succeeded)
            compareURLs.removeAll { succeeded.contains($0) }
            if let curr = currentURL, succeeded.contains(curr) {
                currentURL = nextCandidate
            }
            if let currentPreview = previewURL, succeeded.contains(currentPreview) {
                previewURL = nextCandidate
            }
            clearUndoRedo()
            rebuildBatchItems(autoSelectBlurryIfConfigured: false)
            persistCurrentMarks()
            if photos.isEmpty {
                phase = .empty
            }

            let verb = permanent ? "永久删除" : "移到废纸篓"
            appendLog(
                .delete,
                action: "\(verb) \(succeeded.count) 张照片",
                detail: failures.isEmpty ? "全部成功" : "失败 \(failures.count) 张"
            )
            showToast(
                "已\(verb) \(succeeded.count) 张照片",
                icon: permanent ? "trash.slash.fill" : "trash.fill",
                tint: permanent ? Self.failedTint : Self.softTint
            )
        }

        if !failures.isEmpty {
            let list = failures.prefix(8).map { "• \($0.0)：\($0.1)" }.joined(separator: "\n")
            let suffix = failures.count > 8 ? "\n……共 \(failures.count) 项失败" : ""
            showAlert(title: "部分文件删除失败", message: list + suffix)
        }
    }

    public func revealInFinder(_ url: URL) {
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    public func revealSelectedInFinder() {
        let targets = selectedURLs.isEmpty ? (currentURL.map { [$0] } ?? []) : Array(selectedURLs)
        guard !targets.isEmpty else {
            if let folderURL { revealInFinder(folderURL) }
            return
        }
        NSWorkspace.shared.activateFileViewerSelecting(targets)
    }

    // MARK: - 兼容旧版预览导航（映射到视图模式与 currentURL）

    public func openPreview(for url: URL) {
        let std = url.standardizedFileURL
        previewURL = std
        openLoupe(for: std)
    }

    public func closePreview() {
        previewURL = nil
        if viewMode == .loupe {
            viewMode = .grid
        }
    }

    public func navigatePreview(delta: Int) {
        if delta > 0 {
            navigate(.next)
        } else if delta < 0 {
            navigate(.previous)
        }
    }

    // MARK: - CSV 导出

    public func exportAnalysisReportCSV() {
        guard !photos.isEmpty else {
            showToast("当前没有可导出的分析数据", icon: "exclamationmark.triangle", tint: Self.softTint)
            return
        }
        let panel = NSSavePanel()
        panel.title = "导出选片与合焦分析报告 CSV"
        let folderName = folderURL?.lastPathComponent ?? "FocusCull"
        panel.nameFieldStringValue = "\(folderName)_选片分析报告.csv"
        panel.allowedContentTypes = [.commaSeparatedText]

        if panel.runModal() == .OK, let dest = panel.url {
            let csv = CSVExporter.makeAnalysisReportCSV(items: photos, marks: marks, bursts: bursts)
            do {
                try csv.write(to: dest, atomically: true, encoding: .utf8)
                appendLog(.export, action: "导出选片分析报告 CSV", detail: dest.lastPathComponent)
                showToast("分析报告已导出至 \(dest.lastPathComponent)", icon: "doc.text.fill", tint: Self.sharpTint)
            } catch {
                showAlert(title: "导出失败", message: error.localizedDescription)
            }
        }
    }

    public func exportOperationLogsCSV() {
        let panel = NSSavePanel()
        panel.title = "导出操作记录 CSV"
        panel.nameFieldStringValue = "FocusCull_操作记录.csv"
        panel.allowedContentTypes = [.commaSeparatedText]

        if panel.runModal() == .OK, let dest = panel.url {
            let csv = CSVExporter.makeOperationLogsCSV(logs: operationLogs)
            do {
                try csv.write(to: dest, atomically: true, encoding: .utf8)
                appendLog(.export, action: "导出操作记录 CSV", detail: dest.lastPathComponent)
                showToast("操作记录已导出至 \(dest.lastPathComponent)", icon: "doc.text.fill", tint: Self.sharpTint)
            } catch {
                showAlert(title: "导出失败", message: error.localizedDescription)
            }
        }
    }

    // MARK: - 操作记录管理

    public func appendLog(_ category: OperationLogCategory, action: String, detail: String) {
        let entry = OperationLogEntry(category: category, action: action, detail: detail)
        operationLogs.insert(entry, at: 0)
        if operationLogs.count > Self.maxLogCount {
            operationLogs.removeLast(operationLogs.count - Self.maxLogCount)
        }
        saveLogs()
    }

    public func clearOperationLogs() {
        operationLogs.removeAll()
        saveLogs()
        showToast("已清空操作记录", icon: "trash", tint: settings.theme.accentColor)
    }

    // MARK: - 提示与弹窗

    public func showToast(
        _ text: String,
        icon: String = "info.circle.fill",
        tint: Color? = nil,
        actionTitle: String? = nil,
        onAction: (@MainActor () -> Void)? = nil
    ) {
        toastTask?.cancel()
        toast = ToastMessage(
            text: text,
            icon: icon,
            tint: tint ?? settings.theme.accentColor,
            actionTitle: actionTitle,
            onAction: onAction
        )
        let durationNs: UInt64 = actionTitle == nil ? 2_800_000_000 : 4_500_000_000
        toastTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: durationNs)
            if !Task.isCancelled {
                self?.toast = nil
            }
        }
    }

    public func dismissToast() {
        toastTask?.cancel()
        toast = nil
    }

    public func showAlert(title: String, message: String) {
        alertTitle = title
        alertMessage = message
        showingAlert = true
    }

    // MARK: - 内部辅助：打标、撤销、视图切换、连拍跳转

    private func resolveMarkingTargets(explicitURLs: [URL]?) -> [URL] {
        if let explicitURLs {
            var seen = Set<URL>()
            return explicitURLs
                .map(\.standardizedFileURL)
                .filter { seen.insert($0).inserted && photoIndexByURL[$0] != nil }
        }

        switch viewMode {
        case .compare:
            if let curr = currentURL?.standardizedFileURL, photoIndexByURL[curr] != nil {
                return [curr]
            }
            if let first = compareURLs.first, photoIndexByURL[first] != nil {
                return [first]
            }
            return []
        case .loupe:
            if selectedURLs.count > 1, let curr = currentURL, selectedURLs.contains(curr) {
                return orderedSubset(of: selectedURLs)
            }
            if let curr = currentURL?.standardizedFileURL, photoIndexByURL[curr] != nil {
                return [curr]
            }
            return orderedSubset(of: selectedURLs)
        case .grid:
            if !selectedURLs.isEmpty {
                return orderedSubset(of: selectedURLs)
            }
            if let curr = currentURL?.standardizedFileURL, photoIndexByURL[curr] != nil {
                return [curr]
            }
            return []
        }
    }

    private func orderedSubset(of urlSet: Set<URL>) -> [URL] {
        let visibleOrdered = filteredPhotosUncollapsed.map(\.url).filter { urlSet.contains($0) }
        if visibleOrdered.count == urlSet.count {
            return visibleOrdered
        }
        let remaining = urlSet.subtracting(visibleOrdered).filter { photoIndexByURL[$0] != nil }
            .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
        return visibleOrdered + remaining
    }

    private func applyMarkMutation(
        targets: [URL],
        actionTitle: String,
        autoAdvance: Bool?,
        mutate: (inout CullMark) -> Void
    ) {
        // 判断是否自动跳下一张：比较视图默认不跳；网格/检片仅在单张打标且开启 autoAdvanceAfterMark 时自动跳转
        let shouldAutoAdvance: Bool = {
            if let explicit = autoAdvance { return explicit }
            if viewMode == .compare { return false }
            return autoAdvanceAfterMark && targets.count == 1
        }()

        // 在修改 marks 之前计算下一张候选（防止当前筛选为「未标」时打标后当前项消失导致索引丢失）
        let oldVisible = shouldAutoAdvance ? navigationList : []
        let anchorURL = targets.first

        var previous: [URL: CullMark] = [:]
        var updated: [URL: CullMark] = [:]

        for url in targets {
            let old = marks[url] ?? .unmarked
            var new = old
            mutate(&new)
            recordViewed(url, persist: false)
            if old != new {
                previous[url] = old
                updated[url] = new
            }
        }

        if !updated.isEmpty {
            commitUndoableMarkChange(title: actionTitle, previous: previous, updated: updated)
        } else {
            persistCurrentMarks()
        }

        if shouldAutoAdvance, let anchorURL, !oldVisible.isEmpty {
            advanceAfterMark(from: anchorURL, previousVisibleList: oldVisible)
        }
    }

    private func advanceAfterMark(from anchorURL: URL, previousVisibleList: [PhotoItem]) {
        let newVisible = navigationList
        guard !newVisible.isEmpty else { return }

        let newVisibleSet = Set(newVisible.map(\.url))

        // 优先从旧列表的 anchor 之后找第一张仍在新可见列表中的照片
        if let oldIdx = previousVisibleList.firstIndex(where: { $0.url == anchorURL }) {
            if oldIdx + 1 < previousVisibleList.count {
                for candidate in previousVisibleList[(oldIdx + 1)...] {
                    if newVisibleSet.contains(candidate.url) {
                        currentURL = candidate.url
                        selectedURLs = [candidate.url]
                        return
                    }
                }
            }
            // 若已经是末尾且当前项被筛选移出，则落在新的最后一项
            if !newVisibleSet.contains(anchorURL), let fallback = newVisible.last?.url {
                currentURL = fallback
                selectedURLs = [fallback]
            }
        }
    }

    private func commitUndoableMarkChange(
        title: String,
        previous: [URL: CullMark],
        updated: [URL: CullMark]
    ) {
        let entry = MarkUndoEntry(
            title: title,
            previousMarks: previous,
            updatedMarks: updated,
            previousCurrentURL: currentURL
        )
        for (url, newMark) in updated {
            if newMark.isEmpty {
                marks.removeValue(forKey: url)
            } else {
                marks[url] = newMark
            }
        }
        undoStack.append(entry)
        if undoStack.count > Self.maxUndoDepth {
            undoStack.removeFirst(undoStack.count - Self.maxUndoDepth)
        }
        redoStack.removeAll()
        syncUndoRedoPublishedState()
        persistCurrentMarks()
    }

    private func clearUndoRedo() {
        undoStack.removeAll()
        redoStack.removeAll()
        syncUndoRedoPublishedState()
    }

    private func syncUndoRedoPublishedState() {
        canUndo = !undoStack.isEmpty
        canRedo = !redoStack.isEmpty
        undoActionTitle = undoStack.last?.title
        redoActionTitle = redoStack.last?.title
    }

    private func recordViewed(_ url: URL, persist: Bool = true) {
        let std = url.standardizedFileURL
        guard photoIndexByURL[std] != nil else { return }
        if viewedURLs.insert(std).inserted && persist {
            persistCurrentMarks()
        }
    }

    private func handleViewModeChanged(from oldMode: ViewMode, to newMode: ViewMode) {
        switch newMode {
        case .grid:
            previewURL = nil
        case .loupe:
            if currentURL == nil {
                let fallback = selectedURLs.first ?? filteredPhotos.first?.url
                currentURL = fallback
                if let fallback, selectedURLs.isEmpty {
                    selectedURLs = [fallback]
                }
            }
            if let curr = currentURL {
                recordViewed(curr)
                previewURL = curr
            }
        case .compare:
            previewURL = nil
            populateDefaultCompareURLs(forceRefresh: compareURLs.count < 2)
        }
    }

    private func populateDefaultCompareURLs(forceRefresh: Bool) {
        let validExisting = compareURLs.filter { photoIndexByURL[$0] != nil }
        if !forceRefresh && validExisting.count >= 2 {
            compareURLs = Array(validExisting.prefix(4))
            return
        }

        // 1. 若多选 >= 2 张，直接比较所选照片（最多 4 张）
        if selectedURLs.count >= 2 {
            let ordered = orderedSubset(of: selectedURLs)
            setCompareURLs(Array(ordered.prefix(4)))
            return
        }

        // 2. 否则围绕当前焦点照片自动挑选同连拍组推荐最佳帧/相邻帧，或筛选列表中的下一张
        let visible = filteredPhotosUncollapsed
        guard !visible.isEmpty else {
            compareURLs = []
            return
        }

        let anchor = (currentURL ?? selectedURLs.first ?? visible.first?.url)!.standardizedFileURL
        var picked: [URL] = [anchor]

        if let group = burstByURL[anchor] {
            if let best = group.bestURL?.standardizedFileURL, !picked.contains(best) {
                picked.append(best)
            }
            if let idx = group.index(of: anchor) {
                let neighborOffsets = [1, -1, 2, -2]
                for offset in neighborOffsets where picked.count < min(4, group.urls.count) {
                    let ni = idx + offset
                    if ni >= 0 && ni < group.urls.count {
                        let candidate = group.urls[ni].standardizedFileURL
                        if !picked.contains(candidate) {
                            picked.append(candidate)
                        }
                    }
                }
            }
        }

        if picked.count < 2, let idx = visible.firstIndex(where: { $0.url == anchor }) {
            if idx + 1 < visible.count {
                picked.append(visible[idx + 1].url)
            } else if idx > 0 {
                picked.insert(visible[idx - 1].url, at: 0)
            }
        }

        setCompareURLs(picked)
    }

    private func resolveAdjacentBurstTarget(from anchor: URL?, forward: Bool) -> URL? {
        let visible = filteredPhotosUncollapsed
        guard !visible.isEmpty else { return nil }
        let visibleSet = Set(visible.map(\.url))

        // 按当前列表顺序提取有可见照片的连拍组代表帧
        var orderedBurstTargets: [(groupID: String, repURL: URL, memberSet: Set<URL>, firstVisibleIdx: Int)] = []
        var seenGroupIDs = Set<String>()

        for (idx, item) in visible.enumerated() {
            guard let group = burstByURL[item.url], seenGroupIDs.insert(group.id).inserted else {
                continue
            }
            let members = Set(group.urls.map(\.standardizedFileURL)).intersection(visibleSet)
            let rep: URL = {
                if let best = group.bestURL?.standardizedFileURL, members.contains(best) {
                    return best
                }
                return item.url
            }()
            orderedBurstTargets.append((group.id, rep, members, idx))
        }

        // 若当前批次没有连拍组，回退为普通上一张/下一张
        guard !orderedBurstTargets.isEmpty else {
            let list = navigationList
            guard let anchor, let idx = list.firstIndex(where: { $0.url == anchor }) else {
                return forward ? list.first?.url : list.last?.url
            }
            let nextIdx = forward ? min(idx + 1, list.count - 1) : max(idx - 1, 0)
            return list[nextIdx].url
        }

        guard let anchor else {
            return forward ? orderedBurstTargets.first?.repURL : orderedBurstTargets.last?.repURL
        }

        if let currentBurstIdx = orderedBurstTargets.firstIndex(where: { $0.memberSet.contains(anchor) }) {
            let targetIdx = forward
                ? min(currentBurstIdx + 1, orderedBurstTargets.count - 1)
                : max(currentBurstIdx - 1, 0)
            return orderedBurstTargets[targetIdx].repURL
        }

        // 当前焦点在独立单张上：找其后/前最近的连拍组
        let anchorPos = visible.firstIndex(where: { $0.url == anchor }) ?? 0
        if forward {
            return orderedBurstTargets.first(where: { $0.firstVisibleIdx > anchorPos })?.repURL
                ?? orderedBurstTargets.last?.repURL
        } else {
            return orderedBurstTargets.last(where: { $0.firstVisibleIdx < anchorPos })?.repURL
                ?? orderedBurstTargets.first?.repURL
        }
    }

    private func nextRemainingURL(afterRemoving removed: Set<URL>, in currentVisible: [PhotoItem]) -> URL? {
        let remaining = currentVisible.filter { !removed.contains($0.url) }
        guard !remaining.isEmpty else { return nil }
        if let curr = currentURL, let idx = currentVisible.firstIndex(where: { $0.url == curr }) {
            let targetIdx = min(idx, remaining.count - 1)
            return remaining[targetIdx].url
        }
        return remaining.first?.url
    }

    // MARK: - 持久化（设置 / 日志 / 按文件夹标记）

    private func persistCurrentMarks(immediate: Bool = false) {
        guard let root = folderURL else { return }
        marksSaveTask?.cancel()
        marksSaveTask = nil

        let snapshotMarks = marks
        let snapshotViewed = viewedURLs

        if immediate {
            CullMarksStore.save(marks: snapshotMarks, viewedURLs: snapshotViewed, for: root)
            return
        }

        // 高频键盘打标/切帧时防抖 250ms 并在后台线程原子落盘，避免阻塞主线程
        marksSaveTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 250_000_000)
            guard !Task.isCancelled else { return }
            _ = await Task.detached(priority: .utility) {
                CullMarksStore.save(marks: snapshotMarks, viewedURLs: snapshotViewed, for: root)
            }.value
            if let self, !Task.isCancelled {
                self.marksSaveTask = nil
            }
        }
    }

    private static func loadSettings() -> AppSettings {
        guard let data = UserDefaults.standard.data(forKey: settingsKey),
              let decoded = try? JSONDecoder().decode(AppSettings.self, from: data) else {
            return AppSettings()
        }
        return decoded
    }

    private func saveSettings() {
        if let data = try? JSONEncoder().encode(settings) {
            UserDefaults.standard.set(data, forKey: Self.settingsKey)
        }
    }

    private static var logsFileURL: URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let dir = appSupport.appendingPathComponent("FocusCull", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("operation_logs.json")
    }

    private static func loadLogs() -> [OperationLogEntry] {
        guard let data = try? Data(contentsOf: logsFileURL),
              let decoded = try? JSONDecoder().decode([OperationLogEntry].self, from: data) else {
            return []
        }
        return decoded
    }

    private func saveLogs() {
        if let data = try? JSONEncoder().encode(operationLogs) {
            try? data.write(to: Self.logsFileURL, options: .atomic)
        }
    }
}
