import AppKit
import FocusCullCore
import SwiftUI
import UniformTypeIdentifiers

// MARK: - 通用文件拖放解析辅助器

enum FileDropLoader {
    static func extractFileURLs(from providers: [NSItemProvider], completion: @escaping @MainActor ([URL]) -> Void) {
        let fileProviders = providers.filter { $0.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) }
        guard !fileProviders.isEmpty else { return }

        let group = DispatchGroup()
        let lock = NSLock()
        var urls: [URL] = []

        for provider in fileProviders {
            group.enter()
            provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
                defer { group.leave() }
                var resolved: URL?
                if let data = item as? Data {
                    resolved = URL(dataRepresentation: data, relativeTo: nil)
                } else if let url = item as? URL {
                    resolved = url
                } else if let nsURL = item as? NSURL {
                    resolved = nsURL as URL
                } else if let path = item as? String {
                    resolved = URL(fileURLWithPath: path)
                }

                if let resolved, resolved.isFileURL {
                    lock.lock()
                    urls.append(resolved.standardizedFileURL)
                    lock.unlock()
                }
            }
        }

        group.notify(queue: .main) {
            let finalURLs = urls
            guard !finalURLs.isEmpty else { return }
            Task { @MainActor in
                completion(finalURLs)
            }
        }
    }
}

// MARK: - 三栏主窗口外壳（左侧筛选栏 ⌘⌥S · 中间网格/检片/比较 ⌘1-3 · 右侧检查器 ⌘⌥I · 底部玻璃状态条 · 全局键盘系统）

public struct MainView: View {
    @EnvironmentObject private var model: AppModel

    @State private var columnVisibility: NavigationSplitViewVisibility = .all
    @State private var showInspector: Bool = true
    @State private var isDropTargeted: Bool = false
    @State private var gridColumnCount: Int = 4
    @State private var keyboardController = GlobalKeyboardController()

    public init() {}

    public var body: some View {
        ZStack {
            NavigationSplitView(columnVisibility: $columnVisibility) {
                SidebarFilterView()
                    .navigationSplitViewColumnWidth(min: 224, ideal: 244, max: 280)
            } detail: {
                ZStack {
                    // 纯净中性深灰画布背景（无任何彩色光晕）
                    NeutralCanvasBackground(whiteLevel: model.settings.backdropGray.brightness)

                    // 中间主内容区：按 model.viewMode 挂载网格 / 检片 / 比较视图
                    Group {
                        switch model.viewMode {
                        case .grid:
                            PhotoGridView(gridColumnCount: $gridColumnCount)
                        case .loupe:
                            LoupeView()
                        case .compare:
                            CompareView()
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)

                    // 网格模式下悬浮底部玻璃状态条（检片/比较模式底部保留给胶片条与对比工具）
                    if model.viewMode == .grid && !model.photos.isEmpty && !model.isScanning {
                        VStack {
                            Spacer()
                            BottomStatusBarView {
                                model.showingFinalizeSheet = true
                            }
                            .padding(.horizontal, 18)
                            .padding(.bottom, 14)
                        }
                        .zIndex(10)
                    }
                }
                .inspector(isPresented: $showInspector) {
                    PhotoInspectorView()
                        .inspectorColumnWidth(min: 260, ideal: 286, max: 340)
                }
            }
            .navigationSplitViewStyle(.balanced)
            .toolbar {
                mainToolbarContent
            }

            // 拖放导入高亮覆盖层（纯中性，无星辉）
            if isDropTargeted {
                dropOverlayView
                    .transition(.opacity)
                    .zIndex(30)
            }

            // 底部居中浮动 Toast（支持点击“撤销”等操作回调）
            VStack {
                Spacer()
                if let toast = model.toast {
                    toastBanner(toast)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                        .padding(.bottom, model.viewMode == .grid && !model.photos.isEmpty ? 64 : 22)
                }
            }
            .animation(.spring(response: 0.30, dampingFraction: 0.84), value: model.toast)
            .zIndex(40)
        }
        .frame(minWidth: 1120, minHeight: 720)
        .tint(model.settings.theme.accentColor)
        .preferredColorScheme(model.settings.appearance.colorScheme)
        .onAppear {
            KeyboardFocusGuard.shared.refreshKeyWindowState()
            keyboardController.install(
                model: model,
                gridColumnCount: { gridColumnCount },
                isModalPresented: { model.showingFinalizeSheet }
            )
        }
        .onDisappear {
            keyboardController.uninstall()
        }
        .onChange(of: model.showingFinalizeSheet) { _, presented in
            KeyboardFocusGuard.shared.isModalSheetPresented = presented
        }
        .onDrop(of: [.fileURL], isTargeted: $isDropTargeted) { providers in
            FileDropLoader.extractFileURLs(from: providers) { urls in
                model.handleDroppedOrAddedURLs(urls)
            }
            return true
        }
        .onReceive(NotificationCenter.default.publisher(for: .focusCullToggleSidebar)) { _ in
            withAnimation(.easeInOut(duration: 0.2)) {
                columnVisibility = (columnVisibility == .detailOnly) ? .all : .detailOnly
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .focusCullToggleInspector)) { _ in
            withAnimation(.easeInOut(duration: 0.2)) {
                showInspector.toggle()
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .focusCullOpenFinalizeSheet)) { _ in
            if !model.photos.isEmpty && !model.isScanning {
                model.showingFinalizeSheet = true
            }
        }
        .sheet(isPresented: $model.showingFinalizeSheet) {
            FinalizeSheetView()
                .environmentObject(model)
        }
        .alert(model.alertTitle, isPresented: $model.showingAlert) {
            Button("好", role: .cancel) {}
        } message: {
            Text(model.alertMessage)
        }
        .confirmationDialog(
            "确认将 \(model.pendingTrashURLs.count) 张照片移到废纸篓？",
            isPresented: $model.showingTrashConfirm,
            titleVisibility: .visible
        ) {
            Button("移到废纸篓（\(model.pendingTrashURLs.count) 张）", role: .destructive) {
                let targets = model.pendingTrashURLs
                model.pendingTrashURLs = []
                model.executeTrash(urls: targets)
            }
            Button("取消", role: .cancel) {
                model.pendingTrashURLs = []
            }
        } message: {
            Text("这些文件将被移至系统废纸篓，必要时可在废纸篓中还原。")
        }
        .alert(
            "确认永久删除 \(model.pendingPermanentDeleteURLs.count) 张照片？",
            isPresented: $model.showingPermanentDeleteConfirm
        ) {
            Button("永久删除", role: .destructive) {
                let targets = model.pendingPermanentDeleteURLs
                model.pendingPermanentDeleteURLs = []
                model.executePermanentDelete(urls: targets)
            }
            Button("取消", role: .cancel) {
                model.pendingPermanentDeleteURLs = []
            }
        } message: {
            Text("此操作会直接从磁盘抹除所选文件，不经过废纸篓且无法撤销。")
        }
    }

    // MARK: - 原生统一工具栏（打开/追加 · 网格/检片/比较 · 排序 · 缩略图滑块 · AI 预标记 · 检查器开关）

    @ToolbarContentBuilder
    private var mainToolbarContent: some ToolbarContent {
        ToolbarItemGroup(placement: .navigation) {
            Button {
                model.openFolderPanel()
            } label: {
                Label("打开文件夹", systemImage: "folder.badge.plus")
            }
            .help("打开照片文件夹 (⌘O)")

            Menu {
                Button {
                    model.openAppendFilesPanel()
                } label: {
                    Label("追加照片…", systemImage: "photo.badge.plus")
                }

                Button {
                    model.openAppendFolderPanel()
                } label: {
                    Label("追加文件夹…", systemImage: "folder.fill.badge.plus")
                }

                Divider()

                Button {
                    model.rescanCurrentBatch()
                } label: {
                    Label("重新扫描当前批次", systemImage: "arrow.clockwise")
                }
                .disabled((model.folderURL == nil && model.photos.isEmpty) || model.isScanning)
            } label: {
                Label("追加", systemImage: "plus")
            }
            .help("向当前批次追加照片或文件夹")
        }

        // 中央分段控件：网格 / 检片 / 比较（⌘1 ⌘2 ⌘3）
        ToolbarItem(placement: .principal) {
            Picker("视图模式", selection: $model.viewMode) {
                ForEach(ViewMode.allCases) { mode in
                    Label(mode.title, systemImage: mode.sfSymbol)
                        .tag(mode)
                }
            }
            .pickerStyle(.segmented)
            .frame(width: 210)
            .help("切换视图：网格 (⌘1) / 检片 (⌘2) / 比较 (⌘3)")
        }

        // 右侧工具组：缩略图滑块 + 排序 + AI 建议预标记 + 完成选片（非网格时）+ 检查器开关
        ToolbarItemGroup(placement: .primaryAction) {
            if model.viewMode == .grid && !model.photos.isEmpty {
                HStack(spacing: 4) {
                    Image(systemName: "photo")
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                    Slider(value: $model.settings.thumbnailWidth, in: 140...360, step: 10)
                        .frame(width: 82)
                        .controlSize(.small)
                        .help("调整网格缩略图大小 (⌘+ / ⌘-)")
                    Image(systemName: "photo")
                        .font(.system(size: 13))
                        .foregroundStyle(.secondary)
                }
            }

            Menu {
                ForEach(PhotoSortOrder.allCases) { order in
                    Button {
                        model.sortOrder = order
                    } label: {
                        HStack {
                            Text(order.title)
                            if model.sortOrder == order {
                                Image(systemName: "checkmark")
                            }
                        }
                    }
                }
            } label: {
                Label("排序", systemImage: "arrow.up.arrow.down")
            }
            .disabled(model.photos.isEmpty)
            .help("排序方式：\(model.sortOrder.title)")

            Button {
                model.applyAISuggestions()
            } label: {
                Label("按 AI 建议预标记", systemImage: "wand.and.stars")
            }
            .disabled(model.photos.isEmpty || model.isScanning)
            .help("将疑似失焦帧与连拍组非最佳帧预标为剔除（支持 ⌘Z 撤销）")

            if model.viewMode != .grid && !model.photos.isEmpty {
                Button {
                    model.showingFinalizeSheet = true
                } label: {
                    Label("完成选片", systemImage: "checkmark.seal")
                }
                .disabled(model.isScanning)
                .help("执行选片收尾 (⌘⇧E)")
            }

            Button {
                withAnimation(.easeInOut(duration: 0.2)) {
                    showInspector.toggle()
                }
            } label: {
                Label("检查器", systemImage: "sidebar.right")
            }
            .help("显示或隐藏右侧检查器 (⌘⌥I)")
        }
    }

    // MARK: - 拖放提示与 Toast

    private var dropOverlayView: some View {
        let isAppend = !model.photos.isEmpty
        let accent = model.settings.theme.accentColor

        return ZStack {
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(accent.opacity(0.06))
                .overlay(
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .strokeBorder(accent.opacity(0.8), style: StrokeStyle(lineWidth: 2, dash: [8, 6]))
                )
                .padding(14)

            VStack(spacing: 8) {
                Image(systemName: isAppend ? "plus.rectangle.on.folder" : "tray.and.arrow.down")
                    .font(.system(size: 26, weight: .medium))
                    .foregroundStyle(accent)
                Text(isAppend ? "释放以追加到当前批次" : "释放以打开并分析照片")
                    .font(.system(size: 15, weight: .semibold))
                Text("支持 RAW、HEIC / HIF、JPEG、PNG 与文件夹")
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 28)
            .padding(.vertical, 22)
            .glassPanel(cornerRadius: 16)
        }
        .allowsHitTesting(false)
    }

    private func toastBanner(_ toast: ToastMessage) -> some View {
        HStack(spacing: 10) {
            Image(systemName: toast.icon)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(toast.tint)

            Text(toast.text)
                .font(.system(size: 12.5, weight: .medium))
                .lineLimit(2)

            if let actionTitle = toast.actionTitle, let onAction = toast.onAction {
                Button(actionTitle) {
                    onAction()
                    model.dismissToast()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .glassToolbarCapsule(tint: toast.tint, interactive: toast.onAction != nil)
    }
}
