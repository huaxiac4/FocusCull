import FocusCullCore
import SwiftUI

// MARK: - 左侧选片筛选侧栏（文件夹批次 · 留废筛选 · 最低星级 · AI 建议 · 主体类别 · 连拍组开关）

public struct SidebarFilterView: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.openSettings) private var openSettings

    public init() {}

    private var hasActiveFilters: Bool {
        model.flagFilter != .all
            || model.minRating > 0
            || model.aiFilter != .all
            || model.subjectFilter != nil
    }

    public var body: some View {
        VStack(spacing: 0) {
            ScrollView(.vertical, showsIndicators: false) {
                VStack(alignment: .leading, spacing: 16) {
                    folderBatchSection

                    if !model.photos.isEmpty && !model.isScanning {
                        HairlineDivider()

                        flagFilterSection

                        HairlineDivider()

                        minRatingSection

                        HairlineDivider()

                        aiFilterSection

                        HairlineDivider()

                        subjectFilterSection

                        HairlineDivider()

                        burstControlSection

                        if model.hasActiveFilters {
                            Button {
                                withAnimation(.easeInOut(duration: 0.16)) {
                                    model.resetFilters()
                                }
                            } label: {
                                Label("重置全部筛选", systemImage: "arrow.counterclockwise")
                                    .font(.system(size: 11.5, weight: .medium))
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 6)
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        }
                    } else if model.photos.isEmpty && !model.isScanning {
                        emptyHintSection
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 12)
            }

            HairlineDivider()
            footerBar
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - 1. 文件夹与批次

    private var folderBatchSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 9) {
                FocusCullLogoView(theme: model.settings.theme, size: 28)

                VStack(alignment: .leading, spacing: 1.5) {
                    if let folder = model.folderURL {
                        Button {
                            model.revealInFinder(folder)
                        } label: {
                            HStack(spacing: 3) {
                                Text(folder.lastPathComponent)
                                    .font(.system(size: 13, weight: .semibold))
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                Image(systemName: "arrow.up.forward")
                                    .font(.system(size: 9, weight: .semibold))
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .buttonStyle(.plain)
                        .help("在 Finder 中打开「\(folder.lastPathComponent)」")

                        Text(folder.deletingLastPathComponent().lastPathComponent)
                            .font(.system(size: 10.5))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    } else {
                        Text("FocusCull")
                            .font(.system(size: 13, weight: .semibold))
                        Text(model.photos.isEmpty ? "尚未载入目录" : "自定义照片批次")
                            .font(.system(size: 10.5))
                            .foregroundStyle(.secondary)
                    }
                }

                Spacer(minLength: 0)
            }

            if !model.photos.isEmpty {
                HStack(spacing: 10) {
                    metricChip(label: "总计", value: "\(model.photos.count)")
                    if !model.bursts.isEmpty {
                        metricChip(label: "连拍组", value: "\(model.bursts.count)")
                    }
                    if model.analyzedDuration > 0 {
                        metricChip(label: "分析", value: String(format: "%.1fs", model.analyzedDuration))
                    }
                    Spacer(minLength: 0)
                }
            }
        }
    }

    private func metricChip(label: String, value: String) -> some View {
        HStack(spacing: 3) {
            Text(label)
                .font(.system(size: 10.5))
                .foregroundStyle(.secondary)
            Text(value)
                .font(.system(size: 11, weight: .semibold).monospacedDigit())
        }
    }

    // MARK: - 2. 选片筛选（全部 / 未标 / 留用 / 剔除）

    private var flagFilterSection: some View {
        VStack(alignment: .leading, spacing: 5) {
            sectionTitle("选片筛选")

            sidebarRow(
                title: "全部照片",
                icon: "photo.stack",
                iconColor: .secondary,
                count: model.photos.count,
                isSelected: model.flagFilter == .all
            ) {
                model.flagFilter = .all
            }

            sidebarRow(
                title: "未标记",
                icon: "circle.dashed",
                iconColor: .secondary,
                count: model.unmarkedCount,
                isSelected: model.flagFilter == .unmarked
            ) {
                model.flagFilter = .unmarked
            }

            sidebarRow(
                title: "留用",
                icon: "flag.fill",
                iconColor: FocusSemanticColors.pick,
                count: model.pickCount,
                isSelected: model.flagFilter == .picks
            ) {
                model.flagFilter = .picks
            }

            sidebarRow(
                title: "剔除",
                icon: "xmark.circle.fill",
                iconColor: FocusSemanticColors.reject,
                count: model.rejectCount,
                isSelected: model.flagFilter == .rejects
            ) {
                model.flagFilter = .rejects
            }
        }
    }

    // MARK: - 3. 最低星级

    private var minRatingSection: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack {
                sectionTitle("最低星级")
                Spacer()
                if model.minRating > 0 {
                    Button("不限") {
                        model.minRating = 0
                    }
                    .buttonStyle(.plain)
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(model.settings.theme.accentColor)
                } else {
                    Text("不限")
                        .font(.system(size: 10.5))
                        .foregroundStyle(.tertiary)
                }
            }

            HStack(spacing: 6) {
                Text("≥")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(.secondary)
                StarRatingSelector(rating: $model.minRating, starSize: 13, allowZeroReset: true)
                Spacer()
                if model.minRating > 0 {
                    Text("\(model.minRating) 星")
                        .font(.system(size: 11, weight: .medium).monospacedDigit())
                        .foregroundStyle(FocusSemanticColors.starGold)
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
    }

    // MARK: - 4. AI 建议筛选（全部 / 清晰 / 存疑 / 无法分析）

    private var aiFilterSection: some View {
        VStack(alignment: .leading, spacing: 5) {
            sectionTitle("AI 合焦建议")

            sidebarRow(
                title: "全部",
                icon: "sparkles",
                iconColor: .secondary,
                count: model.photos.count,
                isSelected: model.aiFilter == .all
            ) {
                model.aiFilter = .all
            }

            sidebarRow(
                title: "清晰",
                dotColor: FocusSemanticColors.sharp,
                count: model.sharpCount,
                isSelected: model.aiFilter == .sharp
            ) {
                model.aiFilter = .sharp
            }

            sidebarRow(
                title: "存疑",
                dotColor: FocusSemanticColors.soft,
                count: model.blurryCount,
                isSelected: model.aiFilter == .soft
            ) {
                model.aiFilter = .soft
            }

            if model.failedCount > 0 || model.aiFilter == .failed {
                sidebarRow(
                    title: "无法分析",
                    dotColor: FocusSemanticColors.failed,
                    count: model.failedCount,
                    isSelected: model.aiFilter == .failed
                ) {
                    model.aiFilter = .failed
                }
            }
        }
    }

    // MARK: - 5. 主体类别

    private var subjectFilterSection: some View {
        let counts = model.subjectCounts
        let activeSubjects = PhotoSubject.filterableCases.filter { (counts[$0] ?? 0) > 0 || model.subjectFilter == $0 }

        return VStack(alignment: .leading, spacing: 5) {
            HStack {
                sectionTitle("主体类别")
                Spacer()
                if model.subjectFilter != nil {
                    Button("全部") {
                        model.subjectFilter = nil
                    }
                    .buttonStyle(.plain)
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(model.settings.theme.accentColor)
                }
            }

            if activeSubjects.isEmpty {
                Text("未检测到主体标签")
                    .font(.system(size: 11))
                    .foregroundStyle(.tertiary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 3)
            } else {
                ForEach(activeSubjects) { subject in
                    let isSelected = model.subjectFilter == subject
                    sidebarRow(
                        title: subject.title,
                        icon: subject.sfSymbol,
                        iconColor: isSelected ? model.settings.theme.accentColor : .secondary,
                        count: counts[subject] ?? 0,
                        isSelected: isSelected
                    ) {
                        model.subjectFilter = isSelected ? nil : subject
                    }
                }
            }
        }
    }

    // MARK: - 6. 连拍组折叠开关

    private var burstControlSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            sectionTitle("连拍组")

            Toggle(isOn: $model.burstsCollapsed) {
                VStack(alignment: .leading, spacing: 1.5) {
                    Text("折叠连拍为单张")
                        .font(.system(size: 12, weight: .medium))
                    Text(
                        model.bursts.isEmpty
                            ? "当前批次未检测到连拍"
                            : "共 \(model.bursts.count) 组 · 间隔 ≤ \(String(format: "%.1fs", model.settings.burstMaxGap))"
                    )
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                }
            }
            .toggleStyle(.switch)
            .controlSize(.small)
            .disabled(model.bursts.isEmpty)
            .help("开启后在网格中将每个连拍组合并为推荐最佳帧，点击角标展开对比 (⌘G)")
        }
    }

    // MARK: - 空状态与底栏

    private var emptyHintSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("快捷选片键位")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.secondary)

            shortcutHint("P / X / U", "留用 / 剔除 / 清除")
            shortcutHint("1–5 / 0", "星级评分 / 清零")
            shortcutHint("6–9", "红 / 黄 / 绿 / 蓝色标")
            shortcutHint("Space / Z", "检片 / 100% 合焦点")
            shortcutHint("C / Esc", "并排比较 / 回网格")
        }
        .padding(10)
        .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    private func shortcutHint(_ key: String, _ desc: String) -> some View {
        HStack {
            Text(key)
                .font(.system(size: 10.5, weight: .semibold).monospaced())
                .foregroundStyle(model.settings.theme.accentColor)
            Spacer()
            Text(desc)
                .font(.system(size: 10.5))
                .foregroundStyle(.secondary)
        }
    }

    private var footerBar: some View {
        let metalActive = model.settings.useMetal && MetalFocusEngine.shared.isAvailable
        return HStack(spacing: 6) {
            Circle()
                .fill(metalActive ? FocusSemanticColors.sharp : .secondary)
                .frame(width: 6, height: 6)
            Text(metalActive ? "Metal GPU" : "CPU 并发")
                .font(.system(size: 10.5, weight: .medium))
                .foregroundStyle(.secondary)
            Spacer()
            Button {
                openSettings()
            } label: {
                Image(systemName: "gearshape")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .help("偏好设置 (⌘,)")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    // MARK: - 通用侧栏行

    private func sectionTitle(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 4)
    }

    private func sidebarRow(
        title: String,
        icon: String? = nil,
        iconColor: Color = .secondary,
        dotColor: Color? = nil,
        count: Int,
        isSelected: Bool,
        action: @escaping () -> Void
    ) -> some View {
        let accent = model.settings.theme.accentColor
        return Button(action: action) {
            HStack(spacing: 7) {
                if let dotColor {
                    Circle()
                        .fill(dotColor)
                        .frame(width: 7, height: 7)
                        .frame(width: 14)
                } else if let icon {
                    Image(systemName: icon)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(isSelected ? accent : iconColor)
                        .frame(width: 14)
                }

                Text(title)
                    .font(.system(size: 12, weight: isSelected ? .semibold : .regular))
                    .foregroundStyle(isSelected ? .primary : .secondary)
                    .lineLimit(1)

                Spacer(minLength: 4)

                Text("\(count)")
                    .font(.system(size: 11, weight: .medium).monospacedDigit())
                    .foregroundStyle(isSelected ? accent : .secondary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 1.5)
                    .background(
                        Capsule().fill(isSelected ? accent.opacity(0.16) : Color.primary.opacity(0.06))
                    )
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5.5)
            .background(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(isSelected ? accent.opacity(0.14) : Color.clear)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}
