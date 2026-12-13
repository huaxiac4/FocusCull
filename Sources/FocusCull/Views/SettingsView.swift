import FocusCullCore
import SwiftUI

// MARK: - 偏好设置窗口（选片工作流 · 分析引擎 · 外观与画布 · 操作记录 · 关于）

public struct SettingsView: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.colorScheme) private var colorScheme

    @State private var selectedTab: SettingsTab = .culling
    @State private var showingClearLogsConfirm: Bool = false
    @State private var showingResetAllConfirm: Bool = false
    @State private var logSearchText: String = ""
    @State private var selectedLogCategory: OperationLogCategory? = nil
    @FocusState private var isSearchFieldFocused: Bool

    public init() {}

    private enum SettingsTab: String, CaseIterable, Identifiable {
        case culling
        case analysis
        case appearance
        case logs
        case about

        var id: String { rawValue }

        var title: String {
            switch self {
            case .culling: return "选片"
            case .analysis: return "分析"
            case .appearance: return "外观"
            case .logs: return "记录"
            case .about: return "关于"
            }
        }

        var icon: String {
            switch self {
            case .culling: return "flag"
            case .analysis: return "camera.metering.center.weighted"
            case .appearance: return "paintpalette"
            case .logs: return "clock.arrow.circlepath"
            case .about: return "info.circle"
            }
        }
    }

    private static let logDateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "MM-dd HH:mm:ss"
        return f
    }()

    private var appVersionText: String {
        let shortVersion = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "2.0.0"
        return "v\(shortVersion)"
    }

    private var filteredLogs: [OperationLogEntry] {
        let query = logSearchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return model.operationLogs.filter { entry in
            if let selectedLogCategory, entry.category != selectedLogCategory {
                return false
            }
            if query.isEmpty { return true }
            return entry.action.lowercased().contains(query)
                || entry.detail.lowercased().contains(query)
                || entry.category.rawValue.lowercased().contains(query)
        }
    }

    public var body: some View {
        ZStack {
            NeutralCanvasBackground(whiteLevel: model.settings.backdropGray.brightness)

            HStack(spacing: 0) {
                sidebarView
                HairlineDivider(axis: .vertical)
                contentAreaView
            }
        }
        .frame(width: 680, height: 600)
        .tint(model.settings.theme.accentColor)
        .preferredColorScheme(model.settings.appearance.colorScheme)
        .onChange(of: isSearchFieldFocused) { _, focused in
            KeyboardFocusGuard.shared.isTextInputFocused = focused
        }
        .onDisappear {
            KeyboardFocusGuard.shared.isTextInputFocused = false
        }
        .alert("确认清空全部操作记录？", isPresented: $showingClearLogsConfirm) {
            Button("清空记录", role: .destructive) {
                model.clearOperationLogs()
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("将删除本地保存的 \(model.operationLogs.count) 条操作日志，此操作不可撤销。")
        }
        .alert("确认恢复全部默认设置？", isPresented: $showingResetAllConfirm) {
            Button("恢复默认", role: .destructive) {
                model.settings.resetAllDefaults()
                model.showToast("已恢复全部默认设置", icon: "arrow.counterclockwise", tint: model.settings.theme.accentColor)
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("选片、分析与外观选项将重置为默认值。")
        }
    }

    // MARK: - 左侧导航栏

    private var sidebarView: some View {
        let accent = model.settings.theme.accentColor
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 9) {
                FocusCullLogoView(theme: model.settings.theme, size: 28)
                VStack(alignment: .leading, spacing: 1) {
                    Text("FocusCull")
                        .font(.system(size: 13, weight: .semibold))
                    Text("偏好设置")
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 10)
            .padding(.bottom, 10)

            ForEach(SettingsTab.allCases) { tab in
                let isSelected = selectedTab == tab
                Button {
                    selectedTab = tab
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: tab.icon)
                            .font(.system(size: 12, weight: isSelected ? .semibold : .regular))
                            .foregroundStyle(isSelected ? accent : .secondary)
                            .frame(width: 16)
                        Text(tab.title)
                            .font(.system(size: 12.5, weight: isSelected ? .semibold : .regular))
                            .foregroundStyle(isSelected ? .primary : .secondary)
                        Spacer()
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 7)
                    .background(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(isSelected ? accent.opacity(0.16) : Color.clear)
                    )
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }

            Spacer()

            HStack(spacing: 5) {
                Circle()
                    .fill(MetalFocusEngine.shared.isAvailable ? FocusSemanticColors.sharp : FocusSemanticColors.soft)
                    .frame(width: 6, height: 6)
                Text(MetalFocusEngine.shared.isAvailable ? "Metal 就绪" : "CPU 模式")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                Spacer()
                Text(appVersionText)
                    .font(.system(size: 10.5).monospacedDigit())
                    .foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 8)
        }
        .padding(14)
        .frame(width: 162)
        .background(Color.primary.opacity(colorScheme == .dark ? 0.03 : 0.02))
    }

    // MARK: - 右侧内容区

    private var contentAreaView: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                switch selectedTab {
                case .culling: cullingTab
                case .analysis: analysisTab
                case .appearance: appearanceTab
                case .logs: logsTab
                case .about: aboutTab
                }
            }
            .padding(22)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - 1. 选片与通用

    private var cullingTab: some View {
        VStack(alignment: .leading, spacing: 14) {
            sectionHeader(title: "选片工作流", subtitle: "配置打标跳转、连拍分组间隔与默认收尾行为")

            settingsCard(title: "打标与连拍分组") {
                toggleRow(
                    title: "打标后自动跳到下一张",
                    subtitle: "按 P / X / U 或 1–5 评分后自动前进到下一帧（比较视图中保持当前帧）",
                    isOn: $model.settings.autoAdvanceAfterMark
                )

                HairlineDivider()

                sliderRow(
                    title: "连拍间隔阈值",
                    subtitle: "相邻照片拍摄时间间隔小于等于此值时自动归为同一连拍组",
                    valueText: String(format: "%.1f 秒", model.settings.burstMaxGap),
                    value: $model.settings.burstMaxGap,
                    range: 0.2...3.0,
                    step: 0.1
                )
            }

            settingsCard(title: "收尾与文件安全") {
                HStack(alignment: .center, spacing: 12) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("默认收尾动作")
                            .font(.system(size: 12.5, weight: .medium))
                        Text("按 ⌘⇧E 打开收尾面板时的默认预选方式")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Picker("默认收尾动作", selection: $model.settings.defaultFinalizeAction) {
                        ForEach(CullFinalizeAction.allCases) { action in
                            Text(action.title).tag(action)
                        }
                    }
                    .labelsHidden()
                    .frame(width: 196)
                }

                HairlineDivider()

                toggleRow(
                    title: "同步处理同名 RAW + JPEG 伴随文件",
                    subtitle: "移动或删除剔除照片时，一并移动同目录同名伴随图像",
                    isOn: $model.settings.moveCompanionFiles
                )

                HairlineDivider()

                toggleRow(
                    title: "同步处理 .xmp 旁注文件",
                    subtitle: "移动剔除照片时一并携带对应的 .xmp 文件",
                    isOn: $model.settings.moveXMPSidecars
                )
            }

            settingsCard(title: "目录扫描与启动") {
                toggleRow(
                    title: "扫描时包含子文件夹",
                    subtitle: "递归扫描所选目录下的全部嵌套目录",
                    isOn: $model.settings.includeSubfolders
                )

                HairlineDivider()

                toggleRow(
                    title: "启动时自动恢复上次打开的文件夹",
                    subtitle: "重新打开 FocusCull 时自动载入上次选片目录",
                    isOn: $model.settings.restoreLastFolderOnLaunch
                )

                HairlineDivider()

                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("恢复出厂默认设置")
                            .font(.system(size: 12.5, weight: .medium))
                        Text("重置所有偏好选项，不影响已保存的选片标记与日志")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("恢复默认…", role: .destructive) {
                        showingResetAllConfirm = true
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
            }
        }
    }

    // MARK: - 2. 分析引擎

    private var analysisTab: some View {
        let metalAvailable = MetalFocusEngine.shared.isAvailable
        return VStack(alignment: .leading, spacing: 14) {
            sectionHeader(title: "合焦分析引擎", subtitle: "配置 Metal GPU、Vision 主体识别与局部清晰度权重")

            settingsCard(title: "硬件加速与精度") {
                toggleRow(
                    title: "启用 Metal GPU 加速（\(metalAvailable ? MetalFocusEngine.shared.deviceName : "不可用")）",
                    subtitle: "并行计算分块二阶导数清晰度与方向性指标",
                    isOn: $model.settings.useMetal
                )

                HairlineDivider()

                toggleRow(
                    title: "启用 Vision 主体识别",
                    subtitle: "自动识别鸟类、野生动物、飞机等主体并优先评估主体区域合焦",
                    isOn: $model.settings.enableSubjectDetection
                )

                HairlineDivider()

                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("分析精度")
                            .font(.system(size: 12.5, weight: .medium))
                        Text("分析时缩放的最长边像素")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Picker("分析精度", selection: $model.settings.precision) {
                        ForEach(AnalysisPrecision.allCases) { p in
                            Text(p.title).tag(p)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .frame(width: 248)
                }
            }

            settingsCard(title: "权重与判定灵敏度") {
                sliderRow(
                    title: "主体优先权重",
                    subtitle: "AI 主体框清晰度在综合评分中的占比",
                    valueText: "\(Int(round(model.settings.subjectFocusWeight * 100)))%",
                    value: $model.settings.subjectFocusWeight,
                    range: 0...1,
                    step: 0.05
                )

                HairlineDivider()

                sliderRow(
                    title: "方向模糊惩罚权重",
                    subtitle: "抑制单方向运动拖影与手抖造成的虚高得分",
                    valueText: "\(Int(round(model.settings.directionalWeight * 100)))%",
                    value: $model.settings.directionalWeight,
                    range: 0...1,
                    step: 0.05
                )

                HairlineDivider()

                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("判定灵敏度")
                            .font(.system(size: 12.5, weight: .medium))
                        Text("自动清晰度阈值的偏移档位")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Picker("判定灵敏度", selection: $model.settings.sensitivity) {
                        ForEach(SensitivityPreset.allCases) { preset in
                            Text(preset.title).tag(preset)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .frame(width: 196)
                }

                HairlineDivider()

                HStack {
                    Stepper(value: $model.settings.concurrency, in: 2...8, step: 1) {
                        Text("并发线程：\(model.settings.concurrency)")
                            .font(.system(size: 12.5, weight: .medium).monospacedDigit())
                    }
                    Spacer()
                    Button("应用到当前批次") {
                        model.applyAnalysisSettingsToCurrentBatch()
                    }
                    .adaptiveGlassButtonStyle(prominent: true)
                    .controlSize(.small)
                    .disabled(model.photos.isEmpty || model.isScanning)
                }
            }

            settingsCard(title: "缓存与导出") {
                HStack(spacing: 8) {
                    Button("导出分析报告 CSV") {
                        model.exportAnalysisReportCSV()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(model.photos.isEmpty)

                    Button("清除缩略图缓存") {
                        ThumbnailCache.shared.clearAll()
                        model.showToast("已清除缩略图与预览缓存", icon: "trash", tint: model.settings.theme.accentColor)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)

                    Spacer()

                    Button("重置分析参数") {
                        model.settings.resetAnalysisDefaults()
                        model.showToast("已恢复默认分析参数", icon: "arrow.counterclockwise", tint: model.settings.theme.accentColor)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
            }
        }
    }

    // MARK: - 3. 外观与中性画布

    private var appearanceTab: some View {
        VStack(alignment: .leading, spacing: 14) {
            sectionHeader(title: "外观与暗房画布", subtitle: "中性无色偏背景保障准确审片，强调色仅用于选中态与焦点环")

            settingsCard(title: "照片背景中性灰度") {
                LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 8) {
                    ForEach(BackdropGrayLevel.allCases) { level in
                        let isSelected = model.settings.backdropGray == level
                        Button {
                            model.settings.backdropGray = level
                        } label: {
                            HStack(spacing: 10) {
                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    .fill(level.canvasColor)
                                    .frame(width: 34, height: 24)
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                                            .strokeBorder(Color.white.opacity(0.20), lineWidth: 0.8)
                                    )
                                Text(level.title)
                                    .font(.system(size: 12, weight: isSelected ? .semibold : .regular))
                                Spacer()
                                if isSelected {
                                    Image(systemName: "checkmark.circle.fill")
                                        .foregroundStyle(model.settings.theme.accentColor)
                                }
                            }
                            .padding(9)
                            .background(
                                RoundedRectangle(cornerRadius: 9, style: .continuous)
                                    .fill(Color.primary.opacity(isSelected ? 0.08 : 0.035))
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 9, style: .continuous)
                                    .strokeBorder(isSelected ? model.settings.theme.accentColor : Color.primary.opacity(0.08), lineWidth: isSelected ? 1.4 : 0.7)
                            )
                        }
                        .buttonStyle(.plain)
                    }
                }
            }

            settingsCard(title: "强调色（用于焦点环、选中态与主按钮）") {
                LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 8) {
                    ForEach(AppTheme.allCases) { theme in
                        let isSelected = model.settings.theme == theme
                        Button {
                            model.settings.theme = theme
                        } label: {
                            HStack(spacing: 10) {
                                Circle()
                                    .fill(theme.accentColor)
                                    .frame(width: 18, height: 18)
                                    .overlay(
                                        Circle()
                                            .strokeBorder(Color.white.opacity(0.45), lineWidth: 1)
                                    )
                                Text(theme.title)
                                    .font(.system(size: 12, weight: isSelected ? .semibold : .regular))
                                Spacer()
                                if isSelected {
                                    Image(systemName: "checkmark.circle.fill")
                                        .foregroundStyle(theme.accentColor)
                                }
                            }
                            .padding(9)
                            .background(
                                RoundedRectangle(cornerRadius: 9, style: .continuous)
                                    .fill(Color.primary.opacity(isSelected ? 0.08 : 0.035))
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 9, style: .continuous)
                                    .strokeBorder(isSelected ? theme.accentColor : Color.primary.opacity(0.08), lineWidth: isSelected ? 1.4 : 0.7)
                            )
                        }
                        .buttonStyle(.plain)
                    }
                }
            }

            settingsCard(title: "界面明暗与视图细节") {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("界面外观")
                            .font(.system(size: 12.5, weight: .medium))
                        Text("默认深色暗房界面，更适合判断高光与暗部细节")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Picker("界面外观", selection: $model.settings.appearance) {
                        ForEach(AppearanceMode.allCases) { mode in
                            Text(mode.title).tag(mode)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .frame(width: 196)
                }

                HairlineDivider()

                toggleRow(
                    title: "在网格卡片底部显示清晰度数值",
                    subtitle: "关闭后网格卡片仅保留状态小圆点与文件名",
                    isOn: $model.settings.showSharpnessScore
                )

                HairlineDivider()

                toggleRow(
                    title: "进入检片视图时默认叠加合焦框",
                    subtitle: "可随时按 F 键切换显示或隐藏",
                    isOn: $model.settings.defaultShowFocusRect
                )
            }
        }
    }

    // MARK: - 4. 操作记录

    private var logsTab: some View {
        let entries = filteredLogs
        return VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .bottom) {
                sectionHeader(title: "操作记录", subtitle: "本地保留最近 \(model.operationLogs.count) 条选片与收尾日志")
                Spacer()
                HStack(spacing: 6) {
                    Button("导出 CSV") {
                        model.exportOperationLogsCSV()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(model.operationLogs.isEmpty)

                    Button("清空", role: .destructive) {
                        showingClearLogsConfirm = true
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(model.operationLogs.isEmpty)
                }
            }

            if !model.operationLogs.isEmpty {
                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                    TextField("搜索操作或详情…", text: $logSearchText)
                        .textFieldStyle(.plain)
                        .font(.system(size: 12))
                        .focused($isSearchFieldFocused)
                    if !logSearchText.isEmpty {
                        Button {
                            logSearchText = ""
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.system(size: 11.5))
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            }

            if entries.isEmpty {
                Text("暂无匹配的操作记录")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 40)
            } else {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(entries) { entry in
                        HStack(alignment: .top, spacing: 10) {
                            Text(Self.logDateFormatter.string(from: entry.timestamp))
                                .font(.system(size: 10.5).monospacedDigit())
                                .foregroundStyle(.tertiary)
                                .frame(width: 96, alignment: .leading)
                            VStack(alignment: .leading, spacing: 1.5) {
                                Text("[\(entry.category.rawValue)] \(entry.action)")
                                    .font(.system(size: 11.5, weight: .medium))
                                if !entry.detail.isEmpty {
                                    Text(entry.detail)
                                        .font(.system(size: 10.5))
                                        .foregroundStyle(.secondary)
                                }
                            }
                            Spacer()
                        }
                        .padding(.vertical, 7)
                        .padding(.horizontal, 10)
                        HairlineDivider(opacity: 0.6)
                    }
                }
                .background(Color.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            }
        }
    }

    // MARK: - 5. 关于

    private var aboutTab: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 14) {
                FocusCullLogoView(theme: model.settings.theme, size: 52)
                VStack(alignment: .leading, spacing: 3) {
                    Text("FocusCull \(appVersionText)")
                        .font(.system(size: 17, weight: .semibold))
                    Text("面向鸟类、野生动物与航空连拍摄影师的原生 macOS 极速选片工作台")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                }
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 12, style: .continuous))

            settingsCard(title: "核心能力") {
                aboutRow("本地离线推理", "Metal GPU 清晰度分析 + Apple Vision 主体识别，所有照片均不上传云端")
                HairlineDivider()
                aboutRow("连拍归组与比较", "自动按连拍间隔分组推荐最佳帧，支持 2–4 张同步 100% 放大核验眼睛与机头细节")
                HairlineDivider()
                aboutRow("非破坏性收尾", "默认仅保存选片标记，收尾时可移入 _Rejected、移至废纸篓或写入标准 XMP")
            }
        }
    }

    private func aboutRow(_ title: String, _ desc: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
                .font(.system(size: 12.5, weight: .semibold))
            Text(desc)
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
        }
    }

    // MARK: - 通用设置控件

    private func sectionHeader(title: String, subtitle: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
                .font(.system(size: 16, weight: .semibold))
            Text(subtitle)
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)
        }
    }

    private func settingsCard<Content: View>(title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title)
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 2)

            VStack(alignment: .leading, spacing: 10) {
                content()
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 11, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.07), lineWidth: 0.6)
            )
        }
    }

    private func toggleRow(title: String, subtitle: String, isOn: Binding<Bool>) -> some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: 12.5, weight: .medium))
                Text(subtitle)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Toggle("", isOn: isOn)
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.small)
        }
    }

    private func sliderRow(
        title: String,
        subtitle: String,
        valueText: String,
        value: Binding<Double>,
        range: ClosedRange<Double>,
        step: Double
    ) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                VStack(alignment: .leading, spacing: 1.5) {
                    Text(title)
                        .font(.system(size: 12.5, weight: .medium))
                    Text(subtitle)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Text(valueText)
                    .font(.system(size: 12, weight: .semibold).monospacedDigit())
                    .foregroundStyle(model.settings.theme.accentColor)
            }
            Slider(value: value, in: range, step: step)
                .controlSize(.small)
        }
    }
}
