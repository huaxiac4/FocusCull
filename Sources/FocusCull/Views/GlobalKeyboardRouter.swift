import AppKit
import FocusCullCore
import Foundation
import SwiftUI

// MARK: - 键盘焦点守卫（区分主窗口就绪态与文本框编辑态，避免单键快捷键误抢文本输入）

@MainActor
public final class KeyboardFocusGuard: ObservableObject {
    public static let shared = KeyboardFocusGuard()

    /// 当存在可编辑文本框获得焦点，或模态收尾面板弹出时为 true
    @Published public var isTextInputFocused: Bool = false
    @Published public var isModalSheetPresented: Bool = false
    @Published public var isMainWindowKey: Bool = true

    private var observers: [NSObjectProtocol] = []

    private init() {
        let nc = NotificationCenter.default
        observers.append(
            nc.addObserver(forName: NSWindow.didBecomeKeyNotification, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in
                    self?.refreshKeyWindowState()
                }
            }
        )
        observers.append(
            nc.addObserver(forName: NSWindow.didResignKeyNotification, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in
                    self?.refreshKeyWindowState()
                }
            }
        )
    }

    public func refreshKeyWindowState() {
        guard let keyWindow = NSApp.keyWindow else {
            isMainWindowKey = false
            return
        }
        let isMain = (keyWindow.identifier?.rawValue.contains("main") == true)
            || (keyWindow.title == "FocusCull" && keyWindow.canBecomeMain)
        isMainWindowKey = isMain
    }

    /// 实时检测当前是否处于可编辑文本框输入中
    public var isEditingTextNow: Bool {
        if isTextInputFocused { return true }
        if let responder = NSApp.keyWindow?.firstResponder {
            if let textView = responder as? NSTextView, textView.isEditable {
                return true
            }
            if responder is NSTextField {
                return true
            }
        }
        return false
    }

    /// 实时检测当前是否存在任何系统/应用级弹窗（Sheet / Alert / ConfirmationDialog / Modal Panel）
    public var hasActiveModalOrSheet: Bool {
        if isModalSheetPresented { return true }
        if NSApp.modalWindow != nil { return true }
        if let keyWindow = NSApp.keyWindow, keyWindow.attachedSheet != nil {
            return true
        }
        return false
    }

    /// 菜单栏单键快捷键是否允许响应（实时校验文本框焦点与弹窗状态）
    public var allowsSingleKeyShortcuts: Bool {
        isMainWindowKey && !isEditingTextNow && !hasActiveModalOrSheet
    }
}

// MARK: - 统一选片键盘动作分发器（菜单栏点击与全局键盘共用同一套逻辑，杜绝重复与分歧）

@MainActor
public enum CullKeyboardActions {
    /// 获取当前打标作用的目标 URL 列表：
    /// - 比较视图 (.compare)：仅作用于活动格 `model.currentURL`（不自动跳下一张）
    /// - 检片视图 (.loupe)：作用于 `model.currentURL`
    /// - 网格视图 (.grid)：若有多选则作用于多选集合，否则作用于 `model.currentURL`
    public static func markTargets(in model: AppModel) -> [URL] {
        switch model.viewMode {
        case .compare, .loupe:
            if let current = model.currentURL {
                return [current]
            }
            return Array(model.selectedURLs)
        case .grid:
            if !model.selectedURLs.isEmpty {
                return Array(model.selectedURLs)
            }
            if let current = model.currentURL {
                return [current]
            }
            if let first = model.filteredPhotos.first?.url {
                return [first]
            }
            return []
        }
    }

    public static func applyFlag(_ flag: PickFlag, in model: AppModel) {
        let targets = markTargets(in: model)
        guard !targets.isEmpty else { return }
        model.setFlag(flag, for: targets)
    }

    public static func applyRating(_ rating: Int, in model: AppModel) {
        let targets = markTargets(in: model)
        guard !targets.isEmpty else { return }
        model.setRating(rating, for: targets)
    }

    public static func applyColor(_ color: ColorLabel, in model: AppModel) {
        let targets = markTargets(in: model)
        guard !targets.isEmpty else { return }
        model.setColor(color, for: targets)
    }

    public static func toggleLoupeMode(in model: AppModel) {
        guard !model.filteredPhotos.isEmpty else { return }
        if model.viewMode == .loupe {
            model.viewMode = .grid
        } else {
            if model.currentURL == nil {
                model.currentURL = model.selectedURLs.first ?? model.filteredPhotos.first?.url
            }
            model.viewMode = .loupe
        }
    }

    public static func toggleCompareMode(in model: AppModel) {
        guard !model.filteredPhotos.isEmpty else { return }
        model.toggleCompareMode()
    }

    public static func adjustThumbnailWidth(delta: Double, in model: AppModel) {
        let next = min(max(model.settings.thumbnailWidth + delta, 140), 360)
        model.settings.thumbnailWidth = next
    }
}

// MARK: - 全局唯一键盘监听控制器（挂载于 MainView，onDisappear 严格释放，不与 ui-loupe 重复监听）

@MainActor
public final class GlobalKeyboardController {
    private var monitor: Any?

    public init() {}

    deinit {
        if let monitor {
            NSEvent.removeMonitor(monitor)
        }
    }

    public func install(
        model: AppModel,
        gridColumnCount: @escaping () -> Int,
        isModalPresented: @escaping () -> Bool
    ) {
        uninstall()

        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self, weak model] event in
            guard let model else { return event }

            // 1. 仅在主窗口为 keyWindow 时响应，避免干扰设置窗口或打开/保存面板
            guard let keyWindow = NSApp.keyWindow,
                  (keyWindow.identifier?.rawValue.contains("main") == true
                    || (keyWindow.title == "FocusCull" && keyWindow.canBecomeMain)) else {
                return event
            }

            // 2. 放行带 Cmd / Ctrl / Option 的快捷键（交给 FocusCullCommands 统一处理，杜绝重复触发）
            let disallowed: NSEvent.ModifierFlags = [.command, .control, .option]
            if !event.modifierFlags.intersection(disallowed).isEmpty {
                return event
            }

            // 3. 若模态收尾面板、警告框或确认框弹出，一律放行给系统弹窗处理
            if isModalPresented()
                || KeyboardFocusGuard.shared.hasActiveModalOrSheet
                || model.showingAlert
                || model.showingTrashConfirm
                || model.showingPermanentDeleteConfirm {
                return event
            }

            // 4. 若可编辑文本框获得焦点，一律放行不拦截
            if KeyboardFocusGuard.shared.isEditingTextNow {
                return event
            }

            let keyCode = event.keyCode
            let chars = event.charactersIgnoringModifiers?.lowercased() ?? ""

            let handled = MainActor.assumeIsolated { () -> Bool in
                guard !model.photos.isEmpty || keyCode == 53 else {
                    return false
                }

                // 特殊功能键（keyCode）
                switch keyCode {
                case 53: // Esc：返回网格视图
                    if model.viewMode != .grid {
                        model.viewMode = .grid
                        return true
                    }
                    if !model.selectedURLs.isEmpty {
                        model.clearSelection()
                        return true
                    }
                    return false

                case 49: // Space：网格 ↔ 检片切换
                    CullKeyboardActions.toggleLoupeMode(in: model)
                    return true

                case 36, 76: // Return / Enter：从网格进入检片
                    if model.viewMode == .grid, !model.filteredPhotos.isEmpty {
                        if model.currentURL == nil {
                            model.currentURL = model.selectedURLs.first ?? model.filteredPhotos.first?.url
                        }
                        model.viewMode = .loupe
                        return true
                    }
                    return false

                case 123: // ← 上一张
                    model.navigate(.previous)
                    return true

                case 124: // → 下一张
                    model.navigate(.next)
                    return true

                case 126: // ↑ 检片模式切换上一连拍组；网格模式向上移动一行
                    if model.viewMode == .loupe {
                        model.navigate(.previousBurst)
                    } else if model.viewMode == .grid {
                        self?.moveGridVertically(byRows: -1, columnCount: max(1, gridColumnCount()), in: model)
                    } else {
                        model.navigate(.previousBurst)
                    }
                    return true

                case 125: // ↓ 检片模式切换下一连拍组；网格模式向下移动一行
                    if model.viewMode == .loupe {
                        model.navigate(.nextBurst)
                    } else if model.viewMode == .grid {
                        self?.moveGridVertically(byRows: 1, columnCount: max(1, gridColumnCount()), in: model)
                    } else {
                        model.navigate(.nextBurst)
                    }
                    return true

                default:
                    break
                }

                // 单字符选片与检片快捷键（大小写不敏感）
                switch chars {
                case "p":
                    CullKeyboardActions.applyFlag(.pick, in: model)
                    return true
                case "x":
                    CullKeyboardActions.applyFlag(.reject, in: model)
                    return true
                case "u":
                    CullKeyboardActions.applyFlag(.none, in: model)
                    return true
                case "0":
                    CullKeyboardActions.applyRating(0, in: model)
                    return true
                case "1":
                    CullKeyboardActions.applyRating(1, in: model)
                    return true
                case "2":
                    CullKeyboardActions.applyRating(2, in: model)
                    return true
                case "3":
                    CullKeyboardActions.applyRating(3, in: model)
                    return true
                case "4":
                    CullKeyboardActions.applyRating(4, in: model)
                    return true
                case "5":
                    CullKeyboardActions.applyRating(5, in: model)
                    return true
                case "6":
                    CullKeyboardActions.applyColor(.red, in: model)
                    return true
                case "7":
                    CullKeyboardActions.applyColor(.yellow, in: model)
                    return true
                case "8":
                    CullKeyboardActions.applyColor(.green, in: model)
                    return true
                case "9":
                    CullKeyboardActions.applyColor(.blue, in: model)
                    return true
                case "z":
                    // 若在网格按 Z，使用 AppModel 零竞态状态标记进入检片，由 LoupeView 在图与视口就绪后直接放大至合焦点
                    if model.viewMode == .grid, !model.filteredPhotos.isEmpty {
                        let targetURL = model.currentURL ?? model.selectedURLs.first ?? model.filteredPhotos.first?.url
                        if let targetURL {
                            model.openLoupeAndZoomToFocus(for: targetURL)
                        }
                    } else {
                        NotificationCenter.default.post(name: .focusCullZoomToFocusPoint, object: nil)
                    }
                    return true
                case "c":
                    CullKeyboardActions.toggleCompareMode(in: model)
                    return true
                case "f":
                    if model.viewMode != .grid {
                        NotificationCenter.default.post(name: .focusCullToggleFocusOverlay, object: nil)
                        return true
                    }
                    return false
                case "h":
                    if model.viewMode != .grid {
                        NotificationCenter.default.post(name: .focusCullToggleHeatmap, object: nil)
                        return true
                    }
                    return false
                case "l":
                    if model.viewMode == .compare {
                        NotificationCenter.default.post(name: .focusCullToggleCompareSync, object: nil)
                        return true
                    }
                    return false
                default:
                    return false
                }
            }

            return handled ? nil : event
        }
    }

    public func uninstall() {
        if let monitor {
            NSEvent.removeMonitor(monitor)
            self.monitor = nil
        }
    }

    private func moveGridVertically(byRows deltaRows: Int, columnCount: Int, in model: AppModel) {
        let list = model.filteredPhotos
        guard !list.isEmpty else { return }
        guard let current = model.currentURL,
              let idx = list.firstIndex(where: { $0.url == current }) else {
            let first = list[0].url
            model.currentURL = first
            model.selectedURLs = [first]
            return
        }
        let targetIdx = min(max(0, idx + deltaRows * columnCount), list.count - 1)
        let targetURL = list[targetIdx].url
        model.currentURL = targetURL
        model.selectedURLs = [targetURL]
    }
}
