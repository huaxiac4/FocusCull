import AppKit
import FocusCullCore
import SwiftUI

/// 比较视图（2–4 张并排同步缩放与平移，默认对准各自合焦框，活动格独立打标，一键保留最佳剔除其余）
public struct CompareView: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.colorScheme) private var colorScheme

    // MARK: - 同步缩放与平移状态

    /// true = 同步缩放平移；false = 解锁，每格可单独微调缩放与偏移
    @State private var isSyncLocked: Bool = true
    /// 共享模式：true 为适配全图，false 为按原图像素比例（如 1.0 = 100%，2.0 = 200%）
    @State private var isFitMode: Bool = false
    /// 共享真实像素倍率（1.0 = 100%，2.0 = 200%）
    @State private var sharedPixelRatio: CGFloat = 1.0
    /// 共享归一化平移增量（叠加在每格各自合焦框中心之上）
    @State private var sharedAnchorDelta: CGSize = .zero

    /// 解锁模式下的单格独立像素倍率与独立归一化锚点微调
    @State private var perCellPixelRatio: [URL: CGFloat] = [:]
    @State private var perCellFitMode: [URL: Bool] = [:]
    @State private var perCellAnchorDelta: [URL: CGSize] = [:]

    /// 叠加与浮层控制
    @State private var showFocusRect: Bool = true
    @State private var showHeatmap: Bool = false
    @State private var controlsVisible: Bool = true
    @State private var isHoveringControls: Bool = false
    @State private var hideControlsTask: Task<Void, Never>? = nil

    /// 中央 0.6 秒打标确认玻璃 HUD
    @State private var markFeedback: LoupeMarkFeedback? = nil
    @State private var hudDismissTask: Task<Void, Never>? = nil

    public init() {}

    // MARK: - 比较集合与最佳帧推导

    private var resolvedItems: [PhotoItem] {
        // 1. 优先使用 model.compareURLs（去重，最多 4 张）
        var seen = Set<URL>()
        var explicit: [PhotoItem] = []
        for url in model.compareURLs {
            let std = url.standardizedFileURL
            if seen.insert(std).inserted, let item = model.photoItem(for: std) {
                explicit.append(item)
                if explicit.count == 4 { break }
            }
        }
        if explicit.count >= 2 {
            return explicit
        }

        // 2. 兜底自动构造 2–4 张：当前帧 + 所属连拍组推荐最佳帧与相邻帧，或筛选列表相邻帧
        let baseList = model.filteredPhotosUncollapsed.isEmpty ? model.photos : model.filteredPhotosUncollapsed
        guard !baseList.isEmpty else { return [] }

        let anchorURL = model.currentURL?.standardizedFileURL ?? baseList[0].url.standardizedFileURL
        var candidates: [PhotoItem] = []
        var picked = Set<URL>()

        func appendURL(_ url: URL) {
            let std = url.standardizedFileURL
            guard candidates.count < 4, picked.insert(std).inserted, let item = model.photoItem(for: std) else { return }
            candidates.append(item)
        }

        if let burst = model.burstGroup(for: anchorURL), burst.urls.count >= 2 {
            appendURL(anchorURL)
            if let best = burst.bestURL {
                appendURL(best)
            }
            if let idx = burst.index(of: anchorURL) {
                for offset in [1, -1, 2, -2, 3] {
                    let next = idx + offset
                    if next >= 0, next < burst.urls.count {
                        appendURL(burst.urls[next])
                    }
                }
            }
            let orderMap = Dictionary(uniqueKeysWithValues: burst.urls.enumerated().map { ($0.element.standardizedFileURL, $0.offset) })
            candidates.sort { (orderMap[$0.url.standardizedFileURL] ?? 0) < (orderMap[$1.url.standardizedFileURL] ?? 0) }
        } else {
            appendURL(anchorURL)
            if let idx = baseList.firstIndex(where: { $0.url.standardizedFileURL == anchorURL }) {
                for offset in [1, -1, 2] {
                    let next = idx + offset
                    if next >= 0, next < baseList.count {
                        appendURL(baseList[next].url)
                    }
                }
            } else {
                for item in baseList.prefix(2) {
                    appendURL(item.url)
                }
            }
        }

        return candidates
    }

    private var activeURL: URL? {
        if let curr = model.currentURL?.standardizedFileURL,
           resolvedItems.contains(where: { $0.url.standardizedFileURL == curr }) {
            return curr
        }
        return resolvedItems.first?.url.standardizedFileURL
    }

    private var bestCompareItem: PhotoItem? {
        let valid = resolvedItems.filter { !$0.isFailed }
        guard !valid.isEmpty else { return nil }

        let stdSet = Set(valid.map { $0.url.standardizedFileURL })
        if let sharedBurst = model.bursts.first(where: { group in
            let groupSet = Set(group.urls.map { $0.standardizedFileURL })
            return stdSet.isSubset(of: groupSet)
        }),
           let best = sharedBurst.bestURL?.standardizedFileURL,
           let matched = valid.first(where: { $0.url.standardizedFileURL == best }) {
            return matched
        }

        return valid.max { lhs, rhs in
            if abs(lhs.analysis.rankingScore - rhs.analysis.rankingScore) > 1e-9 {
                return lhs.analysis.rankingScore < rhs.analysis.rankingScore
            }
            return lhs.score < rhs.score
        }
    }

    private var accentColor: Color {
        model.settings.theme.accentColor
    }

    private var canvasBackgroundColor: Color {
        colorScheme == .dark
            ? model.settings.backdropGray.canvasColor
            : LoupePalette.neutralCanvas(for: .light)
    }

    private var compareSignature: [URL] {
        resolvedItems.map { $0.url.standardizedFileURL }
    }

    // MARK: - 主体视图

    public var body: some View {
        ZStack {
            canvasBackgroundColor
                .ignoresSafeArea()

            if resolvedItems.isEmpty {
                emptyCompareView
            } else {
                compareGrid(items: resolvedItems)
                    .padding(2)

                // 顶部悬浮 Liquid Glass 控制栏（鼠标移动显现，静止 2 秒淡出）
                VStack(spacing: 0) {
                    topControlBar
                        .padding(.horizontal, 14)
                        .padding(.top, 12)
                        .opacity(controlsVisible ? 1.0 : 0.0)
                        .allowsHitTesting(controlsVisible)
                        .animation(.easeInOut(duration: 0.25), value: controlsVisible)
                    Spacer()
                }
            }

            if let markFeedback {
                LoupeMarkConfirmationHUD(feedback: markFeedback)
                    .transition(.scale(scale: 0.90).combined(with: .opacity))
                    .zIndex(50)
            }
        }
        .onAppear {
            showFocusRect = model.settings.defaultShowFocusRect
            syncInitialCompareSelectionIfNeeded()
            resetToDefaultFocusAlignment(animated: false)
            wakeControls(autoHideAfter: 2.4)
        }
        .onDisappear {
            hideControlsTask?.cancel()
            hudDismissTask?.cancel()
        }
        .onChange(of: compareSignature) { _, newURLs in
            if let first = newURLs.first,
               model.currentURL == nil || !newURLs.contains(model.currentURL!.standardizedFileURL) {
                model.currentURL = first
            }
            resetToDefaultFocusAlignment(animated: false)
        }
        .onChange(of: model.marks) { oldMarks, newMarks in
            guard let feedback = LoupeMarkFeedback.diff(
                old: oldMarks,
                new: newMarks,
                preferredURL: activeURL
            ) else { return }
            presentMarkHUD(feedback)
        }
        .onReceive(NotificationCenter.default.publisher(for: LoupeNotifications.zoomToFocusPoint)) { _ in
            toggleZoomToFocusPoints()
        }
        .onReceive(NotificationCenter.default.publisher(for: LoupeNotifications.toggleFocusOverlay)) { _ in
            withAnimation(.easeInOut(duration: 0.16)) {
                showFocusRect.toggle()
            }
            wakeControls()
        }
        .onReceive(NotificationCenter.default.publisher(for: LoupeNotifications.toggleHeatmap)) { _ in
            withAnimation(.easeInOut(duration: 0.2)) {
                showHeatmap.toggle()
            }
            wakeControls()
        }
        .onReceive(NotificationCenter.default.publisher(for: LoupeNotifications.toggleCompareSync)) { _ in
            withAnimation(.easeInOut(duration: 0.18)) {
                isSyncLocked.toggle()
            }
            wakeControls()
            presentMarkHUD(
                LoupeMarkFeedback(
                    symbol: isSyncLocked ? "lock.fill" : "lock.open.fill",
                    title: isSyncLocked ? "已锁定同步缩放平移" : "已解锁独立缩放平移",
                    tint: isSyncLocked ? accentColor : .secondary
                )
            )
        }
    }

    // MARK: - 2–4 格自适应并排布局（2/3 张横向并排，4 张 2×2 网格）

    @ViewBuilder
    private func compareGrid(items: [PhotoItem]) -> some View {
        let bestURL = bestCompareItem?.url.standardizedFileURL

        if items.count == 4 {
            VStack(spacing: 2) {
                HStack(spacing: 2) {
                    cellView(for: items[0], bestURL: bestURL)
                    cellView(for: items[1], bestURL: bestURL)
                }
                HStack(spacing: 2) {
                    cellView(for: items[2], bestURL: bestURL)
                    cellView(for: items[3], bestURL: bestURL)
                }
            }
        } else {
            HStack(spacing: 2) {
                ForEach(items) { item in
                    cellView(for: item, bestURL: bestURL)
                }
            }
        }
    }

    private func cellView(for item: PhotoItem, bestURL: URL?) -> some View {
        let stdURL = item.url.standardizedFileURL
        let isActive = (activeURL == stdURL)
        let isBest = (bestURL == stdURL)
        let mark = model.mark(for: item.url)

        let effectiveFit = isSyncLocked ? isFitMode : (perCellFitMode[stdURL] ?? isFitMode)
        let effectiveRatio = isSyncLocked ? sharedPixelRatio : (perCellPixelRatio[stdURL] ?? sharedPixelRatio)
        let localDelta = perCellAnchorDelta[stdURL] ?? .zero
        let totalDelta = CGSize(
            width: localDelta.width + sharedAnchorDelta.width,
            height: localDelta.height + sharedAnchorDelta.height
        )

        return ComparePhotoCell(
            item: item,
            mark: mark,
            focusProbability: item.analysis.focusProbability ?? model.sharpProbability(for: item.url),
            isActive: isActive,
            isBest: isBest,
            isFitMode: effectiveFit,
            pixelZoomRatio: effectiveRatio,
            anchorDelta: totalDelta,
            showFocusRect: showFocusRect,
            showHeatmap: showHeatmap,
            canRemove: resolvedItems.count > 2,
            accentColor: accentColor,
            onActivate: {
                model.currentURL = item.url
            },
            onPointerMove: {
                wakeControls()
            },
            onPanDelta: { normalizedDelta in
                applyPanDelta(normalizedDelta, for: stdURL)
            },
            onZoomFactor: { factor in
                applyZoomFactor(factor, for: stdURL)
            },
            onDoubleClick: {
                toggleCellOrSyncedZoom(for: stdURL)
            },
            onSetFlag: { flag in
                model.currentURL = item.url
                model.setFlag(flag, for: item.url, autoAdvance: false)
            },
            onSetRating: { rating in
                model.currentURL = item.url
                model.setRating(rating, for: item.url, autoAdvance: false)
            },
            onRemove: {
                model.removeFromCompare(item.url)
            }
        )
    }

    // MARK: - 顶部 Liquid Glass 控制条

    private var topControlBar: some View {
        HStack(spacing: 10) {
            // 左：比较计数与活动格提示
            HStack(spacing: 7) {
                Image(systemName: "rectangle.split.2x1")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(accentColor)
                Text("比较 · \(resolvedItems.count) 张")
                    .font(.system(size: 12, weight: .semibold).monospacedDigit())
                Text("·")
                    .foregroundStyle(.tertiary)
                Text("点击画面设为活动格，键盘打标作用于活动格")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .loupeGlassCapsule()

            Spacer(minLength: 8)

            // 右：缩放三档 · 同步锁 · 对准合焦点 · 叠加 · 一键保留最佳剔除其余
            LoupeGlassGroup(spacing: 8) {
                HStack(spacing: 6) {
                    // 缩放三档
                    HStack(spacing: 2) {
                        comparePresetButton(title: "适配", selected: isFitMode) {
                            setComparePreset(.fit)
                        }
                        comparePresetButton(title: "100%", selected: !isFitMode && abs(sharedPixelRatio - 1.0) < 0.04) {
                            setComparePreset(.oneHundred)
                        }
                        comparePresetButton(title: "200%", selected: !isFitMode && abs(sharedPixelRatio - 2.0) < 0.06) {
                            setComparePreset(.twoHundred)
                        }
                    }
                    .padding(.horizontal, 4)
                    .padding(.vertical, 3)
                    .loupeGlassCapsule()

                    // 同步缩放平移锁定/解锁 (L) + 重新对准各自合焦框
                    HStack(spacing: 3) {
                        Button {
                            withAnimation(.easeInOut(duration: 0.16)) {
                                isSyncLocked.toggle()
                            }
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: isSyncLocked ? "lock.fill" : "lock.open")
                                    .font(.system(size: 10.5, weight: .semibold))
                                Text(isSyncLocked ? "同步已锁" : "独立调整")
                                    .font(.system(size: 11, weight: .medium))
                            }
                            .foregroundStyle(isSyncLocked ? accentColor : .secondary)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(
                                Capsule()
                                    .fill(isSyncLocked ? accentColor.opacity(0.18) : Color.clear)
                            )
                        }
                        .buttonStyle(.plain)
                        .help("切换同步缩放与平移锁定状态 (L)")

                        Button {
                            resetToDefaultFocusAlignment(animated: true)
                        } label: {
                            HStack(spacing: 3.5) {
                                Image(systemName: "scope")
                                    .font(.system(size: 10.5, weight: .semibold))
                                Text("对准合焦点")
                                    .font(.system(size: 11, weight: .medium))
                            }
                            .foregroundStyle(.primary)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                        }
                        .buttonStyle(.plain)
                        .help("各格重新对准各自合焦框并放大至 100% (Z)")
                    }
                    .padding(.horizontal, 4)
                    .padding(.vertical, 3)
                    .loupeGlassCapsule()

                    // 合焦框 / 热力图开关
                    HStack(spacing: 2) {
                        Button {
                            withAnimation(.easeInOut(duration: 0.16)) {
                                showFocusRect.toggle()
                            }
                        } label: {
                            Image(systemName: "viewfinder")
                                .font(.system(size: 11.5, weight: .semibold))
                                .foregroundStyle(showFocusRect ? accentColor : .secondary)
                                .frame(width: 26, height: 24)
                                .background(showFocusRect ? accentColor.opacity(0.18) : Color.clear, in: Circle())
                        }
                        .buttonStyle(.plain)
                        .help("切换合焦框叠加 (F)")

                        Button {
                            withAnimation(.easeInOut(duration: 0.2)) {
                                showHeatmap.toggle()
                            }
                        } label: {
                            Image(systemName: "flame")
                                .font(.system(size: 11.5, weight: .semibold))
                                .foregroundStyle(showHeatmap ? accentColor : .secondary)
                                .frame(width: 26, height: 24)
                                .background(showHeatmap ? accentColor.opacity(0.18) : Color.clear, in: Circle())
                        }
                        .buttonStyle(.plain)
                        .help("切换合焦热力图叠加 (H)")
                    }
                    .padding(.horizontal, 4)
                    .padding(.vertical, 3)
                    .loupeGlassCapsule()

                    // 一键「保留最佳，剔除其余」（作用于比较中的照片，单步可撤销）
                    if resolvedItems.count >= 2, bestCompareItem != nil {
                        Button {
                            let targets = resolvedItems.map(\.url)
                            _ = model.keepBestAndRejectOthers(in: targets)
                            presentMarkHUD(
                                LoupeMarkFeedback(
                                    symbol: "crown.fill",
                                    title: "已保留最佳 · 剔除 \(targets.count - 1) 张",
                                    tint: FocusSemanticColors.pick
                                )
                            )
                        } label: {
                            HStack(spacing: 5) {
                                Image(systemName: "crown.fill")
                                    .font(.system(size: 10.5, weight: .bold))
                                    .foregroundStyle(FocusSemanticColors.starGold)
                                Text("保留最佳，剔除其余")
                                    .font(.system(size: 11.5, weight: .semibold))
                                    .foregroundStyle(.primary)
                            }
                            .padding(.horizontal, 11)
                            .padding(.vertical, 6)
                            .loupeGlassCapsule(tint: FocusSemanticColors.pick, interactive: true)
                        }
                        .buttonStyle(.plain)
                        .help("将比较中的最佳合焦帧标为留用，其余 \(resolvedItems.count - 1) 张标为剔除（支持 ⌘Z 撤销）")
                    }
                }
            }
        }
        .onHover { hovering in
            isHoveringControls = hovering
            if hovering {
                wakeControls(autoHideAfter: nil)
            } else {
                scheduleControlsAutoHide()
            }
        }
    }

    private func comparePresetButton(title: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 11, weight: selected ? .semibold : .medium).monospacedDigit())
                .foregroundStyle(selected ? .white : .primary)
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(Capsule().fill(selected ? accentColor : Color.clear))
        }
        .buttonStyle(.plain)
    }

    private var emptyCompareView: some View {
        VStack(spacing: 10) {
            Image(systemName: "rectangle.split.2x1")
                .font(.system(size: 32, weight: .light))
                .foregroundStyle(.tertiary)
            Text("至少需要 2 张照片才能并排比较")
                .font(.system(size: 13.5, weight: .medium))
                .foregroundStyle(.secondary)
        }
    }

    // MARK: - 同步缩放 / 平移 / 对焦控制

    private func syncInitialCompareSelectionIfNeeded() {
        let items = resolvedItems
        guard !items.isEmpty else { return }
        if model.compareURLs.count < 2 && items.count >= 2 {
            model.setCompareURLs(items.map(\.url))
        }
        if model.currentURL == nil || !items.contains(where: { $0.url.standardizedFileURL == model.currentURL?.standardizedFileURL }) {
            model.currentURL = items[0].url
        }
    }

    private func resetToDefaultFocusAlignment(animated: Bool) {
        let hasAnyFocusRect = resolvedItems.contains { $0.analysis.focusRect != nil }
        let apply = {
            sharedAnchorDelta = .zero
            perCellAnchorDelta.removeAll()
            perCellPixelRatio.removeAll()
            perCellFitMode.removeAll()
            isFitMode = !hasAnyFocusRect
            sharedPixelRatio = 1.0
        }
        if animated {
            withAnimation(.spring(response: 0.28, dampingFraction: 0.86)) {
                apply()
            }
        } else {
            apply()
        }
    }

    private func setComparePreset(_ preset: LoupeZoomPreset) {
        wakeControls()
        withAnimation(.spring(response: 0.26, dampingFraction: 0.86)) {
            switch preset {
            case .fit:
                isFitMode = true
                sharedAnchorDelta = .zero
                perCellFitMode.removeAll()
                perCellAnchorDelta.removeAll()
            case .oneHundred:
                isFitMode = false
                sharedPixelRatio = 1.0
                if !isSyncLocked {
                    perCellFitMode.removeAll()
                    perCellPixelRatio.removeAll()
                }
            case .twoHundred:
                isFitMode = false
                sharedPixelRatio = 2.0
                if !isSyncLocked {
                    perCellFitMode.removeAll()
                    perCellPixelRatio.removeAll()
                }
            }
        }
    }

    private func toggleZoomToFocusPoints() {
        wakeControls()
        withAnimation(.spring(response: 0.28, dampingFraction: 0.86)) {
            if isFitMode {
                isFitMode = false
                sharedPixelRatio = 1.0
                sharedAnchorDelta = .zero
                perCellFitMode.removeAll()
                perCellPixelRatio.removeAll()
                perCellAnchorDelta.removeAll()
            } else {
                isFitMode = true
                sharedAnchorDelta = .zero
                perCellFitMode.removeAll()
                perCellAnchorDelta.removeAll()
            }
        }
    }

    private func toggleCellOrSyncedZoom(for stdURL: URL) {
        wakeControls()
        if isSyncLocked {
            toggleZoomToFocusPoints()
        } else {
            let currentlyFit = perCellFitMode[stdURL] ?? isFitMode
            withAnimation(.spring(response: 0.26, dampingFraction: 0.86)) {
                if currentlyFit {
                    perCellFitMode[stdURL] = false
                    perCellPixelRatio[stdURL] = 1.0
                } else {
                    perCellFitMode[stdURL] = true
                    perCellAnchorDelta[stdURL] = .zero
                }
            }
        }
    }

    private func baseFocusAnchor(for stdURL: URL) -> CGPoint {
        if let item = resolvedItems.first(where: { $0.url.standardizedFileURL == stdURL }),
           let rect = item.analysis.focusRect {
            let c = rect.clamped()
            return CGPoint(x: c.midX, y: c.midY)
        }
        return CGPoint(x: 0.5, y: 0.5)
    }

    private func applyPanDelta(_ delta: CGSize, for stdURL: URL) {
        let baseAnchor = baseFocusAnchor(for: stdURL)
        if isSyncLocked {
            let local = perCellAnchorDelta[stdURL] ?? .zero
            let originX = baseAnchor.x + local.width
            let originY = baseAnchor.y + local.height
            // 按当前拖拽格的 [0, 1] 可达边界钳制共享增量，避免偏心合焦框出现回拖死区
            let minDX = -originX
            let maxDX = 1.0 - originX
            let minDY = -originY
            let maxDY = 1.0 - originY
            sharedAnchorDelta = CGSize(
                width: min(max(sharedAnchorDelta.width + delta.width, minDX), maxDX),
                height: min(max(sharedAnchorDelta.height + delta.height, minDY), maxDY)
            )
        } else {
            let current = perCellAnchorDelta[stdURL] ?? .zero
            let originX = baseAnchor.x + sharedAnchorDelta.width
            let originY = baseAnchor.y + sharedAnchorDelta.height
            let minDX = -originX
            let maxDX = 1.0 - originX
            let minDY = -originY
            let maxDY = 1.0 - originY
            perCellAnchorDelta[stdURL] = CGSize(
                width: min(max(current.width + delta.width, minDX), maxDX),
                height: min(max(current.height + delta.height, minDY), maxDY)
            )
        }
    }

    private func applyZoomFactor(_ factor: CGFloat, for stdURL: URL) {
        if isSyncLocked {
            let base = isFitMode ? 0.55 : sharedPixelRatio
            let next = min(max(base * factor, 0.20), 4.0)
            if next <= 0.24 {
                isFitMode = true
            } else {
                isFitMode = false
                sharedPixelRatio = next
            }
        } else {
            let baseFit = perCellFitMode[stdURL] ?? isFitMode
            let base = baseFit ? 0.55 : (perCellPixelRatio[stdURL] ?? sharedPixelRatio)
            let next = min(max(base * factor, 0.20), 4.0)
            if next <= 0.24 {
                perCellFitMode[stdURL] = true
            } else {
                perCellFitMode[stdURL] = false
                perCellPixelRatio[stdURL] = next
            }
        }
    }

    // MARK: - 浮层自动淡出与 HUD 定时

    private func wakeControls(autoHideAfter seconds: Double? = 2.0) {
        hideControlsTask?.cancel()
        if !controlsVisible {
            withAnimation(.easeOut(duration: 0.16)) {
                controlsVisible = true
            }
        }
        if let seconds, !isHoveringControls {
            scheduleControlsAutoHide(delay: seconds)
        }
    }

    private func scheduleControlsAutoHide(delay: Double = 2.0) {
        hideControlsTask?.cancel()
        hideControlsTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard !Task.isCancelled, !isHoveringControls else { return }
            withAnimation(.easeInOut(duration: 0.32)) {
                controlsVisible = false
            }
        }
    }

    private func presentMarkHUD(_ feedback: LoupeMarkFeedback) {
        hudDismissTask?.cancel()
        withAnimation(.spring(response: 0.18, dampingFraction: 0.84)) {
            markFeedback = feedback
        }
        hudDismissTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 600_000_000)
            guard !Task.isCancelled else { return }
            withAnimation(.easeOut(duration: 0.22)) {
                markFeedback = nil
            }
        }
    }
}

// MARK: - 单个比较格（图像视口 + 活动边框 + 底部清晰度与独立打标栏）

private struct ComparePhotoCell: View {
    let item: PhotoItem
    let mark: CullMark
    let focusProbability: Double?
    let isActive: Bool
    let isBest: Bool
    let isFitMode: Bool
    let pixelZoomRatio: CGFloat
    let anchorDelta: CGSize
    let showFocusRect: Bool
    let showHeatmap: Bool
    let canRemove: Bool
    let accentColor: Color

    let onActivate: () -> Void
    let onPointerMove: () -> Void
    let onPanDelta: (CGSize) -> Void
    let onZoomFactor: (CGFloat) -> Void
    let onDoubleClick: () -> Void
    let onSetFlag: (PickFlag) -> Void
    let onSetRating: (Int) -> Void
    let onRemove: () -> Void

    @Environment(\.displayScale) private var displayScale
    @State private var image: NSImage?
    @State private var loadedMaxPixel: Int = 0
    @State private var upgradeTask: Task<Void, Never>? = nil
    @State private var lastDragTranslation: CGSize = .zero
    @State private var lastPinchValue: CGFloat = 1.0

    private var focusAnchor: CGPoint {
        if let rect = item.analysis.focusRect {
            let c = rect.clamped()
            return CGPoint(x: c.midX, y: c.midY)
        }
        return CGPoint(x: 0.5, y: 0.5)
    }

    private var effectiveNormalizedCenter: CGPoint {
        CGPoint(
            x: min(max(focusAnchor.x + anchorDelta.width, 0.0), 1.0),
            y: min(max(focusAnchor.y + anchorDelta.height, 0.0), 1.0)
        )
    }

    var body: some View {
        GeometryReader { proxy in
            let viewport = proxy.size
            let origPixels = LoupeViewportMath.originalPixelSize(for: item.analysis, loadedImage: image)
            let fitted = LoupeViewportMath.fittedSize(imageSize: origPixels, in: viewport)

            let scale: CGFloat = {
                if isFitMode { return 1.0 }
                let scale100 = LoupeViewportMath.scale(
                    for: .oneHundred,
                    originalPixels: origPixels,
                    fitted: fitted,
                    displayScale: displayScale
                )
                return LoupeViewportMath.clampScale(
                    scale100 * pixelZoomRatio,
                    originalPixels: origPixels,
                    fitted: fitted,
                    displayScale: displayScale
                )
            }()

            let offset: CGSize = isFitMode
                ? .zero
                : LoupeViewportMath.offsetCentering(
                    normalizedPoint: effectiveNormalizedCenter,
                    scale: scale,
                    fitted: fitted,
                    viewport: viewport
                )

            let imgFrame = LoupeViewportMath.imageFrame(
                scale: scale,
                offset: offset,
                fitted: fitted,
                viewport: viewport
            )
            let actualPct = LoupeViewportMath.pixelPercentage(
                scale: scale,
                originalPixels: origPixels,
                fitted: fitted,
                displayScale: displayScale
            )

            ZStack {
                Color(white: 0.07)

                LoupeViewportInteractionMonitor(
                    onPointerMoved: { _ in
                        onPointerMove()
                    },
                    onScrollZoom: { delta, _ in
                        onZoomFactor(exp(delta))
                    }
                )
                .allowsHitTesting(false)

                if let image {
                    Image(nsImage: image)
                        .resizable()
                        .interpolation(.high)
                        .aspectRatio(contentMode: .fit)
                        .frame(width: imgFrame.width, height: imgFrame.height)
                        .position(x: imgFrame.midX, y: imgFrame.midY)
                        .opacity(mark.flag == .reject ? 0.58 : 1.0)
                } else {
                    ProgressView()
                        .controlSize(.small)
                }

                if showHeatmap && !item.analysis.focusBlocks.isEmpty {
                    LoupeFocusHeatmapOverlay(
                        url: item.url,
                        blocks: item.analysis.focusBlocks,
                        imageFrame: imgFrame
                    )
                }

                if showFocusRect && (item.analysis.focusRect != nil || item.analysis.subjectRect != nil) {
                    LoupeFocusRectOverlay(
                        focusRect: item.analysis.focusRect,
                        subjectRect: item.analysis.subjectRect,
                        imageFrame: imgFrame,
                        isSharp: item.isSharp,
                        isFailed: item.isFailed,
                        compactLabel: true
                    )
                }

                // 单元格手势层：单击设为活动格、双击切换适配↔100%、拖拽平移（同步或独立）、捏合缩放
                Color.clear
                    .contentShape(Rectangle())
                    .onTapGesture(count: 2) {
                        onActivate()
                        onDoubleClick()
                    }
                    .onTapGesture(count: 1) {
                        onActivate()
                    }
                    .gesture(
                        DragGesture(minimumDistance: 2)
                            .onChanged { value in
                                onActivate()
                                guard !isFitMode else { return }
                                let dx = value.translation.width - lastDragTranslation.width
                                let dy = value.translation.height - lastDragTranslation.height
                                lastDragTranslation = value.translation
                                let denomW = max(1.0, fitted.width * scale)
                                let denomH = max(1.0, fitted.height * scale)
                                onPanDelta(CGSize(width: -dx / denomW, height: -dy / denomH))
                            }
                            .onEnded { _ in
                                lastDragTranslation = .zero
                            }
                    )
                    .simultaneousGesture(
                        MagnificationGesture()
                            .onChanged { value in
                                let step = value / max(0.01, lastPinchValue)
                                lastPinchValue = value
                                onZoomFactor(step)
                            }
                            .onEnded { _ in
                                lastPinchValue = 1.0
                            }
                    )

                // 左上角格标识（活动格标签 / 推荐最佳 / 移除格）
                VStack {
                    HStack(spacing: 6) {
                        if isActive {
                            Text("活动")
                                .font(.system(size: 9.5, weight: .bold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(accentColor, in: Capsule())
                        }
                        if isBest {
                            HStack(spacing: 3) {
                                Image(systemName: "crown.fill")
                                    .font(.system(size: 9, weight: .bold))
                                Text("最佳")
                                    .font(.system(size: 9.5, weight: .semibold))
                            }
                            .foregroundStyle(FocusSemanticColors.starGold)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color.black.opacity(0.68), in: Capsule())
                        }

                        Text("\(actualPct)%")
                            .font(.system(size: 9.5, weight: .medium).monospacedDigit())
                            .foregroundStyle(.white.opacity(0.78))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color.black.opacity(0.55), in: Capsule())

                        Spacer()

                        if canRemove {
                            Button(action: onRemove) {
                                Image(systemName: "xmark")
                                    .font(.system(size: 9, weight: .bold))
                                    .foregroundStyle(.white.opacity(0.8))
                                    .frame(width: 20, height: 20)
                                    .background(Color.black.opacity(0.55), in: Circle())
                            }
                            .buttonStyle(.plain)
                            .help("移出比较")
                        }
                    }
                    .padding(8)
                    Spacer()

                    // 格底部清晰度与独立打标栏
                    cellFooterBar
                        .padding(8)
                }
            }
            .frame(width: viewport.width, height: viewport.height)
            .clipped()
            .overlay {
                RoundedRectangle(cornerRadius: 4, style: .continuous)
                    .strokeBorder(
                        isActive ? accentColor : Color.white.opacity(0.10),
                        lineWidth: isActive ? 2.0 : 0.75
                    )
            }
            .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
            .task(id: item.url) {
                await loadCellImage()
            }
            .onDisappear {
                upgradeTask?.cancel()
                upgradeTask = nil
            }
            .onChange(of: actualPct) { _, pct in
                maybeUpgradeCellResolution(pixelPercentage: pct)
            }
        }
    }

    private var cellFooterBar: some View {
        let scoreColor: Color = item.isFailed
            ? FocusSemanticColors.failed
            : (item.isSharp ? FocusSemanticColors.sharp : FocusSemanticColors.soft)

        return HStack(spacing: 8) {
            // 文件名 + 清晰度/合焦概率
            HStack(spacing: 5) {
                FocusStateSmallDot(isFailed: item.isFailed, isSharp: item.isSharp, diameter: 6)
                Text(item.fileName)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .truncationMode(.middle)

                Text(item.isFailed ? "失败" : String(format: "%.1f", item.score))
                    .font(.system(size: 11.5, weight: .bold).monospacedDigit())
                    .foregroundStyle(scoreColor)

                if let prob = focusProbability, !item.isFailed {
                    Text("\(Int((min(max(prob, 0), 1) * 100).rounded()))%")
                        .font(.system(size: 10.5, weight: .medium).monospacedDigit())
                        .foregroundStyle(scoreColor.opacity(0.85))
                }
            }

            Spacer(minLength: 4)

            // 独立单格打标按钮：留用 / 剔除 / 1–5 星 / 色标点
            HStack(spacing: 4) {
                if let labelCol = LoupeMarkStyle.color(for: mark.color) {
                    ColorLabelSmallDot(color: labelCol, diameter: 7)
                }

                // 紧凑星级点按
                HStack(spacing: 1.5) {
                    ForEach(1...5, id: \.self) { star in
                        Button {
                            onSetRating(mark.rating == star ? 0 : star)
                        } label: {
                            Image(systemName: star <= mark.rating ? "star.fill" : "star")
                                .font(.system(size: 9.5, weight: .semibold))
                                .foregroundStyle(star <= mark.rating ? FocusSemanticColors.starGold : Color.secondary.opacity(0.5))
                        }
                        .buttonStyle(.plain)
                        .help(mark.rating == star ? "清除星级" : "评 \(star) 星")
                    }
                }

                Button {
                    onSetFlag(mark.flag == .pick ? .none : .pick)
                } label: {
                    Image(systemName: mark.flag == .pick ? "flag.fill" : "flag")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(mark.flag == .pick ? .white : .secondary)
                        .frame(width: 22, height: 22)
                        .background(
                            mark.flag == .pick ? FocusSemanticColors.pick : Color.primary.opacity(0.08),
                            in: Circle()
                        )
                }
                .buttonStyle(.plain)
                .help("单格留用 (P)")

                Button {
                    onSetFlag(mark.flag == .reject ? .none : .reject)
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(mark.flag == .reject ? .white : .secondary)
                        .frame(width: 22, height: 22)
                        .background(
                            mark.flag == .reject ? FocusSemanticColors.reject : Color.primary.opacity(0.08),
                            in: Circle()
                        )
                }
                .buttonStyle(.plain)
                .help("单格剔除 (X)")
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5.5)
        .loupeGlassPanel(cornerRadius: 10)
    }

    private func loadCellImage() async {
        let url = item.url
        upgradeTask?.cancel()
        upgradeTask = nil
        loadedMaxPixel = 0
        if let thumb = ThumbnailCache.shared.cachedThumbnail(for: url, maxPixel: 560)
            ?? ThumbnailCache.shared.cachedThumbnail(for: url, maxPixel: 200) {
            image = thumb
        }
        if let preview = await ThumbnailCache.shared.loadFullPreview(for: url, maxPixel: 2800),
           !Task.isCancelled,
           item.url == url {
            image = preview
            loadedMaxPixel = 2800
            // 比较视图默认 100% 对准合焦框，2800px 加载完成后按需补升至高分辨率
            if !isFitMode && pixelZoomRatio >= 0.92 {
                maybeUpgradeCellResolution(pixelPercentage: Int((pixelZoomRatio * 100).rounded()))
            }
        }
    }

    private func maybeUpgradeCellResolution(pixelPercentage: Int) {
        let origMax = max(item.analysis.pixelWidth, item.analysis.pixelHeight)
        let desired = min(origMax, 5200)
        guard pixelPercentage >= 92, desired > loadedMaxPixel, loadedMaxPixel > 0 else { return }
        let url = item.url
        loadedMaxPixel = desired
        upgradeTask?.cancel()
        upgradeTask = Task { @MainActor in
            let hiRes = await ThumbnailCache.shared.loadFullPreview(for: url, maxPixel: desired)
            guard !Task.isCancelled, let hiRes, item.url == url else { return }
            image = hiRes
        }
    }
}
