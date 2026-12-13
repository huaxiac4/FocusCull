# FocusCull 本地工程架构与开发约定

本文档面向本地开发者与自动化代理，说明 FocusCull 的模块划分、构建与测试命令以及代码规范。

---

## 1. 模块架构

工程基于 Swift Package Manager（`swift-tools-version: 6.0`，统一采用 `.swiftLanguageMode(.v5)`，最低目标平台 `macOS 14.0`），同时支持通过脚本生成标准 `FocusCull.xcodeproj`：

- **`Sources/FocusCullCore/`**（静态库 / 模块 `FocusCullCore`）
  - 纯算法与数据处理层，不依赖 SwiftUI：
  - `Models.swift`：核心数据模型（`PhotoAnalysis`、`FocusAnalyzerOptions`、`PhotoSubject`、`SensitivityPreset` 等）。
  - `PhotoScanner.swift`：目录遍历、支持格式过滤与去重。
  - `ImageDecoder.swift`：基于 ImageIO 的高效降采样解码与 EXIF 读取（支持 RAW/HEIC/HIF/JPEG/PNG/TIFF）。
  - `MetalFocusEngine.swift`：Metal Compute 锐度与方向梯度计算，自动回退 CPU。
  - `FocusBlockScoring.swift`：分块局部峰值汇总、合焦框定位与基于缓存分块的瞬时重算。
  - `VisionSubjectAnalyzer.swift`：Apple Vision 离线主体检测。
  - `FocusAnalyzer.swift`：单张照片分析管线入口。
  - `BatchScorer.swift`：批次 `p90` 归一化与自适应阈值计算。
- **`Sources/FocusCull/`**（macOS SwiftUI App）
  - `FocusCullApp.swift`：应用入口、`AppDelegate`（关闭主窗口常驻菜单栏）、主窗口/设置/菜单栏场景与全局快捷键。
  - `State/AppModel.swift`：`@MainActor ObservableObject` 全局状态管理、并发任务调度、文件删除、持久化设置与操作日志。
  - `Models/`：`AppTypes.swift`（UI 模型、主题、设置结构体）、`ThumbnailCache.swift`（异步缩略图缓存）。
  - `Theme/GlassDesignSystem.swift`：Liquid Glass 材质适配、语义状态色与氛围光晕背景。
  - `Utilities/CSVExporter.swift`：UTF-8 BOM CSV 报告与日志导出。
  - `Views/`：界面视图组件（`MainView`、`HeaderBarView`、`FilterBarView`、`PhotoGridView`、`PreviewOverlayView`、`SettingsView`、`MenuBarPopoverView` 等）。
- **`Sources/FocusCullTool/`**（命令行工具 `focuscull-tool`）
  - `main.swift`：复用 `FocusCullCore` 的命令行批量分析与 CSV 导出工具。
- **`Tests/FocusCullCoreTests/`**
  - 核心算法的单元测试（清晰/模糊图像区分、批次归一化、缓存重算、扫描过滤等）。

---

## 2. 本地构建、测试与打包命令

### 单元测试
```bash
swift test
```

### Debug 构建与运行
```bash
swift build
swift run FocusCull
swift run focuscull-tool --help
```

### 生成应用图标
```bash
swift scripts/generate_icon.swift
# 输出：Resources/AppIcon.icns
```

### 生成 / 更新 Xcode 工程
```bash
python3 scripts/generate_xcodeproj.py
# 输出：FocusCull.xcodeproj/project.pbxproj 及 FocusCull.xcscheme
```

### 打包 Release App Bundle（Universal: arm64 + x86_64）
```bash
./scripts/build_app.sh
# 输出：dist/release/FocusCull.app 与 dist/release/focuscull-tool
```

---

## 3. 开发约定

1. **Swift 语言与并发**：
   - 保持 Swift 5 语言模式兼容，UI 状态统一隔离在 `@MainActor`，图像解码与分析工作放至后台并发 `TaskGroup`（并发度限制 `2...8`）。
2. **离线与隐私**：
   - 所有图像分析与主体识别必须完全离线执行，禁止引入第三方网络依赖或遥测上报。
3. **视觉与交互一致性**：
   - 语义状态色固定使用 `FocusSemanticColors`（合焦绿 / 疑似失焦琥珀 / 失败红），不随主题色变化。
   - 所有窗口场景（主窗口、设置窗口、菜单栏弹窗）均需同步 `model.settings.appearance.colorScheme` 与 `.tint(model.settings.theme.accentColor)`。
4. **安全文件操作**：
   - 默认删除行为必须是 `FileManager.default.trashItem`（移到废纸篓）；永久删除必须经过明确二次确认。
5. **工程文件同步**：
   - 新增或删除 `.swift` 源文件后，运行 `python3 scripts/generate_xcodeproj.py` 同步更新 `FocusCull.xcodeproj`。
