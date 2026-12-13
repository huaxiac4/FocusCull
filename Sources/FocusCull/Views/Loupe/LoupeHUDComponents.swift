import AppKit
import FocusCullCore
import SwiftUI

// MARK: - 色标与标记辅助映射

enum LoupeMarkStyle {
    static func color(for label: ColorLabel) -> Color? {
        switch label {
        case .none: return nil
        case .red: return FocusSemanticColors.labelRed
        case .yellow: return FocusSemanticColors.labelYellow
        case .green: return FocusSemanticColors.labelGreen
        case .blue: return FocusSemanticColors.labelBlue
        case .purple: return FocusSemanticColors.labelPurple
        }
    }

    static func flagIconKind(for flag: PickFlag) -> FlagSmallIcon.Kind {
        switch flag {
        case .none: return .none
        case .pick: return .pick
        case .reject: return .reject
        }
    }
}

// MARK: - 中央短暂打标确认玻璃 HUD（0.6 秒克制显现与淡出）

struct LoupeMarkFeedback: Identifiable, Equatable {
    let id = UUID()
    let symbol: String?
    let title: String
    let tint: Color

    static func diff(old: [URL: CullMark], new: [URL: CullMark], preferredURL: URL?) -> LoupeMarkFeedback? {
        let allKeys = Set(old.keys).union(new.keys)
        var changed: [(url: URL, before: CullMark, after: CullMark)] = []
        changed.reserveCapacity(4)

        for url in allKeys {
            let b = old[url] ?? .unmarked
            let a = new[url] ?? .unmarked
            if b != a {
                changed.append((url, b, a))
            }
        }
        guard !changed.isEmpty else { return nil }

        // 优先展示当前或刚刚操作的那张照片的变化；若批量变动超过 3 张则归纳提示
        if changed.count > 3 {
            let pickDelta = changed.filter { $0.after.flag == .pick && $0.before.flag != .pick }.count
            let rejectDelta = changed.filter { $0.after.flag == .reject && $0.before.flag != .reject }.count
            if pickDelta > 0 && rejectDelta > 0 {
                return LoupeMarkFeedback(
                    symbol: "checkmark.circle.fill",
                    title: "留用 \(pickDelta) · 剔除 \(rejectDelta)",
                    tint: FocusSemanticColors.pick
                )
            } else if rejectDelta > 0 {
                return LoupeMarkFeedback(
                    symbol: "xmark",
                    title: "已剔除 \(rejectDelta) 张",
                    tint: FocusSemanticColors.reject
                )
            } else if pickDelta > 0 {
                return LoupeMarkFeedback(
                    symbol: "checkmark",
                    title: "已留用 \(pickDelta) 张",
                    tint: FocusSemanticColors.pick
                )
            }
        }

        let target = changed.first(where: { $0.url == preferredURL }) ?? changed[0]
        return fromChange(before: target.before, after: target.after)
    }

    static func fromChange(before: CullMark, after: CullMark) -> LoupeMarkFeedback? {
        if before.flag != after.flag {
            switch after.flag {
            case .pick:
                return LoupeMarkFeedback(symbol: "checkmark", title: "留用", tint: FocusSemanticColors.pick)
            case .reject:
                return LoupeMarkFeedback(symbol: "xmark", title: "剔除", tint: FocusSemanticColors.reject)
            case .none:
                return LoupeMarkFeedback(symbol: "minus.circle", title: "清除标记", tint: .secondary)
            }
        }
        if before.rating != after.rating {
            if after.rating > 0 {
                let stars = String(repeating: "★", count: after.rating)
                return LoupeMarkFeedback(symbol: nil, title: stars, tint: FocusSemanticColors.starGold)
            } else {
                return LoupeMarkFeedback(symbol: "star.slash", title: "清除星级", tint: .secondary)
            }
        }
        if before.color != after.color {
            if let col = LoupeMarkStyle.color(for: after.color) {
                return LoupeMarkFeedback(symbol: "circle.fill", title: "\(after.color.title)色标", tint: col)
            } else {
                return LoupeMarkFeedback(symbol: "circle.slash", title: "清除色标", tint: .secondary)
            }
        }
        return nil
    }
}

struct LoupeMarkConfirmationHUD: View {
    let feedback: LoupeMarkFeedback

    var body: some View {
        HStack(spacing: 8) {
            if let symbol = feedback.symbol {
                Image(systemName: symbol)
                    .font(.system(size: 16, weight: .bold))
                    .foregroundStyle(feedback.tint)
            }
            Text(feedback.title)
                .font(.system(size: 16, weight: .semibold, design: .rounded))
                .foregroundStyle(feedback.symbol == nil ? feedback.tint : .primary)
                .tracking(feedback.symbol == nil ? 2.0 : 0.2)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 11)
        .loupeGlassCapsule(tint: feedback.tint == .secondary ? nil : feedback.tint)
        .allowsHitTesting(false)
        .accessibilityLabel(feedback.title)
    }
}

// MARK: - 底部玻璃胶片条（LazyHStack + ThumbnailCache + 连拍组/筛选范围切换 + 可折叠）

enum LoupeFilmstripScope: String, CaseIterable {
    case filtered
    case currentBurst
}

struct LoupeFilmstripView: View {
    let items: [PhotoItem]
    let currentURL: URL
    let marks: [URL: CullMark]
    let bestURLs: Set<URL>
    let currentBurstCount: Int
    let accentColor: Color
    @Binding var scope: LoupeFilmstripScope
    @Binding var isExpanded: Bool
    let onSelect: (URL) -> Void

    var body: some View {
        if !isExpanded {
            Button {
                withAnimation(.spring(response: 0.28, dampingFraction: 0.86)) {
                    isExpanded = true
                }
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: "chevron.up")
                        .font(.system(size: 9.5, weight: .bold))
                    Image(systemName: "film")
                        .font(.system(size: 10.5, weight: .medium))
                    Text("胶片条 · \(items.count)")
                        .font(.system(size: 11, weight: .medium).monospacedDigit())
                }
                .foregroundStyle(.secondary)
                .padding(.horizontal, 12)
                .padding(.vertical, 5)
                .loupeGlassCapsule(interactive: true)
            }
            .buttonStyle(.plain)
            .help("展开底部胶片条")
        } else {
            HStack(spacing: 8) {
                // 左侧紧凑控制列：折叠按钮 + 连拍组/全部范围切换
                VStack(spacing: 4) {
                    Button {
                        withAnimation(.spring(response: 0.28, dampingFraction: 0.86)) {
                            isExpanded = false
                        }
                    } label: {
                        Image(systemName: "chevron.down")
                            .font(.system(size: 10, weight: .bold))
                            .foregroundStyle(.secondary)
                            .frame(width: 24, height: 20)
                            .background(Color.primary.opacity(0.08), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .help("折叠胶片条")

                    if currentBurstCount > 1 {
                        Button {
                            withAnimation(.easeInOut(duration: 0.18)) {
                                scope = (scope == .currentBurst) ? .filtered : .currentBurst
                            }
                        } label: {
                            Image(systemName: scope == .currentBurst ? "square.stack.fill" : "photo.stack")
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(scope == .currentBurst ? accentColor : .secondary)
                                .frame(width: 24, height: 20)
                                .background(
                                    (scope == .currentBurst ? accentColor.opacity(0.18) : Color.primary.opacity(0.08)),
                                    in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                                )
                        }
                        .buttonStyle(.plain)
                        .help(scope == .currentBurst ? "当前仅显示本组连拍（\(currentBurstCount) 张），点击切换为当前筛选结果" : "当前显示筛选结果，点击仅查看本组连拍（\(currentBurstCount) 张）")
                    }
                }
                .padding(.leading, 8)

                HairlineDivider(axis: .vertical)
                    .frame(height: 40)

                // 横向懒加载缩略图带
                ScrollViewReader { proxy in
                    ScrollView(.horizontal, showsIndicators: false) {
                        LazyHStack(spacing: 6) {
                            ForEach(items) { item in
                                let mark = marks[item.url] ?? .unmarked
                                LoupeFilmstripCell(
                                    item: item,
                                    mark: mark,
                                    isCurrent: item.url == currentURL,
                                    isBestInBurst: bestURLs.contains(item.url),
                                    accentColor: accentColor
                                ) {
                                    onSelect(item.url)
                                }
                                .id(item.url)
                            }
                        }
                        .padding(.horizontal, 4)
                        .padding(.vertical, 6)
                    }
                    .frame(height: 60)
                    .onAppear {
                        proxy.scrollTo(currentURL, anchor: .center)
                    }
                    .onChange(of: currentURL) { _, nextURL in
                        withAnimation(.easeInOut(duration: 0.2)) {
                            proxy.scrollTo(nextURL, anchor: .center)
                        }
                    }
                    .onChange(of: scope) { _, _ in
                        DispatchQueue.main.async {
                            proxy.scrollTo(currentURL, anchor: .center)
                        }
                    }
                }
                .padding(.trailing, 8)
            }
            .loupeGlassPanel(cornerRadius: 14)
        }
    }
}

private struct LoupeFilmstripCell: View {
    let item: PhotoItem
    let mark: CullMark
    let isCurrent: Bool
    let isBestInBurst: Bool
    let accentColor: Color
    let onTap: () -> Void

    @State private var thumbnail: NSImage?
    @State private var isHovered: Bool = false

    private var cellWidth: CGFloat { isCurrent ? 70 : 60 }
    private var cellHeight: CGFloat { 46 }

    var body: some View {
        Button(action: onTap) {
            ZStack {
                if let thumbnail {
                    Image(nsImage: thumbnail)
                        .resizable()
                        .aspectRatio(contentMode: .fill)
                        .frame(width: cellWidth, height: cellHeight)
                        .clipped()
                } else {
                    Rectangle()
                        .fill(Color.primary.opacity(0.08))
                        .frame(width: cellWidth, height: cellHeight)
                        .overlay {
                            Image(systemName: "photo")
                                .font(.system(size: 11))
                                .foregroundStyle(.tertiary)
                        }
                }

                // 剔除帧轻微压暗，快速区分留废
                if mark.flag == .reject {
                    Color.black.opacity(0.38)
                }

                // 四角极简微状态标
                VStack(spacing: 0) {
                    HStack(spacing: 3) {
                        if mark.flag != .none {
                            FlagSmallIcon(kind: LoupeMarkStyle.flagIconKind(for: mark.flag), size: 7.5)
                        }
                        if let labelColor = LoupeMarkStyle.color(for: mark.color) {
                            ColorLabelSmallDot(color: labelColor, diameter: 6)
                        }
                        Spacer(minLength: 0)
                        if isBestInBurst {
                            Image(systemName: "crown.fill")
                                .font(.system(size: 7.5, weight: .bold))
                                .foregroundStyle(FocusSemanticColors.starGold)
                                .padding(2.5)
                                .background(Color.black.opacity(0.65), in: Circle())
                        }
                    }

                    Spacer(minLength: 0)

                    HStack(spacing: 2) {
                        if mark.rating > 0 {
                            CompactStarsIndicator(rating: mark.rating, size: 6.5)
                        }
                        Spacer(minLength: 0)
                        FocusStateSmallDot(isFailed: item.isFailed, isSharp: item.isSharp, diameter: 5.5)
                    }
                }
                .padding(3)
            }
            .frame(width: cellWidth, height: cellHeight)
            .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .strokeBorder(
                        isCurrent
                            ? accentColor
                            : (isHovered ? Color.white.opacity(0.45) : Color.white.opacity(0.12)),
                        lineWidth: isCurrent ? 2.0 : 0.75
                    )
            }
            .opacity(mark.flag == .reject && !isCurrent ? 0.62 : (isCurrent ? 1.0 : (isHovered ? 0.96 : 0.80)))
            .animation(.easeOut(duration: 0.14), value: isCurrent)
            .animation(.easeOut(duration: 0.12), value: isHovered)
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .help("\(item.fileName) · 清晰度 \(item.isFailed ? "失败" : String(format: "%.1f", item.score))")
        .task(id: item.url) {
            if let hit = ThumbnailCache.shared.cachedThumbnail(for: item.url, maxPixel: 560)
                ?? ThumbnailCache.shared.cachedThumbnail(for: item.url, maxPixel: 200) {
                thumbnail = hit
                return
            }
            let loaded = await ThumbnailCache.shared.loadThumbnail(for: item.url, maxPixel: 200)
            if !Task.isCancelled {
                thumbnail = loaded
            }
        }
    }
}
