import AppKit
import FocusCullCore
import SwiftUI

// MARK: - 摄影师选片主网格视图（无合焦/失焦强制分组 · 连拍组折叠与横向展开 · 克制微图标 · 多选与键盘焦点环）

public struct PhotoGridView: View {
    @EnvironmentObject private var model: AppModel
    @Binding var gridColumnCount: Int

    public init(gridColumnCount: Binding<Int> = .constant(4)) {
        self._gridColumnCount = gridColumnCount
    }

    private var cardWidth: CGFloat {
        CGFloat(min(max(model.settings.thumbnailWidth, 140), 360))
    }

    private var gridColumns: [GridItem] {
        [GridItem(.adaptive(minimum: cardWidth, maximum: cardWidth + 56), spacing: 14, alignment: .top)]
    }

    /// 将当前可见照片拆分为「普通网格段」与「已展开连拍横向条」，实现原地横向展开整组连拍
    private enum GridSection: Identifiable {
        case cards(id: String, entries: [GridCardEntry])
        case expandedBurst(burst: BurstGroup, items: [PhotoItem])

        var id: String {
            switch self {
            case .cards(let id, _): return id
            case .expandedBurst(let burst, _): return "expanded-\(burst.id)"
            }
        }
    }

    private struct GridCardEntry: Identifiable {
        let id: String
        let item: PhotoItem
        let collapsedBurst: BurstGroup?
    }

    private func buildSections() -> [GridSection] {
        let allVisible = model.filteredPhotosUncollapsed
        guard !allVisible.isEmpty else { return [] }

        if !model.burstsCollapsed {
            let entries = allVisible.map { GridCardEntry(id: $0.url.path, item: $0, collapsedBurst: nil) }
            return [.cards(id: "flat-grid", entries: entries)]
        }

        var sections: [GridSection] = []
        var buffer: [GridCardEntry] = []
        var visitedBursts = Set<String>()
        var chunkIndex = 0

        func flushBuffer() {
            guard !buffer.isEmpty else { return }
            sections.append(.cards(id: "chunk-\(chunkIndex)", entries: buffer))
            buffer.removeAll(keepingCapacity: true)
            chunkIndex += 1
        }

        let itemByURL = Dictionary(uniqueKeysWithValues: allVisible.map { ($0.url, $0) })

        for item in allVisible {
            if let burst = model.burstGroup(for: item.url), burst.isMultiFrame {
                guard visitedBursts.insert(burst.id).inserted else { continue }

                let burstItems = burst.urls.compactMap { itemByURL[$0] }
                guard !burstItems.isEmpty else { continue }

                if model.isBurstExpanded(burst.id) {
                    flushBuffer()
                    sections.append(.expandedBurst(burst: burst, items: burstItems))
                } else if let coverItem = model.collapsedRepresentative(for: burst, in: burstItems) {
                    buffer.append(GridCardEntry(id: "stack-\(burst.id)", item: coverItem, collapsedBurst: burst))
                }
            } else {
                buffer.append(GridCardEntry(id: item.url.path, item: item, collapsedBurst: nil))
            }
        }

        flushBuffer()
        return sections
    }

    public var body: some View {
        GeometryReader { geo in
            Group {
                if case .scanning(let done, let total) = model.phase {
                    scanningStateView(done: done, total: total)
                } else if model.photos.isEmpty {
                    emptyStateView
                } else if model.filteredPhotosUncollapsed.isEmpty {
                    filteredEmptyStateView
                } else {
                    let sections = buildSections()
                    ScrollViewReader { scrollProxy in
                        ScrollView {
                            LazyVStack(alignment: .leading, spacing: 18) {
                                ForEach(sections) { section in
                                    switch section {
                                    case .cards(_, let entries):
                                        LazyVGrid(columns: gridColumns, spacing: 16) {
                                            ForEach(entries) { entry in
                                                PhotoGridCardView(
                                                    item: entry.item,
                                                    collapsedBurst: entry.collapsedBurst,
                                                    isCurrent: model.currentURL == entry.item.url,
                                                    isSelected: model.selectedURLs.contains(entry.item.url),
                                                    mark: model.mark(for: entry.item.url),
                                                    isBestInBurst: model.isBestInBurst(entry.item.url),
                                                    accentColor: model.settings.theme.accentColor,
                                                    onToggleBurst: { burstID in
                                                        withAnimation(.easeInOut(duration: 0.2)) {
                                                            model.toggleBurstExpanded(burstID)
                                                        }
                                                    }
                                                )
                                                .id(entry.item.url)
                                            }
                                        }

                                    case .expandedBurst(let burst, let burstItems):
                                        ExpandedBurstStripView(
                                            burst: burst,
                                            items: burstItems,
                                            cardWidth: max(150, min(cardWidth, 230)),
                                            onCollapse: {
                                                withAnimation(.easeInOut(duration: 0.2)) {
                                                    model.toggleBurstExpanded(burst.id)
                                                }
                                            }
                                        )
                                    }
                                }
                            }
                            .padding(.horizontal, 18)
                            .padding(.top, 14)
                            .padding(.bottom, 76)
                        }
                        .onChange(of: model.currentURL) { _, nextURL in
                            guard let nextURL else { return }
                            withAnimation(.easeOut(duration: 0.16)) {
                                scrollProxy.scrollTo(nextURL, anchor: nil)
                            }
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .onChange(of: geo.size.width) { _, newWidth in
                updateColumnCount(for: newWidth)
            }
            .onChange(of: model.settings.thumbnailWidth) { _, _ in
                updateColumnCount(for: geo.size.width)
            }
            .onAppear {
                updateColumnCount(for: geo.size.width)
            }
        }
    }

    private func updateColumnCount(for availableWidth: CGFloat) {
        let usable = max(1, availableWidth - 36)
        let cols = max(1, Int(floor((usable + 14) / (cardWidth + 14))))
        if gridColumnCount != cols {
            gridColumnCount = cols
        }
    }

    // MARK: - 简洁空状态（无星云/星辉装饰，专业暗房拖放区）

    private var emptyStateView: some View {
        let accent = model.settings.theme.accentColor
        return VStack(spacing: 18) {
            Spacer()

            VStack(spacing: 16) {
                Image(systemName: "photo.stack")
                    .font(.system(size: 36, weight: .light))
                    .foregroundStyle(.secondary)

                VStack(spacing: 6) {
                    Text("拖入照片或文件夹开始选片")
                        .font(.system(size: 18, weight: .semibold))
                    Text("支持 RAW（ARW / CR3 / NEF / DNG / RAF）、HEIC / HIF、JPEG 与 PNG，自动按连拍分组并推荐最佳合焦帧。")
                        .font(.system(size: 12.5))
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 440)
                }

                HStack(spacing: 10) {
                    Button {
                        model.openFolderPanel()
                    } label: {
                        Label("打开文件夹…", systemImage: "folder.badge.plus")
                            .font(.system(size: 13, weight: .semibold))
                    }
                    .adaptiveGlassButtonStyle(prominent: true)
                    .controlSize(.large)

                    Button {
                        model.openAppendFilesPanel()
                    } label: {
                        Label("选择照片…", systemImage: "photo.on.rectangle")
                            .font(.system(size: 13, weight: .medium))
                    }
                    .adaptiveGlassButtonStyle(prominent: false)
                    .controlSize(.large)
                }
            }
            .padding(.horizontal, 36)
            .padding(.vertical, 32)
            .background(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .strokeBorder(
                        Color.primary.opacity(0.14),
                        style: StrokeStyle(lineWidth: 1, dash: [6, 5])
                    )
            )
            .tint(accent)

            Spacer()
        }
        .padding(24)
    }

    // MARK: - 扫描进度态

    private func scanningStateView(done: Int, total: Int) -> some View {
        let progress = total > 0 ? min(max(Double(done) / Double(total), 0), 1) : 0.0
        let accent = model.settings.theme.accentColor
        let usingMetal = model.settings.useMetal && MetalFocusEngine.shared.isAvailable

        return VStack {
            Spacer()

            VStack(alignment: .leading, spacing: 14) {
                HStack(spacing: 10) {
                    FocusCullLogoView(theme: model.settings.theme, size: 32)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(total > 0 ? "正在分析清晰度与连拍组…" : "正在扫描照片文件…")
                            .font(.system(size: 14.5, weight: .semibold))
                        Text(model.folderURL?.lastPathComponent ?? "自定义批次")
                            .font(.system(size: 11.5))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Spacer()
                    if total > 0 {
                        Text("\(done) / \(total)")
                            .font(.system(size: 13, weight: .semibold).monospacedDigit())
                            .foregroundStyle(accent)
                    }
                }

                if total > 0 {
                    ProgressView(value: progress)
                        .tint(accent)
                } else {
                    ProgressView()
                        .progressViewStyle(.linear)
                        .tint(accent)
                }

                HStack {
                    Text(usingMetal ? "Metal GPU (\(MetalFocusEngine.shared.deviceName))" : "CPU 并发分析")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("取消", role: .cancel) {
                        model.cancelScan()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
            }
            .padding(20)
            .frame(maxWidth: 460)
            .glassPanel(cornerRadius: 16)

            Spacer()
        }
        .padding(24)
    }

    // MARK: - 筛选无匹配态

    private var filteredEmptyStateView: some View {
        VStack(spacing: 12) {
            Spacer()
            Image(systemName: "line.3.horizontal.decrease.circle")
                .font(.system(size: 32, weight: .light))
                .foregroundStyle(.secondary)
            Text("当前筛选条件下没有匹配的照片")
                .font(.system(size: 14.5, weight: .semibold))
            Text("批次中共有 \(model.photos.count) 张照片，请调整左侧筛选条件。")
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
            Button("重置筛选条件") {
                model.resetFilters()
            }
            .adaptiveGlassButtonStyle(prominent: true)
            .controlSize(.regular)
            Spacer()
        }
        .padding(24)
    }
}

// MARK: - 原地横向展开的连拍组条（便于并排审视同一组连拍的所有帧）

private struct ExpandedBurstStripView: View {
    @EnvironmentObject private var model: AppModel

    let burst: BurstGroup
    let items: [PhotoItem]
    let cardWidth: CGFloat
    let onCollapse: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                HStack(spacing: 5) {
                    Image(systemName: "square.stack.3d.down.right.fill")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(model.settings.theme.accentColor)
                    Text("连拍组 · \(items.count) 帧")
                        .font(.system(size: 12.5, weight: .semibold))
                }

                if let bestURL = burst.bestURL, let idx = burst.index(of: bestURL) {
                    HStack(spacing: 3) {
                        Image(systemName: "crown.fill")
                            .font(.system(size: 9.5))
                            .foregroundStyle(FocusSemanticColors.starGold)
                        Text("推荐第 \(idx + 1) 帧")
                            .font(.system(size: 11, weight: .medium).monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }

                Spacer()

                Button {
                    let compareCandidates = Array(burst.urls.prefix(4))
                    model.enterCompare(urls: compareCandidates)
                } label: {
                    Label("并排比较", systemImage: "rectangle.split.2x1")
                        .font(.system(size: 11, weight: .medium))
                }
                .buttonStyle(.bordered)
                .controlSize(.small)

                Button {
                    _ = model.keepBestAndRejectOthers(in: burst.urls)
                } label: {
                    Label("留最佳去其余", systemImage: "crown")
                        .font(.system(size: 11, weight: .medium))
                }
                .buttonStyle(.bordered)
                .controlSize(.small)

                Button(action: onCollapse) {
                    Label("收起", systemImage: "chevron.up")
                        .font(.system(size: 11, weight: .medium))
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }

            ScrollView(.horizontal, showsIndicators: true) {
                LazyHStack(spacing: 12) {
                    ForEach(Array(items.enumerated()), id: \.element.url) { idx, item in
                        VStack(alignment: .leading, spacing: 3) {
                            PhotoGridCardView(
                                item: item,
                                collapsedBurst: nil,
                                isCurrent: model.currentURL == item.url,
                                isSelected: model.selectedURLs.contains(item.url),
                                mark: model.mark(for: item.url),
                                isBestInBurst: burst.bestURL == item.url,
                                accentColor: model.settings.theme.accentColor,
                                frameBadgeText: "\(idx + 1)/\(items.count)",
                                onToggleBurst: nil
                            )
                            .frame(width: cardWidth)
                            .id(item.url)
                        }
                    }
                }
                .padding(.bottom, 6)
            }
        }
        .padding(12)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(Color.white.opacity(0.04))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(model.settings.theme.accentColor.opacity(0.32), lineWidth: 1)
        )
    }
}

// MARK: - 极简照片卡片（无玻璃外框 · 照片是主角 · 仅微图标表达状态 · 清晰焦点环）

private struct PhotoGridCardView: View {
    @EnvironmentObject private var model: AppModel

    let item: PhotoItem
    let collapsedBurst: BurstGroup?
    let isCurrent: Bool
    let isSelected: Bool
    let mark: CullMark
    let isBestInBurst: Bool
    let accentColor: Color
    var frameBadgeText: String? = nil
    let onToggleBurst: ((String) -> Void)?

    @State private var thumbnail: NSImage?
    @State private var isHovered: Bool = false

    private var isRejected: Bool {
        mark.flag == .reject
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 8, style: .continuous)

        VStack(alignment: .leading, spacing: 5) {
            ZStack {
                // 连拍折叠态的底层堆叠卡片暗示
                if collapsedBurst != nil {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(Color.white.opacity(0.10))
                        .offset(x: 4, y: -4)
                }

                // 4:3 中性暗灰底板 + 照片本体
                Color.clear
                    .aspectRatio(4.0 / 3.0, contentMode: .fit)
                    .overlay {
                        ZStack {
                            shape.fill(Color.black.opacity(0.28))

                            if let thumbnail {
                                Image(nsImage: thumbnail)
                                    .resizable()
                                    .scaledToFill()
                                    .opacity(isRejected ? 0.44 : 1.0)
                            } else if item.isFailed {
                                Image(systemName: "exclamationmark.triangle")
                                    .font(.system(size: 18))
                                    .foregroundStyle(FocusSemanticColors.failed)
                            } else {
                                ProgressView()
                                    .controlSize(.small)
                            }
                        }
                    }
                    .clipShape(shape)
                    // 左上角：留用旗 / 剔除叉小图标
                    .overlay(alignment: .topLeading) {
                        HStack(spacing: 4) {
                            FlagSmallIcon(kind: mark.flag.smallIconKind, size: 9.5)
                            if let frameBadgeText {
                                Text(frameBadgeText)
                                    .font(.system(size: 9.5, weight: .semibold).monospacedDigit())
                                    .foregroundStyle(.white)
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 1.5)
                                    .background(Color.black.opacity(0.60), in: Capsule())
                            }
                        }
                        .padding(6)
                    }
                    // 右上角：连拍层叠角标 "×8"（可点击展开）或组内最佳帧小皇冠
                    .overlay(alignment: .topTrailing) {
                        HStack(spacing: 4) {
                            if isBestInBurst {
                                BestInBurstMicroIcon()
                            }
                            if let burst = collapsedBurst {
                                Button {
                                    onToggleBurst?(burst.id)
                                } label: {
                                    BurstStackBadge(count: burst.count, isExpanded: false)
                                }
                                .buttonStyle(.plain)
                                .help("点击展开此连拍组（共 \(burst.count) 帧）")
                            }
                        }
                        .padding(6)
                    }
                    // 左下角：紧凑星级 + 色标小圆点
                    .overlay(alignment: .bottomLeading) {
                        if mark.rating > 0 || mark.color != .none {
                            HStack(spacing: 4) {
                                CompactStarsIndicator(rating: mark.rating, size: 8.5)
                                ColorLabelSmallDot(color: mark.color.displayColor, diameter: 7.5)
                            }
                            .padding(.horizontal, 5)
                            .padding(.vertical, 2.5)
                            .background(Color.black.opacity(0.50), in: Capsule())
                            .padding(6)
                        }
                    }
                    // 右下角：合焦状态小圆点（仅 6.5pt，不放大徽章）
                    .overlay(alignment: .bottomTrailing) {
                        FocusStateSmallDot(isFailed: item.isFailed, isSharp: item.isSharp, diameter: 7)
                            .padding(7)
                            .help(item.isFailed ? "无法分析" : String(format: "清晰度 %.0f · %@", item.score, item.isSharp ? "清晰" : "存疑"))
                    }
                    // 清晰焦点环 / 选中框
                    .overlay(
                        shape.strokeBorder(
                            isCurrent
                                ? accentColor
                                : (isSelected ? accentColor.opacity(0.75) : (isHovered ? Color.white.opacity(0.28) : Color.clear)),
                            lineWidth: isCurrent ? 2.5 : (isSelected ? 1.8 : 1.0)
                        )
                    )
            }

            // 底部单行精简文件名
            HStack(spacing: 5) {
                Text(item.fileName)
                    .font(.system(size: 11, weight: isCurrent ? .semibold : .regular))
                    .foregroundStyle(isCurrent ? .primary : (isRejected ? .tertiary : .secondary))
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 2)
                if model.settings.showSharpnessScore && !item.isFailed {
                    Text("\(Int(round(item.score)))")
                        .font(.system(size: 10, weight: .medium).monospacedDigit())
                        .foregroundStyle(.tertiary)
                }
            }
            .padding(.horizontal, 2)
        }
        .contentShape(Rectangle())
        .onHover { isHovered = $0 }
        .gesture(
            TapGesture(count: 2)
                .exclusively(before: TapGesture(count: 1))
                .onEnded { result in
                    switch result {
                    case .first:
                        model.openLoupe(for: item.url)
                    case .second:
                        handleSingleClick()
                    }
                }
        )
        .contextMenu {
            Button {
                model.openLoupe(for: item.url)
            } label: {
                Label("检片查看 (Space)", systemImage: "photo")
            }

            Button {
                if model.selectedURLs.count >= 2 && model.selectedURLs.contains(item.url) {
                    model.enterCompare()
                } else {
                    model.currentURL = item.url
                    model.enterCompare()
                }
            } label: {
                Label("并排比较 (C)", systemImage: "rectangle.split.2x1")
            }

            if let burst = collapsedBurst {
                Button {
                    onToggleBurst?(burst.id)
                } label: {
                    Label("展开连拍组（\(burst.count) 帧）", systemImage: "square.stack.3d.down.right")
                }
            }

            Divider()

            Button {
                model.setFlag(.pick, for: targetURLsForContextMenu)
            } label: {
                Label("标记为留用 (P)", systemImage: "flag.fill")
            }

            Button {
                model.setFlag(.reject, for: targetURLsForContextMenu)
            } label: {
                Label("标记为剔除 (X)", systemImage: "xmark")
            }

            Button {
                model.setFlag(.none, for: targetURLsForContextMenu)
            } label: {
                Label("清除旗标 (U)", systemImage: "flag.slash")
            }

            Menu("星级") {
                ForEach(0...5, id: \.self) { star in
                    Button(star == 0 ? "清除星级 (0)" : String(repeating: "★", count: star)) {
                        model.setRating(star, for: targetURLsForContextMenu)
                    }
                }
            }

            Menu("色标") {
                ForEach(ColorLabel.allCases) { color in
                    Button(color.title) {
                        model.setColor(color, for: targetURLsForContextMenu)
                    }
                }
            }

            Divider()

            Button {
                model.revealInFinder(item.url)
            } label: {
                Label("在 Finder 中显示", systemImage: "folder")
            }
        }
        .task(id: item.url) {
            if let cached = ThumbnailCache.shared.cachedThumbnail(for: item.url, maxPixel: 560) {
                thumbnail = cached
                return
            }
            let loaded = await ThumbnailCache.shared.loadThumbnail(for: item.url, maxPixel: 560)
            if !Task.isCancelled {
                thumbnail = loaded
            }
        }
    }

    private var targetURLsForContextMenu: [URL] {
        if model.selectedURLs.contains(item.url) && model.selectedURLs.count > 1 {
            return Array(model.selectedURLs)
        }
        return [item.url]
    }

    private func handleSingleClick() {
        let flags = NSEvent.modifierFlags
        if flags.contains(.command) {
            model.toggleSelection(for: item.url)
            model.currentURL = item.url
        } else if flags.contains(.shift) {
            model.selectRange(to: item.url)
        } else {
            model.selectOnly(item.url)
        }
    }
}
