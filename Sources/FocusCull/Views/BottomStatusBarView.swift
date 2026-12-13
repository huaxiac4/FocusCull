import AppKit
import FocusCullCore
import SwiftUI

// MARK: - 底部浮动玻璃状态条（已看 N/总数 · 留用 · 剔除 · 未标 · 分析进度 · 完成选片按钮）

public struct BottomStatusBarView: View {
    @EnvironmentObject private var model: AppModel
    let onOpenFinalize: () -> Void

    public init(onOpenFinalize: @escaping () -> Void) {
        self.onOpenFinalize = onOpenFinalize
    }

    public var body: some View {
        GlassBarContainer(spacing: 10) {
            HStack(spacing: 14) {
                // 已看进度
                HStack(spacing: 5) {
                    Image(systemName: "eye")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.secondary)
                    Text("已看 \(model.viewedCount)/\(model.photos.count)")
                        .font(.system(size: 11.5, weight: .medium).monospacedDigit())
                }

                HairlineDivider(axis: .vertical)
                    .frame(height: 13)

                // 留用 / 剔除 / 未标计数
                HStack(spacing: 11) {
                    statusCounter(icon: "flag.fill", color: FocusSemanticColors.pick, label: "留用", count: model.pickCount)
                    statusCounter(icon: "xmark", color: FocusSemanticColors.reject, label: "剔除", count: model.rejectCount)
                    statusCounter(icon: "circle.dashed", color: .secondary, label: "未标", count: model.unmarkedCount)
                }

                // 追加或扫描进度
                if let append = model.appendProgress {
                    HairlineDivider(axis: .vertical)
                        .frame(height: 13)
                    HStack(spacing: 5) {
                        ProgressView()
                            .controlSize(.mini)
                        Text("分析中 \(append.done)/\(append.total)")
                            .font(.system(size: 11, weight: .medium).monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                } else if model.selectedURLs.count > 1 {
                    HairlineDivider(axis: .vertical)
                        .frame(height: 13)
                    Text("已选 \(model.selectedURLs.count) 张")
                        .font(.system(size: 11, weight: .semibold).monospacedDigit())
                        .foregroundStyle(model.settings.theme.accentColor)
                }

                Spacer(minLength: 10)

                // 右侧「完成选片…」按钮（⌘⇧E）
                Button(action: onOpenFinalize) {
                    HStack(spacing: 5) {
                        Image(systemName: "checkmark.seal.fill")
                            .font(.system(size: 11.5, weight: .semibold))
                        Text("完成选片…")
                            .font(.system(size: 12, weight: .semibold))
                        if model.rejectCount > 0 {
                            Text("\(model.rejectCount)")
                                .font(.system(size: 10.5, weight: .bold).monospacedDigit())
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1)
                                .background(Color.white.opacity(0.22), in: Capsule())
                        }
                    }
                }
                .adaptiveGlassButtonStyle(prominent: true)
                .controlSize(.small)
                .disabled(model.photos.isEmpty || model.isScanning)
                .help("执行选片收尾：移到 _Rejected / 废纸篓 / 写入 XMP (⌘⇧E)")
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 7)
            .glassToolbarCapsule()
        }
    }

    private func statusCounter(icon: String, color: Color, label: String, count: Int) -> some View {
        HStack(spacing: 4) {
            Image(systemName: icon)
                .font(.system(size: 9.5, weight: .bold))
                .foregroundStyle(color)
            Text(label)
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
            Text("\(count)")
                .font(.system(size: 11.5, weight: .semibold).monospacedDigit())
                .foregroundStyle(count > 0 ? .primary : .secondary)
        }
    }
}

// MARK: - 选片收尾面板（⌘⇧E：展示将处理数量、选择收尾方式、确认后展示逐项结果）

public struct FinalizeSheetView: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss

    @State private var selectedAction: CullFinalizeAction = .moveToRejectedFolder
    @State private var isExecuting: Bool = false
    @State private var report: CullFinalizeReport? = nil

    public init() {}

    /// 统计本次收尾将影响的照片数
    private var markedNonEmptyCount: Int {
        model.photos.filter { item in
            guard let mark = model.marks[item.url] else { return false }
            return !mark.isEmpty
        }.count
    }

    private var targetCount: Int {
        model.finalizePreviewCount(for: selectedAction)
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            // 顶部标题
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(report == nil ? "完成选片" : "收尾处理结果")
                        .font(.system(size: 17, weight: .semibold))
                    Text(model.folderURL?.lastPathComponent ?? "当前批次共 \(model.photos.count) 张")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button {
                    dismiss()
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 18))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .disabled(isExecuting)
            }

            if let report {
                resultView(report)
            } else {
                configurationView
            }
        }
        .padding(20)
        .frame(width: 540)
        .frame(minHeight: report == nil ? 420 : 440, maxHeight: 560)
        .onAppear {
            selectedAction = model.settings.defaultFinalizeAction
        }
    }

    // MARK: - 配置确认态

    private var configurationView: some View {
        VStack(alignment: .leading, spacing: 14) {
            // 当前批次选片统计摘要
            HStack(spacing: 10) {
                summaryTile(title: "留用", count: model.pickCount, color: FocusSemanticColors.pick)
                summaryTile(title: "剔除", count: model.rejectCount, color: FocusSemanticColors.reject)
                summaryTile(title: "有标记", count: markedNonEmptyCount, color: model.settings.theme.accentColor)
                summaryTile(title: "未标记", count: model.unmarkedCount, color: .secondary)
            }

            // 三种收尾动作选择
            VStack(alignment: .leading, spacing: 8) {
                Text("选择收尾处理方式")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.secondary)

                ForEach(CullFinalizeAction.allCases) { action in
                    actionOptionCard(action)
                }
            }

            // 执行前影响提示
            HStack(spacing: 8) {
                Image(systemName: targetCount > 0 ? "info.circle.fill" : "exclamationmark.triangle.fill")
                    .foregroundStyle(targetCount > 0 ? model.settings.theme.accentColor : FocusSemanticColors.soft)
                Text(impactSummaryText)
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 9, style: .continuous))

            if isExecuting, let progress = model.finalizeProgress {
                VStack(alignment: .leading, spacing: 4) {
                    ProgressView(value: Double(progress.done), total: Double(max(1, progress.total)))
                        .tint(model.settings.theme.accentColor)
                    Text("正在处理 \(progress.done) / \(progress.total)…")
                        .font(.system(size: 11).monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }

            Spacer(minLength: 4)

            HStack {
                Button("取消") {
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)
                .disabled(isExecuting)

                Spacer()

                Button {
                    executeFinalize()
                } label: {
                    HStack(spacing: 6) {
                        if isExecuting {
                            ProgressView()
                                .controlSize(.small)
                        }
                        Text(confirmButtonTitle)
                    }
                }
                .adaptiveGlassButtonStyle(prominent: true)
                .keyboardShortcut(.defaultAction)
                .disabled(isExecuting || targetCount == 0)
            }
        }
    }

    private func summaryTile(title: String, count: Int, color: Color) -> some View {
        VStack(spacing: 3) {
            Text("\(count)")
                .font(.system(size: 17, weight: .bold).monospacedDigit())
                .foregroundStyle(color)
            Text(title)
                .font(.system(size: 10.5))
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 9)
        .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
    }

    private func actionOptionCard(_ action: CullFinalizeAction) -> some View {
        let isSelected = selectedAction == action
        let accent = model.settings.theme.accentColor

        return Button {
            selectedAction = action
        } label: {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: isSelected ? "largecircle.fill.circle" : "circle")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(isSelected ? accent : .secondary)
                    .padding(.top, 1)

                VStack(alignment: .leading, spacing: 2.5) {
                    HStack(spacing: 6) {
                        Image(systemName: action.sfSymbol)
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundStyle(isSelected ? accent : .secondary)
                        Text(action.title)
                            .font(.system(size: 13, weight: .semibold))
                        if action == .moveToRejectedFolder {
                            Text("推荐")
                                .font(.system(size: 9.5, weight: .semibold))
                                .foregroundStyle(FocusSemanticColors.sharp)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1)
                                .background(FocusSemanticColors.sharp.opacity(0.14), in: Capsule())
                        }
                    }

                    Text(action.subtitle)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                Spacer(minLength: 0)
            }
            .padding(11)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(isSelected ? accent.opacity(0.10) : Color.primary.opacity(0.04))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(isSelected ? accent : Color.primary.opacity(0.08), lineWidth: isSelected ? 1.2 : 0.7)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(isExecuting)
    }

    private var impactSummaryText: String {
        switch selectedAction {
        case .moveToRejectedFolder:
            return targetCount > 0
                ? "将把 \(targetCount) 张已标记「剔除」的照片（含 RAW+JPEG 同名伴随文件与 .xmp）移入 _Rejected 子文件夹，原文件夹仅保留未剔除照片。"
                : "当前没有标记为「剔除」的照片。按 X 键标记废片后再执行。"
        case .moveToTrash:
            return targetCount > 0
                ? "将把 \(targetCount) 张已标记「剔除」的照片（含同名伴随文件）移入系统废纸篓，必要时可在废纸篓中恢复。"
                : "当前没有标记为「剔除」的照片。"
        case .writeXMPOnly:
            return targetCount > 0
                ? "不移动任何原文件，将为 \(targetCount) 张有标记的照片写入或合并标准 .xmp 旁注文件（剔除记为 Rating=-1）。"
                : "当前没有任何星级、色标或留废标记可写入 XMP。"
        }
    }

    private var confirmButtonTitle: String {
        switch selectedAction {
        case .moveToRejectedFolder:
            return "确认移到 _Rejected（\(targetCount) 张）"
        case .moveToTrash:
            return "确认移到废纸篓（\(targetCount) 张）"
        case .writeXMPOnly:
            return "确认写入 XMP（\(targetCount) 张）"
        }
    }

    // MARK: - 逐项结果态

    private func resultView(_ report: CullFinalizeReport) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                Image(systemName: report.isAllSucceeded ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                    .font(.system(size: 20))
                    .foregroundStyle(report.isAllSucceeded ? FocusSemanticColors.sharp : FocusSemanticColors.soft)

                VStack(alignment: .leading, spacing: 2) {
                    Text("已处理 \(report.succeededCount) 项\(report.failedCount > 0 ? "，失败 \(report.failedCount) 项" : "，全部成功")")
                        .font(.system(size: 13.5, weight: .semibold))
                    Text("\(report.action.title)\(report.succeededCompanionCount > 0 ? "（含 \(report.succeededCompanionCount) 个同名伴随文件）" : "")")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }

                Spacer()

                if let rejectedDir = report.rejectedFolderURL {
                    Button {
                        NSWorkspace.shared.activateFileViewerSelecting([rejectedDir])
                    } label: {
                        Label("打开 _Rejected", systemImage: "folder")
                            .font(.system(size: 11.5, weight: .medium))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
            }
            .padding(11)
            .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 10, style: .continuous))

            // 逐项清单
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(report.items) { item in
                        HStack(spacing: 8) {
                            Image(systemName: item.succeeded ? "checkmark.circle.fill" : "xmark.circle.fill")
                                .font(.system(size: 12))
                                .foregroundStyle(item.succeeded ? FocusSemanticColors.sharp : FocusSemanticColors.failed)

                            VStack(alignment: .leading, spacing: 1) {
                                HStack(spacing: 5) {
                                    Text(item.fileName)
                                        .font(.system(size: 11.5, weight: .medium))
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                    if item.isCompanion {
                                        Text("伴随文件")
                                            .font(.system(size: 9.5, weight: .medium))
                                            .foregroundStyle(.secondary)
                                            .padding(.horizontal, 5)
                                            .padding(.vertical, 1)
                                            .background(Color.primary.opacity(0.07), in: Capsule())
                                    }
                                }
                                if let err = item.errorMessage {
                                    Text(err)
                                        .font(.system(size: 10.5))
                                        .foregroundStyle(FocusSemanticColors.failed)
                                } else if let dest = item.destinationURL {
                                    Text("→ \(dest.lastPathComponent)")
                                        .font(.system(size: 10.5))
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                }
                            }

                            Spacer()
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6.5)

                        HairlineDivider(opacity: 0.6)
                    }
                }
            }
            .frame(maxHeight: 260)
            .background(Color.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.6)
            )

            HStack {
                Spacer()
                Button("完成") {
                    dismiss()
                }
                .adaptiveGlassButtonStyle(prominent: true)
                .keyboardShortcut(.defaultAction)
            }
        }
    }

    private func executeFinalize() {
        isExecuting = true
        Task {
            let result = await model.finalize(action: selectedAction)
            isExecuting = false
            report = result
        }
    }
}
