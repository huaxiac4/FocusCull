import AppKit
import Combine
import FocusCullCore
import SwiftUI

// MARK: - 全局通知名（ui-shell 与 ui-loupe 共享约定）

public extension Notification.Name {
    static let focusCullOpenMainWindow = Notification.Name("com.lee.focuscull.openMainWindow")
    static let focusCullToggleSidebar = Notification.Name("com.lee.focuscull.toggleSidebar")
    static let focusCullToggleInspector = Notification.Name("com.lee.focuscull.toggleInspector")
    static let focusCullOpenFinalizeSheet = Notification.Name("com.lee.focuscull.openFinalizeSheet")
    static let focusCullZoomToFocusPoint = Notification.Name("focusCull.zoomToFocusPoint")
    static let focusCullToggleFocusOverlay = Notification.Name("focusCull.toggleFocusOverlay")
    static let focusCullToggleHeatmap = Notification.Name("focusCull.toggleHeatmap")
    static let focusCullToggleCompareSync = Notification.Name("focusCull.toggleCompareSync")
}

// MARK: - AppDelegate（关闭主窗口常驻菜单栏、支持 Dock/菜单栏重新唤起）

@MainActor
public final class AppDelegate: NSObject, NSApplicationDelegate {
    /// 由 SwiftUI 场景注入的打开主窗口闭包（即使主窗口已关闭也可唤起）
    var openMainWindowHandler: (() -> Void)?

    public func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleOpenMainWindowNotification),
            name: .focusCullOpenMainWindow,
            object: nil
        )
    }

    public func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    public func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag {
            activateOrOpenMainWindow()
        } else {
            NSApp.activate(ignoringOtherApps: true)
        }
        return true
    }

    @objc private func handleOpenMainWindowNotification() {
        activateOrOpenMainWindow()
    }

    public func activateOrOpenMainWindow() {
        NSApp.activate(ignoringOtherApps: true)

        if let existing = NSApp.windows.first(where: { window in
            window.identifier?.rawValue.contains("main") == true
                || (window.title == "FocusCull" && window.canBecomeMain)
        }) {
            if existing.isMiniaturized {
                existing.deminiaturize(nil)
            }
            existing.makeKeyAndOrderFront(nil)
            return
        }

        openMainWindowHandler?()
    }
}

// MARK: - 应用主入口

@main
struct FocusCullApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var model = AppModel()

    var body: some Scene {
        Window("FocusCull", id: "main") {
            MainWindowRoot(appDelegate: appDelegate)
                .environmentObject(model)
                .frame(minWidth: 1120, minHeight: 720)
                .preferredColorScheme(model.settings.appearance.colorScheme)
                .tint(model.settings.theme.accentColor)
        }
        .defaultSize(width: 1380, height: 880)
        .windowStyle(.titleBar)
        .windowToolbarStyle(.unified)
        .commands {
            FocusCullCommands(model: model, appDelegate: appDelegate)
        }

        Settings {
            SettingsRoot()
                .environmentObject(model)
                .preferredColorScheme(model.settings.appearance.colorScheme)
                .tint(model.settings.theme.accentColor)
        }

        MenuBarExtra("FocusCull", systemImage: "camera.aperture") {
            MenuBarRoot(appDelegate: appDelegate)
                .environmentObject(model)
                .preferredColorScheme(model.settings.appearance.colorScheme)
                .tint(model.settings.theme.accentColor)
        }
        .menuBarExtraStyle(.window)
    }
}

// MARK: - 场景桥接视图

private struct MainWindowRoot: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.openWindow) private var openWindow
    let appDelegate: AppDelegate

    var body: some View {
        MainView()
            .onAppear {
                registerOpenHandler()
                syncNSAppearance(model.settings.appearance)
            }
            .onChange(of: model.settings.appearance) { _, newValue in
                syncNSAppearance(newValue)
            }
    }

    private func registerOpenHandler() {
        appDelegate.openMainWindowHandler = {
            openWindow(id: "main")
            NSApp.activate(ignoringOtherApps: true)
        }
    }
}

private struct SettingsRoot: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        SettingsView()
            .onAppear {
                syncNSAppearance(model.settings.appearance)
            }
            .onChange(of: model.settings.appearance) { _, newValue in
                syncNSAppearance(newValue)
            }
    }
}

private struct MenuBarRoot: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.openWindow) private var openWindow
    let appDelegate: AppDelegate

    var body: some View {
        MenuBarPopoverView()
            .onAppear {
                if appDelegate.openMainWindowHandler == nil {
                    appDelegate.openMainWindowHandler = {
                        openWindow(id: "main")
                        NSApp.activate(ignoringOtherApps: true)
                    }
                }
                syncNSAppearance(model.settings.appearance)
            }
            .onChange(of: model.settings.appearance) { _, newValue in
                syncNSAppearance(newValue)
            }
    }
}

@MainActor
private func syncNSAppearance(_ mode: AppearanceMode) {
    switch mode {
    case .system:
        NSApp.appearance = nil
    case .light:
        NSApp.appearance = NSAppearance(named: .aqua)
    case .dark:
        NSApp.appearance = NSAppearance(named: .darkAqua)
    }
}

// MARK: - 全局菜单栏与快捷键（所有核心打标与导航快捷键均在菜单栏可见）

private struct FocusCullCommands: Commands {
    @ObservedObject var model: AppModel
    @ObservedObject private var focusGuard = KeyboardFocusGuard.shared
    let appDelegate: AppDelegate

    private var singleKeyDisabled: Bool {
        model.photos.isEmpty
            || model.showingAlert
            || model.showingTrashConfirm
            || model.showingPermanentDeleteConfirm
            || model.showingFinalizeSheet
            || !focusGuard.allowsSingleKeyShortcuts
    }

    var body: some Commands {
        // 文件菜单
        CommandGroup(replacing: .newItem) {
            Button("打开文件夹…") {
                appDelegate.activateOrOpenMainWindow()
                model.openFolderPanel()
            }
            .keyboardShortcut("o", modifiers: .command)

            Button("追加照片…") {
                appDelegate.activateOrOpenMainWindow()
                model.openAppendFilesPanel()
            }
            .keyboardShortcut("o", modifiers: [.command, .shift])

            Button("追加文件夹…") {
                appDelegate.activateOrOpenMainWindow()
                model.openAppendFolderPanel()
            }
            .keyboardShortcut("o", modifiers: [.command, .option])

            Divider()

            Button("重新扫描当前批次") {
                model.rescanCurrentBatch()
            }
            .keyboardShortcut("r", modifiers: .command)
            .disabled((model.folderURL == nil && model.photos.isEmpty) || model.isScanning)

            Divider()

            Button("完成选片…") {
                NotificationCenter.default.post(name: .focusCullOpenFinalizeSheet, object: nil)
            }
            .keyboardShortcut("e", modifiers: [.command, .shift])
            .disabled(model.photos.isEmpty || model.isScanning)

            Button("导出分析报告 CSV…") {
                model.exportAnalysisReportCSV()
            }
            .disabled(model.photos.isEmpty)
        }

        // 编辑菜单：撤销/重做 + 全选/取消选择
        CommandGroup(replacing: .undoRedo) {
            Button("撤销选片操作") {
                model.undo()
            }
            .keyboardShortcut("z", modifiers: .command)
            .disabled(!model.canUndo)

            Button("重做选片操作") {
                model.redo()
            }
            .keyboardShortcut("z", modifiers: [.command, .shift])
            .disabled(!model.canRedo)
        }

        CommandGroup(after: .pasteboard) {
            Divider()

            Button("全选当前列表") {
                model.selectAllVisible()
            }
            .keyboardShortcut("a", modifiers: .command)
            .disabled(model.filteredPhotos.isEmpty)

            Button("取消选择") {
                model.clearSelection()
            }
            .keyboardShortcut("a", modifiers: [.command, .shift])
            .disabled(model.selectedURLs.isEmpty)
        }

        // 视图菜单：网格/检片/比较 + 侧栏/检查器 + 缩略图缩放
        CommandGroup(after: .sidebar) {
            Divider()

            Button("网格视图") {
                model.viewMode = .grid
            }
            .keyboardShortcut("1", modifiers: .command)

            Button("检片视图") {
                if model.currentURL == nil {
                    model.currentURL = model.selectedURLs.first ?? model.filteredPhotos.first?.url
                }
                model.viewMode = .loupe
            }
            .keyboardShortcut("2", modifiers: .command)
            .disabled(model.filteredPhotos.isEmpty)

            Button("比较视图") {
                model.enterCompare()
            }
            .keyboardShortcut("3", modifiers: .command)
            .disabled(model.filteredPhotos.isEmpty)

            Divider()

            Button("显示/隐藏左侧筛选栏") {
                NotificationCenter.default.post(name: .focusCullToggleSidebar, object: nil)
            }
            .keyboardShortcut("s", modifiers: [.command, .option])

            Button("显示/隐藏右侧检查器") {
                NotificationCenter.default.post(name: .focusCullToggleInspector, object: nil)
            }
            .keyboardShortcut("i", modifiers: [.command, .option])

            Divider()

            Button("放大缩略图") {
                CullKeyboardActions.adjustThumbnailWidth(delta: 24, in: model)
            }
            .keyboardShortcut("+", modifiers: .command)

            Button("缩小缩略图") {
                CullKeyboardActions.adjustThumbnailWidth(delta: -24, in: model)
            }
            .keyboardShortcut("-", modifiers: .command)

            Divider()

            Button(model.burstsCollapsed ? "展开全部连拍组" : "折叠连拍组") {
                model.burstsCollapsed.toggle()
            }
            .keyboardShortcut("g", modifiers: .command)
            .disabled(model.bursts.isEmpty)

            Button("显示主窗口") {
                appDelegate.activateOrOpenMainWindow()
            }
        }

        // 选片菜单：所有单键打标与导航快捷键一目了然
        CommandMenu("选片") {
            Button("标记为留用") {
                CullKeyboardActions.applyFlag(.pick, in: model)
            }
            .keyboardShortcut("p", modifiers: [])
            .disabled(singleKeyDisabled)

            Button("标记为剔除") {
                CullKeyboardActions.applyFlag(.reject, in: model)
            }
            .keyboardShortcut("x", modifiers: [])
            .disabled(singleKeyDisabled)

            Button("清除留废旗标") {
                CullKeyboardActions.applyFlag(.none, in: model)
            }
            .keyboardShortcut("u", modifiers: [])
            .disabled(singleKeyDisabled)

            Divider()

            Menu("星级评分") {
                Button("清除星级") {
                    CullKeyboardActions.applyRating(0, in: model)
                }
                .keyboardShortcut("0", modifiers: [])
                .disabled(singleKeyDisabled)

                ForEach(1...5, id: \.self) { stars in
                    Button(String(repeating: "★", count: stars) + "（\(stars) 星）") {
                        CullKeyboardActions.applyRating(stars, in: model)
                    }
                    .keyboardShortcut(KeyEquivalent(Character("\(stars)")), modifiers: [])
                    .disabled(singleKeyDisabled)
                }
            }

            Menu("色标") {
                Button("红色标签") {
                    CullKeyboardActions.applyColor(.red, in: model)
                }
                .keyboardShortcut("6", modifiers: [])
                .disabled(singleKeyDisabled)

                Button("黄色标签") {
                    CullKeyboardActions.applyColor(.yellow, in: model)
                }
                .keyboardShortcut("7", modifiers: [])
                .disabled(singleKeyDisabled)

                Button("绿色标签") {
                    CullKeyboardActions.applyColor(.green, in: model)
                }
                .keyboardShortcut("8", modifiers: [])
                .disabled(singleKeyDisabled)

                Button("蓝色标签") {
                    CullKeyboardActions.applyColor(.blue, in: model)
                }
                .keyboardShortcut("9", modifiers: [])
                .disabled(singleKeyDisabled)

                Divider()

                Button("紫色标签") {
                    CullKeyboardActions.applyColor(.purple, in: model)
                }
                .disabled(singleKeyDisabled)

                Button("清除色标") {
                    CullKeyboardActions.applyColor(.none, in: model)
                }
                .disabled(singleKeyDisabled)
            }

            Divider()

            Button("上一张") {
                model.navigate(.previous)
            }
            .keyboardShortcut(.leftArrow, modifiers: [])
            .disabled(singleKeyDisabled)

            Button("下一张") {
                model.navigate(.next)
            }
            .keyboardShortcut(.rightArrow, modifiers: [])
            .disabled(singleKeyDisabled)

            Button("上一连拍组") {
                model.navigate(.previousBurst)
            }
            .keyboardShortcut(.upArrow, modifiers: [])
            .disabled(singleKeyDisabled)

            Button("下一连拍组") {
                model.navigate(.nextBurst)
            }
            .keyboardShortcut(.downArrow, modifiers: [])
            .disabled(singleKeyDisabled)

            Divider()

            Button("切换检片视图") {
                CullKeyboardActions.toggleLoupeMode(in: model)
            }
            .keyboardShortcut(.space, modifiers: [])
            .disabled(singleKeyDisabled)

            Button("放大到合焦点 100%") {
                NotificationCenter.default.post(name: .focusCullZoomToFocusPoint, object: nil)
            }
            .keyboardShortcut("z", modifiers: [])
            .disabled(singleKeyDisabled)

            Button("比较当前与下一张 / 多选") {
                CullKeyboardActions.toggleCompareMode(in: model)
            }
            .keyboardShortcut("c", modifiers: [])
            .disabled(singleKeyDisabled)

            Button("切换合焦框叠加") {
                NotificationCenter.default.post(name: .focusCullToggleFocusOverlay, object: nil)
            }
            .keyboardShortcut("f", modifiers: [])
            .disabled(singleKeyDisabled || model.viewMode == .grid)

            Button("切换合焦热力图") {
                NotificationCenter.default.post(name: .focusCullToggleHeatmap, object: nil)
            }
            .keyboardShortcut("h", modifiers: [])
            .disabled(singleKeyDisabled || model.viewMode == .grid)

            Button("锁定/解锁比较同步缩放") {
                NotificationCenter.default.post(name: .focusCullToggleCompareSync, object: nil)
            }
            .keyboardShortcut("l", modifiers: [])
            .disabled(singleKeyDisabled || model.viewMode != .compare)

            Button("返回网格视图") {
                model.viewMode = .grid
            }
            .keyboardShortcut(.escape, modifiers: [])
            .disabled(singleKeyDisabled || model.viewMode == .grid)

            Divider()

            Button("按 AI 建议预标记…") {
                model.applyAISuggestions()
            }
            .disabled(model.photos.isEmpty || model.isScanning)

            Button("在 Finder 中显示") {
                model.revealSelectedInFinder()
            }
            .keyboardShortcut("r", modifiers: [.command, .shift])
            .disabled(model.selectedURLs.isEmpty && model.currentURL == nil && model.folderURL == nil)
        }
    }
}
