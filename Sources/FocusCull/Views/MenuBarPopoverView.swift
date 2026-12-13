import AppKit
import SwiftUI

// MARK: - 菜单栏常驻快捷弹窗（精简中性暗房风格 · 宽 304）

public struct MenuBarPopoverView: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.openWindow) private var openWindow
    @Environment(\.openSettings) private var openSettings

    @State private var isDropTargeted: Bool = false

    public init() {}

    public var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            // 顶部标题与当前目录状态
            HStack(spacing: 9) {
                FocusCullLogoView(theme: model.settings.theme, size: 28)
                VStack(alignment: .leading, spacing: 1) {
                    Text("FocusCull")
                        .font(.system(size: 13.5, weight: .semibold))
                    Text(statusSubtitle)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Spacer()
            }

            // 扫描进度或选片统计摘要
            batchStatusSection

            // 简洁拖放区
            dropZoneSection

            // 快捷打开与追加
            VStack(spacing: 6) {
                Button {
                    activateMainWindow()
                    model.openFolderPanel()
                } label: {
                    Label("打开文件夹…", systemImage: "folder.badge.plus")
                        .font(.system(size: 12, weight: .medium))
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .buttonStyle(.bordered)
                .controlSize(.regular)

                HStack(spacing: 6) {
                    Button {
                        activateMainWindow()
                        model.openAppendFilesPanel()
                    } label: {
                        Label("追加照片", systemImage: "photo.badge.plus")
                            .font(.system(size: 11.5, weight: .medium))
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)

                    Button {
                        activateMainWindow()
                        model.openAppendFolderPanel()
                    } label: {
                        Label("追加目录", systemImage: "folder.fill.badge.plus")
                            .font(.system(size: 11.5, weight: .medium))
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
            }

            HairlineDivider()

            // 底部窗口/设置/退出
            HStack(spacing: 8) {
                Button {
                    activateMainWindow()
                } label: {
                    Label("显示主窗口", systemImage: "macwindow")
                        .font(.system(size: 12, weight: .medium))
                        .frame(maxWidth: .infinity)
                }
                .adaptiveGlassButtonStyle(prominent: true)
                .controlSize(.regular)

                Button {
                    NSApp.activate(ignoringOtherApps: true)
                    openSettings()
                } label: {
                    Image(systemName: "gearshape")
                }
                .buttonStyle(.bordered)
                .help("偏好设置")

                Button(role: .destructive) {
                    NSApp.terminate(nil)
                } label: {
                    Image(systemName: "power")
                }
                .buttonStyle(.bordered)
                .help("彻底退出 FocusCull")
            }
        }
        .padding(14)
        .frame(width: 304)
        .tint(model.settings.theme.accentColor)
        .preferredColorScheme(model.settings.appearance.colorScheme)
    }

    private var statusSubtitle: String {
        if case .scanning(let done, let total) = model.phase {
            return total > 0 ? "分析中 \(done) / \(total)" : "正在扫描文件夹…"
        }
        if let folder = model.folderURL {
            return folder.lastPathComponent
        }
        return model.photos.isEmpty ? "就绪 · 拖入照片开始选片" : "自定义批次"
    }

    @ViewBuilder
    private var batchStatusSection: some View {
        if case .scanning(let done, let total) = model.phase {
            VStack(alignment: .leading, spacing: 6) {
                ProgressView(value: total > 0 ? Double(done) / Double(total) : 0)
                    .tint(model.settings.theme.accentColor)
                HStack {
                    Text(total > 0 ? "\(done) / \(total) 张" : "准备中…")
                        .font(.system(size: 10.5).monospacedDigit())
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("取消") {
                        model.cancelScan()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                }
            }
            .padding(10)
            .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
        } else if !model.photos.isEmpty {
            HStack(spacing: 0) {
                statCell("总计", "\(model.photos.count)", .primary)
                HairlineDivider(axis: .vertical).frame(height: 20)
                statCell("留用", "\(model.pickCount)", FocusSemanticColors.pick)
                HairlineDivider(axis: .vertical).frame(height: 20)
                statCell("剔除", "\(model.rejectCount)", FocusSemanticColors.reject)
                HairlineDivider(axis: .vertical).frame(height: 20)
                statCell("未标", "\(model.unmarkedCount)", .secondary)
            }
            .padding(.vertical, 8)
            .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
        }
    }

    private func statCell(_ title: String, _ value: String, _ color: Color) -> some View {
        VStack(spacing: 2) {
            Text(value)
                .font(.system(size: 13.5, weight: .bold).monospacedDigit())
                .foregroundStyle(color)
            Text(title)
                .font(.system(size: 10))
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
    }

    private var dropZoneSection: some View {
        let accent = model.settings.theme.accentColor
        return VStack(spacing: 4) {
            Image(systemName: isDropTargeted ? "arrow.down.circle.fill" : "tray.and.arrow.down")
                .font(.system(size: 16, weight: .medium))
                .foregroundStyle(isDropTargeted ? accent : .secondary)
            Text(isDropTargeted ? "释放以立即分析" : "拖入照片或文件夹")
                .font(.system(size: 12, weight: .medium))
            Text("RAW · HEIC / HIF · JPEG · PNG")
                .font(.system(size: 10))
                .foregroundStyle(.tertiary)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 12)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(isDropTargeted ? accent.opacity(0.12) : Color.primary.opacity(0.035))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(
                    isDropTargeted ? accent : Color.primary.opacity(0.14),
                    style: StrokeStyle(lineWidth: isDropTargeted ? 1.4 : 1, dash: [5, 4])
                )
        )
        .onDrop(of: [.fileURL], isTargeted: $isDropTargeted) { providers in
            FileDropLoader.extractFileURLs(from: providers) { urls in
                activateMainWindow()
                model.handleDroppedOrAddedURLs(urls)
            }
            return true
        }
    }

    private func activateMainWindow() {
        openWindow(id: "main")
        NSApp.activate(ignoringOtherApps: true)
    }
}
