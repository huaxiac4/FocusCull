import AppKit
import FocusCullCore
import SwiftUI

/// 检片视图（主窗口内嵌，由 MainView 按 model.viewMode == .loupe 挂载）
public struct LoupeView: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.displayScale) private var displayScale

    // MARK: - 图像与元数据状态

    @State private var displayImage: NSImage?
    @State private var loadedMaxPixel: Int = 0
    @State private var isLoadingPreview: Bool = false
    @State private var shootingSummary: LoupeShootingSummary = .init()
    @State private var hiResUpgradeTask: Task<Void, Never>? = nil

    // MARK: - 缩放与平移状态（按原图像素换算）

    @State private var zoomScale: CGFloat = 1.0
    @State private var panOffset: CGSize = .zero
    @State private var dragStartOffset: CGSize? = nil
    @State private var pinchStartScale: CGFloat? = nil
    @State private var pinchAnchorNorm: CGPoint? = nil
    @State private var viewportSize: CGSize = .zero
    @State private var lastPointerInViewport: CGPoint? = nil

    // MARK: - 叠加层与浮层显隐状态

    @State private var showFocusRect: Bool = true
    @State private var showHeatmap: Bool = false
    @State private var showFilmstrip: Bool = true
    @State private var filmstripScope: LoupeFilmstripScope = .filtered

    /// 鼠标移动显现、静止 2 秒自动淡出
    @State private var controlsVisible: Bool = true
    @State private var isHoveringControls: Bool = false
    @State private var hideControlsTask: Task<Void, Never>? = nil

    /// 打标确认中央玻璃 HUD（0.6 秒）
    @State private var markFeedback: LoupeMarkFeedback? = nil
    @State private var hudDismissTask: Task<Void, Never>? = nil

    public init() {}

    // MARK: - 派生数据

    private var visibleList: [PhotoItem] {
        let filtered = model.filteredPhotosUncollapsed
        if let url = model.currentURL, filtered.contains(where: { $0.url == url }) {
            return filtered
        }
        return filtered.isEmpty ? model.photos : filtered
    }

    private var currentIndex: Int? {
        if let url = model.currentURL,
           let idx = visibleList.firstIndex(where: { $0.url == url }) {
            return idx
        }
        return visibleList.isEmpty ? nil : 0
    }

    private var currentItem: PhotoItem? {
        guard let idx = currentIndex, idx >= 0, idx < visibleList.count else { return nil }
        return visibleList[idx]
    }

    private var currentBurstInfo: (group: BurstGroup, frameIndex: Int, frameNumber: Int, totalFrames: Int, isBest: Bool)? {
        guard let url = currentItem?.url else { return nil }
        guard let info = model.burstFrameInfo(for: url), info.totalFrames > 1 else { return nil }
        return info
    }

    private var filmstripItems: [PhotoItem] {
        if filmstripScope == .currentBurst, let info = currentBurstInfo {
            let burstItems = model.burstPhotos(for: info.group.id)
            if !burstItems.isEmpty {
                return burstItems
            }
        }
        return visibleList
    }

    private var bestURLSet: Set<URL> {
        var result = Set<URL>()
        for group in model.bursts where group.urls.count > 1 {
            if let best = group.bestURL {
                result.insert(best.standardizedFileURL)
            }
        }
        return result
    }

    private var accentColor: Color {
        model.settings.theme.accentColor
    }

    private var canvasBackgroundColor: Color {
        colorScheme == .dark
            ? model.settings.backdropGray.canvasColor
            : LoupePalette.neutralCanvas(for: .light)
    }

    // MARK: - 主体视图

    public var body: some View {
        ZStack {
            // 纯中性暗房灰画布（零彩色光晕，尊重设置中的背景灰度）
            canvasBackgroundColor
                .ignoresSafeArea()

            if let item = currentItem {
                loupeCanvas(for: item)
            } else {
                emptyStateView
            }

            // 中央 0.6 秒打标确认玻璃 HUD
            if let markFeedback {
                LoupeMarkConfirmationHUD(feedback: markFeedback)
                    .transition(.scale(scale: 0.90).combined(with: .opacity))
                    .zIndex(50)
            }
        }
        .onAppear {
            showFocusRect = model.settings.defaultShowFocusRect
            if model.currentURL == nil, let first = visibleList.first {
                model.currentURL = first.url
            }
            wakeControls(autoHideAfter: 2.2)
        }
        .onDisappear {
            hideControlsTask?.cancel()
            hudDismissTask?.cancel()
            hiResUpgradeTask?.cancel()
        }
        .onChange(of: model.marks) { oldMarks, newMarks in
            guard let feedback = LoupeMarkFeedback.diff(
                old: oldMarks,
                new: newMarks,
                preferredURL: currentItem?.url
            ) else { return }
            presentMarkHUD(feedback)
        }
        .onChange(of: model.pendingZoomToFocusURL) { _, _ in
            guard let item = currentItem else { return }
            consumePendingZoomIfReady(for: item)
        }
        .onReceive(NotificationCenter.default.publisher(for: LoupeNotifications.zoomToFocusPoint)) { notification in
            if let targetURL = notification.object as? URL {
                LoupeCommandBus.pendingZoomToFocusURL = targetURL
            }
            guard let item = currentItem else { return }
            if viewportSize.width > 1, viewportSize.height > 1 {
                LoupeCommandBus.pendingZoomToFocusURL = nil
                _ = model.consumePendingZoomToFocus(for: item.url)
                handleZoomToFocusPointShortcut(for: item)
            } else {
                LoupeCommandBus.pendingZoomToFocusURL = item.url
            }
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
    }

    // MARK: - 检片主画布

    private func loupeCanvas(for item: PhotoItem) -> some View {
        GeometryReader { proxy in
            let containerSize = proxy.size
            let origPixels = LoupeViewportMath.originalPixelSize(for: item.analysis, loadedImage: displayImage)
            let fitted = LoupeViewportMath.fittedSize(imageSize: origPixels, in: containerSize)
            let imgFrame = LoupeViewportMath.imageFrame(
                scale: zoomScale,
                offset: panOffset,
                fitted: fitted,
                viewport: containerSize
            )
            let pixelPct = LoupeViewportMath.pixelPercentage(
                scale: zoomScale,
                originalPixels: origPixels,
                fitted: fitted,
                displayScale: displayScale
            )
            let activePreset = LoupeViewportMath.activePreset(
                scale: zoomScale,
                originalPixels: origPixels,
                fitted: fitted,
                displayScale: displayScale
            )

            ZStack {
                // 滚轮缩放 + 光标移动监控宿主（绝不拦截键盘）
                LoupeViewportInteractionMonitor(
                    onPointerMoved: { pt in
                        lastPointerInViewport = pt
                        wakeControls()
                    },
                    onScrollZoom: { delta, cursorPt in
                        lastPointerInViewport = cursorPt
                        handleScrollWheelZoom(
                            delta: delta,
                            cursorPoint: cursorPt,
                            originalPixels: origPixels,
                            fitted: fitted,
                            viewport: containerSize,
                            item: item
                        )
                    }
                )
                .allowsHitTesting(false)

                // 主图像层
                if let image = displayImage {
                    Image(nsImage: image)
                        .resizable()
                        .interpolation(.high)
                        .aspectRatio(contentMode: .fit)
                        .frame(width: imgFrame.width, height: imgFrame.height)
                        .position(x: imgFrame.midX, y: imgFrame.midY)
                } else if isLoadingPreview {
                    ProgressView()
                        .controlSize(.regular)
                } else {
                    VStack(spacing: 8) {
                        Image(systemName: "photo.badge.exclamationmark")
                            .font(.system(size: 28, weight: .light))
                            .foregroundStyle(FocusSemanticColors.failed)
                        Text("无法加载预览图像")
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(.secondary)
                    }
                }

                // 可选：合焦能量热力图叠加
                if showHeatmap && !item.analysis.focusBlocks.isEmpty {
                    LoupeFocusHeatmapOverlay(
                        url: item.url,
                        blocks: item.analysis.focusBlocks,
                        imageFrame: imgFrame
                    )
                    .transition(.opacity)
                }

                // 可选：细线取景器风格合焦框叠加
                if showFocusRect && (item.analysis.focusRect != nil || item.analysis.subjectRect != nil) {
                    LoupeFocusRectOverlay(
                        focusRect: item.analysis.focusRect,
                        subjectRect: item.analysis.subjectRect,
                        imageFrame: imgFrame,
                        isSharp: item.isSharp,
                        isFailed: item.isFailed
                    )
                    .transition(.opacity)
                }

                // 交互手势捕获层（双击切换 适配↔100%、拖拽平移限边界、触控板捏合连续缩放）
                Color.clear
                    .contentShape(Rectangle())
                    .highPriorityGesture(
                        SpatialTapGesture(count: 2)
                            .onEnded { event in
                                handleDoubleClickZoom(
                                    at: event.location,
                                    originalPixels: origPixels,
                                    fitted: fitted,
                                    viewport: containerSize,
                                    item: item
                                )
                            }
                    )
                    .gesture(
                        DragGesture(minimumDistance: 2)
                            .onChanged { value in
                                let scaledW = fitted.width * zoomScale
                                let scaledH = fitted.height * zoomScale
                                guard scaledW > containerSize.width + 0.5 || scaledH > containerSize.height + 0.5 else {
                                    return
                                }
                                let start = dragStartOffset ?? panOffset
                                if dragStartOffset == nil {
                                    dragStartOffset = panOffset
                                }
                                let proposed = CGSize(
                                    width: start.width + value.translation.width,
                                    height: start.height + value.translation.height
                                )
                                panOffset = LoupeViewportMath.clampedOffset(
                                    proposed,
                                    scale: zoomScale,
                                    fitted: fitted,
                                    viewport: containerSize
                                )
                            }
                            .onEnded { _ in
                                dragStartOffset = nil
                            }
                    )
                    .simultaneousGesture(
                        MagnificationGesture()
                            .onChanged { value in
                                let base = pinchStartScale ?? zoomScale
                                if pinchStartScale == nil {
                                    pinchStartScale = zoomScale
                                    let centerPt = CGPoint(x: containerSize.width * 0.5, y: containerSize.height * 0.5)
                                    pinchAnchorNorm = LoupeViewportMath.normalizedPoint(
                                        at: centerPt,
                                        scale: zoomScale,
                                        offset: panOffset,
                                        fitted: fitted,
                                        viewport: containerSize
                                    )
                                }
                                let nextScale = LoupeViewportMath.clampScale(
                                    base * value,
                                    originalPixels: origPixels,
                                    fitted: fitted,
                                    displayScale: displayScale
                                )
                                let anchor = pinchAnchorNorm ?? CGPoint(x: 0.5, y: 0.5)
                                zoomScale = nextScale
                                panOffset = LoupeViewportMath.offsetCentering(
                                    normalizedPoint: anchor,
                                    scale: nextScale,
                                    fitted: fitted,
                                    viewport: containerSize
                                )
                                maybeUpgradeResolution(
                                    for: item,
                                    pixelPercentage: LoupeViewportMath.pixelPercentage(
                                        scale: nextScale,
                                        originalPixels: origPixels,
                                        fitted: fitted,
                                        displayScale: displayScale
                                    )
                                )
                            }
                            .onEnded { _ in
                                pinchStartScale = nil
                                pinchAnchorNorm = nil
                            }
                    )

                // 左右悬浮切图箭头（鼠标移动显现，静止 2 秒淡出）
                edgeNavigationArrows
                    .opacity(controlsVisible ? 1.0 : 0.0)
                    .allowsHitTesting(controlsVisible)
                    .animation(.easeInOut(duration: 0.25), value: controlsVisible)

                // 顶部 + 底部 Liquid Glass 浮层
                VStack(spacing: 0) {
                    topFloatingChrome(
                        for: item,
                        activePreset: activePreset,
                        pixelPercentage: pixelPct,
                        originalPixels: origPixels,
                        fitted: fitted,
                        viewport: containerSize
                    )
                    .padding(.horizontal, 14)
                    .padding(.top, 12)
                    .opacity(controlsVisible ? 1.0 : 0.0)
                    .allowsHitTesting(controlsVisible)

                    Spacer(minLength: 0)

                    // 热力图开启时的极简图例
                    if showHeatmap && !item.analysis.focusBlocks.isEmpty {
                        HStack {
                            Spacer()
                            heatmapLegendPill
                                .padding(.trailing, 14)
                                .padding(.bottom, 6)
                        }
                        .allowsHitTesting(false)
                    }

                    // 底部一行拍摄参数 + 可折叠玻璃胶片条
                    VStack(spacing: 8) {
                        shootingParametersBar(for: item)

                        if visibleList.count > 1 {
                            LoupeFilmstripView(
                                items: filmstripItems,
                                currentURL: item.url,
                                marks: model.marks,
                                bestURLs: bestURLSet,
                                currentBurstCount: currentBurstInfo?.totalFrames ?? 0,
                                accentColor: accentColor,
                                scope: $filmstripScope,
                                isExpanded: $showFilmstrip
                            ) { selectedURL in
                                model.currentURL = selectedURL
                            }
                        }
                    }
                    .padding(.horizontal, 14)
                    .padding(.bottom, 12)
                    .onHover { hovering in
                        isHoveringControls = hovering
                        if hovering {
                            wakeControls(autoHideAfter: nil)
                        } else {
                            scheduleControlsAutoHide()
                        }
                    }
                    .opacity(controlsVisible ? 1.0 : 0.0)
                    .allowsHitTesting(controlsVisible)
                }
                .animation(.easeInOut(duration: 0.25), value: controlsVisible)
            }
            .frame(width: containerSize.width, height: containerSize.height)
            .clipped()
            .onAppear {
                viewportSize = containerSize
                consumePendingZoomIfReady(for: item)
            }
            .onChange(of: containerSize) { _, newSize in
                viewportSize = newSize
                let newFitted = LoupeViewportMath.fittedSize(imageSize: origPixels, in: newSize)
                panOffset = LoupeViewportMath.clampedOffset(panOffset, scale: zoomScale, fitted: newFitted, viewport: newSize)
                consumePendingZoomIfReady(for: item)
            }
            .task(id: item.url) {
                await loadAssetsForCurrentItem(item)
            }
        }
    }

    // MARK: - 顶部浮层（左上角极简信息 + 右上角缩放/叠加/快捷打标）

    private func topFloatingChrome(
        for item: PhotoItem,
        activePreset: LoupeZoomPreset?,
        pixelPercentage: Int,
        originalPixels: CGSize,
        fitted: CGSize,
        viewport: CGSize
    ) -> some View {
        let mark = model.mark(for: item.url)

        return HStack(spacing: 10) {
            // 左上角：文件名 · 组内第 k/n 帧 · 是否为推荐最佳帧 · 当前标记状态
            HStack(spacing: 7) {
                Text(item.fileName)
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(item.url.path)

                if let burstInfo = currentBurstInfo {
                    Text("·")
                        .foregroundStyle(.tertiary)
                    Text("组内 \(burstInfo.frameNumber)/\(burstInfo.totalFrames)")
                        .font(.system(size: 11, weight: .medium).monospacedDigit())
                        .foregroundStyle(.secondary)

                    if burstInfo.isBest {
                        HStack(spacing: 3) {
                            Image(systemName: "crown.fill")
                                .font(.system(size: 9.5, weight: .bold))
                            Text("推荐最佳")
                                .font(.system(size: 10.5, weight: .semibold))
                        }
                        .foregroundStyle(FocusSemanticColors.starGold)
                        .padding(.horizontal, 6.5)
                        .padding(.vertical, 2)
                        .background(FocusSemanticColors.starGold.opacity(0.16), in: Capsule())
                    }
                } else if let idx = currentIndex {
                    Text("·")
                        .foregroundStyle(.tertiary)
                    Text("\(idx + 1)/\(visibleList.count)")
                        .font(.system(size: 11, weight: .medium).monospacedDigit())
                        .foregroundStyle(.secondary)
                }

                // 当前标记微状态
                if !mark.isEmpty {
                    HairlineDivider(axis: .vertical)
                        .frame(height: 12)
                    HStack(spacing: 4) {
                        if mark.flag != .none {
                            FlagSmallIcon(kind: LoupeMarkStyle.flagIconKind(for: mark.flag), size: 9)
                        }
                        if mark.rating > 0 {
                            CompactStarsIndicator(rating: mark.rating, size: 8.5)
                        }
                        if let labelCol = LoupeMarkStyle.color(for: mark.color) {
                            ColorLabelSmallDot(color: labelCol, diameter: 7)
                        }
                    }
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .loupeGlassCapsule()

            Spacer(minLength: 8)

            // 右上角：缩放三档 + 叠加开关 + 鼠标快捷打标
            LoupeGlassGroup(spacing: 8) {
                HStack(spacing: 6) {
                    // 三档缩放：适配 / 100% / 200%
                    HStack(spacing: 2) {
                        ForEach(LoupeZoomPreset.allCases) { preset in
                            let selected = (activePreset == preset)
                            Button {
                                applyZoomPreset(
                                    preset,
                                    for: item,
                                    originalPixels: originalPixels,
                                    fitted: fitted,
                                    viewport: viewport
                                )
                            } label: {
                                Text(preset.title)
                                    .font(.system(size: 11, weight: selected ? .semibold : .medium).monospacedDigit())
                                    .foregroundStyle(selected ? .white : .primary)
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 4)
                                    .background(
                                        Capsule()
                                            .fill(selected ? accentColor : Color.clear)
                                    )
                            }
                            .buttonStyle(.plain)
                        }

                        Text("\(pixelPercentage)%")
                            .font(.system(size: 10.5, weight: .medium).monospacedDigit())
                            .foregroundStyle(.secondary)
                            .frame(minWidth: 36, alignment: .trailing)
                            .padding(.trailing, 4)
                    }
                    .padding(.horizontal, 4)
                    .padding(.vertical, 3)
                    .loupeGlassCapsule()

                    // 合焦框 (F) 与 合焦热力图 (H) 开关
                    HStack(spacing: 3) {
                        overlayToggleButton(
                            icon: "viewfinder",
                            title: "合焦框",
                            active: showFocusRect,
                            disabled: item.analysis.focusRect == nil && item.analysis.subjectRect == nil,
                            help: "切换合焦框叠加 (F)"
                        ) {
                            withAnimation(.easeInOut(duration: 0.16)) {
                                showFocusRect.toggle()
                            }
                        }

                        overlayToggleButton(
                            icon: "flame",
                            title: "热力图",
                            active: showHeatmap,
                            disabled: item.analysis.focusBlocks.isEmpty,
                            help: "切换合焦能量热力图叠加 (H)"
                        ) {
                            withAnimation(.easeInOut(duration: 0.2)) {
                                showHeatmap.toggle()
                            }
                        }
                    }
                    .padding(.horizontal, 4)
                    .padding(.vertical, 3)
                    .loupeGlassCapsule()

                    // 快捷打标（留用 / 剔除）
                    HStack(spacing: 2) {
                        Button {
                            model.toggleFlag(.pick, for: item.url)
                        } label: {
                            Image(systemName: mark.flag == .pick ? "flag.fill" : "flag")
                                .font(.system(size: 11.5, weight: .semibold))
                                .foregroundStyle(mark.flag == .pick ? FocusSemanticColors.pick : .primary)
                                .frame(width: 26, height: 24)
                                .background(
                                    mark.flag == .pick ? FocusSemanticColors.pick.opacity(0.18) : Color.clear,
                                    in: Circle()
                                )
                        }
                        .buttonStyle(.plain)
                        .help("标记为留用 (P)")

                        Button {
                            model.toggleFlag(.reject, for: item.url)
                        } label: {
                            Image(systemName: "xmark")
                                .font(.system(size: 11, weight: .bold))
                                .foregroundStyle(mark.flag == .reject ? FocusSemanticColors.reject : .primary)
                                .frame(width: 26, height: 24)
                                .background(
                                    mark.flag == .reject ? FocusSemanticColors.reject.opacity(0.18) : Color.clear,
                                    in: Circle()
                                )
                        }
                        .buttonStyle(.plain)
                        .help("标记为剔除 (X)")
                    }
                    .padding(.horizontal, 4)
                    .padding(.vertical, 3)
                    .loupeGlassCapsule()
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

    private func overlayToggleButton(
        icon: String,
        title: String,
        active: Bool,
        disabled: Bool,
        help: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: icon)
                    .font(.system(size: 10.5, weight: .semibold))
                Text(title)
                    .font(.system(size: 11, weight: .medium))
            }
            .foregroundStyle(active && !disabled ? accentColor : .secondary)
            .padding(.horizontal, 7.5)
            .padding(.vertical, 4)
            .background(
                Capsule()
                    .fill(active && !disabled ? accentColor.opacity(0.18) : Color.clear)
            )
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .opacity(disabled ? 0.4 : 1.0)
        .help(help)
    }

    // MARK: - 底部一行拍摄参数（快门 · 光圈 · ISO · 焦距 · 清晰度/合焦概率）

    private func shootingParametersBar(for item: PhotoItem) -> some View {
        let exifParts = shootingSummary.formattedSegments
        let scoreColor: Color = item.isFailed
            ? FocusSemanticColors.failed
            : (item.isSharp ? FocusSemanticColors.sharp : FocusSemanticColors.soft)
        let prob = item.analysis.focusProbability ?? model.sharpProbability(for: item.url)

        return HStack(spacing: 8) {
            if !exifParts.isEmpty {
                ForEach(Array(exifParts.enumerated()), id: \.offset) { idx, segment in
                    if idx > 0 {
                        Text("·")
                            .foregroundStyle(.tertiary)
                    }
                    Text(segment)
                        .font(.system(size: 11.5, weight: .medium).monospacedDigit())
                        .foregroundStyle(.primary.opacity(0.92))
                }
            } else if item.analysis.pixelWidth > 0, item.analysis.pixelHeight > 0 {
                Text("\(item.analysis.pixelWidth)×\(item.analysis.pixelHeight)")
                    .font(.system(size: 11.5, weight: .medium).monospacedDigit())
                    .foregroundStyle(.secondary)
            }

            Text("·")
                .foregroundStyle(.tertiary)

            HStack(spacing: 5) {
                FocusStateSmallDot(isFailed: item.isFailed, isSharp: item.isSharp, diameter: 6)
                Text(item.isFailed ? "分析失败" : String(format: "清晰度 %.1f", item.score))
                    .font(.system(size: 11.5, weight: .semibold).monospacedDigit())
                    .foregroundStyle(scoreColor)
            }

            if let prob, !item.isFailed {
                Text("·")
                    .foregroundStyle(.tertiary)
                Text("合焦概率 \(Int((min(max(prob, 0), 1) * 100).rounded()))%")
                    .font(.system(size: 11.5, weight: .medium).monospacedDigit())
                    .foregroundStyle(scoreColor.opacity(0.92))
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 6)
        .loupeGlassCapsule()
        .help(shootingSummary.equipmentTooltip ?? "拍摄参数与合焦指标")
    }

    // MARK: - 左右边界导航按钮与热力图图例

    private var edgeNavigationArrows: some View {
        let canPrev = (currentIndex ?? 0) > 0
        let canNext = (currentIndex ?? 0) + 1 < visibleList.count

        return HStack {
            if canPrev {
                Button {
                    model.navigate(.previous)
                } label: {
                    Image(systemName: "chevron.left")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(.primary)
                        .frame(width: 34, height: 34)
                        .loupeGlassCapsule(interactive: true)
                }
                .buttonStyle(.plain)
                .help("上一张 (←)")
            }

            Spacer()

            if canNext {
                Button {
                    model.navigate(.next)
                } label: {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(.primary)
                        .frame(width: 34, height: 34)
                        .loupeGlassCapsule(interactive: true)
                }
                .buttonStyle(.plain)
                .help("下一张 (→)")
            }
        }
        .padding(.horizontal, 14)
    }

    private var heatmapLegendPill: some View {
        HStack(spacing: 6) {
            Text("焦点能量")
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(.secondary)
            Text("低")
                .font(.system(size: 9.5))
                .foregroundStyle(.tertiary)
            LinearGradient(
                colors: [
                    Color(red: 0.05, green: 0.62, blue: 0.95),
                    Color(red: 0.14, green: 0.86, blue: 0.52),
                    Color(red: 0.98, green: 0.78, blue: 0.14),
                    Color(red: 1.00, green: 0.24, blue: 0.22)
                ],
                startPoint: .leading,
                endPoint: .trailing
            )
            .frame(width: 56, height: 5)
            .clipShape(Capsule())
            Text("高")
                .font(.system(size: 9.5))
                .foregroundStyle(.tertiary)
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 4)
        .loupeGlassCapsule()
    }

    private var emptyStateView: some View {
        VStack(spacing: 10) {
            Image(systemName: "photo.on.rectangle")
                .font(.system(size: 32, weight: .light))
                .foregroundStyle(.tertiary)
            Text("当前筛选下无可检视照片")
                .font(.system(size: 13.5, weight: .medium))
                .foregroundStyle(.secondary)
        }
    }

    // MARK: - 缩放控制逻辑

    private func applyZoomPreset(
        _ preset: LoupeZoomPreset,
        for item: PhotoItem,
        originalPixels: CGSize,
        fitted: CGSize,
        viewport: CGSize
    ) {
        wakeControls()
        if preset == .fit {
            withAnimation(.spring(response: 0.28, dampingFraction: 0.86)) {
                zoomScale = 1.0
                panOffset = .zero
            }
            return
        }

        let targetScale = LoupeViewportMath.scale(
            for: preset,
            originalPixels: originalPixels,
            fitted: fitted,
            displayScale: displayScale
        )
        let anchor: CGPoint
        if abs(zoomScale - 1.0) <= 0.03 {
            if let rect = item.analysis.focusRect {
                let c = rect.clamped()
                anchor = CGPoint(x: c.midX, y: c.midY)
            } else {
                anchor = CGPoint(x: 0.5, y: 0.5)
            }
        } else {
            let centerPt = CGPoint(x: viewport.width * 0.5, y: viewport.height * 0.5)
            anchor = LoupeViewportMath.normalizedPoint(
                at: centerPt,
                scale: zoomScale,
                offset: panOffset,
                fitted: fitted,
                viewport: viewport
            )
        }

        let targetOffset = LoupeViewportMath.offsetCentering(
            normalizedPoint: anchor,
            scale: targetScale,
            fitted: fitted,
            viewport: viewport
        )
        withAnimation(.spring(response: 0.28, dampingFraction: 0.86)) {
            zoomScale = targetScale
            panOffset = targetOffset
        }
        let pct = LoupeViewportMath.pixelPercentage(
            scale: targetScale,
            originalPixels: originalPixels,
            fitted: fitted,
            displayScale: displayScale
        )
        maybeUpgradeResolution(for: item, pixelPercentage: pct)
    }

    private func consumePendingZoomIfReady(for item: PhotoItem) {
        guard viewportSize.width > 1, viewportSize.height > 1 else {
            return
        }
        let consumedFromModel = model.consumePendingZoomToFocus(for: item.url)
        let consumedFromBus: Bool = {
            guard let pendingURL = LoupeCommandBus.pendingZoomToFocusURL,
                  pendingURL.standardizedFileURL == item.url.standardizedFileURL else {
                return false
            }
            LoupeCommandBus.pendingZoomToFocusURL = nil
            return true
        }()
        guard consumedFromModel || consumedFromBus else { return }
        zoomToFocusPoint(for: item, animated: false)
    }

    private func handleZoomToFocusPointShortcut(for item: PhotoItem) {
        guard viewportSize.width > 1, viewportSize.height > 1 else { return }
        if abs(zoomScale - 1.0) > 0.03 {
            withAnimation(.spring(response: 0.26, dampingFraction: 0.86)) {
                zoomScale = 1.0
                panOffset = .zero
            }
            return
        }
        zoomToFocusPoint(for: item, animated: true)
    }

    private func zoomToFocusPoint(for item: PhotoItem, animated: Bool) {
        guard viewportSize.width > 1, viewportSize.height > 1 else { return }
        let origPixels = LoupeViewportMath.originalPixelSize(for: item.analysis, loadedImage: displayImage)
        let fitted = LoupeViewportMath.fittedSize(imageSize: origPixels, in: viewportSize)
        let targetScale = LoupeViewportMath.interactiveZoomInScale(
            originalPixels: origPixels,
            fitted: fitted,
            displayScale: displayScale
        )
        let anchor: CGPoint
        if let rect = item.analysis.focusRect {
            let c = rect.clamped()
            anchor = CGPoint(x: c.midX, y: c.midY)
        } else if let pointer = lastPointerInViewport {
            anchor = LoupeViewportMath.normalizedPoint(
                at: pointer,
                scale: zoomScale,
                offset: panOffset,
                fitted: fitted,
                viewport: viewportSize
            )
        } else {
            anchor = CGPoint(x: 0.5, y: 0.5)
        }

        let targetOffset = LoupeViewportMath.offsetCentering(
            normalizedPoint: anchor,
            scale: targetScale,
            fitted: fitted,
            viewport: viewportSize
        )
        if animated {
            withAnimation(.spring(response: 0.28, dampingFraction: 0.86)) {
                zoomScale = targetScale
                panOffset = targetOffset
            }
        } else {
            zoomScale = targetScale
            panOffset = targetOffset
        }
        let pct = LoupeViewportMath.pixelPercentage(
            scale: targetScale,
            originalPixels: origPixels,
            fitted: fitted,
            displayScale: displayScale
        )
        maybeUpgradeResolution(for: item, pixelPercentage: pct)
    }

    private func handleDoubleClickZoom(
        at location: CGPoint,
        originalPixels: CGSize,
        fitted: CGSize,
        viewport: CGSize,
        item: PhotoItem
    ) {
        wakeControls()
        if abs(zoomScale - 1.0) > 0.03 {
            withAnimation(.spring(response: 0.26, dampingFraction: 0.86)) {
                zoomScale = 1.0
                panOffset = .zero
            }
        } else {
            let anchor = LoupeViewportMath.normalizedPoint(
                at: location,
                scale: zoomScale,
                offset: panOffset,
                fitted: fitted,
                viewport: viewport
            )
            let targetScale = LoupeViewportMath.interactiveZoomInScale(
                originalPixels: originalPixels,
                fitted: fitted,
                displayScale: displayScale
            )
            let targetOffset = LoupeViewportMath.offsetCentering(
                normalizedPoint: anchor,
                scale: targetScale,
                fitted: fitted,
                viewport: viewport
            )
            withAnimation(.spring(response: 0.28, dampingFraction: 0.86)) {
                zoomScale = targetScale
                panOffset = targetOffset
            }
            let pct = LoupeViewportMath.pixelPercentage(
                scale: targetScale,
                originalPixels: originalPixels,
                fitted: fitted,
                displayScale: displayScale
            )
            maybeUpgradeResolution(for: item, pixelPercentage: pct)
        }
    }

    private func handleScrollWheelZoom(
        delta: CGFloat,
        cursorPoint: CGPoint,
        originalPixels: CGSize,
        fitted: CGSize,
        viewport: CGSize,
        item: PhotoItem
    ) {
        guard displayImage != nil else { return }
        let factor = exp(delta)
        let nextScale = LoupeViewportMath.clampScale(
            zoomScale * factor,
            originalPixels: originalPixels,
            fitted: fitted,
            displayScale: displayScale
        )
        guard abs(nextScale - zoomScale) > 0.0005 else { return }

        let anchor = LoupeViewportMath.normalizedPoint(
            at: cursorPoint,
            scale: zoomScale,
            offset: panOffset,
            fitted: fitted,
            viewport: viewport
        )
        let nextOffset = LoupeViewportMath.offsetAnchoring(
            normalizedPoint: anchor,
            at: cursorPoint,
            scale: nextScale,
            fitted: fitted,
            viewport: viewport
        )
        zoomScale = nextScale
        panOffset = nextOffset

        let pct = LoupeViewportMath.pixelPercentage(
            scale: nextScale,
            originalPixels: originalPixels,
            fitted: fitted,
            displayScale: displayScale
        )
        maybeUpgradeResolution(for: item, pixelPercentage: pct)
    }

    // MARK: - 图像异步加载、高倍清晰度升级与前后 1–2 张预加载

    private func loadAssetsForCurrentItem(_ item: PhotoItem) async {
        let url = item.url
        hiResUpgradeTask?.cancel()
        hiResUpgradeTask = nil
        model.markViewed(url)

        let hasPendingZoom =
            (model.pendingZoomToFocusURL?.standardizedFileURL == url.standardizedFileURL)
            || (LoupeCommandBus.pendingZoomToFocusURL?.standardizedFileURL == url.standardizedFileURL)
        if !hasPendingZoom {
            zoomScale = 1.0
            panOffset = .zero
        }
        loadedMaxPixel = 0

        // 先用已缓存缩略图过渡，消除切帧闪烁
        if let thumb = ThumbnailCache.shared.cachedThumbnail(for: url, maxPixel: 560)
            ?? ThumbnailCache.shared.cachedThumbnail(for: url, maxPixel: 200) {
            displayImage = thumb
        } else {
            displayImage = nil
        }
        if let cachedExif = LoupeExifSummaryCache.shared.cached(for: url) {
            shootingSummary = cachedExif
        } else {
            shootingSummary = .init()
        }

        if hasPendingZoom {
            consumePendingZoomIfReady(for: item)
        }

        isLoadingPreview = true

        async let previewImg = ThumbnailCache.shared.loadFullPreview(for: url, maxPixel: 2800)
        async let exifSummary = LoupeExifSummaryCache.shared.load(for: url)

        let (img, exif) = await (previewImg, exifSummary)
        guard !Task.isCancelled, currentItem?.url == url else { return }

        if let img {
            displayImage = img
            loadedMaxPixel = 2800
            consumePendingZoomIfReady(for: item)
            // 若在 2800px 预览解码完成前已触发 Z/双击放大至 ≥100%，补升一次高分辨率预览
            if zoomScale > 1.05, viewportSize.width > 1, viewportSize.height > 1 {
                let origPixels = LoupeViewportMath.originalPixelSize(for: item.analysis, loadedImage: img)
                let fitted = LoupeViewportMath.fittedSize(imageSize: origPixels, in: viewportSize)
                let pct = LoupeViewportMath.pixelPercentage(
                    scale: zoomScale,
                    originalPixels: origPixels,
                    fitted: fitted,
                    displayScale: displayScale
                )
                maybeUpgradeResolution(for: item, pixelPercentage: pct)
            }
        }
        shootingSummary = exif
        isLoadingPreview = false

        prefetchNeighbors(around: url)
    }

    private func maybeUpgradeResolution(for item: PhotoItem, pixelPercentage: Int) {
        let origMax = max(item.analysis.pixelWidth, item.analysis.pixelHeight)
        let desired = min(origMax, 5600)
        guard pixelPercentage >= 92, desired > loadedMaxPixel, loadedMaxPixel > 0 else { return }
        let url = item.url
        loadedMaxPixel = desired
        hiResUpgradeTask?.cancel()
        hiResUpgradeTask = Task { @MainActor in
            let hiRes = await ThumbnailCache.shared.loadFullPreview(for: url, maxPixel: desired)
            guard !Task.isCancelled, let hiRes, currentItem?.url == url else { return }
            displayImage = hiRes
        }
    }

    private func prefetchNeighbors(around url: URL) {
        let list = visibleList
        guard let idx = list.firstIndex(where: { $0.url == url }) else { return }
        let offsets = [1, -1, 2, -2]
        var targets: [URL] = []
        for delta in offsets {
            let nextIdx = idx + delta
            if nextIdx >= 0, nextIdx < list.count {
                targets.append(list[nextIdx].url)
            }
        }
        for neighborURL in targets {
            Task.detached(priority: .utility) {
                _ = await ThumbnailCache.shared.loadFullPreview(for: neighborURL, maxPixel: 2800)
                _ = await LoupeExifSummaryCache.shared.load(for: neighborURL)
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
