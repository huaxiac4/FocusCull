import AppKit
import FocusCullCore
import SwiftUI

// MARK: - 右侧检查器（合焦详情 + 合焦框局部裁切 + RGB/亮度直方图 + EXIF 关键参数）

public struct PhotoInspectorView: View {
    @EnvironmentObject private var model: AppModel

    @State private var histogram: PhotoHistogramData?
    @State private var exifSections: [ExifSection] = []
    @State private var isLoadingExif: Bool = false

    public init() {}

    /// 检查器当前展示的照片：优先 currentURL，其次选中的第一张
    private var inspectedItem: PhotoItem? {
        if let current = model.currentURL,
           let found = model.photos.first(where: { $0.url == current }) {
            return found
        }
        if let firstSelected = model.selectedURLs.first,
           let found = model.photos.first(where: { $0.url == firstSelected }) {
            return found
        }
        return model.filteredPhotos.first
    }

    public var body: some View {
        Group {
            if let item = inspectedItem {
                ScrollView(.vertical, showsIndicators: false) {
                    VStack(alignment: .leading, spacing: 14) {
                        headerSummary(for: item)
                        quickMarkControls(for: item)
                        HairlineDivider()
                        focusDetailsSection(for: item)
                        HairlineDivider()
                        histogramSection(for: item)
                        HairlineDivider()
                        exifSection(for: item)
                    }
                    .padding(14)
                }
                .task(id: item.url) {
                    await loadInspectorAssets(for: item.url)
                }
            } else {
                VStack(spacing: 8) {
                    Image(systemName: "sidebar.right")
                        .font(.system(size: 26, weight: .light))
                        .foregroundStyle(.tertiary)
                    Text("未选中照片")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(.secondary)
                    Text("选择任意照片后可查看合焦细节、直方图与 EXIF 拍摄参数")
                        .font(.system(size: 11))
                        .foregroundStyle(.tertiary)
                        .multilineTextAlignment(.center)
                }
                .padding(24)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - 文件名与快捷操作

    private func headerSummary(for item: PhotoItem) -> some View {
        HStack(alignment: .top, spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Text(item.fileName)
                    .font(.system(size: 13, weight: .semibold))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(item.url.path)

                let sizeText = ByteCountFormatter.string(fromByteCount: item.analysis.fileSize, countStyle: .file)
                let dims = (item.analysis.pixelWidth > 0 && item.analysis.pixelHeight > 0)
                    ? "\(item.analysis.pixelWidth)×\(item.analysis.pixelHeight) · "
                    : ""
                Text("\(item.analysis.formatKind.displayName) · \(dims)\(sizeText)")
                    .font(.system(size: 10.5).monospacedDigit())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 4)

            Button {
                model.revealInFinder(item.url)
            } label: {
                Image(systemName: "folder")
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .help("在 Finder 中显示")
        }
    }

    // MARK: - 快捷打标行（旗标 / 星级 / 色标）

    private func quickMarkControls(for item: PhotoItem) -> some View {
        let mark = model.marks[item.url] ?? .unmarked

        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                flagButton(
                    title: "留用",
                    icon: "flag.fill",
                    shortcut: "P",
                    active: mark.flag == .pick,
                    tint: FocusSemanticColors.pick
                ) {
                    model.setFlag(mark.flag == .pick ? .none : .pick, for: [item.url], autoAdvance: false)
                }

                flagButton(
                    title: "剔除",
                    icon: "xmark",
                    shortcut: "X",
                    active: mark.flag == .reject,
                    tint: FocusSemanticColors.reject
                ) {
                    model.setFlag(mark.flag == .reject ? .none : .reject, for: [item.url], autoAdvance: false)
                }

                Spacer()

                if !mark.isEmpty {
                    Button("清除") {
                        model.clearMark(for: [item.url], autoAdvance: false)
                    }
                    .buttonStyle(.plain)
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                    .help("清除当前照片的所有标记")
                }
            }

            HStack {
                StarRatingSelector(
                    rating: Binding(
                        get: { model.marks[item.url]?.rating ?? 0 },
                        set: { model.setRating($0, for: [item.url], autoAdvance: false) }
                    ),
                    starSize: 12.5,
                    allowZeroReset: true
                )

                Spacer()

                HStack(spacing: 6) {
                    ForEach([ColorLabel.red, .yellow, .green, .blue, .purple], id: \.self) { label in
                        let isSelected = mark.color == label
                        Button {
                            model.setColor(isSelected ? .none : label, for: [item.url], autoAdvance: false)
                        } label: {
                            Circle()
                                .fill(label.displayColor ?? .clear)
                                .frame(width: 11, height: 11)
                                .overlay(
                                    Circle()
                                        .strokeBorder(Color.white.opacity(isSelected ? 0.95 : 0.2), lineWidth: isSelected ? 1.8 : 0.7)
                                )
                                .scaleEffect(isSelected ? 1.15 : 1.0)
                        }
                        .buttonStyle(.plain)
                        .help(isSelected ? "取消\(label.title)" : "设为\(label.title)")
                    }
                }
            }
        }
        .padding(10)
        .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    private func flagButton(
        title: String,
        icon: String,
        shortcut: String,
        active: Bool,
        tint: Color,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: icon)
                    .font(.system(size: 10, weight: .bold))
                Text(title)
                    .font(.system(size: 11, weight: .semibold))
            }
            .foregroundStyle(active ? .white : .secondary)
            .padding(.horizontal, 9)
            .padding(.vertical, 4.5)
            .background(
                Capsule().fill(active ? tint : Color.primary.opacity(0.07))
            )
        }
        .buttonStyle(.plain)
        .help("\(title) (\(shortcut))")
    }

    // MARK: - 1. 合焦详情（合焦框局部裁切 + 分数 + 合焦概率 + 主体 + 连拍最佳帧）

    private func focusDetailsSection(for item: PhotoItem) -> some View {
        let statusColor: Color = item.isFailed
            ? FocusSemanticColors.failed
            : (item.isSharp ? FocusSemanticColors.sharp : FocusSemanticColors.soft)
        let burst = model.burstGroup(for: item.url)
        let isBestInBurst = burst?.bestURL == item.url

        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("合焦详情")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                HStack(spacing: 4) {
                    FocusStateSmallDot(isFailed: item.isFailed, isSharp: item.isSharp, diameter: 6)
                    Text(item.isFailed ? "无法分析" : (item.isSharp ? "AI 清晰" : "AI 存疑"))
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(statusColor)
                }
            }

            // 合焦框局部裁切预览
            FocusRegionCropPreview(
                url: item.url,
                focusRect: item.analysis.focusRect,
                isSharp: item.isSharp,
                isFailed: item.isFailed
            ) {
                if model.viewMode == .loupe && model.currentURL == item.url {
                    NotificationCenter.default.post(name: .focusCullZoomToFocusPoint, object: nil)
                } else {
                    model.openLoupeAndZoomToFocus(for: item.url)
                }
            }

            VStack(spacing: 7) {
                // 清晰度评分条
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text("清晰度分数")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                        Spacer()
                        Text(item.isFailed ? "--" : String(format: "%.1f / 100", item.score))
                            .font(.system(size: 11.5, weight: .bold).monospacedDigit())
                            .foregroundStyle(statusColor)
                    }

                    GeometryReader { geo in
                        ZStack(alignment: .leading) {
                            Capsule().fill(Color.primary.opacity(0.08))
                            Capsule()
                                .fill(statusColor)
                                .frame(width: max(3, geo.size.width * min(max(item.score / 100.0, 0), 1)))
                        }
                    }
                    .frame(height: 4.5)
                }

                // 合焦概率（来自 FocusClassifier，若有）
                if let prob = item.sharpProbability ?? item.analysis.focusProbability {
                    inspectorKeyValue(
                        label: "合焦概率",
                        value: String(format: "%.0f%%", min(max(prob, 0), 1) * 100),
                        valueColor: prob >= 0.5 ? FocusSemanticColors.sharp : FocusSemanticColors.soft
                    )
                }

                // 主体识别
                if let subject = item.analysis.subject, subject.subject != .unknown {
                    inspectorKeyValue(
                        label: "识别主体",
                        value: "\(subject.subject.title) (\(Int((subject.confidence * 100).rounded()))%)"
                    )
                } else {
                    inspectorKeyValue(label: "识别主体", value: "未识别（全局评估）", valueColor: .secondary)
                }

                // 连拍组与组内最佳帧
                if let burst {
                    let frameIndex = (burst.index(of: item.url) ?? 0) + 1
                    HStack(alignment: .center) {
                        Text("连拍组状态")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                        Spacer()
                        if isBestInBurst {
                            HStack(spacing: 3) {
                                Image(systemName: "crown.fill")
                                    .font(.system(size: 9.5))
                                    .foregroundStyle(FocusSemanticColors.starGold)
                                Text("第 \(frameIndex)/\(burst.count) 帧 · 组内最佳")
                                    .font(.system(size: 11, weight: .semibold).monospacedDigit())
                                    .foregroundStyle(FocusSemanticColors.starGold)
                            }
                        } else {
                            Text("第 \(frameIndex)/\(burst.count) 帧")
                                .font(.system(size: 11, weight: .medium).monospacedDigit())
                        }
                    }

                    if !isBestInBurst, let bestURL = burst.bestURL {
                        HStack(spacing: 6) {
                            Button {
                                model.currentURL = bestURL
                                model.selectedURLs = [bestURL]
                            } label: {
                                Label("跳到最佳帧", systemImage: "crown")
                                    .font(.system(size: 10.5, weight: .medium))
                                    .frame(maxWidth: .infinity)
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)

                            Button {
                                model.enterCompare(urls: [bestURL, item.url])
                                model.currentURL = item.url
                            } label: {
                                Label("与最佳帧对比", systemImage: "rectangle.split.2x1")
                                    .font(.system(size: 10.5, weight: .medium))
                                    .frame(maxWidth: .infinity)
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        }
                    }
                } else {
                    inspectorKeyValue(label: "连拍组", value: "单张拍摄", valueColor: .secondary)
                }
            }
            .padding(10)
            .background(Color.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
    }

    // MARK: - 2. 直方图

    private func histogramSection(for item: PhotoItem) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack {
                Text("直方图")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                Text("RGB · 亮度")
                    .font(.system(size: 10))
                    .foregroundStyle(.tertiary)
            }

            PhotoHistogramCanvasView(data: histogram)
        }
    }

    // MARK: - 3. EXIF 关键参数

    private func exifSection(for item: PhotoItem) -> some View {
        let shutter = exifValue(section: "曝光", label: "快门速度") ?? "--"
        let aperture = exifValue(section: "曝光", label: "光圈") ?? "--"
        let iso = exifValue(section: "曝光", label: "ISO") ?? "--"
        let focal = exifValue(section: "镜头", label: "焦距") ?? "--"
        let camera = exifValue(section: "相机", label: "机身型号")
        let lens = exifValue(section: "镜头", label: "镜头型号")
        let bias = exifValue(section: "曝光", label: "曝光补偿")
        let captureTime = exifValue(section: "相机", label: "拍摄时间")

        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("EXIF 关键参数")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                if isLoadingExif {
                    ProgressView()
                        .controlSize(.mini)
                } else if !exifSections.isEmpty {
                    Button {
                        copyExifSummary(for: item)
                    } label: {
                        Image(systemName: "doc.on.doc")
                            .font(.system(size: 10.5))
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .help("复制 EXIF 参数")
                }
            }

            // 摄影师核心四参数（快门 / 光圈 / ISO / 焦距）
            LazyVGrid(
                columns: [GridItem(.flexible(), spacing: 6), GridItem(.flexible(), spacing: 6)],
                spacing: 6
            ) {
                exposureMetricBox(title: "快门", value: shutter)
                exposureMetricBox(title: "光圈", value: aperture)
                exposureMetricBox(title: "ISO", value: iso == "--" ? "--" : "ISO \(iso)")
                exposureMetricBox(title: "焦距", value: focal)
            }

            // 机身、镜头与拍摄时间明细
            VStack(spacing: 6) {
                if let camera {
                    inspectorKeyValue(label: "机身", value: camera)
                }
                if let lens {
                    inspectorKeyValue(label: "镜头", value: lens)
                }
                if let bias {
                    inspectorKeyValue(label: "曝光补偿", value: bias)
                }
                if let captureTime {
                    inspectorKeyValue(label: "拍摄时间", value: captureTime)
                }
                inspectorKeyValue(label: "计算引擎", value: item.analysis.backend.displayName)
            }
            .padding(10)
            .background(Color.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
    }

    private func exposureMetricBox(title: String, value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
                .font(.system(size: 9.5))
                .foregroundStyle(.secondary)
            Text(value)
                .font(.system(size: 12, weight: .semibold).monospacedDigit())
                .lineLimit(1)
                .minimumScaleFactor(0.8)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 9)
        .padding(.vertical, 7)
        .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    private func inspectorKeyValue(label: String, value: String, valueColor: Color = .primary) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(label)
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
            Spacer(minLength: 4)
            Text(value)
                .font(.system(size: 11, weight: .medium).monospacedDigit())
                .foregroundStyle(valueColor)
                .multilineTextAlignment(.trailing)
                .lineLimit(2)
                .textSelection(.enabled)
        }
    }

    private func exifValue(section title: String, label: String) -> String? {
        exifSections
            .first(where: { $0.title == title })?
            .fields
            .first(where: { $0.label == label })?
            .value
    }

    private func loadInspectorAssets(for url: URL) async {
        histogram = HistogramCache.shared.cached(for: url)
        isLoadingExif = true

        async let loadedHist = HistogramCache.shared.computeHistogram(for: url)
        async let loadedExif: [ExifSection] = Task.detached(priority: .utility) {
            ImageDecoder.readExifSections(url: url, includeFull: false)
        }.value

        let (h, e) = await (loadedHist, loadedExif)
        guard !Task.isCancelled else { return }
        histogram = h
        exifSections = e
        isLoadingExif = false
    }

    private func copyExifSummary(for item: PhotoItem) {
        var lines = ["\(item.fileName) · 清晰度 \(String(format: "%.1f", item.score))"]
        for section in exifSections {
            for field in section.fields {
                lines.append("\(field.label): \(field.value)")
            }
        }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(lines.joined(separator: "\n"), forType: .string)
        model.showToast("已复制 EXIF 参数", icon: "doc.on.doc.fill", tint: model.settings.theme.accentColor)
    }
}
