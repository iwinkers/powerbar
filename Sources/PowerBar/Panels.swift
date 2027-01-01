import Cocoa
import SwiftUI
import Combine
import ServiceManagement
import IOKit
import WidgetKit
import UserNotifications


struct DetailView: View {
    @ObservedObject var model: PowerModel


    @Environment(\.colorScheme) private var scheme

    private var isDark: Bool { scheme == .dark }

    /// 主题主色；随当前主题与深浅模式自适应
    private var accent: Color {
        Color(nsColor: ThemeManager.current.accent(forDark: isDark))
    }

    private var memoryPercentText: String {
        String(format: "%.0f%%", model.memoryUsage * 100)
    }

    private var cpuDetail: String {
        "\(ProcessInfo.processInfo.processorCount) 核"
    }

    private var memoryDetail: String {
        DiskProbe.memoryString(model.memoryUsed) + " / " + DiskProbe.memoryString(model.memoryTotal)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            // 顶部：实时功耗 + 今日累计 / 数据源
            HStack(alignment: .top, spacing: 8) {
                VStack(alignment: .leading, spacing: 5) {
                    // 实时功耗，带闪电图标
                    HStack(alignment: .center, spacing: 8) {
                        heroChip(icon: "bolt.fill", tint: accent)
                        Text(model.numberText(model.watts))
                            .font(.system(size: 36, weight: .bold, design: .rounded))
                            .monospacedDigit()
                        Text("W").font(.system(size: 22, weight: .semibold, design: .rounded)).foregroundStyle(.secondary)
                    }
                    // 平均 / 高峰 / 最低 紧跟实时功耗
                    Text("平均 \(model.format(model.averageWatts)) · 高峰 \(model.format(model.peakWatts)) · 最低 \(model.format(model.minWatts))")
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                    // 电源 / 充电功率
                    HStack(alignment: .center, spacing: 8) {
                        heroChip(icon: "powerplug", tint: Color.secondary)
                        Text(model.powerSourceText)
                            .font(.system(size: 36, weight: .bold, design: .rounded))
                            .foregroundStyle(.primary)
                            .monospacedDigit()
                            .lineLimit(1)
                            .minimumScaleFactor(0.5)
                    }
                    Text("\(model.intervalLabel)刷新一次")
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
                Spacer(minLength: 4)
                VStack(alignment: .trailing, spacing: 3) {
                    Text("今日 ≈ " + model.todayWhText)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                    Text("本月 ≈ " + model.monthWhText)
                        .font(.system(size: 13, weight: .semibold, design: .rounded))
                        .monospacedDigit()
                    Text(model.sourceLabel)
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }

            // 网络：胶囊标签（置于 CPU / 内存之上）
            HStack(spacing: 8) {
                netChip(arrow: "↑", text: model.netUpText)
                netChip(arrow: "↓", text: model.netDownText)
                Spacer(minLength: 4)
                Text("网络 · 每 10 秒")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
            }

            // CPU / 内存
            HStack(spacing: 8) {
                SystemTile(title: "CPU", value: model.cpuPercentText,
                           ratio: max(0, model.cpuUsage), detail: cpuDetail)
                SystemTile(title: "内存", value: memoryPercentText,
                           ratio: model.memoryUsage, detail: memoryDetail)
            }

            Divider()

            sectionHeader(icon: "internaldrive", title: "硬盘", trailing: "每 10 分钟刷新")

            VStack(alignment: .leading, spacing: 8) {
                ForEach(model.disks) { disk in
                    DiskRow(disk: disk)
                }
            }
        }
        .padding(15)
        .frame(width: 360)
        .background(LiquidGlassBackground(strength: model.glassStrength))
    }

    private func heroChip(icon: String, tint: Color) -> some View {
        Image(systemName: icon)
            .font(.system(size: 16, weight: .semibold))
            .foregroundStyle(tint)
            .frame(width: 36, height: 36)
            .background(Circle().fill(tint.opacity(isDark ? 0.20 : 0.14)))
    }

    private func sectionHeader(icon: String, title: String, trailing: String? = nil) -> some View {
        HStack(spacing: 6) {
            Image(systemName: icon)
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(.secondary)
            Text(title)
                .font(.system(size: 11.5, weight: .semibold, design: .rounded))
            Spacer(minLength: 4)
            if let trailing {
                Text(trailing)
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func netChip(arrow: String, text: String) -> some View {
        HStack(spacing: 3) {
            Text(arrow)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.secondary)
            Text(text)
                .font(.system(size: 12, weight: .medium, design: .rounded))
                .monospacedDigit()
                .lineLimit(1)
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 5)
        .background(Capsule().fill(Color.primary.opacity(0.07)))
    }
}


/// 桌面可新建的空白文件类型



/// 桌面可新建的空白文件类型
enum NewFileKind: String, CaseIterable {
    case txt, word, excel, powerpoint

    var label: String {
        switch self {
        case .txt: "TXT"
        case .word: "Word"
        case .excel: "Excel"
        case .powerpoint: "PowerPoint"
        }
    }

    var ext: String {
        switch self {
        case .txt: "txt"
        case .word: "docx"
        case .excel: "xlsx"
        case .powerpoint: "pptx"
        }
    }
}

/// App Store 地区商店：仅唤起 App Store 对应地区商店深链，不改动本机 Apple ID 商店地区
enum StoreRegion: String, CaseIterable {
    case cn, tw

    var label: String {
        switch self {
        case .cn: "中国大陆"
        case .tw: "中国台北"
        }
    }

    var url: URL? {
        switch self {
        case .cn: URL(string: "itms-apps://itunes.apple.com/WebObjects/MZStore.woa/wa/resetAndRedirect?dsf=143465&cc=cn")
        case .tw: URL(string: "itms-apps://itunes.apple.com/WebObjects/MZStore.woa/wa/resetAndRedirect?dsf=143470&cc=tw")
        }
    }
}

/// 右键弹出的自定义玻璃面板：菜条目走 SwiftUI，半透明毛玻璃液态底，操作回调给 AppDelegate


/// 右键弹出的自定义玻璃面板：菜条目走 SwiftUI，半透明毛玻璃液态底，操作回调给 AppDelegate
struct MenuPanelView: View {
    @ObservedObject var model: PowerModel
    let history: [(month: String, wh: Double)]
    let onAbout: () -> Void
    let onQuit: () -> Void
    let onResize: () -> Void
    /// 点击「设置」：在该行右侧弹出设置二级面板
    let onShowSettings: () -> Void
    /// 注册设置面板锚点视图，供二级面板定位
    let onSettingsAnchor: (NSView) -> Void
    /// 点击「端口占用」：在该行右侧弹出二级端口面板
    let onShowPorts: () -> Void
    /// 注册锚点视图，供二级面板定位
    let onPortAnchor: (NSView) -> Void
    /// 点击「能耗」：在该行右侧弹出二级面板
    let onShowTopApps: () -> Void
    /// 注册能耗榜单锚点视图，供二级面板定位
    let onTopAppsAnchor: (NSView) -> Void
    /// 点击「磁盘」：在该行右侧弹出磁盘活动二级面板
    let onShowDisk: () -> Void
    /// 注册磁盘榜单锚点视图
    let onDiskAnchor: (NSView) -> Void
    /// 点击「网络」：在该行右侧弹出网络活动二级面板
    let onShowNet: () -> Void
    /// 注册网络榜单锚点视图
    let onNetAnchor: (NSView) -> Void
    /// 点击「网速测试」：在该行右侧弹出网速测试二级面板
    let onShowSpeed: () -> Void
    /// 注册网速测试锚点视图
    let onSpeedAnchor: (NSView) -> Void
    /// 点击「接口设备」：在该行右侧弹出接口与设备二级面板
    let onShowDevices: () -> Void
    /// 注册接口设备锚点视图
    let onDeviceAnchor: (NSView) -> Void
    /// 点击「应用音量」：在该行右侧弹出应用音量二级面板
    let onShowVolume: () -> Void
    /// 注册应用音量锚点视图
    let onVolumeAnchor: (NSView) -> Void
    /// 点击「分贝仪」：在该行右侧弹出实时分贝仪二级面板
    let onShowDecibel: () -> Void
    /// 注册分贝仪锚点视图
    let onDecibelAnchor: (NSView) -> Void
    /// 点击「锁定输入法」：在该行右侧弹出锁定输入法二级面板
    let onShowInputLock: () -> Void
    /// 注册锁定输入法锚点视图
    let onInputLockAnchor: (NSView) -> Void
    /// 点击「清洁我的键盘」：在该行右侧弹出清洁键盘二级面板
    let onShowCleanKeyboard: () -> Void
    /// 注册清洁键盘锚点视图
    let onCleanKeyboardAnchor: (NSView) -> Void
    /// 手动刷新小组件：重采电量并刷新时间线
    let onRefreshWidget: () -> Void
    /// 切换某台设备在小组件中的显示/隐藏
    let onToggleDevice: (String) -> Void
    /// 切换小组件排序方案
    let onSetOrderScheme: (String) -> Void
    /// 在桌面新建对应类型的空白文件
    let onNewFile: (NewFileKind) -> Void
    /// 打开对应地区的 App Store 网页
    let onOpenStore: (StoreRegion) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            sectionTitle("监控")

            // 端口占用：点击后在右侧弹出二级端口面板
            Button {
                onShowPorts()
            } label: {
                HStack(spacing: 8) {
                    rowIcon("network")
                    Text("端口占用")
                    Spacer()
                    Image(systemName: "chevron.right")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(Capsule().fill(Color.primary.opacity(0.07)))
                .background(AnchorView(onAppear: onPortAnchor))
            }
            .buttonStyle(.plain)
            .noFocusEffect()

            // 能耗：点击后在右侧弹出二级面板，口径与端口占用一致
            Button {
                onShowTopApps()
            } label: {
                HStack(spacing: 8) {
                    rowIcon("gauge")
                    Text("能耗")
                    Spacer()
                    Image(systemName: "chevron.right")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(Capsule().fill(Color.primary.opacity(0.07)))
                .background(AnchorView(onAppear: onTopAppsAnchor))
            }
            .buttonStyle(.plain)
            .noFocusEffect()

            // 磁盘：点击后在右侧弹出磁盘活动二级面板，口径与能耗面板一致
            Button {
                onShowDisk()
            } label: {
                HStack(spacing: 8) {
                    rowIcon("internaldrive")
                    Text("磁盘")
                    Spacer()
                    Image(systemName: "chevron.right")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(Capsule().fill(Color.primary.opacity(0.07)))
                .background(AnchorView(onAppear: onDiskAnchor))
            }
            .buttonStyle(.plain)
            .noFocusEffect()

            // 网络：点击后在右侧弹出网络活动二级面板，口径与能耗面板一致
            Button {
                onShowNet()
            } label: {
                HStack(spacing: 8) {
                    rowIcon("wifi")
                    Text("网络")
                    Spacer()
                    Image(systemName: "chevron.right")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(Capsule().fill(Color.primary.opacity(0.07)))
                .background(AnchorView(onAppear: onNetAnchor))
            }
            .buttonStyle(.plain)
            .noFocusEffect()

            // 接口设备：点击后在右侧弹出接口与设备二级面板，口径与端口/能耗面板一致
            Button {
                onShowDevices()
            } label: {
                HStack(spacing: 8) {
                    rowIcon("cable.connector")
                    Text("接口设备")
                    Spacer()
                    Image(systemName: "chevron.right")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(Capsule().fill(Color.primary.opacity(0.07)))
                .background(AnchorView(onAppear: onDeviceAnchor))
            }
            .buttonStyle(.plain)
            .noFocusEffect()

            sectionTitle("工具")

            // 网速测试：点击后在右侧弹出网速测试二级面板，口径与网络活动面板一致
            Button {
                onShowSpeed()
            } label: {
                HStack(spacing: 8) {
                    rowIcon("speedometer")
                    Text("网速测试")
                    Spacer()
                    Image(systemName: "chevron.right")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(Capsule().fill(Color.primary.opacity(0.07)))
                .background(AnchorView(onAppear: onSpeedAnchor))
            }
            .buttonStyle(.plain)
            .noFocusEffect()

            // 应用音量：点击后在右侧弹出应用音量二级面板，口径与网速测试面板一致
            Button {
                onShowVolume()
            } label: {
                HStack(spacing: 8) {
                    rowIcon("speaker.wave.2")
                    Text("应用音量")
                    Spacer()
                    Image(systemName: "chevron.right")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(Capsule().fill(Color.primary.opacity(0.07)))
                .background(AnchorView(onAppear: onVolumeAnchor))
            }
            .buttonStyle(.plain)
            .noFocusEffect()

            // 分贝仪：点击后在右侧弹出实时分贝仪二级面板，口径与工具组各面板一致
            Button {
                onShowDecibel()
            } label: {
                HStack(spacing: 8) {
                    rowIcon("waveform")
                    Text("分贝仪")
                    Spacer()
                    Image(systemName: "chevron.right")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(Capsule().fill(Color.primary.opacity(0.07)))
                .background(AnchorView(onAppear: onDecibelAnchor))
            }
            .buttonStyle(.plain)
            .noFocusEffect()

            // 锁定输入法：点击后在右侧弹出锁定输入法二级面板，口径与应用音量面板一致
            Button {
                onShowInputLock()
            } label: {
                HStack(spacing: 8) {
                    rowIcon("keyboard")
                    Text("锁定输入法")
                    Spacer()
                    Image(systemName: "chevron.right")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(Capsule().fill(Color.primary.opacity(0.07)))
                .background(AnchorView(onAppear: onInputLockAnchor))
            }
            .buttonStyle(.plain)
            .noFocusEffect()

            // 清洁我的键盘：点击后在右侧弹出清洁键盘二级面板，口径与锁定输入法面板一致
            Button {
                onShowCleanKeyboard()
            } label: {
                HStack(spacing: 8) {
                    rowIcon("sparkles")
                    Text("清洁我的键盘")
                    Spacer()
                    Image(systemName: "chevron.right")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(Capsule().fill(Color.primary.opacity(0.07)))
                .background(AnchorView(onAppear: onCleanKeyboardAnchor))
            }
            .buttonStyle(.plain)
            .noFocusEffect()

            sectionTitle("快捷入口")

            // 切换商店：下拉选择地区，在浏览器打开对应 App Store 网页（不改本机商店地区）
            Menu {
                ForEach(StoreRegion.allCases, id: \.self) { region in
                    Button(region.label) { onOpenStore(region) }
                }
            } label: { rowLabel("切换商店", systemImage: "globe") }
            .frame(maxWidth: .infinity, alignment: .leading)
            .buttonStyle(.plain)
            .noFocusEffect()

            Menu {
                ForEach(NewFileKind.allCases, id: \.self) { kind in
                    Button(kind.label) { onNewFile(kind) }
                }
            } label: { rowLabel("在桌面新建", systemImage: "doc.badge.plus") }
            .frame(maxWidth: .infinity, alignment: .leading)
            .buttonStyle(.plain)
            .noFocusEffect()

            Divider()

            if history.count > 1 {
                Menu {
                    ForEach(history, id: \.month) { row in
                        Button(row.month.replacingOccurrences(of: "-", with: " 年 ") + " 月 ≈ " + PowerModel.whText(row.wh)) {}
                    }
                } label: { rowLabel("历史用电", systemImage: "chart.bar.xaxis") }
                .frame(maxWidth: .infinity, alignment: .leading)
                .buttonStyle(.plain)
                .noFocusEffect()
            }

            sectionTitle("小组件")

            Menu {
                Menu("设备排序") {
                    ForEach(WidgetOrderScheme.allCases, id: \.rawValue) { scheme in
                        Button(scheme.label) { onSetOrderScheme(scheme.rawValue) }
                    }
                }
                Divider()
                if model.devices.isEmpty {
                    Text("暂无可显示设备")
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(model.devices) { device in
                        Button {
                            onToggleDevice(device.id)
                        } label: {
                            HStack(spacing: 7) {
                                Image(systemName: device.kind.symbol)
                                    .font(.system(size: 11))
                                Text(device.name).lineLimit(1)
                                Spacer()
                                if !model.hiddenDeviceIDs.contains(device.id) {
                                    Image(systemName: "checkmark")
                                        .font(.system(size: 11, weight: .semibold))
                                }
                            }
                        }
                    }
                }
            } label: { rowLabel("小组件设备", systemImage: "square.grid.2x2") }
            .frame(maxWidth: .infinity, alignment: .leading)
            .buttonStyle(.plain)
            .noFocusEffect()

            Button {
                onRefreshWidget()
            } label: {
                HStack(spacing: 8) {
                    rowIcon("arrow.clockwise")
                    Text("刷新小组件")
                    Spacer()
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(Capsule().fill(Color.primary.opacity(0.07)))
            }
            .buttonStyle(.plain)
            .noFocusEffect()

            Divider()

            Button {
                onShowSettings()
            } label: {
                HStack(spacing: 8) {
                    rowIcon("gearshape")
                    Text("设置")
                    Spacer()
                    Image(systemName: "chevron.right")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(Capsule().fill(Color.primary.opacity(0.07)))
                .background(AnchorView(onAppear: onSettingsAnchor))
            }
            .buttonStyle(.plain)
            .noFocusEffect()

            Button(action: onAbout) {
                HStack {
                    Text(versionText)
                        .font(.system(size: 12.5))
                        .foregroundStyle(.secondary)
                    Spacer()
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .buttonStyle(.plain)
            .padding(.vertical, 5)

            Button("退出 小电表") { onQuit() }
        }
        .padding(16)
        .font(.system(size: 12.5))
        .background(LiquidGlassBackground(strength: model.glassStrength))
    }

    private func sectionTitle(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(.secondary)
    }

    private func rowIcon(_ name: String) -> some View {
        Image(systemName: name)
            .font(.system(size: 13, weight: .regular))
            .foregroundStyle(.secondary)
            .frame(width: 18, height: 18, alignment: .center)
    }

    private func rowLabel(_ text: String, systemImage: String) -> some View {
        HStack(spacing: 8) {
            rowIcon(systemImage)
            Text(text)
            Spacer()
            Image(systemName: "chevron.down")
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(Capsule().fill(Color.primary.opacity(0.07)))
    }

    /// 底部版本号行：小电表 1.40.9（build 76）
    private var versionText: String {
        let v = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
        let b = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? ""
        return "小电表 \(v)（build \(b)）"
    }
}

/// 设置二级面板：提醒/告警开关、自启动、自动更新、检查更新与打开日志
struct SettingsSidePanelView: View {
    @ObservedObject var model: PowerModel
    let onToggleLogin: () -> Void
    let onCheckUpdate: () -> Void
    let onShowLog: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("提醒与告警")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.secondary)
            Divider()

            Toggle("充电到 90% 提醒", isOn: $model.chargeNotifyEnabled)
            Toggle("电量低于 10% 提醒", isOn: $model.lowNotifyEnabled)
            Toggle("外设电量低于 20% 提醒", isOn: $model.peripheralNotifyEnabled)
            Toggle("磁盘 / 内存 / 温度告警", isOn: $model.systemAlertEnabled)

            Divider()

            Toggle("开机自启动", isOn: Binding(get: { model.loginOn }, set: { _ in onToggleLogin() }))
            Toggle("自动更新", isOn: $model.autoUpdateEnabled)

            HStack(spacing: 8) {
                Button("检查更新") { onCheckUpdate() }
                Button("打开日志") { onShowLog() }
            }
        }
        .padding(14)
        .frame(width: 330)
        .background(LiquidGlassBackground(strength: model.glassStrength))
    }
}

/// 把 SwiftUI 行的锚点 NSView 回传给 AppDelegate，供二级 NSPopover 定位


/// 把 SwiftUI 行的锚点 NSView 回传给 AppDelegate，供二级 NSPopover 定位
private struct AnchorView: NSViewRepresentable {
    let onAppear: (NSView) -> Void

    func makeNSView(context: Context) -> NSView {
        let v = NSView()
        DispatchQueue.main.async { onAppear(v) }
        return v
    }

    func updateNSView(_ nsView: NSView, context: Context) {}
}

/// 榜单行应用图标：有图标按圆角裁切，无图标用兜底圆角块 + 系统符号
struct AppIconView: View {
    let icon: NSImage?
    let symbol: String?

    var body: some View {
        if let icon {
            Image(nsImage: icon)
                .resizable()
                .frame(width: 22, height: 22)
                .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
        } else {
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(Color.secondary.opacity(0.22))
                .frame(width: 22, height: 22)
                .overlay(
                    Image(systemName: symbol ?? "questionmark")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.secondary)
                )
        }
    }
}

/// 端口占用右侧二级面板：按应用分组，同应用端口号流式排列、每行右对齐，一行放不下自动换行
struct PortSidePanelView: View {
    @ObservedObject var model: PowerModel
    /// 退出指定第三方 App 实例：回传可停止的 PID 集合与应用名，由上层弹确认后终止
    var onStop: ([Int32], String) -> Void = { _, _ in }

    private var rows: [NetPortRow] {
        model.netPorts.sorted { $0.name < $1.name }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if model.netPorts.isEmpty {
                Text("暂未发现本机监听端口")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
            } else {
                HStack(alignment: .center, spacing: 9) {
                    Spacer().frame(width: 22)
                    Text("App")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.secondary)
                    Spacer(minLength: 8)
                    Text("端口")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.secondary)
                }
                Divider()
                ForEach(rows) { row in
                    HStack(alignment: .center, spacing: 9) {
                        AppIconView(icon: row.icon, symbol: row.symbol)
                        Text(row.name)
                            .font(.system(size: 12.5, design: .rounded))
                            .lineLimit(1)
                        Spacer(minLength: 8)
                        PortFlow(ports: row.ports)
                        if row.stoppable {
                            Button {
                                onStop(row.appPids, row.name)
                            } label: {
                                Image(systemName: "xmark.circle")
                                    .font(.system(size: 12))
                                    .foregroundStyle(.secondary)
                            }
                            .buttonStyle(.plain)
                            .help("退出 \(row.name)，释放其占用的端口")
                        }
                    }
                }
            }
        }
        .padding(14)
        .frame(width: 330)
        .background(LiquidGlassBackground(strength: model.glassStrength))
    }

}

/// 能耗前 10 二级面板：表头「对能耗的影响」，图标 → 应用名 → 右侧能耗分（相对分值，不写单位），口径与端口面板一致


/// 能耗前 10 二级面板：表头「对能耗的影响」，图标 → 应用名 → 右侧能耗分（相对分值，不写单位），口径与端口面板一致
struct TopAppSidePanelView: View {
    @ObservedObject var model: PowerModel

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if model.topApps.isEmpty {
                Text("正在统计能耗…")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
            } else {
                HStack(alignment: .center, spacing: 9) {
                    Spacer().frame(width: 22)
                    Text("App")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.secondary)
                    Spacer(minLength: 8)
                    Text("对能耗的影响")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.secondary)
                }
                Divider()
                ForEach(model.topApps) { row in
                    HStack(alignment: .center, spacing: 9) {
                        AppIconView(icon: row.icon, symbol: row.symbol)
                        Text(row.name)
                            .font(.system(size: 12.5, design: .rounded))
                            .lineLimit(1)
                        Spacer(minLength: 8)
                        Text(row.energyText)
                            .font(.system(size: 12, weight: .medium, design: .rounded))
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                    }
                }
            }
        }
        .padding(14)
        .frame(width: 330)
        .background(LiquidGlassBackground(strength: model.glassStrength))
    }

}

/// 通用活动二级面板（磁盘/网络）：表头「磁盘活动/网络活动」，图标 → 应用名 → 右侧速率，口径与能耗面板一致


/// 通用活动二级面板（磁盘/网络）：表头「磁盘活动/网络活动」，图标 → 应用名 → 右侧速率，口径与能耗面板一致
struct ActivitySidePanelView: View {
    @ObservedObject var model: PowerModel
    let rows: [ActivityRow]
    let rightHeader: String
    let emptyText: String

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if rows.isEmpty {
                Text(emptyText)
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
            } else {
                HStack(alignment: .center, spacing: 9) {
                    Spacer().frame(width: 22)
                    Text("App")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.secondary)
                    Spacer(minLength: 8)
                    Text(rightHeader)
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.secondary)
                }
                Divider()
                ForEach(rows) { row in
                    HStack(alignment: .center, spacing: 9) {
                        AppIconView(icon: row.icon, symbol: row.symbol)
                        Text(row.name)
                            .font(.system(size: 12.5, design: .rounded))
                            .lineLimit(1)
                        Spacer(minLength: 8)
                        Text(row.text)
                            .font(.system(size: 12, weight: .medium, design: .rounded))
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                    }
                }
            }
        }
        .padding(14)
        .frame(width: 330)
        .background(LiquidGlassBackground(strength: model.glassStrength))
    }

}

/// 接口与设备二级面板：雷雳/USB/显示器/网口/打印机等外接设备，口径同左键原列表


/// 接口与设备二级面板：雷雳/USB/显示器/网口/打印机等外接设备，口径同左键原列表
struct DeviceSidePanelView: View {
    @ObservedObject var model: PowerModel
    @Environment(\.colorScheme) private var scheme

    private var isDark: Bool { scheme == .dark }
    private var accent: Color {
        Color(nsColor: ThemeManager.current.accent(forDark: isDark))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if model.ports.isEmpty {
                Text("正在扫描接口与设备…")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
            } else {
                HStack(alignment: .center, spacing: 6) {
                    Text("接口与设备")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.secondary)
                    Spacer(minLength: 8)
                    Text("每天扫描一次")
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                }
                Divider()
                ForEach(model.ports) { port in
                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: port.icon)
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(port.active ? accent : Color.secondary)
                            .frame(width: 20, height: 20)
                            .background(RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .fill(port.active ? accent.opacity(isDark ? 0.22 : 0.15) : Color.primary.opacity(0.07)))
                        VStack(alignment: .leading, spacing: 2) {
                            Text(port.title)
                                .font(.system(size: 11, design: .rounded))
                                .lineLimit(1)
                            Text(port.detail)
                                .font(.system(size: 10.5))
                                .foregroundStyle(.secondary)
                                .monospacedDigit()
                                .lineLimit(2)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .opacity(port.active ? 1 : 0.62)
                }
            }
        }
        .padding(14)
        .frame(width: 330)
        .background(LiquidGlassBackground(strength: model.glassStrength))
    }
}

// MARK: - 网速测试


/// 端口号流式布局：从左往右排列，每行靠右对齐，放不下自动换行
private struct PortFlow: View {
    let ports: [Int]

    var body: some View {
        PortFlowLayout(spacing: 6, lineSpacing: 4) {
            ForEach(ports, id: \.self) { port in
                Text("\(port)")
                    .font(.system(size: 12, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
        }
    }
}


private struct PortFlowLayout: Layout {
    var spacing: CGFloat
    var lineSpacing: CGFloat

    private func lineLayout(_ subviews: Subviews, maxWidth: CGFloat) -> (lines: [[Int]], widths: [CGFloat], heights: [CGFloat]) {
        let widths = subviews.map { $0.dimensions(in: .unspecified).width }
        let heights = subviews.map { $0.dimensions(in: .unspecified).height }
        let wrap = maxWidth > 1
        var lines: [[Int]] = [[]]
        var lineWidth: CGFloat = 0
        for (i, w) in widths.enumerated() {
            if lines[0].isEmpty {
                lines[0] = [i]; lineWidth = w
            } else if !wrap || lineWidth + spacing + w <= maxWidth {
                lineWidth += spacing + w
                lines[lines.count - 1].append(i)
            } else {
                lines.append([i]); lineWidth = w
            }
        }
        return (lines, widths, heights)
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout Void) -> CGSize {
        let available = proposal.width ?? .infinity
        let (lines, widths, heights) = lineLayout(subviews, maxWidth: available)
        let lineHeights = lines.map { $0.map { heights[$0] }.max() ?? 0 }
        let totalH = lineHeights.reduce(0, +) + lineSpacing * CGFloat(max(0, lines.count - 1))
        let lineWidths = lines.map { $0.map { widths[$0] }.reduce(0, +) + spacing * CGFloat($0.count - 1) }
        let totalW = lineWidths.max() ?? 0
        return CGSize(width: totalW, height: totalH)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout Void) {
        let (lines, widths, heights) = lineLayout(subviews, maxWidth: bounds.width)
        var y = bounds.minY
        for line in lines {
            let w = line.map { widths[$0] }.reduce(0, +) + spacing * CGFloat(line.count - 1)
            var x = bounds.maxX - w   // 每行端口号右对齐
            let h = line.map { heights[$0] }.max() ?? 0
            for i in line {
                subviews[i].place(at: CGPoint(x: x, y: y), proposal: .unspecified)
                x += widths[i] + spacing
            }
            y += h + lineSpacing
        }
    }
}

// MARK: - 内置更新检查

/// 远端清单固定地址（公开匿名访问；每次发版重新部署覆盖同一文件）


/// CPU / 内存小卡片：标题 + 大号百分比 + 细进度条 + 明细
struct SystemTile: View {
    let title: String
    let value: String
    let ratio: Double
    let detail: String

    private var clamped: Double { min(max(ratio, 0), 1) }

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(alignment: .firstTextBaseline, spacing: 5) {
                Text(title)
                    .font(.system(size: 11, weight: .semibold, design: .rounded))
                    .foregroundStyle(.secondary)
                Spacer(minLength: 2)
                Text(value)
                    .font(.system(size: 16, weight: .bold, design: .rounded))
                    .foregroundStyle(Color(nsColor: DiskProbe.levelColor(usedRatio: clamped)))
                    .monospacedDigit()
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
            }
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(Color.primary.opacity(0.10))
                    Capsule()
                        .fill(Color(nsColor: DiskProbe.levelColor(usedRatio: clamped)))
                        .frame(width: max(4, geo.size.width * CGFloat(clamped)))
                }
            }
            .frame(height: 7)
            if !detail.isEmpty {
                Text(detail)
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
            }
        }
        .padding(11)
        .frame(maxWidth: .infinity, alignment: .leading)
        .glassCard(radius: 14)
    }
}


struct DiskRow: View {
    let disk: DiskInfo

    private var barColor: Color {
        Color(nsColor: DiskProbe.levelColor(usedRatio: disk.usedRatio))
    }

    private let columns = Array(repeating: GridItem(.flexible(), spacing: 6, alignment: .leading), count: 4)

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: disk.isInternal ? "internaldrive" : "externaldrive")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 22, height: 22)
                    .background(RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(Color.primary.opacity(0.08)))
                Text(disk.name)
                    .font(.system(size: 13, weight: .semibold, design: .rounded))
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 6)
                Text("\(disk.freeText) 可用 / \(disk.totalText)")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                    .lineLimit(1)
            }
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(Color.primary.opacity(0.10))
                    Capsule()
                        .fill(barColor)
                        .frame(width: max(4, geo.size.width * CGFloat(disk.usedRatio)))
                }
            }
            .frame(height: 6)

            if let smart = disk.smart {
                LazyVGrid(columns: columns, alignment: .leading, spacing: 8) {
                    metric("读取", DiskProbe.speed(disk.readSpeed))
                    metric("写入", DiskProbe.speed(disk.writeSpeed))
                    metric("温度", "\(smart.temperatureC) °C", tint: smart.temperatureC >= 70 ? .orange : nil)
                    metric("健康度", "\(smart.healthPercent)%", tint: smart.healthPercent <= 10 ? .red : nil)

                    metric("本次读", DiskProbe.size(disk.readTotal))
                    metric("本次写", DiskProbe.size(disk.writeTotal))
                    metric("通电", DiskProbe.number(smart.powerOnHours) + " h")
                    metric("循环", DiskProbe.number(smart.powerCycles))

                    metric("历史读", DiskProbe.size(smart.lifetimeRead))
                    metric("历史写", DiskProbe.size(smart.lifetimeWritten))
                    metric("异常关机", DiskProbe.number(smart.unsafeShutdowns),
                           tint: smart.unsafeShutdowns > 0 ? .orange : nil)
                    metric("严重警告", smart.warningText,
                           tint: smart.criticalWarning != 0 ? .red : nil)
                }
            } else {
                // 拿不到的项直接不占位，只显示这块盘真实可读的数据
                LazyVGrid(columns: columns, alignment: .leading, spacing: 8) {
                    metric("读取", DiskProbe.speed(disk.readSpeed))
                    metric("写入", DiskProbe.speed(disk.writeSpeed))
                    metric("本次读", DiskProbe.size(disk.readTotal))
                    metric("本次写", DiskProbe.size(disk.writeTotal))
                }
            }
        }
        .padding(11)
        .glassCard(radius: 13)
    }

    private func metric(_ title: String, _ value: String, tint: Color? = nil) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(title)
                .font(.system(size: 10.5))
                .foregroundStyle(.secondary)
                .lineLimit(1)
            Text(value)
                .font(.system(size: 12, weight: .medium))
                .monospacedDigit()
                .foregroundStyle(tint ?? .primary)
                .lineLimit(1)
                .minimumScaleFactor(0.6)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

// MARK: - AppDelegate


/// 菜单里的纯信息行：用自定义视图绘制主文字色。
/// 禁用项在系统菜单里会被强制压成灰色，attributedTitle 也压不住，必须靠视图自己上色。
