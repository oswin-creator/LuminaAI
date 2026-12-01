import SwiftUI
import AppKit
import Carbon

// MARK: - Navigation Tab

enum DashboardTab: String, CaseIterable, Identifiable {
    case overview = "概览"
    case apiConfig = "API 配置"
    case selection = "划词"
    case screenshot = "截屏"
    case radialMenu = "快捷轮盘"
    case clipboardHistory = "剪贴板"
    case appearance = "外观权限"
    case logs = "日志"

    var id: String { rawValue }

    var symbol: String {
        switch self {
        case .overview: return "square.grid.2x2"
        case .apiConfig: return "cpu"
        case .selection: return "text.cursor"
        case .screenshot: return "viewfinder"
        case .radialMenu: return "circle.hexagongrid"
        case .clipboardHistory: return "doc.on.clipboard"
        case .appearance: return "slider.horizontal.3"
        case .logs: return "doc.text.magnifyingglass"
        }
    }
}

enum HotkeyRecordingTarget: Equatable {
    case screenshot
    case radialGlobal
    case radialSlot(UUID)
    case clipboardGlobal
}

// MARK: - Dashboard ViewModel (ObservableObject, ZERO @State)

final class DashboardViewModel: ObservableObject {
    @Published var selectedTab: DashboardTab = .overview
    @Published var metricMode: UsageMetricMode = .calls
    @Published var selectedDayIndex: Int = 6 // Today (last of 7 days)
    @Published var visibleFeatures: Set<FeatureKind> = Set(FeatureKind.allCases)

    // API Config Editor State
    @Published var editingFeature: FeatureKind = .translate {
        didSet {
            testResultSuccess = nil
            testResultMessage = ""
        }
    }
    @Published var showAPIKeyPlaintext: Bool = false
    @Published var showTTSAPIKeyPlaintext: Bool = false
    @Published var isTestingConnection: Bool = false
    @Published var testResultSuccess: Bool? = nil
    @Published var testResultMessage: String = ""
    @Published var copyIncludeModel: Bool = true
    @Published var copyIncludePricing: Bool = true
    @Published var copyIncludeThinking: Bool = true
    @Published var copyTargetFeature: FeatureKind = .explain
    @Published var copyFeedbackMessage: String = ""

    // Pricing Editor State on Overview
    @Published var pricingFeature: FeatureKind = .translate
    @Published var pricingInputText: String = "0.8"
    @Published var pricingOutputText: String = "2.0"
    @Published var pricingCurrency: String = "¥"

    // Radial Menu Editor State
    @Published var selectedRadialSlotID: UUID? = SettingsStore.shared.radialSlots.first?.id

    // Hotkey Recorder State (shared across screenshot, radial global, and radial slot)
    @Published var recordingTarget: HotkeyRecordingTarget? = nil
    @Published var recordingPreviewModifiers: String = ""
    private var hotkeyMonitor: Any?
    private var flagsMonitor: Any?

    var isRecordingHotkey: Bool {
        recordingTarget == .screenshot
    }

    init() {
        syncPricingFields(for: .translate)
    }

    func selectPricingFeature(_ feature: FeatureKind) {
        pricingFeature = feature
        syncPricingFields(for: feature)
    }

    func syncPricingFields(for feature: FeatureKind) {
        let cfg = SettingsStore.shared.config(for: feature)
        pricingInputText = String(format: "%.2f", cfg.inputPricePerMillion)
        pricingOutputText = String(format: "%.2f", cfg.outputPricePerMillion)
        pricingCurrency = cfg.currencySymbol
    }

    func savePricingFields() {
        let inVal = Double(pricingInputText.trimmingCharacters(in: .whitespaces)) ?? 0
        let outVal = Double(pricingOutputText.trimmingCharacters(in: .whitespaces)) ?? 0
        SettingsStore.shared.updatePricing(
            for: pricingFeature,
            inputPrice: inVal,
            outputPrice: outVal,
            currency: pricingCurrency
        )
        ToastHUD.shared.show("已更新「\(pricingFeature.shortName)」单价并重算费用")
    }

    func runConnectionTest() {
        guard !isTestingConnection else { return }
        isTestingConnection = true
        testResultSuccess = nil
        testResultMessage = "正在测试「\(editingFeature.displayName)」连通性..."
        let targetFeature = editingFeature

        AIClient.shared.testConnection(for: targetFeature) { [weak self] result in
            guard let self = self, self.editingFeature == targetFeature else { return }
            self.isTestingConnection = false
            switch result {
            case .success(let info):
                self.testResultSuccess = true
                let modeHint = targetFeature.isVisionCapable ? "多模态视觉验证通过" : "文本接口验证通过"
                self.testResultMessage = "连接成功（\(info.latencyMs) ms · \(modeHint)）· 回复：\(info.replyPreview)"
            case .failure(let error):
                self.testResultSuccess = false
                self.testResultMessage = "\(error.localizedDescription)（详细报错已写入日志）"
            }
        }
    }

    func toggleFeatureInChart(_ feature: FeatureKind) {
        if visibleFeatures.contains(feature) {
            if visibleFeatures.count > 1 {
                visibleFeatures.remove(feature)
            }
        } else {
            visibleFeatures.insert(feature)
        }
    }

    func startHotkeyRecording(target: HotkeyRecordingTarget = .screenshot) {
        stopHotkeyRecording()
        recordingTarget = target
        recordingPreviewModifiers = ""

        flagsMonitor = NSEvent.addLocalMonitorForEvents(matching: [.flagsChanged]) { [weak self] event in
            guard let self = self else { return event }
            let mods = HotkeyConfig.carbonModifiers(from: event.modifierFlags)
            var parts: [String] = []
            if (mods & UInt32(controlKey)) != 0 { parts.append("⌃") }
            if (mods & UInt32(optionKey)) != 0 { parts.append("⌥") }
            if (mods & UInt32(shiftKey)) != 0 { parts.append("⇧") }
            if (mods & UInt32(cmdKey)) != 0 { parts.append("⌘") }
            self.recordingPreviewModifiers = parts.joined()
            return event
        }

        hotkeyMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown]) { [weak self] event in
            guard let self = self, let activeTarget = self.recordingTarget else { return event }
            if event.keyCode == 53 { // Esc cancels
                self.stopHotkeyRecording()
                return nil
            }
            let mods = HotkeyConfig.carbonModifiers(from: event.modifierFlags)
            let newHotkey = HotkeyConfig(keyCode: UInt32(event.keyCode), modifiers: mods)

            switch activeTarget {
            case .screenshot:
                SettingsStore.shared.screenshotHotkey = newHotkey
                ToastHUD.shared.show("截屏快捷键已更新为 \(newHotkey.displayString)")
            case .radialGlobal:
                SettingsStore.shared.radialHotkey = newHotkey
                ToastHUD.shared.show("快捷轮盘快捷键已更新为 \(newHotkey.displayString)")
            case .radialSlot(let slotID):
                if var slot = SettingsStore.shared.radialSlots.first(where: { $0.id == slotID }) {
                    slot.shortcut = newHotkey
                    SettingsStore.shared.updateRadialSlot(slot)
                    ToastHUD.shared.show("槽位「\(slot.title)」快捷键已设为 \(newHotkey.displayString)")
                }
            case .clipboardGlobal:
                SettingsStore.shared.clipboardHotkey = newHotkey
                ToastHUD.shared.show("剪贴板历史快捷键已更新为 \(newHotkey.displayString)")
            }
            self.stopHotkeyRecording()
            return nil
        }
    }

    func stopHotkeyRecording() {
        recordingTarget = nil
        recordingPreviewModifiers = ""
        if let m = hotkeyMonitor {
            NSEvent.removeMonitor(m)
            hotkeyMonitor = nil
        }
        if let f = flagsMonitor {
            NSEvent.removeMonitor(f)
            flagsMonitor = nil
        }
    }

    func greetingString() -> String {
        let hour = Calendar.current.component(.hour, from: Date())
        switch hour {
        case 5..<12: return "早上好，Lumina"
        case 12..<18: return "下午好，Lumina"
        default: return "晚上好，Lumina"
        }
    }

    func formattedTodayDate() -> String {
        let df = DateFormatter()
        df.locale = Locale(identifier: "zh_CN")
        df.dateFormat = "EEEE, yyyy年M月d日"
        return df.string(from: Date())
    }
}

// MARK: - Main Dashboard Root View

struct MainDashboardView: View {
    @ObservedObject var vm: DashboardViewModel
    @ObservedObject var settings: SettingsStore
    @ObservedObject var usage: UsageStore
    @ObservedObject var permissions: PermissionManager
    @ObservedObject var logger: AppLogger
    @ObservedObject var updater: UpdateManager
    @ObservedObject var clipboardStore: ClipboardHistoryStore
    @ObservedObject var tts: TTSManager

    var body: some View {
        ZStack {
            HStack(spacing: 0) {
                sidebarView
                    .frame(width: 236)
                    .background(LuminaTheme.sidebarBg)

                ScrollView {
                    VStack(alignment: .leading, spacing: 18) {
                        topBarView
                        switch vm.selectedTab {
                        case .overview:
                            overviewContent
                        case .apiConfig:
                            apiConfigContent
                        case .selection:
                            selectionSettingsContent
                        case .screenshot:
                            screenshotSettingsContent
                        case .radialMenu:
                            radialMenuContent
                        case .clipboardHistory:
                            clipboardHistoryContent
                        case .appearance:
                            appearanceAndPermissionContent
                        case .logs:
                            logsContent
                        }
                    }
                    .padding(.horizontal, 24)
                    .padding(.top, 20)
                    .padding(.bottom, 36)
                }
                .background(LuminaTheme.canvasBg)
            }

            if permissions.showGuideModal {
                permissionGuideOverlay
            }

            if updater.showUpdateSheet {
                updateModalOverlay
            }
        }
        .frame(minWidth: 1020, minHeight: 680)
        .background(LuminaTheme.canvasBg)
    }

    // MARK: - Sidebar (ZIXO 2x3 Bento Nav + Quick Controls + Status Card)

    private var sidebarView: some View {
        VStack(alignment: .leading, spacing: 18) {
            // Wordmark header
            HStack {
                HStack(spacing: 8) {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(LuminaTheme.activeTileGradient)
                        .frame(width: 28, height: 28)
                        .overlay(
                            Image(systemName: "sparkle")
                                .font(.system(size: 13, weight: .bold))
                                .foregroundColor(LuminaTheme.champagneLight)
                        )
                    Text("LUMINA")
                        .font(.system(size: 16, weight: .bold, design: .serif))
                        .tracking(1.5)
                        .foregroundColor(LuminaTheme.textPrimary)
                }
                Spacer()
                Circle()
                    .fill(permissions.allGranted ? LuminaTheme.emerald : LuminaTheme.coral)
                    .frame(width: 8, height: 8)
                    .help(permissions.allGranted ? "系统权限已就绪" : "缺少辅助功能或屏幕录制权限")
            }
            .padding(.top, 6)

            // Full-width Overview Hero Tile + 2x3 Module Navigation Bento Grid
            VStack(spacing: 10) {
                let isOverview = (vm.selectedTab == .overview)
                Button(action: { vm.selectedTab = .overview }) {
                    HStack(spacing: 8) {
                        Image(systemName: DashboardTab.overview.symbol)
                            .font(.system(size: 14, weight: .medium))
                        Text(DashboardTab.overview.rawValue)
                            .font(.system(size: 12.5, weight: .semibold))
                        Spacer()
                        Image(systemName: "chevron.right")
                            .font(.system(size: 10, weight: .semibold))
                            .opacity(0.6)
                    }
                    .foregroundColor(isOverview ? .white : LuminaTheme.textPrimary)
                    .padding(.horizontal, 14)
                    .frame(maxWidth: .infinity)
                    .frame(height: 40)
                    .background(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .fill(isOverview ? LuminaTheme.activeTileGradient : LinearGradient(colors: [Color(hex: "#F6F6F7"), Color(hex: "#F6F6F7")], startPoint: .top, endPoint: .bottom))
                            .shadow(color: Color.black.opacity(isOverview ? 0.14 : 0.03), radius: 6, x: 0, y: 3)
                    )
                }
                .buttonStyle(.plain)

                LazyVGrid(columns: [GridItem(.flexible(), spacing: 10), GridItem(.flexible(), spacing: 10)], spacing: 10) {
                    ForEach(DashboardTab.allCases.filter { $0 != .overview }) { tab in
                        let isSelected = (vm.selectedTab == tab)
                        Button(action: { vm.selectedTab = tab }) {
                            VStack(spacing: 6) {
                                Image(systemName: tab.symbol)
                                    .font(.system(size: 14.5, weight: .medium))
                                Text(tab.rawValue)
                                    .font(.system(size: 11.5, weight: .medium))
                            }
                            .foregroundColor(isSelected ? .white : LuminaTheme.textPrimary)
                            .frame(maxWidth: .infinity)
                            .frame(height: 58)
                            .background(
                                RoundedRectangle(cornerRadius: 14, style: .continuous)
                                    .fill(isSelected ? LuminaTheme.activeTileGradient : LinearGradient(colors: [Color(hex: "#F6F6F7"), Color(hex: "#F6F6F7")], startPoint: .top, endPoint: .bottom))
                                    .shadow(color: Color.black.opacity(isSelected ? 0.14 : 0.03), radius: 6, x: 0, y: 3)
                            )
                        }
                        .buttonStyle(.plain)
                    }
                }
            }

            // Stacked Quick Controls (ZIXO Card Controls)
            VStack(alignment: .leading, spacing: 6) {
                Text("快捷操作")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundColor(LuminaTheme.textSecondary)
                    .padding(.leading, 4)

                sidebarControlRow(icon: "camera.viewfinder", title: "立即截屏提问", badge: settings.screenshotHotkey.displayString) {
                    NotificationCenter.default.post(name: .luminaTriggerScreenshot, object: nil)
                }
                sidebarControlRow(icon: "text.bubble", title: "测试划词浮窗", badge: nil) {
                    FloatingPanelController.shared.showSelectionCapsule(
                        for: "LuminaAI 是一款原生轻量的 macOS 桌面 AI 助手，支持全局划词与多模态截屏提问。",
                        near: NSEvent.mouseLocation
                    )
                }
                sidebarControlRow(icon: "hand.raised", title: "检查系统权限", badge: permissions.allGranted ? "正常" : "待授权") {
                    permissions.refreshStatus()
                    permissions.showGuideModal = true
                }
                sidebarControlRow(icon: "folder", title: "打开日志目录", badge: nil) {
                    logger.revealInFinder()
                }
            }

            Spacer()

            // Bottom Champagne Status Card (ZIXO Pro Promo style)
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("默认引擎")
                        .font(.system(size: 12, weight: .bold, design: .serif))
                        .foregroundColor(LuminaTheme.textPrimary)
                    Spacer()
                    Image(systemName: "sparkles")
                        .font(.system(size: 12))
                        .foregroundColor(LuminaTheme.charcoalDark)
                }
                Text(settings.config(for: .translate).providerName)
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundColor(LuminaTheme.textPrimary)
                Text("支持为每个划词/截屏功能独立接入不同模型与单价。")
                    .font(.system(size: 10.5))
                    .foregroundColor(LuminaTheme.textPrimary.opacity(0.68))
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(14)
            .background(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .fill(LuminaTheme.champagneGradient)
                    .overlay(
                        RoundedRectangle(cornerRadius: 16, style: .continuous)
                            .stroke(Color.white.opacity(0.6), lineWidth: 1)
                    )
            )

            // Bottom-Left Version Badge & Check for Updates Button
            HStack(spacing: 8) {
                Text("v\(updater.currentVersion)")
                    .font(.system(size: 11, weight: .semibold, design: .monospaced))
                    .foregroundColor(LuminaTheme.textSecondary)
                Spacer()
                Button(action: { updater.checkForUpdates(silent: false) }) {
                    HStack(spacing: 4) {
                        if case .checking = updater.status {
                            ProgressView().scaleEffect(0.5).frame(width: 11, height: 11)
                        } else {
                            Image(systemName: "arrow.triangle.2.circlepath")
                                .font(.system(size: 10.5, weight: .medium))
                        }
                        Text("检查更新")
                            .font(.system(size: 11, weight: .medium))
                    }
                    .foregroundColor(LuminaTheme.textPrimary)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(Capsule().fill(Color.white.opacity(0.65)))
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 4)
        }
        .padding(18)
    }

    private func sidebarControlRow(icon: String, title: String, badge: String?, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 10) {
                Image(systemName: icon)
                    .font(.system(size: 13))
                    .foregroundColor(LuminaTheme.textPrimary.opacity(0.75))
                    .frame(width: 20)
                Text(title)
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundColor(LuminaTheme.textPrimary)
                Spacer()
                if let badge = badge {
                    Text(badge)
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundColor(badge == "待授权" ? LuminaTheme.coral : LuminaTheme.textSecondary)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(Capsule().fill(Color.black.opacity(0.05)))
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background(RoundedRectangle(cornerRadius: 10).fill(Color.white.opacity(0.45)))
        }
        .buttonStyle(.plain)
    }

    // MARK: - Top Bar

    private var topBarView: some View {
        HStack(alignment: .center) {
            VStack(alignment: .leading, spacing: 3) {
                Text(vm.greetingString())
                    .font(.system(size: 24, weight: .semibold, design: .serif))
                    .foregroundColor(LuminaTheme.textPrimary)
                Text(vm.formattedTodayDate())
                    .font(.system(size: 12))
                    .foregroundColor(LuminaTheme.textSecondary)
            }

            Spacer()

            HStack(spacing: 10) {
                Button(action: {
                    NotificationCenter.default.post(name: .luminaTriggerScreenshot, object: nil)
                }) {
                    HStack(spacing: 6) {
                        Image(systemName: "viewfinder")
                            .font(.system(size: 12, weight: .semibold))
                        Text("截屏提问 (\(settings.screenshotHotkey.displayString))")
                            .font(.system(size: 12, weight: .medium))
                    }
                    .foregroundColor(.white)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .background(Capsule().fill(LuminaTheme.activeTileGradient))
                }
                .buttonStyle(.plain)

                Button(action: {
                    settings.enableTextSelectionPopup.toggle()
                    ToastHUD.shared.show(settings.enableTextSelectionPopup ? "已开启全局划词弹窗" : "已暂停全局划词弹窗")
                }) {
                    HStack(spacing: 6) {
                        Circle()
                            .fill(settings.enableTextSelectionPopup ? LuminaTheme.emerald : LuminaTheme.textTertiary)
                            .frame(width: 7, height: 7)
                        Text(settings.enableTextSelectionPopup ? "划词已开启" : "划词已关闭")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundColor(LuminaTheme.textPrimary)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .background(
                        Capsule()
                            .fill(LuminaTheme.cardBg)
                            .overlay(Capsule().stroke(Color.white.opacity(0.8), lineWidth: 1))
                    )
                }
                .buttonStyle(.plain)
            }
        }
    }

    // MARK: - Overview Dashboard Content

    private var overviewContent: some View {
        let configuredCount = FeatureKind.allCases.filter { settings.config(for: $0).isConfigured }.count
        let totalCalls = usage.totalCallsLast7Days()
        let totalTokens = usage.totalTokensLast7Days()
        let totalCost = usage.totalCostLast7Days(settings: settings)
        let callSpark = usage.dailyTotalsLast7Days(mode: .calls, settings: settings)
        let tokSpark = usage.dailyTotalsLast7Days(mode: .tokens, settings: settings)
        let costSpark = usage.dailyTotalsLast7Days(mode: .cost, settings: settings)
        let currency = settings.config(for: .translate).currencySymbol

        let allSeries = usage.weeklySeriesByFeature(mode: vm.metricMode, settings: settings)
        let filteredSeries = allSeries.filter { vm.visibleFeatures.contains($0.feature) }
        let dayLabels = usage.last7Days().map { usage.dayLabel(for: $0) }

        return VStack(spacing: 16) {
            // 4-Column Frosted KPI Strip (ZIXO Signature)
            HStack(spacing: 0) {
                kpiColumn(
                    title: "近 7 天总调用",
                    valueView: AnyView(
                        Text("\(totalCalls)")
                            .font(.system(size: 24, weight: .semibold, design: .serif))
                            .foregroundColor(LuminaTheme.textPrimary)
                    ),
                    subtitle: "▲ 实时统计",
                    subtitleColor: LuminaTheme.emerald,
                    sparklineValues: callSpark,
                    sparkColor: LuminaTheme.charcoalDark
                )
                Divider().frame(height: 46).opacity(0.25)

                kpiColumn(
                    title: "近 7 天总 Token",
                    valueView: AnyView(
                        Text(formatCompactNumber(totalTokens))
                            .font(.system(size: 24, weight: .semibold, design: .serif))
                            .foregroundColor(LuminaTheme.textPrimary)
                    ),
                    subtitle: "输入 + 输出",
                    subtitleColor: LuminaTheme.textSecondary,
                    sparklineValues: tokSpark,
                    sparkColor: LuminaTheme.emerald
                )
                Divider().frame(height: 46).opacity(0.25)

                kpiColumn(
                    title: "预估总费用",
                    valueView: AnyView(
                        MutedDecimalText(prefix: currency, value: totalCost, fontSize: 24, decimals: 3)
                    ),
                    subtitle: "按手动单价计算",
                    subtitleColor: LuminaTheme.coral,
                    sparklineValues: costSpark,
                    sparkColor: LuminaTheme.coral
                )
                Divider().frame(height: 46).opacity(0.25)

                kpiColumn(
                    title: "已配置 API",
                    valueView: AnyView(
                        Text("\(configuredCount) / \(FeatureKind.allCases.count)")
                            .font(.system(size: 24, weight: .semibold, design: .serif))
                            .foregroundColor(LuminaTheme.textPrimary)
                    ),
                    subtitle: configuredCount > 0 ? "▲ 可独立路由" : "请前往 API 配置",
                    subtitleColor: configuredCount > 0 ? LuminaTheme.emerald : LuminaTheme.coral,
                    sparklineValues: [1, 2, 2, 3, 4, 5, Double(max(configuredCount, 1))],
                    sparkColor: Color(hex: "#C59B5F")
                )
            }
            .bentoCard(cornerRadius: 20, padding: 16)

            // Asymmetric 2-Column Bento Grid
            HStack(alignment: .top, spacing: 16) {
                // Left (~63%): 7-Day Multi-API Spline Curve Card
                VStack(alignment: .leading, spacing: 14) {
                    HStack(alignment: .top, spacing: 10) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text("API 近一周使用量趋势")
                                .font(.system(size: 16, weight: .semibold, design: .serif))
                                .foregroundColor(LuminaTheme.textPrimary)
                            Text(vm.metricMode == .cost ? "按相对比例缩放曲线，清晰对比每日开销占比" : "点击下方日期或功能标签可切换对比曲线")
                                .font(.system(size: 11))
                                .foregroundColor(LuminaTheme.textSecondary)
                                .lineLimit(2)
                        }
                        Spacer(minLength: 8)

                        // Metric switcher pill
                        HStack(spacing: 2) {
                            ForEach(UsageMetricMode.allCases) { mode in
                                Button(action: { vm.metricMode = mode }) {
                                    Text(mode.rawValue)
                                        .font(.system(size: 11, weight: .medium))
                                        .fixedSize(horizontal: true, vertical: false)
                                        .foregroundColor(vm.metricMode == mode ? .white : LuminaTheme.textSecondary)
                                        .padding(.horizontal, 10)
                                        .padding(.vertical, 5)
                                        .background(
                                            Capsule().fill(vm.metricMode == mode ? LuminaTheme.charcoalDark : Color.clear)
                                        )
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .fixedSize(horizontal: true, vertical: false)
                        .padding(3)
                        .background(Capsule().fill(Color.black.opacity(0.05)))
                    }

                    MultiSeriesSplineChartView(
                        seriesList: filteredSeries,
                        dayLabels: dayLabels,
                        selectedDayIndex: vm.selectedDayIndex,
                        metricMode: vm.metricMode,
                        currencySymbol: currency,
                        onSelectDay: { idx in vm.selectedDayIndex = idx }
                    )

                    // Interactive feature legend pills
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 6) {
                            ForEach(FeatureKind.allCases) { kind in
                                let active = vm.visibleFeatures.contains(kind)
                                Button(action: { vm.toggleFeatureInChart(kind) }) {
                                    HStack(spacing: 5) {
                                        Circle()
                                            .fill(Color(hex: kind.chartColorHex))
                                            .frame(width: 7, height: 7)
                                            .opacity(active ? 1.0 : 0.3)
                                        Text(kind.shortName)
                                            .font(.system(size: 11, weight: .medium))
                                            .foregroundColor(active ? LuminaTheme.textPrimary : LuminaTheme.textTertiary)
                                    }
                                    .padding(.horizontal, 9)
                                    .padding(.vertical, 4)
                                    .background(
                                        Capsule().fill(active ? Color.black.opacity(0.06) : Color.black.opacity(0.02))
                                    )
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                }
                .bentoCard(cornerRadius: 20, padding: 18)
                .frame(maxWidth: .infinity)

                // Right (~37%): Radial-Ticked Arc Gauge + Manual Pricing Input Card
                VStack(alignment: .leading, spacing: 12) {
                    HStack {
                        Text("单价与成本估算")
                            .font(.system(size: 16, weight: .semibold, design: .serif))
                            .foregroundColor(LuminaTheme.textPrimary)
                        Spacer()
                        Button(action: { vm.selectedTab = .apiConfig }) {
                            Image(systemName: "arrow.up.right")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundColor(LuminaTheme.textPrimary)
                                .frame(width: 28, height: 28)
                                .background(Circle().fill(Color.black.opacity(0.05)))
                        }
                        .buttonStyle(.plain)
                    }

                    RadialTickArcGauge(
                        progress: Double(configuredCount) / Double(FeatureKind.allCases.count),
                        centerTitle: "\(Int((Double(configuredCount) / Double(FeatureKind.allCases.count)) * 100))%",
                        centerSubtitle: "功能 API 已配置"
                    )

                    Divider().opacity(0.25)

                    // Manual Pricing Editor
                    VStack(alignment: .leading, spacing: 9) {
                        HStack {
                            Text("手动单价 (/1M Tok)")
                                .font(.system(size: 11.5, weight: .semibold))
                                .foregroundColor(LuminaTheme.textPrimary)
                                .lineLimit(1)
                            Spacer()
                            Picker("", selection: Binding(
                                get: { vm.pricingFeature },
                                set: { vm.selectPricingFeature($0) }
                            )) {
                                ForEach(FeatureKind.allCases) { f in
                                    Text(f.shortName).tag(f)
                                }
                            }
                            .labelsHidden()
                            .frame(width: 88)
                        }

                        HStack(spacing: 8) {
                            VStack(alignment: .leading, spacing: 3) {
                                Text("输入价格")
                                    .font(.system(size: 10))
                                    .foregroundColor(LuminaTheme.textSecondary)
                                TextField("0.80", text: $vm.pricingInputText)
                                    .textFieldStyle(.roundedBorder)
                                    .font(.system(size: 12))
                            }
                            VStack(alignment: .leading, spacing: 3) {
                                Text("输出价格")
                                    .font(.system(size: 10))
                                    .foregroundColor(LuminaTheme.textSecondary)
                                TextField("2.00", text: $vm.pricingOutputText)
                                    .textFieldStyle(.roundedBorder)
                                    .font(.system(size: 12))
                            }
                            VStack(alignment: .leading, spacing: 3) {
                                Text("币种")
                                    .font(.system(size: 10))
                                    .foregroundColor(LuminaTheme.textSecondary)
                                TextField("¥", text: $vm.pricingCurrency)
                                    .textFieldStyle(.roundedBorder)
                                    .font(.system(size: 12))
                                    .frame(width: 46)
                            }
                        }

                        Button(action: { vm.savePricingFields() }) {
                            Text("应用单价并重算曲线")
                                .font(.system(size: 12, weight: .medium))
                                .foregroundColor(.white)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 7)
                                .background(Capsule().fill(LuminaTheme.activeTileGradient))
                        }
                        .buttonStyle(.plain)
                    }
                }
                .bentoCard(cornerRadius: 20, padding: 18)
                .frame(width: 300)
            }

            // Bottom Full-Width Card: Recent API Calls (ZIXO Transactions Style)
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Text("最近调用记录")
                        .font(.system(size: 16, weight: .semibold, design: .serif))
                        .foregroundColor(LuminaTheme.textPrimary)
                    Spacer()
                    if !usage.records.isEmpty {
                        Button("清空记录") {
                            usage.clearHistory()
                        }
                        .font(.system(size: 11.5))
                        .foregroundColor(LuminaTheme.textSecondary)
                        .buttonStyle(.plain)
                    }
                }

                if usage.records.isEmpty {
                    HStack {
                        Spacer()
                        VStack(spacing: 6) {
                            Image(systemName: "waveform.path.ecg")
                                .font(.system(size: 22))
                                .foregroundColor(LuminaTheme.textTertiary)
                            Text("暂无调用记录。选中文字或按下 \(settings.screenshotHotkey.displayString) 截屏即可开始使用。")
                                .font(.system(size: 12.5))
                                .foregroundColor(LuminaTheme.textSecondary)
                        }
                        .padding(.vertical, 22)
                        Spacer()
                    }
                } else {
                    ForEach(Array(usage.records.prefix(8))) { rec in
                        let dynCost = usage.dynamicCost(for: rec, settings: settings)
                        HStack(spacing: 12) {
                            Circle()
                                .fill(Color(hex: rec.feature.chartColorHex).opacity(0.14))
                                .frame(width: 34, height: 34)
                                .overlay(
                                    Image(systemName: rec.feature.symbolName)
                                        .font(.system(size: 13, weight: .medium))
                                        .foregroundColor(Color(hex: rec.feature.chartColorHex))
                                )

                            VStack(alignment: .leading, spacing: 2) {
                                Text(rec.feature.displayName)
                                    .font(.system(size: 13, weight: .semibold))
                                    .foregroundColor(LuminaTheme.textPrimary)
                                Text("\(rec.modelName) • \(formatRecordTime(rec.timestamp))")
                                    .font(.system(size: 11))
                                    .foregroundColor(LuminaTheme.textSecondary)
                            }

                            Spacer()

                            VStack(alignment: .trailing, spacing: 2) {
                                MutedDecimalText(
                                    prefix: settings.config(for: rec.feature).currencySymbol,
                                    value: dynCost,
                                    fontSize: 14,
                                    decimals: 4
                                )
                                Text(rec.success ? "▲ \(rec.totalTokens) tokens" : "▼ 调用失败")
                                    .font(.system(size: 10.5, weight: .medium))
                                    .foregroundColor(rec.success ? LuminaTheme.emerald : LuminaTheme.coral)
                            }
                        }
                        .padding(.vertical, 4)
                    }
                }
            }
            .bentoCard(cornerRadius: 20, padding: 18)
        }
    }

    private func kpiColumn(
        title: String,
        valueView: AnyView,
        subtitle: String,
        subtitleColor: Color,
        sparklineValues: [Double],
        sparkColor: Color
    ) -> some View {
        HStack(alignment: .bottom, spacing: 8) {
            VStack(alignment: .leading, spacing: 4) {
                Text(title)
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundColor(LuminaTheme.textSecondary)
                valueView
                Text(subtitle)
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundColor(subtitleColor)
            }
            Spacer(minLength: 4)
            MiniSparklineView(values: sparklineValues, strokeColor: sparkColor)
        }
        .padding(.horizontal, 14)
        .frame(maxWidth: .infinity)
    }

    // MARK: - API Configuration Content (Per-Feature + Copy to Other Features)

    private var apiConfigContent: some View {
        let currentCfg = settings.config(for: vm.editingFeature)

        return VStack(alignment: .leading, spacing: 16) {
            // Feature Selector Bar
            VStack(alignment: .leading, spacing: 10) {
                Text("选择要独立配置 API 的功能")
                    .font(.system(size: 14, weight: .semibold, design: .serif))
                    .foregroundColor(LuminaTheme.textPrimary)

                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(FeatureKind.allCases) { kind in
                            let selected = (vm.editingFeature == kind)
                            let configured = settings.config(for: kind).isConfigured
                            Button(action: { vm.editingFeature = kind }) {
                                HStack(spacing: 6) {
                                    Circle()
                                        .fill(configured ? LuminaTheme.emerald : LuminaTheme.textTertiary)
                                        .frame(width: 6, height: 6)
                                    Image(systemName: kind.symbolName)
                                        .font(.system(size: 11.5))
                                    Text(kind.displayName)
                                        .font(.system(size: 12, weight: .medium))
                                }
                                .foregroundColor(selected ? .white : LuminaTheme.textPrimary)
                                .padding(.horizontal, 12)
                                .padding(.vertical, 8)
                                .background(
                                    Capsule().fill(selected ? LuminaTheme.activeTileGradient : LinearGradient(colors: [Color.black.opacity(0.05), Color.black.opacity(0.05)], startPoint: .top, endPoint: .bottom))
                                )
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }
            .bentoCard()

            // Main API Form Card
            VStack(alignment: .leading, spacing: 14) {
                HStack(spacing: 8) {
                    Text("\(vm.editingFeature.displayName) — 接口配置")
                        .font(.system(size: 16, weight: .semibold, design: .serif))
                        .foregroundColor(LuminaTheme.textPrimary)
                    Spacer()

                    // Quick provider presets
                    HStack(spacing: 5) {
                        presetChip("火山方舟/豆包") {
                            var cfg = settings.config(for: vm.editingFeature)
                            cfg.providerName = "火山方舟 · 豆包"
                            cfg.baseURL = "https://ark.cn-beijing.volces.com/api/v3"
                            cfg.modelName = vm.editingFeature.isVisionCapable ? "doubao-1-5-vision-pro-32k-250115" : "doubao-1-5-pro-32k-250115"
                            settings.updateConfig(cfg)
                        }
                        presetChip("硅基流动") {
                            var cfg = settings.config(for: vm.editingFeature)
                            cfg.providerName = "硅基流动"
                            cfg.baseURL = "https://api.siliconflow.cn/v1"
                            cfg.modelName = vm.editingFeature.isVisionCapable ? "Qwen/Qwen2.5-VL-7B-Instruct" : "Qwen/Qwen2.5-7B-Instruct"
                            settings.updateConfig(cfg)
                        }
                        presetChip("OpenAI") {
                            var cfg = settings.config(for: vm.editingFeature)
                            cfg.providerName = "OpenAI"
                            cfg.baseURL = "https://api.openai.com/v1"
                            cfg.modelName = vm.editingFeature.isVisionCapable ? "gpt-4o" : "gpt-4o-mini"
                            settings.updateConfig(cfg)
                        }
                        presetChip("DeepSeek") {
                            var cfg = settings.config(for: vm.editingFeature)
                            cfg.providerName = "DeepSeek"
                            cfg.baseURL = "https://api.deepseek.com/v1"
                            cfg.modelName = "deepseek-chat"
                            settings.updateConfig(cfg)
                        }
                    }

                    // One-click connectivity test button
                    Button(action: { vm.runConnectionTest() }) {
                        HStack(spacing: 5) {
                            if vm.isTestingConnection {
                                ProgressView().scaleEffect(0.55).frame(width: 12, height: 12)
                            } else {
                                Image(systemName: "bolt.horizontal.circle")
                                    .font(.system(size: 12, weight: .semibold))
                            }
                            Text(vm.isTestingConnection ? "测试中..." : "测试连通性")
                                .font(.system(size: 11.5, weight: .medium))
                        }
                        .foregroundColor(.white)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(Capsule().fill(LuminaTheme.activeTileGradient))
                    }
                    .buttonStyle(.plain)
                    .disabled(vm.isTestingConnection)
                }

                // Inline connection test result banner
                if !vm.testResultMessage.isEmpty {
                    let isOK = (vm.testResultSuccess == true)
                    let isPending = (vm.testResultSuccess == nil)
                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: isPending ? "hourglass" : (isOK ? "checkmark.circle.fill" : "exclamationmark.triangle.fill"))
                            .font(.system(size: 13))
                            .foregroundColor(isPending ? LuminaTheme.textSecondary : (isOK ? LuminaTheme.emerald : LuminaTheme.coral))
                        Text(vm.testResultMessage)
                            .font(.system(size: 12))
                            .foregroundColor(isPending ? LuminaTheme.textSecondary : (isOK ? Color(hex: "#1E6F36") : Color(hex: "#A82A27")))
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .padding(10)
                    .background(
                        RoundedRectangle(cornerRadius: 10)
                            .fill(isPending ? Color.black.opacity(0.04) : (isOK ? LuminaTheme.emerald.opacity(0.10) : LuminaTheme.coral.opacity(0.10)))
                    )
                }

                HStack(spacing: 14) {
                    labeledField("服务商名称") {
                        TextField("如：火山方舟 · 豆包", text: configBinding(\.providerName))
                            .textFieldStyle(.roundedBorder)
                    }
                    labeledField("模型名称 / Endpoint ID") {
                        TextField("如：doubao-1-5-pro-32k-250115", text: configBinding(\.modelName))
                            .textFieldStyle(.roundedBorder)
                    }
                }

                labeledField("Base URL (OpenAI 兼容接口)") {
                    TextField("https://ark.cn-beijing.volces.com/api/v3", text: configBinding(\.baseURL))
                        .textFieldStyle(.roundedBorder)
                }

                labeledField("API Key") {
                    HStack {
                        if vm.showAPIKeyPlaintext {
                            TextField("sk-... 或火山方舟 API Key", text: configBinding(\.apiKey))
                                .textFieldStyle(.roundedBorder)
                        } else {
                            SecureField("sk-... 或火山方舟 API Key", text: configBinding(\.apiKey))
                                .textFieldStyle(.roundedBorder)
                        }
                        Button(action: { vm.showAPIKeyPlaintext.toggle() }) {
                            Image(systemName: vm.showAPIKeyPlaintext ? "eye.slash" : "eye")
                                .foregroundColor(LuminaTheme.textSecondary)
                        }
                        .buttonStyle(.plain)
                    }
                }

                HStack(spacing: 14) {
                    labeledField("输入单价 (/ 1M Tokens)") {
                        TextField("0.8", value: configDoubleBinding(\.inputPricePerMillion), format: .number)
                            .textFieldStyle(.roundedBorder)
                    }
                    labeledField("输出单价 (/ 1M Tokens)") {
                        TextField("2.0", value: configDoubleBinding(\.outputPricePerMillion), format: .number)
                            .textFieldStyle(.roundedBorder)
                    }
                    labeledField("货币符号") {
                        TextField("¥", text: configBinding(\.currencySymbol))
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 64)
                    }
                }

                // Thinking / Reasoning Options
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Toggle("开启深度思考（Thinking / Reasoning）", isOn: configBoolBinding(\.enableThinking))
                            .font(.system(size: 13, weight: .medium))
                        Spacer()
                        if currentCfg.enableThinking {
                            HStack(spacing: 4) {
                                Text("思考强度")
                                    .font(.system(size: 11.5))
                                    .foregroundColor(LuminaTheme.textSecondary)
                                Picker("", selection: configThinkingEffortBinding()) {
                                    ForEach(ThinkingEffort.allCases) { effort in
                                        Text(effort.displayName).tag(effort)
                                    }
                                }
                                .pickerStyle(.segmented)
                                .labelsHidden()
                                .frame(width: 220)
                            }
                        }
                    }
                    Text("开启后将自动随请求发送 `reasoning_effort` 与火山方舟 `thinking: enabled` 参数，并在回复浮窗中流式展示可折叠的「深度思考过程」。")
                        .font(.system(size: 11))
                        .foregroundColor(LuminaTheme.textSecondary)
                }
                .padding(12)
                .background(
                    RoundedRectangle(cornerRadius: 12)
                        .fill(Color.black.opacity(0.03))
                )

                // Preset System Prompt Editor + Reset
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("预设提示词 (System Prompt)")
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundColor(LuminaTheme.textSecondary)
                        Spacer()
                        Button("恢复默认提示词") {
                            settings.resetSystemPrompt(for: vm.editingFeature)
                            ToastHUD.shared.show("已恢复「\(vm.editingFeature.shortName)」默认提示词")
                        }
                        .font(.system(size: 11, weight: .medium))
                        .foregroundColor(LuminaTheme.textPrimary)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 3)
                        .background(Capsule().fill(Color.black.opacity(0.06)))
                        .buttonStyle(.plain)
                    }
                    TextEditor(text: configBinding(\.systemPrompt))
                        .font(.system(size: 12.5))
                        .frame(height: 82)
                        .padding(6)
                        .background(RoundedRectangle(cornerRadius: 8).fill(Color.white))
                        .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.black.opacity(0.1), lineWidth: 1))
                }
            }
            .bentoCard()

            // Copy API Config to Other Features Card
            VStack(alignment: .leading, spacing: 12) {
                Text("复制当前 API 信息到其他功能")
                    .font(.system(size: 15, weight: .semibold, design: .serif))
                    .foregroundColor(LuminaTheme.textPrimary)

                HStack(spacing: 16) {
                    Toggle("同时复制模型名称", isOn: $vm.copyIncludeModel)
                        .font(.system(size: 12))
                    Toggle("同时复制单价设置", isOn: $vm.copyIncludePricing)
                        .font(.system(size: 12))
                    Toggle("同时复制思考设置", isOn: $vm.copyIncludeThinking)
                        .font(.system(size: 12))
                }

                HStack(spacing: 10) {
                    Picker("复制到指定功能", selection: $vm.copyTargetFeature) {
                        ForEach(FeatureKind.allCases.filter { $0 != vm.editingFeature }) { target in
                            Text(target.displayName).tag(target)
                        }
                    }
                    .frame(width: 240)

                    Button("复制到该功能") {
                        settings.copyAPIConfig(
                            from: vm.editingFeature,
                            to: [vm.copyTargetFeature],
                            includeModel: vm.copyIncludeModel,
                            includePricing: vm.copyIncludePricing,
                            includeThinking: vm.copyIncludeThinking
                        )
                        ToastHUD.shared.show("已将「\(vm.editingFeature.shortName)」API 复制到「\(vm.copyTargetFeature.shortName)」")
                    }
                    .buttonStyle(.bordered)

                    Spacer()

                    Button("复制到全部文本功能") {
                        let textFeatures: [FeatureKind] = [.translate, .explain, .summarize, .followUp]
                        settings.copyAPIConfig(
                            from: vm.editingFeature,
                            to: textFeatures,
                            includeModel: vm.copyIncludeModel,
                            includePricing: vm.copyIncludePricing,
                            includeThinking: vm.copyIncludeThinking
                        )
                        ToastHUD.shared.show("已应用到全部划词文本功能")
                    }
                    .buttonStyle(.bordered)

                    Button(action: {
                        settings.copyAPIConfig(
                            from: vm.editingFeature,
                            to: FeatureKind.allCases,
                            includeModel: vm.copyIncludeModel,
                            includePricing: vm.copyIncludePricing,
                            includeThinking: vm.copyIncludeThinking
                        )
                        ToastHUD.shared.show("已将当前 API 配置复制到全部 7 个功能")
                    }) {
                        Text("一键应用到全部功能")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundColor(.white)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 7)
                            .background(Capsule().fill(LuminaTheme.activeTileGradient))
                    }
                    .buttonStyle(.plain)
                }

                if currentCfg.apiKey.isEmpty {
                    Text("提示：当前功能的 API Key 为空，填写后再复制会更省事。")
                        .font(.system(size: 11))
                        .foregroundColor(LuminaTheme.textSecondary)
                }
            }
            .bentoCard()
        }
    }

    // MARK: - Selection Settings Content

    private var selectionSettingsContent: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 14) {
                Text("全局划词弹窗设置")
                    .font(.system(size: 16, weight: .semibold, design: .serif))
                    .foregroundColor(LuminaTheme.textPrimary)

                Toggle("启用全局划词悬浮胶囊（选中文字后在鼠标附近弹出翻译/解释/总结/追问）", isOn: $settings.enableTextSelectionPopup)
                    .font(.system(size: 13))

                Toggle("启用兼容兜底模式（在浏览器/Electron 应用中无障碍无法直接读取选区时，自动无痕借用 ⌘C 并还原剪贴板）", isOn: $settings.useClipboardFallbackForSelection)
                    .font(.system(size: 13))

                Divider().opacity(0.25)

                HStack {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("划词弹窗实时预览")
                            .font(.system(size: 13, weight: .medium))
                        Text("点击右侧按钮可在当前鼠标位置弹出悬浮胶囊，体验流式回复浮窗。")
                            .font(.system(size: 11.5))
                            .foregroundColor(LuminaTheme.textSecondary)
                    }
                    Spacer()
                    Button(action: {
                        FloatingPanelController.shared.showSelectionCapsule(
                            for: "Artificial Intelligence is transforming personal productivity on macOS.",
                            near: NSEvent.mouseLocation
                        )
                    }) {
                        Text("立即预览划词胶囊")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundColor(.white)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 8)
                            .background(Capsule().fill(LuminaTheme.activeTileGradient))
                    }
                    .buttonStyle(.plain)
                }
            }
            .bentoCard()

            // Capsule Items Order & Visibility Customization Card
            VStack(alignment: .leading, spacing: 14) {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("划词胶囊选项自定义（显示与排序）")
                            .font(.system(size: 16, weight: .semibold, design: .serif))
                            .foregroundColor(LuminaTheme.textPrimary)
                        Text("自由勾选需要放入悬浮胶囊的功能，并使用上下箭头调整显示顺序。")
                            .font(.system(size: 11.5))
                            .foregroundColor(LuminaTheme.textSecondary)
                    }
                    Spacer()
                    Button("恢复默认") {
                        settings.resetCapsuleActions()
                        ToastHUD.shared.show("已恢复默认胶囊顺序")
                    }
                    .buttonStyle(.bordered)
                }

                // Live Capsule Preview
                HStack {
                    Text("实时预览：")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundColor(LuminaTheme.textSecondary)
                    HStack(spacing: 4) {
                        Circle()
                            .fill(LuminaTheme.activeTileGradient)
                            .frame(width: 22, height: 22)
                            .overlay(
                                Image(systemName: "sparkle")
                                    .font(.system(size: 9, weight: .bold))
                                    .foregroundColor(LuminaTheme.champagneLight)
                            )
                        ForEach(settings.enabledCapsuleActions) { item in
                            HStack(spacing: 4) {
                                Image(systemName: item.symbolName)
                                    .font(.system(size: 10.5))
                                Text(item.shortName)
                                    .font(.system(size: 11.5, weight: .medium))
                            }
                            .foregroundColor(LuminaTheme.textPrimary)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 5)
                            .background(Capsule().fill(Color.black.opacity(0.05)))
                        }
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 6)
                    .background(
                        Capsule()
                            .fill(Color.white)
                            .shadow(color: Color.black.opacity(0.10), radius: 8, x: 0, y: 3)
                    )
                    Spacer()
                }
                .padding(.vertical, 4)

                // Reorderable Toggle Rows
                VStack(spacing: 8) {
                    ForEach(Array(settings.capsuleActions.enumerated()), id: \.element.id) { idx, item in
                        HStack(spacing: 12) {
                            Toggle("", isOn: Binding(
                                get: { item.isEnabled },
                                set: { settings.toggleCapsuleAction(item.action, enabled: $0) }
                            ))
                            .labelsHidden()
                            .toggleStyle(.switch)

                            Image(systemName: item.action.symbolName)
                                .font(.system(size: 13))
                                .foregroundColor(item.isEnabled ? LuminaTheme.textPrimary : LuminaTheme.textTertiary)
                                .frame(width: 20)

                            Text(item.action.displayName)
                                .font(.system(size: 13, weight: .medium))
                                .foregroundColor(item.isEnabled ? LuminaTheme.textPrimary : LuminaTheme.textSecondary)

                            Spacer()

                            HStack(spacing: 4) {
                                Button(action: { settings.moveCapsuleAction(at: idx, offset: -1) }) {
                                    Image(systemName: "chevron.up")
                                        .font(.system(size: 11, weight: .semibold))
                                        .foregroundColor(idx == 0 ? LuminaTheme.textTertiary : LuminaTheme.textPrimary)
                                        .frame(width: 26, height: 24)
                                        .background(RoundedRectangle(cornerRadius: 6).fill(Color.black.opacity(0.05)))
                                }
                                .buttonStyle(.plain)
                                .disabled(idx == 0)

                                Button(action: { settings.moveCapsuleAction(at: idx, offset: 1) }) {
                                    Image(systemName: "chevron.down")
                                        .font(.system(size: 11, weight: .semibold))
                                        .foregroundColor(idx == settings.capsuleActions.count - 1 ? LuminaTheme.textTertiary : LuminaTheme.textPrimary)
                                        .frame(width: 26, height: 24)
                                        .background(RoundedRectangle(cornerRadius: 6).fill(Color.black.opacity(0.05)))
                                }
                                .buttonStyle(.plain)
                                .disabled(idx == settings.capsuleActions.count - 1)
                            }
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                        .background(
                            RoundedRectangle(cornerRadius: 11)
                                .fill(Color.white.opacity(0.75))
                                .overlay(RoundedRectangle(cornerRadius: 11).stroke(Color.black.opacity(0.05), lineWidth: 1))
                        )
                    }
                }
            }
            .bentoCard()

            // Cloud & System TTS Voice Settings Card
            ttsSettingsCard
        }
    }

    private var ttsSettingsCard: some View {
        let provider = settings.ttsConfig.provider
        return VStack(alignment: .leading, spacing: 14) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("朗读语音设置（云端 TTS / 系统离线）")
                        .font(.system(size: 16, weight: .semibold, design: .serif))
                        .foregroundColor(LuminaTheme.textPrimary)
                    Text("用于划词胶囊「朗读」及独立朗读状态悬浮胶囊，支持阿里云 Qwen TTS、硅基流动、OpenAI 及本机离线语音。")
                        .font(.system(size: 11.5))
                        .foregroundColor(LuminaTheme.textSecondary)
                }
                Spacer()
                Button(action: {
                    tts.togglePreviewSpeak("你好，我是 LuminaAI 语音朗读助手。Hello, welcome to LuminaAI.")
                }) {
                    HStack(spacing: 5) {
                        if tts.isLoading {
                            ProgressView().scaleEffect(0.55).frame(width: 12, height: 12)
                        } else {
                            Image(systemName: tts.isSpeaking ? "stop.fill" : "play.fill")
                                .font(.system(size: 11))
                        }
                        Text(tts.isSpeaking ? "停止试听" : "试听当前音色")
                            .font(.system(size: 12, weight: .medium))
                    }
                    .foregroundColor(.white)
                    .padding(.horizontal, 13)
                    .padding(.vertical, 7)
                    .background(Capsule().fill(LuminaTheme.activeTileGradient))
                }
                .buttonStyle(.plain)
            }

            // Provider Picker + Quick Console Link
            labeledField("语音引擎") {
                HStack(spacing: 10) {
                    Picker("", selection: Binding(
                        get: { settings.ttsConfig.provider },
                        set: { newProv in
                            settings.switchTTSProvider(to: newProv)
                        }
                    )) {
                        ForEach(TTSProviderKind.allCases) { p in
                            Text(p.displayName).tag(p)
                        }
                    }
                    .labelsHidden()
                    .frame(maxWidth: 280, alignment: .leading)

                    if let consoleURL = provider.consoleURL {
                        Button(action: { NSWorkspace.shared.open(consoleURL) }) {
                            HStack(spacing: 4) {
                                Text(provider.consoleLinkLabel)
                                    .font(.system(size: 11.5, weight: .medium))
                                Image(systemName: "arrow.up.right")
                                    .font(.system(size: 10, weight: .semibold))
                            }
                            .foregroundColor(LuminaTheme.textPrimary)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .background(Capsule().fill(Color.black.opacity(0.06)))
                        }
                        .buttonStyle(.plain)
                        .help(consoleURL.absoluteString)
                    }
                }
            }

            if provider != .system {
                HStack(spacing: 14) {
                    labeledField("Base URL") {
                        TextField(provider.defaultBaseURL, text: Binding(
                            get: { settings.ttsConfig.baseURL },
                            set: { var c = settings.ttsConfig; c.baseURL = $0; settings.ttsConfig = c }
                        ))
                        .textFieldStyle(.roundedBorder)
                    }
                    labeledField("模型名称") {
                        TextField(provider.defaultModel, text: Binding(
                            get: { settings.ttsConfig.modelName },
                            set: { var c = settings.ttsConfig; c.modelName = $0; settings.ttsConfig = c }
                        ))
                        .textFieldStyle(.roundedBorder)
                    }
                }

                labeledField("API Key") {
                    HStack(spacing: 8) {
                        if vm.showTTSAPIKeyPlaintext {
                            TextField("输入该 TTS 服务商的 API Key", text: Binding(
                                get: { settings.ttsConfig.apiKey },
                                set: { var c = settings.ttsConfig; c.apiKey = $0; settings.ttsConfig = c }
                            ))
                            .textFieldStyle(.roundedBorder)
                        } else {
                            SecureField("输入该 TTS 服务商的 API Key", text: Binding(
                                get: { settings.ttsConfig.apiKey },
                                set: { var c = settings.ttsConfig; c.apiKey = $0; settings.ttsConfig = c }
                            ))
                            .textFieldStyle(.roundedBorder)
                        }
                        Button(action: { vm.showTTSAPIKeyPlaintext.toggle() }) {
                            Image(systemName: vm.showTTSAPIKeyPlaintext ? "eye.slash" : "eye")
                                .foregroundColor(LuminaTheme.textSecondary)
                        }
                        .buttonStyle(.plain)
                        .help(vm.showTTSAPIKeyPlaintext ? "隐藏 API Key" : "显示 API Key")
                    }
                }
            }

            HStack(spacing: 14) {
                labeledField("预设音色选择") {
                    Picker("", selection: Binding(
                        get: { settings.ttsConfig.voice },
                        set: { var c = settings.ttsConfig; c.voice = $0; settings.ttsConfig = c }
                    )) {
                        ForEach(provider.presetVoices, id: \.id) { item in
                            Text(item.label).tag(item.id)
                        }
                    }
                    .labelsHidden()
                }

                if provider != .system {
                    labeledField("自定义音色 ID（可选覆盖）") {
                        TextField(provider.defaultVoice, text: Binding(
                            get: { settings.ttsConfig.voice },
                            set: { var c = settings.ttsConfig; c.voice = $0; settings.ttsConfig = c }
                        ))
                        .textFieldStyle(.roundedBorder)
                    }
                }

                VStack(alignment: .leading, spacing: 4) {
                    Text(String(format: "语速（%.1f×）", settings.ttsConfig.speed))
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundColor(LuminaTheme.textSecondary)
                    Slider(
                        value: Binding(
                            get: { settings.ttsConfig.speed },
                            set: { var c = settings.ttsConfig; c.speed = $0; settings.ttsConfig = c }
                        ),
                        in: 0.6...1.8,
                        step: 0.1
                    )
                    .frame(width: 150)
                }
            }

            if !tts.lastStatusMessage.isEmpty {
                Text(tts.lastStatusMessage)
                    .font(.system(size: 11.5))
                    .foregroundColor(tts.lastStatusMessage.contains("失败") ? LuminaTheme.coral : LuminaTheme.textSecondary)
            }
        }
        .bentoCard()
    }

    // MARK: - Screenshot Settings Content

    private var screenshotSettingsContent: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 14) {
                Text("全局快捷键截屏提问")
                    .font(.system(size: 16, weight: .semibold, design: .serif))
                    .foregroundColor(LuminaTheme.textPrimary)

                HStack {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("截屏框选快捷键")
                            .font(.system(size: 13, weight: .medium))
                        Text("点击录制后，可自由按下任意单键（如 F1–F12）或任意多键组合（如 ⌘⌥⇧A、⌃⌥S 等）。")
                            .font(.system(size: 11.5))
                            .foregroundColor(LuminaTheme.textSecondary)
                    }
                    Spacer()

                    let recText = vm.recordingPreviewModifiers.isEmpty
                        ? "请按下快捷键 (ESC 取消)..."
                        : "\(vm.recordingPreviewModifiers) + ..."
                    Text(vm.isRecordingHotkey ? recText : settings.screenshotHotkey.displayString)
                        .font(.system(size: 14, weight: .semibold, design: .monospaced))
                        .foregroundColor(vm.isRecordingHotkey ? LuminaTheme.coral : LuminaTheme.textPrimary)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 7)
                        .background(
                            RoundedRectangle(cornerRadius: 10)
                                .fill(Color.white)
                                .overlay(RoundedRectangle(cornerRadius: 10).stroke(vm.isRecordingHotkey ? LuminaTheme.coral : Color.black.opacity(0.1), lineWidth: 1))
                        )

                    Button(action: {
                        if vm.isRecordingHotkey {
                            vm.stopHotkeyRecording()
                        } else {
                            vm.startHotkeyRecording()
                        }
                    }) {
                        Text(vm.isRecordingHotkey ? "取消" : "修改快捷键")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundColor(.white)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 8)
                            .background(Capsule().fill(LuminaTheme.activeTileGradient))
                    }
                    .buttonStyle(.plain)
                }

                Divider().opacity(0.25)

                HStack {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("截图清晰度档位")
                            .font(.system(size: 13, weight: .medium))
                        Text(settings.screenshotQuality.detailDescription)
                            .font(.system(size: 11.5))
                            .foregroundColor(LuminaTheme.textSecondary)
                    }
                    Spacer()
                    Picker("", selection: $settings.screenshotQuality) {
                        ForEach(ScreenshotQuality.allCases) { q in
                            Text(q.rawValue).tag(q)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .frame(width: 240)
                }

                Divider().opacity(0.25)

                Toggle("提取文字（OCR）时优先使用 macOS 本机 Vision 离线高精度识别（速度更快且零费用，未识别到文字时自动回退到多模态 AI）", isOn: $settings.useNativeVisionOCRFirst)
                    .font(.system(size: 13))

                HStack {
                    Text("框选截屏包含暗角遮罩、呼吸准星指针、L 型角标及悬浮工具条（复制 / OCR / AI 翻译 / AI 提问）。")
                        .font(.system(size: 11.5))
                        .foregroundColor(LuminaTheme.textSecondary)
                    Spacer()
                    Button("立即体验截屏") {
                        NotificationCenter.default.post(name: .luminaTriggerScreenshot, object: nil)
                    }
                    .buttonStyle(.bordered)
                }
            }
            .bentoCard()
        }
    }

    // MARK: - Radial Menu Management Content

    private var radialMenuContent: some View {
        let curatedSymbols = [
            "doc.on.doc", "doc.on.clipboard", "scissors", "arrow.uturn.backward",
            "magnifyingglass", "terminal", "folder", "safari",
            "camera", "sparkles", "paperplane", "bookmark",
            "play.fill", "speaker.wave.2", "lock", "gearshape"
        ]
        let isRecordingGlobal = (vm.recordingTarget == .radialGlobal)

        return VStack(alignment: .leading, spacing: 16) {
            // Card 1: Enable & Hold-Hotkey Recorder
            VStack(alignment: .leading, spacing: 14) {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("快捷轮盘（Radial Menu）")
                            .font(.system(size: 16, weight: .semibold, design: .serif))
                            .foregroundColor(LuminaTheme.textPrimary)
                        Text("按住专属快捷键在鼠标四周弹出毛玻璃圆环，滑动选中槽位后松开即触发，停在中心松手取消。")
                            .font(.system(size: 11.5))
                            .foregroundColor(LuminaTheme.textSecondary)
                    }
                    Spacer()
                    Toggle("", isOn: $settings.enableRadialMenu)
                        .labelsHidden()
                        .toggleStyle(.switch)
                }

                Divider().opacity(0.25)

                HStack {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("轮盘按住呼出快捷键")
                            .font(.system(size: 13, weight: .medium))
                        Text("兼容 F1–F12 单键、任意多修饰键组合及鼠标侧键宏绑定。")
                            .font(.system(size: 11.5))
                            .foregroundColor(LuminaTheme.textSecondary)
                    }
                    Spacer()

                    let recText = vm.recordingPreviewModifiers.isEmpty
                        ? "请按下快捷键 (ESC 取消)..."
                        : "\(vm.recordingPreviewModifiers) + ..."
                    Text(isRecordingGlobal ? recText : settings.radialHotkey.displayString)
                        .font(.system(size: 14, weight: .semibold, design: .monospaced))
                        .foregroundColor(isRecordingGlobal ? LuminaTheme.coral : LuminaTheme.textPrimary)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 7)
                        .background(
                            RoundedRectangle(cornerRadius: 10)
                                .fill(Color.white)
                                .overlay(RoundedRectangle(cornerRadius: 10).stroke(isRecordingGlobal ? LuminaTheme.coral : Color.black.opacity(0.1), lineWidth: 1))
                        )

                    Button(action: {
                        if isRecordingGlobal {
                            vm.stopHotkeyRecording()
                        } else {
                            vm.startHotkeyRecording(target: .radialGlobal)
                        }
                    }) {
                        Text(isRecordingGlobal ? "取消" : "修改快捷键")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundColor(.white)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 8)
                            .background(Capsule().fill(LuminaTheme.activeTileGradient))
                    }
                    .buttonStyle(.plain)
                }
            }
            .bentoCard()

            // Card 2 & 3 side-by-side: Slot List + Selected Slot Detail Editor
            HStack(alignment: .top, spacing: 16) {
                // Left: Slot list (add, delete, reorder)
                VStack(alignment: .leading, spacing: 12) {
                    HStack {
                        Text("轮盘槽位（\(settings.radialSlots.count) 个）")
                            .font(.system(size: 15, weight: .semibold, design: .serif))
                            .foregroundColor(LuminaTheme.textPrimary)
                        Spacer()
                        Button(action: {
                            let created = settings.addRadialSlot()
                            vm.selectedRadialSlotID = created.id
                        }) {
                            HStack(spacing: 4) {
                                Image(systemName: "plus")
                                    .font(.system(size: 11, weight: .bold))
                                Text("新增槽位")
                                    .font(.system(size: 11.5, weight: .medium))
                            }
                            .foregroundColor(.white)
                            .padding(.horizontal, 11)
                            .padding(.vertical, 6)
                            .background(Capsule().fill(LuminaTheme.activeTileGradient))
                        }
                        .buttonStyle(.plain)
                    }

                    if settings.radialSlots.isEmpty {
                        Text("暂无槽位，点击右上角「新增槽位」添加常用应用或快捷键。")
                            .font(.system(size: 12))
                            .foregroundColor(LuminaTheme.textSecondary)
                            .padding(.vertical, 24)
                    } else {
                        VStack(spacing: 7) {
                            ForEach(Array(settings.radialSlots.enumerated()), id: \.element.id) { idx, slot in
                                let isSelected = (vm.selectedRadialSlotID == slot.id)
                                HStack(spacing: 10) {
                                    RadialSlotIconView(slot: slot, iconSize: 26)
                                        .frame(width: 30, height: 30)

                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(slot.title)
                                            .font(.system(size: 13, weight: .semibold))
                                            .foregroundColor(LuminaTheme.textPrimary)
                                            .lineLimit(1)
                                        Text(slot.actionType == .launchApp ? (URL(fileURLWithPath: slot.appPath).deletingPathExtension().lastPathComponent) : "快捷键 \(slot.shortcut.displayString)")
                                            .font(.system(size: 10.5))
                                            .foregroundColor(LuminaTheme.textSecondary)
                                            .lineLimit(1)
                                    }

                                    Spacer()

                                    HStack(spacing: 3) {
                                        Button(action: { settings.moveRadialSlot(at: idx, offset: -1) }) {
                                            Image(systemName: "chevron.up")
                                                .font(.system(size: 10, weight: .semibold))
                                                .foregroundColor(idx == 0 ? LuminaTheme.textTertiary : LuminaTheme.textPrimary)
                                                .frame(width: 22, height: 22)
                                                .background(RoundedRectangle(cornerRadius: 5).fill(Color.black.opacity(0.05)))
                                        }
                                        .buttonStyle(.plain)
                                        .disabled(idx == 0)

                                        Button(action: { settings.moveRadialSlot(at: idx, offset: 1) }) {
                                            Image(systemName: "chevron.down")
                                                .font(.system(size: 10, weight: .semibold))
                                                .foregroundColor(idx == settings.radialSlots.count - 1 ? LuminaTheme.textTertiary : LuminaTheme.textPrimary)
                                                .frame(width: 22, height: 22)
                                                .background(RoundedRectangle(cornerRadius: 5).fill(Color.black.opacity(0.05)))
                                        }
                                        .buttonStyle(.plain)
                                        .disabled(idx == settings.radialSlots.count - 1)

                                        Button(action: {
                                            settings.deleteRadialSlot(id: slot.id)
                                            if vm.selectedRadialSlotID == slot.id {
                                                vm.selectedRadialSlotID = settings.radialSlots.first?.id
                                            }
                                        }) {
                                            Image(systemName: "trash")
                                                .font(.system(size: 10.5))
                                                .foregroundColor(LuminaTheme.coral)
                                                .frame(width: 22, height: 22)
                                                .background(RoundedRectangle(cornerRadius: 5).fill(LuminaTheme.coral.opacity(0.10)))
                                        }
                                        .buttonStyle(.plain)
                                    }
                                }
                                .padding(.horizontal, 10)
                                .padding(.vertical, 8)
                                .background(
                                    RoundedRectangle(cornerRadius: 11)
                                        .fill(isSelected ? Color.white : Color.white.opacity(0.55))
                                        .overlay(
                                            RoundedRectangle(cornerRadius: 11)
                                                .stroke(isSelected ? LuminaTheme.charcoalDark.opacity(0.55) : Color.black.opacity(0.05), lineWidth: isSelected ? 1.4 : 1)
                                        )
                                )
                                .contentShape(Rectangle())
                                .onTapGesture {
                                    vm.selectedRadialSlotID = slot.id
                                }
                            }
                        }
                    }
                }
                .bentoCard()
                .frame(width: 315)

                // Right: Selected Slot Editor
                VStack(alignment: .leading, spacing: 14) {
                    if let selID = vm.selectedRadialSlotID,
                       let currentSlot = settings.radialSlots.first(where: { $0.id == selID }) {
                        HStack {
                            Text("编辑槽位：\(currentSlot.title)")
                                .font(.system(size: 15, weight: .semibold, design: .serif))
                                .foregroundColor(LuminaTheme.textPrimary)
                            Spacer()
                            RadialSlotIconView(slot: currentSlot, iconSize: 28)
                                .frame(width: 36, height: 36)
                                .background(Circle().fill(Color.white).shadow(color: Color.black.opacity(0.08), radius: 4, x: 0, y: 2))
                        }

                        labeledField("槽位名称") {
                            TextField("输入名称", text: Binding(
                                get: { currentSlot.title },
                                set: { newTitle in
                                    var updated = currentSlot
                                    updated.title = newTitle
                                    settings.updateRadialSlot(updated)
                                }
                            ))
                            .textFieldStyle(.roundedBorder)
                        }

                        labeledField("绑定动作类型") {
                            Picker("", selection: Binding(
                                get: { currentSlot.actionType },
                                set: { newType in
                                    var updated = currentSlot
                                    updated.actionType = newType
                                    settings.updateRadialSlot(updated)
                                }
                            )) {
                                ForEach(RadialActionType.allCases) { t in
                                    Text(t.displayName).tag(t)
                                }
                            }
                            .pickerStyle(.segmented)
                            .labelsHidden()
                        }

                        if currentSlot.actionType == .launchApp {
                            labeledField("目标应用程序") {
                                HStack(spacing: 8) {
                                    Text(currentSlot.appPath.isEmpty ? "尚未选择应用" : currentSlot.appPath)
                                        .font(.system(size: 11.5, design: .monospaced))
                                        .foregroundColor(LuminaTheme.textSecondary)
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                        .padding(.horizontal, 10)
                                        .padding(.vertical, 6)
                                        .background(RoundedRectangle(cornerRadius: 8).fill(Color.white))

                                    Button("选择应用...") {
                                        let panel = NSOpenPanel()
                                        panel.directoryURL = URL(fileURLWithPath: "/Applications")
                                        panel.allowsMultipleSelection = false
                                        panel.canChooseDirectories = false
                                        panel.canChooseFiles = true
                                        panel.allowedContentTypes = [.application]
                                        if panel.runModal() == .OK, let url = panel.url {
                                            var updated = currentSlot
                                            updated.appPath = url.path
                                            if updated.title == "新槽位" || updated.title.isEmpty {
                                                updated.title = url.deletingPathExtension().lastPathComponent
                                            }
                                            updated.iconType = .appIcon
                                            settings.updateRadialSlot(updated)
                                        }
                                    }
                                    .buttonStyle(.bordered)
                                }
                            }
                        } else {
                            let isRecSlot = (vm.recordingTarget == .radialSlot(currentSlot.id))
                            labeledField("模拟发送快捷键（直接发送给当前前台应用）") {
                                HStack(spacing: 10) {
                                    let slotRecText = vm.recordingPreviewModifiers.isEmpty
                                        ? "请按下快捷键 (ESC 取消)..."
                                        : "\(vm.recordingPreviewModifiers) + ..."
                                    Text(isRecSlot ? slotRecText : currentSlot.shortcut.displayString)
                                        .font(.system(size: 13.5, weight: .semibold, design: .monospaced))
                                        .foregroundColor(isRecSlot ? LuminaTheme.coral : LuminaTheme.textPrimary)
                                        .padding(.horizontal, 12)
                                        .padding(.vertical, 6)
                                        .background(
                                            RoundedRectangle(cornerRadius: 8)
                                                .fill(Color.white)
                                                .overlay(RoundedRectangle(cornerRadius: 8).stroke(isRecSlot ? LuminaTheme.coral : Color.black.opacity(0.1), lineWidth: 1))
                                        )
                                    Button(isRecSlot ? "取消" : "录制快捷键") {
                                        if isRecSlot {
                                            vm.stopHotkeyRecording()
                                        } else {
                                            vm.startHotkeyRecording(target: .radialSlot(currentSlot.id))
                                        }
                                    }
                                    .buttonStyle(.bordered)
                                    Spacer()
                                }
                            }
                        }

                        Divider().opacity(0.25)

                        labeledField("槽位图标来源") {
                            Picker("", selection: Binding(
                                get: { currentSlot.iconType },
                                set: { newIconType in
                                    var updated = currentSlot
                                    updated.iconType = newIconType
                                    settings.updateRadialSlot(updated)
                                }
                            )) {
                                ForEach(RadialIconType.allCases) { t in
                                    Text(t.displayName).tag(t)
                                }
                            }
                            .pickerStyle(.segmented)
                            .labelsHidden()
                        }

                        switch currentSlot.iconType {
                        case .appIcon:
                            let resolvedPath = currentSlot.effectiveIconAppPath
                            VStack(alignment: .leading, spacing: 6) {
                                HStack(spacing: 8) {
                                    Text(resolvedPath.isEmpty ? "尚未选择图标来源应用" : URL(fileURLWithPath: resolvedPath).deletingPathExtension().lastPathComponent + "  (" + resolvedPath + ")")
                                        .font(.system(size: 11.5, design: .monospaced))
                                        .foregroundColor(LuminaTheme.textSecondary)
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                        .padding(.horizontal, 10)
                                        .padding(.vertical, 6)
                                        .background(RoundedRectangle(cornerRadius: 8).fill(Color.white))

                                    Button("选择应用图标...") {
                                        let panel = NSOpenPanel()
                                        panel.directoryURL = URL(fileURLWithPath: "/Applications")
                                        panel.allowsMultipleSelection = false
                                        panel.canChooseDirectories = false
                                        panel.canChooseFiles = true
                                        panel.allowedContentTypes = [.application]
                                        if panel.runModal() == .OK, let url = panel.url {
                                            var updated = currentSlot
                                            updated.iconAppPath = url.path
                                            updated.iconType = .appIcon
                                            settings.updateRadialSlot(updated)
                                        }
                                    }
                                    .buttonStyle(.bordered)

                                    if currentSlot.actionType == .launchApp && !(currentSlot.iconAppPath ?? "").isEmpty {
                                        Button("跟随目标应用") {
                                            var updated = currentSlot
                                            updated.iconAppPath = nil
                                            settings.updateRadialSlot(updated)
                                        }
                                        .buttonStyle(.bordered)
                                    }
                                }
                                Text("独立选择任意本地 App 提取高清原生图标，不影响「模拟快捷键」或「打开应用」的动作配置。")
                                    .font(.system(size: 11))
                                    .foregroundColor(LuminaTheme.textSecondary)
                            }

                        case .sfSymbol:
                            VStack(alignment: .leading, spacing: 8) {
                                TextField("输入 SF Symbol 名称，如 sparkle", text: Binding(
                                    get: { currentSlot.symbolName },
                                    set: { sym in
                                        var updated = currentSlot
                                        updated.symbolName = sym
                                        settings.updateRadialSlot(updated)
                                    }
                                ))
                                .textFieldStyle(.roundedBorder)

                                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 6), count: 8), spacing: 6) {
                                    ForEach(curatedSymbols, id: \.self) { sym in
                                        Button(action: {
                                            var updated = currentSlot
                                            updated.symbolName = sym
                                            settings.updateRadialSlot(updated)
                                        }) {
                                            Image(systemName: sym)
                                                .font(.system(size: 13))
                                                .foregroundColor(currentSlot.symbolName == sym ? .white : LuminaTheme.textPrimary)
                                                .frame(width: 32, height: 30)
                                                .background(
                                                    RoundedRectangle(cornerRadius: 7)
                                                        .fill(currentSlot.symbolName == sym ? LuminaTheme.charcoalDark : Color.black.opacity(0.05))
                                                )
                                        }
                                        .buttonStyle(.plain)
                                    }
                                }
                            }

                        case .customImage:
                            HStack(spacing: 10) {
                                Button("上传本地图片...") {
                                    let panel = NSOpenPanel()
                                    panel.allowsMultipleSelection = false
                                    panel.canChooseDirectories = false
                                    panel.canChooseFiles = true
                                    panel.allowedContentTypes = [.image]
                                    if panel.runModal() == .OK, let url = panel.url {
                                        if let fname = settings.saveCustomRadialIcon(from: url, for: currentSlot.id) {
                                            var updated = currentSlot
                                            updated.customIconFilename = fname
                                            updated.iconType = .customImage
                                            settings.updateRadialSlot(updated)
                                            ToastHUD.shared.show("已更新自定义图标")
                                        }
                                    }
                                }
                                .buttonStyle(.bordered)
                                Text("支持 PNG / JPG / WebP / ICNS，自动缩放缓存为 128×128 轻量图标。")
                                    .font(.system(size: 11))
                                    .foregroundColor(LuminaTheme.textSecondary)
                            }
                        }
                    } else {
                        Text("请在左侧选择一个槽位进行编辑，或点击「新增槽位」。")
                            .font(.system(size: 13))
                            .foregroundColor(LuminaTheme.textSecondary)
                            .padding(.vertical, 40)
                            .frame(maxWidth: .infinity, alignment: .center)
                    }
                }
                .bentoCard()
                .frame(maxWidth: .infinity)
            }
        }
    }

    // MARK: - Clipboard History Settings Content

    private var clipboardHistoryContent: some View {
        let isRecClipboard = (vm.recordingTarget == .clipboardGlobal)
        let usedMB = Double(clipboardStore.totalStorageBytes) / (1024.0 * 1024.0)

        return VStack(alignment: .leading, spacing: 16) {
            // Card 1: Enable, Hotkey & Default Paste Mode
            VStack(alignment: .leading, spacing: 14) {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("剪贴板历史（Clipboard History）")
                            .font(.system(size: 16, weight: .semibold, design: .serif))
                            .foregroundColor(LuminaTheme.textPrimary)
                        Text("后台轻量监听系统剪贴板（自动去重），支持纯文本、富文本与图片预览，按下快捷键在光标旁呼出毛玻璃浮窗。")
                            .font(.system(size: 11.5))
                            .foregroundColor(LuminaTheme.textSecondary)
                    }
                    Spacer()
                    Toggle("", isOn: $settings.enableClipboardHistory)
                        .labelsHidden()
                        .toggleStyle(.switch)
                }

                Divider().opacity(0.25)

                HStack {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("剪贴板浮窗呼出快捷键")
                            .font(.system(size: 13, weight: .medium))
                        Text("支持自由录制任意组合键、F 键或绑定到鼠标侧键宏，随时在光标旁一键呼出。")
                            .font(.system(size: 11.5))
                            .foregroundColor(LuminaTheme.textSecondary)
                    }
                    Spacer()

                    let recText = vm.recordingPreviewModifiers.isEmpty
                        ? "请按下快捷键 (ESC 取消)..."
                        : "\(vm.recordingPreviewModifiers) + ..."
                    Text(isRecClipboard ? recText : settings.clipboardHotkey.displayString)
                        .font(.system(size: 14, weight: .semibold, design: .monospaced))
                        .foregroundColor(isRecClipboard ? LuminaTheme.coral : LuminaTheme.textPrimary)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 7)
                        .background(
                            RoundedRectangle(cornerRadius: 10)
                                .fill(Color.white)
                                .overlay(RoundedRectangle(cornerRadius: 10).stroke(isRecClipboard ? LuminaTheme.coral : Color.black.opacity(0.1), lineWidth: 1))
                        )

                    Button(action: {
                        if isRecClipboard {
                            vm.stopHotkeyRecording()
                        } else {
                            vm.startHotkeyRecording(target: .clipboardGlobal)
                        }
                    }) {
                        Text(isRecClipboard ? "取消" : "修改快捷键")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundColor(.white)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 8)
                            .background(Capsule().fill(LuminaTheme.activeTileGradient))
                    }
                    .buttonStyle(.plain)
                }

                Divider().opacity(0.25)

                HStack {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("富文本条目默认粘贴方式")
                            .font(.system(size: 13, weight: .medium))
                        Text("悬停在富文本卡片上时，右上角会显示极简按钮支持单次切换为另一种模式粘贴。")
                            .font(.system(size: 11.5))
                            .foregroundColor(LuminaTheme.textSecondary)
                    }
                    Spacer()
                    Picker("", selection: $settings.clipboardDefaultPasteMode) {
                        ForEach(ClipboardPasteMode.allCases) { mode in
                            Text("默认\(mode.rawValue)").tag(mode)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .frame(width: 190)
                }

                HStack {
                    Text("支持键盘 ↑ ↓ 选择、回车直接粘贴并收起，点击外部自动关闭，右上角图钉可固定。")
                        .font(.system(size: 11.5))
                        .foregroundColor(LuminaTheme.textSecondary)
                    Spacer()
                    Button("立即呼出剪贴板浮窗") {
                        ClipboardPanelController.shared.show()
                    }
                    .buttonStyle(.bordered)
                }
            }
            .bentoCard()

            // Card 2: Storage Policy & Quota Management
            VStack(alignment: .leading, spacing: 14) {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("存储策略与空间上限")
                            .font(.system(size: 16, weight: .semibold, design: .serif))
                            .foregroundColor(LuminaTheme.textPrimary)
                        Text(String(format: "当前已保存 %d 条记录 · 已占用 %.2f MB 磁盘空间（超限时自动按最旧优先清理）", clipboardStore.items.count, usedMB))
                            .font(.system(size: 11.5))
                            .foregroundColor(LuminaTheme.textSecondary)
                    }
                    Spacer()
                    Button(action: {
                        clipboardStore.clearAll()
                        ToastHUD.shared.show("已清空全部剪贴板历史")
                    }) {
                        HStack(spacing: 5) {
                            Image(systemName: "trash")
                                .font(.system(size: 11.5))
                            Text("一键清空")
                                .font(.system(size: 12, weight: .medium))
                        }
                        .foregroundColor(LuminaTheme.coral)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(Capsule().fill(LuminaTheme.coral.opacity(0.11)))
                    }
                    .buttonStyle(.plain)
                }

                HStack(spacing: 24) {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("最大保留条数（上限 500 条）")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundColor(LuminaTheme.textPrimary)
                        HStack(spacing: 8) {
                            Picker("", selection: $settings.clipboardMaxItems) {
                                Text("50 条").tag(50)
                                Text("100 条").tag(100)
                                Text("200 条").tag(200)
                                Text("300 条").tag(300)
                                Text("500 条").tag(500)
                            }
                            .labelsHidden()
                            .frame(width: 110)

                            Stepper("\(settings.clipboardMaxItems) 条", value: $settings.clipboardMaxItems, in: 20...500, step: 20)
                                .font(.system(size: 12))
                        }
                    }

                    VStack(alignment: .leading, spacing: 6) {
                        Text("最大占用存储空间（MB）")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundColor(LuminaTheme.textPrimary)
                        HStack(spacing: 8) {
                            Picker("", selection: $settings.clipboardMaxStorageMB) {
                                Text("20 MB").tag(20)
                                Text("50 MB").tag(50)
                                Text("100 MB").tag(100)
                                Text("200 MB").tag(200)
                                Text("500 MB").tag(500)
                            }
                            .labelsHidden()
                            .frame(width: 110)

                            TextField("100", value: $settings.clipboardMaxStorageMB, format: .number)
                                .textFieldStyle(.roundedBorder)
                                .frame(width: 68)
                            Text("MB")
                                .font(.system(size: 12))
                                .foregroundColor(LuminaTheme.textSecondary)
                        }
                    }
                    Spacer()
                }
            }
            .bentoCard()
        }
    }

    // MARK: - Appearance & Permissions Content

    private var appearanceAndPermissionContent: some View {
        VStack(alignment: .leading, spacing: 16) {
            // Presence card
            VStack(alignment: .leading, spacing: 12) {
                Text("图标显示位置（Dock 栏 / 顶部菜单栏）")
                    .font(.system(size: 16, weight: .semibold, design: .serif))
                    .foregroundColor(LuminaTheme.textPrimary)

                Toggle("在 Dock 栏显示应用图标", isOn: Binding(
                    get: { settings.showInDock },
                    set: { settings.applyPresenceChange(dock: $0, menuBar: settings.showInMenuBar) }
                ))
                .font(.system(size: 13))

                Toggle("在顶部菜单栏显示常驻图标", isOn: Binding(
                    get: { settings.showInMenuBar },
                    set: { settings.applyPresenceChange(dock: settings.showInDock, menuBar: $0) }
                ))
                .font(.system(size: 13))

                Toggle("开机自动启动（登录 macOS 时自动在后台运行）", isOn: Binding(
                    get: { settings.launchAtLogin },
                    set: { settings.setLaunchAtLogin($0) }
                ))
                .font(.system(size: 13))

                Text("提示：为避免应用无法唤出，Dock 与菜单栏至少会保留一个入口。")
                    .font(.system(size: 11.5))
                    .foregroundColor(LuminaTheme.textSecondary)

                Divider().opacity(0.25)

                HStack {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("软件版本与自动更新（当前 v\(updater.currentVersion)）")
                            .font(.system(size: 13, weight: .medium))
                            .foregroundColor(LuminaTheme.textPrimary)
                        Text("已自动关联官方 GitHub 仓库，一键下载后自动使用本机证书重签，无需重新授权权限。")
                            .font(.system(size: 11))
                            .foregroundColor(LuminaTheme.textSecondary)
                    }
                    Spacer()
                    Button(action: { updater.checkForUpdates(silent: false) }) {
                        Text("立即检查更新")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundColor(.white)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 7)
                            .background(Capsule().fill(LuminaTheme.activeTileGradient))
                    }
                    .buttonStyle(.plain)
                }
            }
            .bentoCard()

            // Permissions card
            VStack(alignment: .leading, spacing: 14) {
                HStack {
                    Text("macOS 系统权限状态")
                        .font(.system(size: 16, weight: .semibold, design: .serif))
                        .foregroundColor(LuminaTheme.textPrimary)
                    Spacer()
                    Button("重新检测") {
                        permissions.refreshStatus()
                    }
                    .buttonStyle(.bordered)
                }

                permissionRow(
                    title: "辅助功能（Accessibility）",
                    desc: "用于全局监听鼠标划词选区并弹出悬浮操作胶囊。",
                    granted: permissions.hasAccessibility,
                    onRequest: { permissions.requestAccessibilityPrompt() },
                    onOpenSettings: { permissions.openAccessibilitySettings() }
                )

                Divider().opacity(0.25)

                permissionRow(
                    title: "屏幕录制（Screen Recording）",
                    desc: "用于快捷键框选截屏、本机 OCR 提取文字及多模态 AI 识图。",
                    granted: permissions.hasScreenRecording,
                    onRequest: { permissions.requestScreenRecordingPrompt() },
                    onOpenSettings: { permissions.openScreenRecordingSettings() }
                )
            }
            .bentoCard()
        }
    }

    private func permissionRow(
        title: String,
        desc: String,
        granted: Bool,
        onRequest: @escaping () -> Void,
        onOpenSettings: @escaping () -> Void
    ) -> some View {
        HStack(spacing: 12) {
            Circle()
                .fill(granted ? LuminaTheme.emerald.opacity(0.15) : LuminaTheme.coral.opacity(0.15))
                .frame(width: 36, height: 36)
                .overlay(
                    Image(systemName: granted ? "checkmark.shield.fill" : "exclamationmark.shield.fill")
                        .foregroundColor(granted ? LuminaTheme.emerald : LuminaTheme.coral)
                )

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 8) {
                    Text(title)
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundColor(LuminaTheme.textPrimary)
                    Text(granted ? "已授权" : "未授权")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundColor(granted ? LuminaTheme.emerald : LuminaTheme.coral)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 2)
                        .background(Capsule().fill((granted ? LuminaTheme.emerald : LuminaTheme.coral).opacity(0.12)))
                }
                Text(desc)
                    .font(.system(size: 11.5))
                    .foregroundColor(LuminaTheme.textSecondary)
            }

            Spacer()

            if !granted {
                Button("请求弹窗", action: onRequest)
                    .buttonStyle(.bordered)
                Button(action: onOpenSettings) {
                    Text("前往系统设置")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundColor(.white)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(Capsule().fill(LuminaTheme.activeTileGradient))
                }
                .buttonStyle(.plain)
            }
        }
    }

    // MARK: - Background Logs Content (With Retention & Line Cap)

    private var logsContent: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("后台运行与错误日志")
                        .font(.system(size: 16, weight: .semibold, design: .serif))
                        .foregroundColor(LuminaTheme.textPrimary)
                    Text("\(logger.logFileURL.path)  （当前 \(logger.currentLineCount) 行）")
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundColor(LuminaTheme.textSecondary)
                }
                Spacer()
                Button("立即清理过期") {
                    logger.pruneNow()
                    ToastHUD.shared.show("已按保留策略清理日志")
                }
                .buttonStyle(.bordered)
                Button("刷新") { logger.reloadRecentLogs() }
                    .buttonStyle(.bordered)
                Button("清空") { logger.clearLogs() }
                    .buttonStyle(.bordered)
                Button(action: { logger.revealInFinder() }) {
                    Text("在 Finder 中查看")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundColor(.white)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(Capsule().fill(LuminaTheme.activeTileGradient))
                }
                .buttonStyle(.plain)
            }

            // Retention & Max Lines Controls
            HStack(spacing: 18) {
                HStack(spacing: 6) {
                    Text("日志保留时长")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundColor(LuminaTheme.textSecondary)
                    Picker("", selection: $settings.logRetentionPeriod) {
                        ForEach(LogRetentionPeriod.allCases) { p in
                            Text(p.rawValue).tag(p)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .frame(width: 170)
                }

                HStack(spacing: 6) {
                    Text("最大保存行数")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundColor(LuminaTheme.textSecondary)
                    Picker("", selection: $settings.logMaxLines) {
                        Text("200 行").tag(200)
                        Text("500 行").tag(500)
                        Text("2000 行").tag(2000)
                        Text("5000 行").tag(5000)
                    }
                    .labelsHidden()
                    .frame(width: 100)
                }

                Spacer()
                Text("已启用 3 秒去重与写入限流，防止异常死循环刷爆磁盘")
                    .font(.system(size: 11))
                    .foregroundColor(LuminaTheme.textSecondary)
            }
            .padding(10)
            .background(RoundedRectangle(cornerRadius: 10).fill(Color.black.opacity(0.03)))

            ScrollView {
                Text(logger.recentLogText.isEmpty ? "暂无日志记录。" : logger.recentLogText)
                    .font(.system(size: 11.5, design: .monospaced))
                    .foregroundColor(LuminaTheme.textPrimary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .textSelection(.enabled)
                    .padding(12)
            }
            .frame(height: 330)
            .background(
                RoundedRectangle(cornerRadius: 12)
                    .fill(Color.white.opacity(0.9))
                    .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color.black.opacity(0.08), lineWidth: 1))
            )
        }
        .bentoCard()
    }

    // MARK: - GitHub Update Modal Overlay

    private var updateModalOverlay: some View {
        ZStack {
            Color.black.opacity(0.32)
                .ignoresSafeArea()
                .onTapGesture { updater.showUpdateSheet = false }

            VStack(alignment: .leading, spacing: 14) {
                HStack {
                    Text("软件更新")
                        .font(.system(size: 18, weight: .semibold, design: .serif))
                        .foregroundColor(LuminaTheme.textPrimary)
                    Spacer()
                    Button(action: { updater.showUpdateSheet = false }) {
                        Image(systemName: "xmark")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundColor(LuminaTheme.textSecondary)
                            .frame(width: 28, height: 28)
                            .background(Circle().fill(Color.black.opacity(0.06)))
                    }
                    .buttonStyle(.plain)
                }

                switch updater.status {
                case .available(let latest, let pendingReleases):
                    HStack(spacing: 8) {
                        Text("发现新版本 v\(latest.version)")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundColor(LuminaTheme.emerald)
                        Text("（当前 v\(updater.currentVersion)，共跨越 \(pendingReleases.count) 个版本）")
                            .font(.system(size: 12))
                            .foregroundColor(LuminaTheme.textSecondary)
                    }

                    ScrollView {
                        VStack(alignment: .leading, spacing: 10) {
                            ForEach(pendingReleases) { rel in
                                releaseCardRow(rel)
                            }
                        }
                    }
                    .frame(maxHeight: 220)

                    HStack {
                        Spacer()
                        Button("稍后") { updater.showUpdateSheet = false }
                            .buttonStyle(.bordered)
                        Button(action: { updater.downloadAndInstall(from: latest.downloadURL) }) {
                            Text("一键更新至 v\(latest.version) 并重启")
                                .font(.system(size: 12.5, weight: .medium))
                                .foregroundColor(.white)
                                .padding(.horizontal, 16)
                                .padding(.vertical, 8)
                                .background(Capsule().fill(LuminaTheme.activeTileGradient))
                        }
                        .buttonStyle(.plain)
                    }

                case .upToDate(let recentReleases):
                    Text("当前已是最新版本 v\(updater.currentVersion)")
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundColor(LuminaTheme.emerald)
                    if !recentReleases.isEmpty {
                        Text("最近版本更新说明：")
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundColor(LuminaTheme.textSecondary)
                        ScrollView {
                            VStack(alignment: .leading, spacing: 10) {
                                ForEach(recentReleases) { rel in
                                    releaseCardRow(rel)
                                }
                            }
                        }
                        .frame(maxHeight: 190)
                    }
                    HStack {
                        Spacer()
                        Button("好的") { updater.showUpdateSheet = false }
                            .buttonStyle(.bordered)
                    }

                case .downloading:
                    HStack(spacing: 10) {
                        ProgressView().scaleEffect(0.75)
                        Text("正在从 GitHub 下载更新包...")
                            .font(.system(size: 13))
                    }
                    .padding(.vertical, 14)

                case .installing:
                    HStack(spacing: 10) {
                        ProgressView().scaleEffect(0.75)
                        Text("正在本地重签名（保留系统权限）并准备重启...")
                            .font(.system(size: 13))
                    }
                    .padding(.vertical, 14)

                case .error(let msg):
                    Text(msg)
                        .font(.system(size: 13))
                        .foregroundColor(LuminaTheme.coral)
                    HStack {
                        Spacer()
                        Button("重试") { updater.checkForUpdates(silent: false) }
                            .buttonStyle(.bordered)
                        Button("关闭") { updater.showUpdateSheet = false }
                            .buttonStyle(.bordered)
                    }

                default:
                    HStack(spacing: 10) {
                        ProgressView().scaleEffect(0.75)
                        Text("正在检查更新...")
                            .font(.system(size: 13))
                    }
                    .padding(.vertical, 14)
                }
            }
            .padding(22)
            .frame(width: 500)
            .background(
                RoundedRectangle(cornerRadius: 22, style: .continuous)
                    .fill(LuminaTheme.cardBg)
                    .shadow(color: Color.black.opacity(0.24), radius: 24, x: 0, y: 12)
            )
        }
    }

    private func releaseCardRow(_ rel: ReleaseItem) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                Text("v\(rel.version)")
                    .font(.system(size: 12.5, weight: .bold, design: .monospaced))
                    .foregroundColor(LuminaTheme.textPrimary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 2)
                    .background(Capsule().fill(Color.black.opacity(0.06)))
                if rel.title != "v\(rel.version)" {
                    Text(rel.title)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundColor(LuminaTheme.textPrimary)
                        .lineLimit(1)
                }
                Spacer()
                if !rel.publishedDate.isEmpty {
                    Text(rel.publishedDate)
                        .font(.system(size: 11))
                        .foregroundColor(LuminaTheme.textSecondary)
                }
            }
            Text(rel.notes)
                .font(.system(size: 12))
                .foregroundColor(LuminaTheme.textPrimary.opacity(0.85))
                .lineSpacing(3)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(11)
        .background(
            RoundedRectangle(cornerRadius: 12)
                .fill(Color.white.opacity(0.88))
                .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color.black.opacity(0.06), lineWidth: 1))
        )
    }

    // MARK: - Permission Guide Modal Overlay

    private var permissionGuideOverlay: some View {
        ZStack {
            Color.black.opacity(0.32)
                .ignoresSafeArea()
                .onTapGesture { permissions.showGuideModal = false }

            VStack(alignment: .leading, spacing: 16) {
                HStack {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("需要授予系统权限")
                            .font(.system(size: 18, weight: .semibold, design: .serif))
                            .foregroundColor(LuminaTheme.textPrimary)
                        Text("为了使用全局划词与快捷键截屏提问，请在系统设置中勾选 LuminaAI。")
                            .font(.system(size: 12))
                            .foregroundColor(LuminaTheme.textSecondary)
                    }
                    Spacer()
                    Button(action: { permissions.showGuideModal = false }) {
                        Image(systemName: "xmark")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundColor(LuminaTheme.textSecondary)
                            .frame(width: 28, height: 28)
                            .background(Circle().fill(Color.black.opacity(0.06)))
                    }
                    .buttonStyle(.plain)
                }

                permissionRow(
                    title: "辅助功能",
                    desc: "全局划词选区读取必需权限",
                    granted: permissions.hasAccessibility,
                    onRequest: { permissions.requestAccessibilityPrompt() },
                    onOpenSettings: { permissions.openAccessibilitySettings() }
                )

                permissionRow(
                    title: "屏幕录制",
                    desc: "框选截屏与视觉 AI 提问必需权限",
                    granted: permissions.hasScreenRecording,
                    onRequest: { permissions.requestScreenRecordingPrompt() },
                    onOpenSettings: { permissions.openScreenRecordingSettings() }
                )

                HStack {
                    Button("重新检测状态") {
                        permissions.refreshStatus()
                    }
                    .buttonStyle(.bordered)
                    Spacer()
                    Button(action: { permissions.showGuideModal = false }) {
                        Text(permissions.allGranted ? "全部就绪，开始使用" : "稍后设置")
                            .font(.system(size: 12.5, weight: .medium))
                            .foregroundColor(.white)
                            .padding(.horizontal, 16)
                            .padding(.vertical, 8)
                            .background(Capsule().fill(LuminaTheme.activeTileGradient))
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(22)
            .frame(width: 520)
            .background(
                RoundedRectangle(cornerRadius: 22, style: .continuous)
                    .fill(LuminaTheme.cardBg)
                    .shadow(color: Color.black.opacity(0.24), radius: 24, x: 0, y: 12)
            )
        }
    }

    // MARK: - Helpers

    private func presetChip(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 11, weight: .medium))
                .foregroundColor(LuminaTheme.textPrimary)
                .padding(.horizontal, 9)
                .padding(.vertical, 4)
                .background(Capsule().fill(Color.black.opacity(0.06)))
        }
        .buttonStyle(.plain)
    }

    private func labeledField<Content: View>(_ label: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(label)
                .font(.system(size: 11.5, weight: .medium))
                .foregroundColor(LuminaTheme.textSecondary)
            content()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func configBinding(_ keyPath: WritableKeyPath<APIEndpointConfig, String>) -> Binding<String> {
        Binding(
            get: { settings.config(for: vm.editingFeature)[keyPath: keyPath] },
            set: { newVal in
                var cfg = settings.config(for: vm.editingFeature)
                cfg[keyPath: keyPath] = newVal
                settings.updateConfig(cfg)
            }
        )
    }

    private func configDoubleBinding(_ keyPath: WritableKeyPath<APIEndpointConfig, Double>) -> Binding<Double> {
        Binding(
            get: { settings.config(for: vm.editingFeature)[keyPath: keyPath] },
            set: { newVal in
                var cfg = settings.config(for: vm.editingFeature)
                cfg[keyPath: keyPath] = max(0, newVal)
                settings.updateConfig(cfg)
            }
        )
    }

    private func configBoolBinding(_ keyPath: WritableKeyPath<APIEndpointConfig, Bool>) -> Binding<Bool> {
        Binding(
            get: { settings.config(for: vm.editingFeature)[keyPath: keyPath] },
            set: { newVal in
                var cfg = settings.config(for: vm.editingFeature)
                cfg[keyPath: keyPath] = newVal
                settings.updateConfig(cfg)
            }
        )
    }

    private func configThinkingEffortBinding() -> Binding<ThinkingEffort> {
        Binding(
            get: { settings.config(for: vm.editingFeature).thinkingEffort },
            set: { newVal in
                var cfg = settings.config(for: vm.editingFeature)
                cfg.thinkingEffort = newVal
                settings.updateConfig(cfg)
            }
        )
    }

    private func formatCompactNumber(_ n: Int) -> String {
        if n >= 1_000_000 { return String(format: "%.2fM", Double(n) / 1_000_000.0) }
        if n >= 1_000 { return String(format: "%.1fK", Double(n) / 1_000.0) }
        return "\(n)"
    }

    private func formatRecordTime(_ date: Date) -> String {
        let df = DateFormatter()
        df.dateFormat = "MM-dd HH:mm"
        return df.string(from: date)
    }
}
