import Cocoa
import SwiftUI
import Combine
import ServiceManagement
import IOKit
import WidgetKit
import UserNotifications


// MARK: - AppDelegate


/// 菜单里的纯信息行：用自定义视图绘制主文字色。
/// 禁用项在系统菜单里会被强制压成灰色，attributedTitle 也压不住，必须靠视图自己上色。
final class MenuInfoRowView: NSView {
    private let textField: NSTextField

    init(title: String) {
        textField = NSTextField(labelWithString: title)
        super.init(frame: NSRect(x: 0, y: 0, width: 260, height: 22))
        textField.font = NSFont.menuFont(ofSize: 0)
        textField.textColor = .labelColor
        textField.lineBreakMode = .byTruncatingTail
        textField.cell?.usesSingleLineMode = true
        addSubview(textField)
        textField.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            textField.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 16),
            textField.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
            textField.centerYAnchor.constraint(equalTo: centerYAnchor)
        ])
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var intrinsicContentSize: NSSize { NSSize(width: 260, height: 22) }
}

// MARK: - 菜单栏量柱分组


// MARK: - 菜单栏量柱分组

enum BarGroup: String, CaseIterable {
    case cpu, memory, disk

    var label: String {
        switch self {
        case .cpu: return "CPU"
        case .memory: return "RAM"
        case .disk: return "SSD"
        }
    }

    static func load() -> [BarGroup] {
        allCases
    }

    static func save(_ order: [BarGroup]) {
        // 量柱顺序已固定为默认顺序，不再持久化
    }
}


final class AppDelegate: NSObject, NSApplicationDelegate, NSPopoverDelegate, UNUserNotificationCenterDelegate {
    private var statusItem: NSStatusItem!
    private var popover: NSPopover!
    private var host: NSHostingController<AnyView>!
    private var menuPopover: NSPopover!
    private var menuHost: NSHostingController<MenuPanelView>!
    private var portPopover: NSPopover!
    private var portHost: NSHostingController<PortSidePanelView>!
    private var portAnchor: NSView?
    private var powerPopover: NSPopover!
    private var powerHost: NSHostingController<TopAppSidePanelView>!
    private var powerAnchor: NSView?
    private var diskPopover: NSPopover!
    private var diskHost: NSHostingController<ActivitySidePanelView>!
    private var diskAnchor: NSView?
    private var netPopover: NSPopover!
    private var netHost: NSHostingController<ActivitySidePanelView>!
    private var netAnchor: NSView?
    private var devicePopover: NSPopover!
    private var deviceHost: NSHostingController<DeviceSidePanelView>!
    private var deviceAnchor: NSView?
    private var speedPopover: NSPopover!
    private var speedHost: NSHostingController<SpeedSidePanelView>!
    private var speedAnchor: NSView?
    private var volumePopover: NSPopover!
    private var volumeHost: NSHostingController<VolumeSidePanelView>!
    private var volumeAnchor: NSView?
    private let volumeEngine = VolumeEngine()
    private var decibelPopover: NSPopover!
    private var decibelHost: NSHostingController<DecibelSidePanelView>!
    private var decibelAnchor: NSView?
    private let decibelMeter = DecibelMeter()
    private var inputLockPopover: NSPopover!
    private var inputLockHost: NSHostingController<InputLockSidePanelView>!
    private var inputLockAnchor: NSView?
    private let inputLockManager = InputLockManager()
    private var cleanKeyboardPopover: NSPopover!
    private var cleanKeyboardHost: NSHostingController<KeyboardCleanSidePanelView>!
    private var cleanKeyboardAnchor: NSView?
    private var settingsPopover: NSPopover!
    private var settingsHost: NSHostingController<SettingsSidePanelView>!
    private var settingsAnchor: NSView?
    private let cleanKeyboardManager = KeyboardCleanManager()
    private let speedManager = SpeedTestManager()
    private let model = PowerModel()
    private var barOrder: [BarGroup] = BarGroup.load()
    private var appearanceObservation: NSKeyValueObservation?

    func applicationDidFinishLaunching(_ notification: Notification) {
        // 单实例由 main 入口的 flock 进程锁保证：拿不到锁的第二实例已直接退出，这里不再查包 terminate

        // 非正常退出检测：上一轮未走正常退出流程（崩溃/被杀/断电），记录一条便于事后排查
        let launchDefaults = UserDefaults.standard
        let hadLaunched = launchDefaults.bool(forKey: "pbHasLaunched")
        let cleanExit = launchDefaults.bool(forKey: "pbCleanExit")
        if hadLaunched && !cleanExit {
            AppLogger.shared.warn("上次为非正常退出（崩溃/被杀/断电），本次启动恢复")
        }
        launchDefaults.set(true, forKey: "pbHasLaunched")
        launchDefaults.set(false, forKey: "pbCleanExit")

        AppLogger.shared.info("小电表启动 v\(self.appVersion)")
        // 接收更新通知的点击回调（点通知即下载安装），并在前台也允许横幅展示
        UNUserNotificationCenter.current().delegate = self
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        // 有 autosaveName 系统才会记住 ⌘ 拖动后的位置，否则每次启动都回到默认位置
        statusItem.autosaveName = "PowerBarMain"
        if let button = statusItem.button {
            button.font = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .medium)
            button.cell?.alignment = .right
            button.title = "读取中"
            button.toolTip = "小电表 · 整机实时功耗"
            // 用 target/action 处理点击，不再往按钮上盖自绘视图：
            // 盖视图会吞掉 mouseDown，系统的 ⌘ 拖动排序就拿不到事件，图标无法换位置
            button.target = self
            button.action = #selector(statusItemClicked(_:))
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
            appearanceObservation = button.observe(\.effectiveAppearance, options: [.new]) { [weak self] _, _ in
                DispatchQueue.main.async { self?.updateStatusTitle() }
            }
        }

        popover = NSPopover()
        popover.behavior = .transient
        host = NSHostingController(rootView: AnyView(DetailView(model: model)))
        popover.contentViewController = host
        // 先按内容算出稳定尺寸，避免显示后内容变高把面板向上顶出屏幕
        host.view.layoutSubtreeIfNeeded()
        popover.contentSize = host.view.fittingSize

        // 右键玻璃面板：独立浮层，结构与原右键菜单一致
        menuPopover = NSPopover()
        menuPopover.behavior = .transient
        menuHost = NSHostingController(rootView: makeMenuPanel())
        menuPopover.contentViewController = menuHost
        menuHost.view.layoutSubtreeIfNeeded()
        menuPopover.contentSize = menuHost.view.fittingSize

        // 以下二级面板懒加载：启动时仅创建 popover/host 实例，不做视图布局与尺寸测量；
        // 首次从对应菜单行展开时，各 toggle 函数会再重算 rootView / 布局 / contentSize，避免启动期主线程重复构建全部视图树。

        // 端口占用二级面板：从「端口占用」行右侧滑出
        portPopover = NSPopover()
        portPopover.behavior = .transient
        portHost = NSHostingController(rootView: makePortPanel())
        portPopover.contentViewController = portHost

        // 能耗二级面板：从对应菜单行右侧滑出
        powerPopover = NSPopover()
        powerPopover.behavior = .transient
        powerHost = NSHostingController(rootView: makeTopPanel())
        powerPopover.contentViewController = powerHost

        // 磁盘活动二级面板：从「磁盘」行右侧滑出
        diskPopover = NSPopover()
        diskPopover.behavior = .transient
        diskHost = NSHostingController(rootView: makeDiskPanel())
        diskPopover.contentViewController = diskHost

        // 网络活动二级面板：从「网络」行右侧滑出
        netPopover = NSPopover()
        netPopover.behavior = .transient
        netHost = NSHostingController(rootView: makeNetPanel())
        netPopover.contentViewController = netHost

        // 接口与设备二级面板：从「接口设备」行右侧滑出
        devicePopover = NSPopover()
        devicePopover.behavior = .transient
        deviceHost = NSHostingController(rootView: makeDevicePanel())
        devicePopover.contentViewController = deviceHost

        // 网速测试二级面板：从「网速测试」行右侧滑出
        speedPopover = NSPopover()
        speedPopover.behavior = .transient
        speedPopover.delegate = self
        speedHost = NSHostingController(rootView: makeSpeedPanel())
        speedPopover.contentViewController = speedHost

        // 应用音量二级面板：从「应用音量」行右侧滑出
        volumePopover = NSPopover()
        volumePopover.behavior = .transient
        volumePopover.delegate = self
        volumeHost = NSHostingController(rootView: makeVolumePanel())
        volumePopover.contentViewController = volumeHost

        // 分贝仪二级面板：从「分贝仪」行右侧滑出
        decibelPopover = NSPopover()
        decibelPopover.behavior = .transient
        decibelPopover.delegate = self
        decibelHost = NSHostingController(rootView: makeDecibelPanel())
        decibelPopover.contentViewController = decibelHost

        // 锁定输入法二级面板：从「锁定输入法」行右侧滑出
        inputLockPopover = NSPopover()
        inputLockPopover.behavior = .transient
        inputLockHost = NSHostingController(rootView: makeInputLockPanel())
        inputLockPopover.contentViewController = inputLockHost

        // 清洁我的键盘二级面板：从「清洁我的键盘」行右侧滑出
        cleanKeyboardPopover = NSPopover()
        cleanKeyboardPopover.behavior = .transient
        cleanKeyboardHost = NSHostingController(rootView: makeCleanKeyboardPanel())
        cleanKeyboardPopover.contentViewController = cleanKeyboardHost

        // 设置二级面板：从「设置」行右侧滑出
        settingsPopover = NSPopover()
        settingsPopover.behavior = .transient
        settingsHost = NSHostingController(rootView: makeSettingsPanel())
        settingsPopover.contentViewController = settingsHost

        inputLockManager.start()
        cleanKeyboardManager.start()

        if CommandLine.arguments.contains("--demo") {
            popover.behavior = .applicationDefined
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
                self?.togglePopover()
            }
        }

        model.onTick = { [weak self] _ in
            self?.updateStatusTitle()
        }

        // 先核对上一轮安装是否真的生效（清掉“跳过此版本”的错误记录），再静默检查更新
        resolvePendingInstall()
        // 启动后静默检查更新；用户手动从菜单触发时才提示“已是最新”
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
            self?.checkUpdate(silent: true)
        }

        // 图标已由 bundle 内 Assets.car 的外观变体处理，不再在运行时覆盖

        let workspaceCenter = NSWorkspace.shared.notificationCenter
        workspaceCenter.addObserver(self, selector: #selector(screenDidSleep),
                                    name: NSWorkspace.screensDidSleepNotification, object: nil)
        workspaceCenter.addObserver(self, selector: #selector(screenDidWake),
                                    name: NSWorkspace.screensDidWakeNotification, object: nil)
        workspaceCenter.addObserver(self, selector: #selector(screenDidSleep),
                                    name: NSWorkspace.willSleepNotification, object: nil)
        workspaceCenter.addObserver(self, selector: #selector(screenDidWake),
                                    name: NSWorkspace.didWakeNotification, object: nil)
        // 立刻显示一次读数
        if model.watts > 0 {
            updateStatusTitle()
        }
    }

    /// 小组件点击通过 powerbar://refresh 深链唤起：立即重采电量并刷新小组件时间线。
    func application(_ app: NSApplication, open urls: [URL]) {
        for url in urls {
            guard url.host == "refresh" else { continue }
            model.refreshDevices()
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
                WidgetCenter.shared.reloadTimelines(ofKind: "PowerBarBatteryWidget")
            }
        }
    }

    /// 菜单栏状态项宽度：按当前精度取“刚好容下最宽读数”的固定值。
    /// 同一精度下一位数/两位数/三位数宽度不变（相邻项目不跳动），同时不留多余空白。
    private func menuBarWidth() -> CGFloat {
        let font = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .medium)
        let widest = model.precision == .integer ? "888 W" : "888.8 W"
        let textWidth = (widest as NSString).size(withAttributes: [.font: font]).width
        // 显示充电功率时，左侧再多留一块同样宽度的空间
        let chargeWidth = model.chargeWatts == nil ? 0 : ceil(textWidth) + 8
        return ceil(textWidth) + 4 + chargeWidth
    }

    private struct BarSpec {
        let label: String
        let ratios: [Double]
        let available: Bool
    }

    private var menuBarGroups: [BarSpec] {
        barOrder.compactMap { group -> BarSpec? in
            switch group {
            case .cpu:
                return BarSpec(label: group.label,
                               ratios: [min(max(model.cpuUsage, 0), 1)],
                               available: model.cpuUsage >= 0)
            case .memory:
                return BarSpec(label: group.label,
                               ratios: [model.memoryUsage],
                               available: model.memoryUsed > 0)
            case .disk:
                let ratios = model.disks.map { $0.usedRatio }
                return ratios.isEmpty ? nil : BarSpec(label: group.label, ratios: ratios, available: true)
            }
        }
    }

    /// 菜单栏：CPU / RAM / SSD 名称标识 + 胶囊量柱，画法与硬盘量柱完全一致
    /// （外框描边 + 内部按占用比例从底往上填充，绿 / 橙 / 红分级）。
    private func menuBarImage() -> NSImage? {
        let groups = menuBarGroups
        guard !groups.isEmpty else { return nil }

        let barWidth: CGFloat = 10.5
        let barGap: CGFloat = 2
        let height: CGFloat = 20
        let labelGap: CGFloat = 1.5
        let groupGap: CGFloat = 3.5
        let netGap: CGFloat = 3
        let font = NSFont.systemFont(ofSize: 6.2, weight: .semibold)
        let attrs: [NSAttributedString.Key: Any] = [.font: font]

        // 名称竖排（逐字符自上而下），宽度取最宽字符 ≈ 4~5pt，比横排省 20pt 以上
        func labelWidth(_ text: String) -> CGFloat {
            let widest = text.map { ceil(($0.description as NSString).size(withAttributes: attrs).width) }.max() ?? 4
            return widest + 0.6
        }

        // 网络速率两行文本（上传在上、下载在下），宽度按模板固定，数字居中对齐，位数变化时不动
        let netFont = NSFont.monospacedDigitSystemFont(ofSize: 8.5, weight: .medium)
        let netWidth = ceil(("888 MB/s" as NSString).size(withAttributes: [.font: netFont]).width)

        var totalWidth: CGFloat = 0
        for (index, group) in groups.enumerated() {
            totalWidth += labelWidth(group.label) + labelGap
            totalWidth += CGFloat(group.ratios.count) * barWidth + CGFloat(group.ratios.count - 1) * barGap
            if index < groups.count - 1 { totalWidth += groupGap }
        }
        totalWidth += netGap + netWidth

        // 右侧功率块：⚡ 实时功率；充电时左侧再加 🔌 充电功率
        let powerFont = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .medium)
        let appearance = statusItem.button?.effectiveAppearance ?? NSApp.effectiveAppearance
        let isDarkBar = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let plugIcon = menuIcon("plug", dark: isDarkBar)
        let boltIcon = menuIcon("bolt", dark: isDarkBar)
        // 图标一律按"看得见的墨迹边缘"和数字对齐，间距对两种图标都一致
        let iconGap: CGFloat = 3.0
        let plugWidth = plugIcon?.ink.width ?? 13
        let boltWidth = boltIcon?.ink.width ?? 10.5
        let minNumberText = model.precision == .integer ? "88 W" : "88.8 W"
        func numberSlot(_ text: String) -> CGFloat {
            let actual = ceil((text as NSString).size(withAttributes: [.font: powerFont]).width)
            let minimum = ceil((minNumberText as NSString).size(withAttributes: [.font: powerFont]).width)
            return max(actual, minimum) + 1
        }
        let realtimeText = model.numberText(model.watts) + " W"
        let hasCharge = model.chargeWatts != nil
        let chargeText = hasCharge
            ? String(format: model.precision.numberFormat, model.chargeWatts ?? 0) + " W"
            : ""
        let realtimeSlot = numberSlot(realtimeText)
        let chargeSlot = hasCharge ? numberSlot(chargeText) : 0
        let powerWidth = (hasCharge ? plugWidth + iconGap + chargeSlot + 6 : 0)
            + boltWidth + iconGap + realtimeSlot
        totalWidth += 3 + powerWidth + 4

        let image = NSImage(size: NSSize(width: ceil(totalWidth), height: height), flipped: false) { _ in
            appearance.performAsCurrentDrawingAppearance {
                var x: CGFloat = 0
                let inset: CGFloat = 1.6
                let radius: CGFloat = 4.6

                for (groupIndex, group) in groups.enumerated() {
                    let attributes: [NSAttributedString.Key: Any] = [
                        .font: font,
                        .foregroundColor: NSColor.labelColor.withAlphaComponent(0.85)
                    ]
                    // 逐字符竖排：字符从上往下均匀铺满量柱高度，整体水平居中
                    let chars = group.label.map { String($0) }
                    let column = labelWidth(group.label)
                    let lineHeight = height / CGFloat(max(chars.count, 1))
                    for (index, ch) in chars.enumerated() {
                        let text = ch as NSString
                        let textSize = text.size(withAttributes: attributes)
                        let top = height - CGFloat(index + 1) * lineHeight
                        text.draw(at: NSPoint(x: x + floor((column - textSize.width) / 2),
                                              y: top + floor((lineHeight - textSize.height) / 2) + 0.5),
                                  withAttributes: attributes)
                    }
                    x += column + labelGap

                    for (barIndex, ratio) in group.ratios.enumerated() {
                        let barX = x + CGFloat(barIndex) * (barWidth + barGap)
                        let color = group.available
                            ? DiskProbe.levelColor(usedRatio: ratio)
                            : NSColor.secondaryLabelColor

                        let outline = NSBezierPath(roundedRect: NSRect(x: barX + 0.5, y: 0.5,
                                                                      width: barWidth - 1, height: height - 1),
                                                   xRadius: radius, yRadius: radius)
                        outline.lineWidth = 1
                        // 外框固定黑白：跟随菜单栏明暗自动取 labelColor（深色菜单栏白框、浅色黑框）
                        NSColor.labelColor.withAlphaComponent(group.available ? 0.55 : 0.3).setStroke()
                        outline.stroke()

                        if group.available {
                            let innerHeight = height - inset * 2
                            let filledHeight = max(2.5, innerHeight * CGFloat(min(max(ratio, 0), 1)))
                            color.setFill()
                            NSBezierPath(roundedRect: NSRect(x: barX + inset, y: inset,
                                                            width: barWidth - inset * 2, height: filledHeight),
                                         xRadius: 2.2, yRadius: 2.2).fill()
                        }
                    }

                    x += CGFloat(group.ratios.count) * barWidth
                        + CGFloat(group.ratios.count - 1) * barGap
                    if groupIndex < groups.count - 1 { x += groupGap }
                }

                // 网络：上上传、下下载，在固定宽度块内居中
                x += netGap
                let netAttrs: [NSAttributedString.Key: Any] = [
                    .font: netFont,
                    .foregroundColor: NSColor.labelColor.withAlphaComponent(0.9)
                ]
                let lineHeight = height / 2
                func drawCenter(_ text: String, centerY: CGFloat) {
                    let string = text as NSString
                    let size = string.size(withAttributes: netAttrs)
                    string.draw(at: NSPoint(x: x + floor((netWidth - size.width) / 2),
                                            y: centerY - size.height / 2),
                                withAttributes: netAttrs)
                }
                let upText = self.model.netText(self.model.netUp)
                let downText = self.model.netText(self.model.netDown)
                drawCenter(upText, centerY: height - lineHeight / 2)
                drawCenter(downText, centerY: lineHeight / 2)

                // 功率：图标 + 数字。充电功率在左，实时功率在右，市电时只有实时功率
                x += netGap + netWidth + 3
                let powerAttrs: [NSAttributedString.Key: Any] = [
                    .font: powerFont,
                    .foregroundColor: NSColor.labelColor
                ]
                // 图标按墨迹边界绘制：右边缘到数字的距离固定，不会因符号自带留白而忽远忽近
                func drawIcon(_ icon: MenuIcon?, gap: CGFloat) {
                    guard let icon else { return }
                    let iconY = (height - icon.ink.height) / 2 - icon.ink.minY
                    icon.image.draw(in: NSRect(x: x - icon.ink.minX, y: iconY,
                                               width: icon.image.size.width,
                                               height: icon.image.size.height))
                    x += icon.ink.width + gap
                }
                func drawNumber(_ text: String, slot: CGFloat) {
                    let string = text as NSString
                    let size = string.size(withAttributes: powerAttrs)
                    // 槽位内右对齐：W 边缘固定，个位数时空隙留在图标与数字之间，右侧不再留白
                    string.draw(at: NSPoint(x: x + slot - size.width, y: (height - size.height) / 2),
                                withAttributes: powerAttrs)
                    x += slot
                }
                if hasCharge {
                    drawIcon(plugIcon, gap: iconGap)
                    drawNumber(chargeText, slot: chargeSlot)
                    x += 6
                }
                drawIcon(boltIcon, gap: iconGap)
                drawNumber(realtimeText, slot: realtimeSlot)
            }
            return true
        }
        return image
    }

    private var lastBarsKey: String = ""
    private var cachedBars: NSImage?
    private var lastTitleText: String = ""

    /// 菜单栏图标 + 它的墨迹范围（点坐标），用于按"看得见的边缘"排版
    private struct MenuIcon {
        let image: NSImage
        let ink: NSRect
    }
    private var menuIconCache: [String: MenuIcon] = [:]

    private func menuIcon(_ kind: String, dark: Bool) -> MenuIcon? {
        let key = "\(kind)-\(dark ? "w" : "b")"
        if let cached = menuIconCache[key] { return cached }
        guard let image = powerIcon(kind, color: dark ? .white : .black) else { return nil }
        let icon = MenuIcon(image: image, ink: inkBounds(of: image))
        menuIconCache[key] = icon
        return icon
    }

    /// 扫一遍位图透明度，得到实际着色像素的包围盒（SF Symbol 自带留白不算）
    private func inkBounds(of image: NSImage) -> NSRect {
        let fallback = NSRect(origin: .zero, size: image.size)
        guard let rep = image.representations.compactMap({ $0 as? NSBitmapImageRep }).first,
              let data = rep.bitmapData, rep.pixelsWide > 0, rep.pixelsHigh > 0 else { return fallback }
        let pw = rep.pixelsWide, ph = rep.pixelsHigh
        let bpr = rep.bytesPerRow, spp = rep.samplesPerPixel
        var minX = pw, maxX = -1, minY = ph, maxY = -1
        for y in 0..<ph {
            for x in 0..<pw where data[y * bpr + x * spp + 3] > 12 {
                if x < minX { minX = x }
                if x > maxX { maxX = x }
                if y < minY { minY = y }
                if y > maxY { maxY = y }
            }
        }
        guard maxX >= minX, maxY >= minY else { return fallback }
        let sx = image.size.width / CGFloat(pw)
        let sy = image.size.height / CGFloat(ph)
        // 位图 y 自上而下，绘制坐标自下而上
        let left = CGFloat(minX) * sx
        let right = CGFloat(maxX + 1) * sx
        let bottom = CGFloat(ph - maxY - 1) * sy
        let top = CGFloat(ph - minY) * sy
        return NSRect(x: left, y: bottom, width: right - left, height: top - bottom)
    }

    /// 菜单栏用的图标：和面板里同一套 SF Symbol（⚡ bolt.fill / 🔌 powerplug），
    /// 颜色按深/浅色自动取白或黑；闪电额外做一步"圆角化"让尖角更柔和
    private func powerIcon(_ kind: String, color: NSColor) -> NSImage? {
        let name = kind == "bolt" ? "bolt.fill" : "powerplug.fill"
        let config = NSImage.SymbolConfiguration(pointSize: 14, weight: .medium)
            .applying(NSImage.SymbolConfiguration(paletteColors: [color]))
        guard let symbol = NSImage(systemSymbolName: name, accessibilityDescription: nil)?
            .withSymbolConfiguration(config) else { return nil }
        let box = NSSize(width: ceil(symbol.size.width), height: ceil(symbol.size.height))
        // 闪电实心较厚，圆角可以给足；插头的插脚细，圆角小一点，避免被侵蚀成一团
        let radius = kind == "bolt" ? 4 : 2
        if let rounded = roundedSymbol(symbol, box: box, color: color, radius: radius) {
            return rounded
        }
        guard let rep = renderSymbol(symbol, box: box, scale: 2) else { return nil }
        let image = NSImage(size: box)
        image.addRepresentation(rep)
        image.isTemplate = false
        return image
    }

    private func renderSymbol(_ symbol: NSImage, box: NSSize, scale: CGFloat) -> NSBitmapImageRep? {
        guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil,
                                         pixelsWide: Int(box.width * scale),
                                         pixelsHigh: Int(box.height * scale),
                                         bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                                         isPlanar: false, colorSpaceName: .deviceRGB,
                                         bytesPerRow: 0, bitsPerPixel: 0) else { return nil }
        rep.size = box
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        symbol.draw(in: NSRect(origin: .zero, size: box))
        NSGraphicsContext.restoreGraphicsState()
        return rep
    }

    /// 把符号做"模糊后取阈值"的形态学圆角化：凸角变圆，尖角收掉一点，再降采样成 2x 图
    private func roundedSymbol(_ symbol: NSImage, box: NSSize, color: NSColor, radius r: Int) -> NSImage? {
        let scale: CGFloat = 4
        guard let src = renderSymbol(symbol, box: box, scale: scale),
              let data = src.bitmapData else { return nil }
        let w = src.pixelsWide, h = src.pixelsHigh, bpr = src.bytesPerRow, spp = src.samplesPerPixel
        var cov = [Float](repeating: 0, count: w * h)
        for y in 0..<h {
            for x in 0..<w {
                cov[y * w + x] = Float(data[y * bpr + x * spp + 3]) / 255
            }
        }
        let blurred = boxBlur(boxBlur(cov, w: w, h: h, r: r), w: w, h: h, r: r)
        let mask = blurred.map { $0 > 0.5 }

        let w2 = Int(box.width * 2), h2 = Int(box.height * 2)
        guard let out = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: w2, pixelsHigh: h2,
                                         bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                                         isPlanar: false, colorSpaceName: .deviceRGB,
                                         bytesPerRow: 0, bitsPerPixel: 0),
              let outData = out.bitmapData else { return nil }
        out.size = box
        let rgb = color.usingColorSpace(.deviceRGB) ?? color
        for y in 0..<h2 {
            for x in 0..<w2 {
                var hits = 0
                for dy in 0..<2 {
                    for dx in 0..<2 {
                        let sx = min(x * 2 + dx, w - 1), sy = min(y * 2 + dy, h - 1)
                        if mask[sy * w + sx] { hits += 1 }
                    }
                }
                let a = Float(hits) / 4
                let o = y * out.bytesPerRow + x * 4
                outData[o] = UInt8(Float(rgb.redComponent) * a * 255)
                outData[o + 1] = UInt8(Float(rgb.greenComponent) * a * 255)
                outData[o + 2] = UInt8(Float(rgb.blueComponent) * a * 255)
                outData[o + 3] = UInt8(a * 255)
            }
        }
        let image = NSImage(size: box)
        image.addRepresentation(out)
        image.isTemplate = false
        return image
    }

    private func boxBlur(_ src: [Float], w: Int, h: Int, r: Int) -> [Float] {
        guard r > 0, w > 0, h > 0 else { return src }
        var out = [Float](repeating: 0, count: w * h)
        let denom = Float(2 * r + 1)
        var line = [Float](repeating: 0, count: max(w, h))
        // 水平
        for y in 0..<h {
            var acc: Float = 0
            for x in -r...r { acc += src[y * w + min(max(x, 0), w - 1)] }
            for x in 0..<w {
                line[x] = acc / denom
                let add = min(x + r + 1, w - 1), sub = max(x - r, 0)
                acc += src[y * w + add] - src[y * w + sub]
            }
            for x in 0..<w { out[y * w + x] = line[x] }
        }
        // 垂直
        let tmp = out
        var out2 = [Float](repeating: 0, count: w * h)
        for x in 0..<w {
            var acc: Float = 0
            for y in -r...r { acc += tmp[min(max(y, 0), h - 1) * w + x] }
            for y in 0..<h {
                line[y] = acc / denom
                let add = min(y + r + 1, h - 1), sub = max(y - r, 0)
                acc += tmp[add * w + x] - tmp[sub * w + x]
            }
            for y in 0..<h { out2[y * w + x] = line[y] }
        }
        return out2
    }

    private func updateStatusTitle() {
        guard let button = statusItem.button else { return }

        let appearance = button.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua])?.rawValue ?? ""
        let diskKey = model.disks.map { "\($0.id):\($0.usedRatio)" }.joined(separator: ",")
        let barsKey = [model.numberText(model.watts), "\(model.chargeWatts ?? -1)",
                       model.netUpText, model.netDownText,
                       model.cpuPercentText, model.memoryText, diskKey, appearance,
                       String(describing: barOrder), model.themeId].joined(separator: "|")

        // 内容没变就直接复用上次画好的图标，避免每秒重绘整条菜单栏图形
        if cachedBars == nil || barsKey != lastBarsKey {
            lastBarsKey = barsKey
            let bars = menuBarImage()
            cachedBars = bars
            button.image = bars
            button.title = ""
            button.imagePosition = .imageOnly
            if let bars = bars, abs(statusItem.length - (bars.size.width + 2)) > 0.5 {
                statusItem.length = bars.size.width + 2
            }
        }
        lastTitleText = ""
    }
    @objc private func screenDidSleep() {
        model.flushEnergyNow()
        model.pauseTimers()
    }

    @objc private func screenDidWake() {
        model.resumeTimers()
        updateStatusTitle()
    }

    private func togglePopover() {
        guard let button = statusItem.button else { return }
        if popover.isShown {
            popover.performClose(nil)
        } else {
            if menuPopover.isShown { menuPopover.performClose(nil) }
            if portPopover.isShown { portPopover.performClose(nil) }
            if powerPopover.isShown { powerPopover.performClose(nil) }
            if diskPopover.isShown { diskPopover.performClose(nil) }
            if netPopover.isShown { netPopover.performClose(nil) }
            host.view.layoutSubtreeIfNeeded()
            model.refreshPortsIfNeeded()
            model.refreshNetPortsIfNeeded()
            popover.contentSize = host.view.fittingSize
            popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
            NSApp.activate(ignoringOtherApps: true)
        }
    }

    @objc private func statusItemClicked(_ sender: Any?) {
        let event = NSApp.currentEvent
        if event?.type == .rightMouseUp || (event?.modifierFlags.contains(.control) ?? false) {
            showMenu()
        } else {
            togglePopover()
        }
    }

    private func makeMenuPanel() -> MenuPanelView {
        MenuPanelView(
            model: model,
            history: model.energyHistory(),
            onAbout: { [weak self] in self?.menuAbout() },
            onQuit: { [weak self] in self?.menuQuit() },
            onResize: { [weak self] in self?.refitMenu() },
            onShowSettings: { [weak self] in self?.toggleSettingsSide() },
            onSettingsAnchor: { [weak self] view in self?.settingsAnchor = view },
            onShowPorts: { [weak self] in self?.togglePortSide() },
            onPortAnchor: { [weak self] view in self?.portAnchor = view },
            onShowTopApps: { [weak self] in self?.togglePowerSide() },
            onTopAppsAnchor: { [weak self] view in self?.powerAnchor = view },
            onShowDisk: { [weak self] in self?.toggleDiskSide() },
            onDiskAnchor: { [weak self] view in self?.diskAnchor = view },
            onShowNet: { [weak self] in self?.toggleNetSide() },
            onNetAnchor: { [weak self] view in self?.netAnchor = view },
            onShowSpeed: { [weak self] in self?.toggleSpeedSide() },
            onSpeedAnchor: { [weak self] view in self?.speedAnchor = view },
            onShowDevices: { [weak self] in self?.toggleDeviceSide() },
            onDeviceAnchor: { [weak self] view in self?.deviceAnchor = view },
            onShowVolume: { [weak self] in self?.toggleVolumeSide() },
            onVolumeAnchor: { [weak self] view in self?.volumeAnchor = view },
            onShowDecibel: { [weak self] in self?.toggleDecibelSide() },
            onDecibelAnchor: { [weak self] view in self?.decibelAnchor = view },
            onShowInputLock: { [weak self] in self?.toggleInputLockSide() },
            onInputLockAnchor: { [weak self] view in self?.inputLockAnchor = view },
            onShowCleanKeyboard: { [weak self] in self?.toggleCleanKeyboardSide() },
            onCleanKeyboardAnchor: { [weak self] view in self?.cleanKeyboardAnchor = view },
            onRefreshWidget: { [weak self] in self?.model.refreshWidget() },
            onToggleDevice: { [weak self] id in self?.model.toggleDeviceHidden(id) },
            onSetOrderScheme: { [weak self] raw in self?.model.setWidgetOrderScheme(raw) },
            onNewFile: { [weak self] kind in self?.menuNewFile(kind) },
            onOpenStore: { [weak self] region in self?.menuOpenStore(region) }
        )
    }

    private func makePortPanel() -> PortSidePanelView {
        PortSidePanelView(model: model, onStop: { [weak self] pids, name in
            self?.stopUserApp(pids: pids, name: name)
        })
    }

    private func makeTopPanel() -> TopAppSidePanelView {
        TopAppSidePanelView(model: model)
    }

    private func makeDiskPanel() -> ActivitySidePanelView {
        ActivitySidePanelView(model: model, rows: model.diskApps, rightHeader: "磁盘活动",
                              emptyText: "正在统计磁盘活动…")
    }

    private func makeNetPanel() -> ActivitySidePanelView {
        ActivitySidePanelView(model: model, rows: model.netApps, rightHeader: "网络活动",
                              emptyText: "正在统计网络活动…")
    }

    private func makeDevicePanel() -> DeviceSidePanelView {
        DeviceSidePanelView(model: model)
    }

    private func makeSpeedPanel() -> SpeedSidePanelView {
        SpeedSidePanelView(glassStrength: model.glassStrength, speed: speedManager)
    }

    private func makeDecibelPanel() -> DecibelSidePanelView {
        DecibelSidePanelView(glassStrength: model.glassStrength, meter: decibelMeter)
    }

    private func makeVolumePanel() -> VolumeSidePanelView {
        VolumeSidePanelView(glassStrength: model.glassStrength, engine: volumeEngine)
    }

    private func makeInputLockPanel() -> InputLockSidePanelView {
        InputLockSidePanelView(glassStrength: model.glassStrength, manager: inputLockManager)
    }

    private func makeCleanKeyboardPanel() -> KeyboardCleanSidePanelView {
        KeyboardCleanSidePanelView(glassStrength: model.glassStrength, manager: cleanKeyboardManager)
    }

    private func makeSettingsPanel() -> SettingsSidePanelView {
        SettingsSidePanelView(
            model: model,
            onToggleLogin: { [weak self] in self?.menuToggleLogin() },
            onCheckUpdate: { [weak self] in self?.checkUpdate(silent: false) },
            onShowLog: { [weak self] in self?.menuOpenLog() }
        )
    }

    /// 能耗二级面板：锚定在对应菜单行右侧，再次点击收起
    private func togglePowerSide() {
        if powerPopover.isShown {
            powerPopover.performClose(nil)
            return
        }
        closeOtherSides(except: powerPopover)
        guard let anchor = powerAnchor else { return }
        model.refreshTopAppsIfNeeded(force: true)
        powerHost.rootView = makeTopPanel()
        powerHost.view.layoutSubtreeIfNeeded()
        powerPopover.contentSize = powerHost.view.fittingSize
        var anchorRect = anchor.bounds
        anchorRect.origin.x = anchorRect.width + 16
        anchorRect.size.width = 0
        powerPopover.show(relativeTo: anchorRect, of: anchor, preferredEdge: .maxX)
    }

    /// 磁盘活动二级面板：锚定在「磁盘」行右侧，再次点击收起
    private func toggleDiskSide() {
        if diskPopover.isShown {
            diskPopover.performClose(nil)
            return
        }
        closeOtherSides(except: diskPopover)
        guard let anchor = diskAnchor else { return }
        model.refreshActivityIfNeeded(force: true)
        diskHost.rootView = makeDiskPanel()
        diskHost.view.layoutSubtreeIfNeeded()
        diskPopover.contentSize = diskHost.view.fittingSize
        var anchorRect = anchor.bounds
        anchorRect.origin.x = anchorRect.width + 16
        anchorRect.size.width = 0
        diskPopover.show(relativeTo: anchorRect, of: anchor, preferredEdge: .maxX)
    }

    /// 网络活动二级面板：锚定在「网络」行右侧，再次点击收起
    private func toggleNetSide() {
        if netPopover.isShown {
            netPopover.performClose(nil)
            return
        }
        closeOtherSides(except: netPopover)
        guard let anchor = netAnchor else { return }
        model.refreshActivityIfNeeded(force: true)
        netHost.rootView = makeNetPanel()
        netHost.view.layoutSubtreeIfNeeded()
        netPopover.contentSize = netHost.view.fittingSize
        var anchorRect = anchor.bounds
        anchorRect.origin.x = anchorRect.width + 16
        anchorRect.size.width = 0
        netPopover.show(relativeTo: anchorRect, of: anchor, preferredEdge: .maxX)
    }

    /// 接口与设备二级面板：锚定在「接口设备」行右侧，再次点击收起
    private func toggleDeviceSide() {
        if devicePopover.isShown {
            devicePopover.performClose(nil)
            return
        }
        closeOtherSides(except: devicePopover)
        guard let anchor = deviceAnchor else { return }
        model.refreshPortsIfNeeded(force: true)
        deviceHost.rootView = makeDevicePanel()
        deviceHost.view.layoutSubtreeIfNeeded()
        devicePopover.contentSize = deviceHost.view.fittingSize
        var anchorRect = anchor.bounds
        anchorRect.origin.x = anchorRect.width + 16
        anchorRect.size.width = 0
        devicePopover.show(relativeTo: anchorRect, of: anchor, preferredEdge: .maxX)
    }

    /// 网速测试二级面板：锚定在「网速测试」行右侧，再次点击收起
    private func toggleSpeedSide() {
        if speedPopover.isShown {
            speedPopover.performClose(nil)
            return
        }
        closeOtherSides(except: speedPopover)
        guard let anchor = speedAnchor else { return }
        speedHost.rootView = makeSpeedPanel()
        speedHost.view.layoutSubtreeIfNeeded()
        speedPopover.contentSize = speedHost.view.fittingSize
        var anchorRect = anchor.bounds
        anchorRect.origin.x = anchorRect.width + 16
        anchorRect.size.width = 0
        speedPopover.show(relativeTo: anchorRect, of: anchor, preferredEdge: .maxX)
    }

    /// 分贝仪二级面板：锚定在「分贝仪」行右侧，再次点击收起；打开即开始监听，收起即停止
    private func toggleDecibelSide() {
        if decibelPopover.isShown {
            decibelPopover.performClose(nil)
            return
        }
        closeOtherSides(except: decibelPopover)
        guard let anchor = decibelAnchor else { return }
        decibelHost.rootView = makeDecibelPanel()
        decibelHost.view.layoutSubtreeIfNeeded()
        decibelPopover.contentSize = decibelHost.view.fittingSize
        var anchorRect = anchor.bounds
        anchorRect.origin.x = anchorRect.width + 16
        anchorRect.size.width = 0
        decibelPopover.show(relativeTo: anchorRect, of: anchor, preferredEdge: .maxX)
        decibelMeter.start()
    }

    /// 应用音量二级面板：锚定在「应用音量」行右侧，再次点击收起
    private func toggleVolumeSide() {
        if volumePopover.isShown {
            volumePopover.performClose(nil)
            return
        }
        closeOtherSides(except: volumePopover)
        volumeEngine.start()
        guard let anchor = volumeAnchor else { return }
        volumeHost.rootView = makeVolumePanel()
        volumeHost.view.layoutSubtreeIfNeeded()
        volumePopover.contentSize = volumeHost.view.fittingSize
        var anchorRect = anchor.bounds
        anchorRect.origin.x = anchorRect.width + 16
        anchorRect.size.width = 0
        volumePopover.show(relativeTo: anchorRect, of: anchor, preferredEdge: .maxX)
    }

    /// 锁定输入法二级面板：锚定在「锁定输入法」行右侧，再次点击收起
    private func toggleInputLockSide() {
        if inputLockPopover.isShown {
            inputLockPopover.performClose(nil)
            return
        }
        closeOtherSides(except: inputLockPopover)
        guard let anchor = inputLockAnchor else { return }
        inputLockManager.reloadSources()
        inputLockHost.rootView = makeInputLockPanel()
        inputLockHost.view.layoutSubtreeIfNeeded()
        inputLockPopover.contentSize = inputLockHost.view.fittingSize
        var anchorRect = anchor.bounds
        anchorRect.origin.x = anchorRect.width + 16
        anchorRect.size.width = 0
        inputLockPopover.show(relativeTo: anchorRect, of: anchor, preferredEdge: .maxX)
    }

    /// 清洁我的键盘二级面板：锚定在「清洁我的键盘」行右侧，再次点击收起
    private func toggleCleanKeyboardSide() {
        if cleanKeyboardPopover.isShown {
            cleanKeyboardPopover.performClose(nil)
            return
        }
        closeOtherSides(except: cleanKeyboardPopover)
        guard let anchor = cleanKeyboardAnchor else { return }
        cleanKeyboardHost.rootView = makeCleanKeyboardPanel()
        cleanKeyboardHost.view.layoutSubtreeIfNeeded()
        cleanKeyboardPopover.contentSize = cleanKeyboardHost.view.fittingSize
        var anchorRect = anchor.bounds
        anchorRect.origin.x = anchorRect.width + 16
        anchorRect.size.width = 0
        cleanKeyboardPopover.show(relativeTo: anchorRect, of: anchor, preferredEdge: .maxX)
    }

    /// 设置二级面板：锚定在「设置」行右侧，再次点击收起
    private func toggleSettingsSide() {
        if settingsPopover.isShown {
            settingsPopover.performClose(nil)
            return
        }
        closeOtherSides(except: settingsPopover)
        guard let anchor = settingsAnchor else { return }
        settingsHost.rootView = makeSettingsPanel()
        settingsHost.view.layoutSubtreeIfNeeded()
        settingsPopover.contentSize = settingsHost.view.fittingSize
        var anchorRect = anchor.bounds
        anchorRect.origin.x = anchorRect.width + 16
        anchorRect.size.width = 0
        settingsPopover.show(relativeTo: anchorRect, of: anchor, preferredEdge: .maxX)
    }

    /// 关闭除指定面板外的其余二级浮层，保证同一时间只显示一个侧面板
    private func closeOtherSides(except active: NSPopover) {
        if portPopover !== active && portPopover.isShown { portPopover.performClose(nil) }
        if powerPopover !== active && powerPopover.isShown { powerPopover.performClose(nil) }
        if diskPopover !== active && diskPopover.isShown { diskPopover.performClose(nil) }
        if netPopover !== active && netPopover.isShown { netPopover.performClose(nil) }
        if devicePopover !== active && devicePopover.isShown { devicePopover.performClose(nil) }
        if speedPopover !== active && speedPopover.isShown { speedPopover.performClose(nil) }
        if volumePopover !== active && volumePopover.isShown { volumePopover.performClose(nil) }
        if decibelPopover !== active && decibelPopover.isShown { decibelPopover.performClose(nil) }
        if inputLockPopover !== active && inputLockPopover.isShown { inputLockPopover.performClose(nil) }
        if cleanKeyboardPopover !== active && cleanKeyboardPopover.isShown { cleanKeyboardPopover.performClose(nil) }
        if settingsPopover !== active && settingsPopover.isShown { settingsPopover.performClose(nil) }
    }

    /// 端口占用二级面板：锚定在「端口占用」行右侧，再次点击收起
    private func togglePortSide() {
        if portPopover.isShown {
            portPopover.performClose(nil)
            return
        }
        closeOtherSides(except: portPopover)
        guard let anchor = portAnchor else { return }
        model.refreshNetPortsIfNeeded(force: true)
        portHost.rootView = makePortPanel()
        portHost.view.layoutSubtreeIfNeeded()
        portPopover.contentSize = portHost.view.fittingSize
        // 优先从锚点行右侧弹出；右侧无空间时 NSPopover 自动翻到左侧。
        // 锚点取行右缘外侧（越过面板内边距），避免侧面板压住右键菜单面板背景
        var anchorRect = anchor.bounds
        anchorRect.origin.x = anchorRect.width + 16
        anchorRect.size.width = 0
        portPopover.show(relativeTo: anchorRect, of: anchor, preferredEdge: .maxX)
    }

    /// 退出端口占用列表里的第三方 App：二次确认后先请求正常退出，约 1 秒后仍存活则兜底强杀，随后刷新端口列表
    private func stopUserApp(pids: [Int32], name: String) {
        guard !pids.isEmpty else { return }
        let alert = NSAlert()
        alert.messageText = "退出 \(name)？"
        alert.informativeText = "将结束该 App 占用网络端口的进程，\(name) 会被关闭，未保存的内容可能丢失。"
        alert.addButton(withTitle: "退出")
        alert.addButton(withTitle: "取消")
        guard alert.runModal() == .alertFirstButtonReturn else { return }

        for pid in pids {
            if let app = NSRunningApplication(processIdentifier: pid) {
                app.terminate()
            } else {
                kill(pid, SIGTERM)
            }
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
            guard let self else { return }
            for pid in pids {
                // 进程仍存活（探测成功，或存在但无权限）时再兜底强杀；已退出则跳过
                if kill(pid, 0) == 0 || errno == EPERM {
                    kill(pid, SIGKILL)
                }
            }
            self.model.refreshNetPortsIfNeeded(force: true)
        }
    }

    /// 内联展开/收起后按新内容重算右键面板高度
    private func refitMenu() {
        menuHost.view.layoutSubtreeIfNeeded()
        menuPopover.contentSize = menuHost.view.fittingSize
    }

    private func showMenu() {
        guard let button = statusItem.button else { return }
        // 主面板与右键玻璃面板互斥，不同时叠着
        if popover.isShown { popover.performClose(nil) }
        if portPopover.isShown { portPopover.performClose(nil) }
        if powerPopover.isShown { powerPopover.performClose(nil) }
        if diskPopover.isShown { diskPopover.performClose(nil) }
        if netPopover.isShown { netPopover.performClose(nil) }
        if devicePopover.isShown { devicePopover.performClose(nil) }
        if speedPopover.isShown { speedPopover.performClose(nil) }
        if volumePopover.isShown { volumePopover.performClose(nil) }
        if inputLockPopover.isShown { inputLockPopover.performClose(nil) }
        if cleanKeyboardPopover.isShown { cleanKeyboardPopover.performClose(nil) }
        if settingsPopover.isShown { settingsPopover.performClose(nil) }
        if menuPopover.isShown { menuPopover.performClose(nil); return }

        // 打开右键面板时强制刷新端口占用与活动榜单（能耗/磁盘/网络），供二级面板展示最新聚合结果
        model.refreshNetPortsIfNeeded(force: true)
        model.refreshTopAppsIfNeeded(force: true)
        menuHost.rootView = makeMenuPanel()
        menuHost.view.layoutSubtreeIfNeeded()
        menuPopover.contentSize = menuHost.view.fittingSize
        menuPopover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        NSApp.activate(ignoringOtherApps: true)
    }

    func applicationWillTerminate(_ notification: Notification) {
        UserDefaults.standard.set(true, forKey: "pbCleanExit")
        model.flushEnergyNow()
        volumeEngine.stop()
        inputLockManager.stop()
        cleanKeyboardManager.stop()
        AppLogger.shared.info("小电表退出")
        AppLogger.shared.flush()
    }

    /// 音量面板关闭（含点外部 transient 收起）后停止音量引擎，避免定时器与 CoreAudio 监听常驻；
    /// 测速面板关闭后取消进行中的下载/上传任务，避免后台跑到资源超时
    func popoverDidClose(_ notification: Notification) {
        guard let popover = notification.object as? NSPopover else { return }
        if popover === volumePopover {
            volumeEngine.stop()
        } else if popover === speedPopover {
            speedManager.cancel()
        } else if popover === decibelPopover {
            // 面板收起就停掉音频引擎，不让麦克风采集常驻
            decibelMeter.stop()
        }
    }

    @objc private func menuQuit() { NSApp.terminate(nil) }

    /// 在桌面新建对应类型的空白文件；重名自动追加序号（未命名 1、未命名 2…）
    private func menuNewFile(_ kind: NewFileKind) {
        let desktop = FileManager.default.urls(for: .desktopDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory())
        let base = "未命名"
        var index = 0
        var url = desktop.appendingPathComponent("\(base).\(kind.ext)")
        while FileManager.default.fileExists(atPath: url.path) {
            index += 1
            url = desktop.appendingPathComponent("\(base) \(index).\(kind.ext)")
        }
        FileManager.default.createFile(atPath: url.path, contents: Data())
    }

    private func menuOpenStore(_ region: StoreRegion) {
        guard let url = region.url else { return }
        AppLogger.shared.update("打开 App Store 地区商店：\(region.label) \(url.absoluteString)")
        NSWorkspace.shared.open(url)
    }

    private var appVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
    }

    private func checkUpdate(silent: Bool) {
        UpdateChecker.shared.check { [weak self] result in
            guard let self else { return }
            switch result {
            case .success(let rel):
                guard versionNewer(rel.version, than: self.appVersion) else {
                    if !silent { self.showLatest() }
                    return
                }
                let auto = self.model.autoUpdateEnabled
                // 静默检查跳过用户明确忽略过的版本；开启自动更新时不再受跳过记录限制
                if silent, !auto,
                   UserDefaults.standard.string(forKey: "skippedUpdateVersion") == rel.version {
                    return
                }
                if auto {
                    // 开启自动更新：不弹确认框，直接下载安装
                    UpdateInstaller.shared.begin(rel)
                } else if silent {
                    // 后台静默检查发现新版本：走系统通知，不再弹模态确认框（每版本只提醒一次）
                    self.notifyUpdate(rel)
                } else {
                    // 用户主动点「检查更新」：保留确认框，交互上下文明确
                    self.promptUpdate(rel)
                }
            case .failure(let error):
                if !silent { self.showUpdateFail(error) }
            }
        }
    }

    /// 后台发现新版本时用系统通知提示：同一版本只提醒一次；点通知即开始下载安装
    private func notifyUpdate(_ rel: RemoteRelease) {
        let key = "notifiedUpdateVersion"
        if UserDefaults.standard.string(forKey: key) == rel.version { return }
        UserDefaults.standard.set(rel.version, forKey: key)
        if let data = try? JSONEncoder().encode(rel) {
            UserDefaults.standard.set(data, forKey: "pendingUpdateRelease")
        }
        AppLogger.shared.update("推送新版本通知 v\(rel.version)")
        let content = UNMutableNotificationContent()
        content.title = "小电表 v\(rel.version) 可用"
        let notes = rel.notes?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        content.body = notes.isEmpty
            ? "点按此通知即可下载并安装更新"
            : notes + "\n点按此通知即可下载并安装更新"
        content.sound = .default
        let request = UNNotificationRequest(identifier: "update-\(rel.version)",
                                            content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request) { error in
            if let error { AppLogger.shared.error("新版本通知推送失败：\(error)") }
        }
    }

    /// 前台也展示通知横幅，避免应用正在运行时更新提示被系统吞掉
    func userNotificationCenter(_ center: UNUserNotificationCenter,
                                willPresent notification: UNNotification,
                                withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .sound])
    }

    /// 核对上次「正在安装」的版本是否真的装上了。
    /// 安装脚本中途失败（exit 1/2/3 回滚）时用户仍停在旧版，此时必须清掉该版本的跳过记录，
    /// 否则后台静默检查会把这个版本永久拉黑，用户再也收不到更新提示。
    private func resolvePendingInstall() {
        let pendingKey = "pendingInstallVersion"
        guard let pending = UserDefaults.standard.string(forKey: pendingKey), !pending.isEmpty else { return }
        UserDefaults.standard.removeObject(forKey: pendingKey)
        UserDefaults.standard.removeObject(forKey: "skippedUpdateVersion")
        UserDefaults.standard.removeObject(forKey: "notifiedUpdateVersion")
        if pending == appVersion {
            AppLogger.shared.update("更新已生效：v\(pending)")
            return
        }
        AppLogger.shared.error("更新未完成：目标 v\(pending)，当前仍为 v\(appVersion)")
        UserDefaults.standard.removeObject(forKey: "pendingUpdateRelease")
        let content = UNMutableNotificationContent()
        content.title = "小电表更新未完成"
        content.body = "安装 v\(pending) 时被中断，当前仍是 v\(appVersion)。请在菜单里点「检查更新」重试。"
        content.sound = .default
        let request = UNNotificationRequest(identifier: "update-failed-\(pending)",
                                            content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request) { error in
            if let error { AppLogger.shared.error("更新失败提示推送失败：\(error)") }
        }
    }

    /// 点击更新通知：直接开始下载安装（等同用户确认）
    func userNotificationCenter(_ center: UNUserNotificationCenter,
                                didReceive response: UNNotificationResponse,
                                withCompletionHandler completionHandler: @escaping () -> Void) {
        if response.notification.request.identifier.hasPrefix("update-"),
           let data = UserDefaults.standard.data(forKey: "pendingUpdateRelease"),
           let rel = try? JSONDecoder().decode(RemoteRelease.self, from: data) {
            UpdateInstaller.shared.begin(rel)
        }
        completionHandler()
    }

    private func promptUpdate(_ rel: RemoteRelease) {
        let alert = NSAlert()
        alert.messageText = "发现新版本 v\(rel.version)"
        let notes = rel.notes?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        alert.informativeText = notes.isEmpty ? "是否立即下载并安装？" : notes + "\n\n是否立即下载并安装？"
        alert.addButton(withTitle: "立即更新")
        alert.addButton(withTitle: "稍后")
        alert.addButton(withTitle: "跳过此版本")
        let choice = alert.runModal()
        if choice == .alertFirstButtonReturn {
            UpdateInstaller.shared.begin(rel)
        } else if choice == .alertThirdButtonReturn {
            UserDefaults.standard.set(rel.version, forKey: "skippedUpdateVersion")
        }
    }

    private func showLatest() {
        let alert = NSAlert()
        alert.messageText = "小电表已是最新版本"
        alert.informativeText = "当前版本 v\(appVersion)"
        alert.addButton(withTitle: "好")
        alert.runModal()
    }

    private func showUpdateFail(_ error: Error) {
        let alert = NSAlert()
        alert.messageText = "检查更新失败"
        alert.informativeText = error.localizedDescription
        alert.addButton(withTitle: "好")
        alert.runModal()
    }

    @objc private func menuOpenLog() {
        let logURL = AppLogger.shared.logFileURL()
        let dir = logURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        if !FileManager.default.fileExists(atPath: logURL.path) {
            FileManager.default.createFile(atPath: logURL.path, contents: nil)
        }
        NSWorkspace.shared.open(dir)
    }

    @objc private func menuAbout() {
        let alert = NSAlert()
        alert.messageText = "小电表 " + (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "")
        alert.informativeText = "菜单栏实时显示整机功耗（瓦特）。数据读取自 Apple SMC 电源传感器，含 CPU、GPU、内存、硬盘与接口的整体功耗，无需管理员权限。今日累计耗电按采样值积分估算。硬盘区展示读写速度、本次开机读写总量，内置 NVMe 盘另附温度、健康度、通电小时、电源循环、异常关机、严重警告与出厂累计读写。菜单栏另有 CPU / RAM / SSD 三组量柱，每 1 分钟刷新，顺序可在右键菜单调整。"
        alert.addButton(withTitle: "好")
        alert.runModal()
    }

    @objc private func menuToggleLogin() {
        do {
            if model.loginOn {
                try SMAppService.mainApp.unregister()
            } else {
                try SMAppService.mainApp.register()
            }
        } catch {
            let alert = NSAlert()
            alert.messageText = "设置开机自启动失败"
            alert.informativeText = error.localizedDescription
            alert.addButton(withTitle: "好")
            alert.runModal()
            return
        }
        // 注册/注销可能异步落库，先按当前状态回显，稍后再同步一次系统真实状态
        model.loginOn = SMAppService.mainApp.status == .enabled
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
            guard let self else { return }
            self.model.loginOn = SMAppService.mainApp.status == .enabled
        }
    }
}

// MARK: - 设备电量展示辅助
