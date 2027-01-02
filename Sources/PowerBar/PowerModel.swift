import Cocoa
import SwiftUI
import Combine
import ServiceManagement
import IOKit
import WidgetKit
import UserNotifications


// MARK: - 数据模型

final class PowerModel: ObservableObject {
    @Published var watts: Double = 0
    @Published var samples: [Double] = []
    @Published var todayWh: Double = 0
    @Published var sourceLabel: String = "正在读取…"
    @Published var updatedAt: Date = Date()
    @Published var disks: [DiskInfo] = []
    @Published var cpuUsage: Double = -1
    @Published var memoryUsed: UInt64 = 0
    @Published var memoryTotal: UInt64 = ProcessInfo.processInfo.physicalMemory
    @Published var netUp: Double = 0        // 上传，字节/秒
    @Published var netDown: Double = 0      // 下载，字节/秒
    @Published var devices: [BatteryDevice] = []
    /// 小组件展示偏好：被隐藏的设备 id 集合 + 排序方案
    @Published var hiddenDeviceIDs: Set<String> = []
    @Published var widgetOrderScheme: String = WidgetOrderScheme.phoneWatchPad.rawValue

    var memoryUsage: Double {
        memoryTotal > 0 ? min(1, Double(memoryUsed) / Double(memoryTotal)) : 0
    }
    var cpuPercentText: String {
        cpuUsage < 0 ? "—" : String(format: "%.0f%%", cpuUsage * 100)
    }
    /// 网络速率文本：统一 MB/s，精确到个位数（不显示小数）
    func netText(_ bytesPerSec: Double) -> String {
        let mb = bytesPerSec / 1_048_576
        return String(format: "%.0f MB/s", mb)
    }
    /// 功耗刷新间隔的文案
    var intervalLabel: String {
        switch Int(interval) {
        case 1: return "每秒"
        case 30: return "每 30 秒"
        case 60: return "每 1 分钟"
        default: return "每 10 秒"
        }
    }

    var netUpText: String { netText(netUp) }
    var netDownText: String { netText(netDown) }

    var memoryText: String {
        DiskProbe.memoryString(memoryUsed) + " / " + DiskProbe.memoryString(memoryTotal)
            + " · " + String(format: "%.0f%%", memoryUsage * 100)
    }

    @Published var powerSourceText: String = "市电"
    @Published var chargeWatts: Double? = nil

    @Published var ports: [PortItem] = []
    private var portScanAt: Date?

    /// 接口每天只扫一次，启动时若有缓存也直接复用，避免频繁调用 system_profiler
    func refreshPortsIfNeeded(force: Bool = false) {
        if !force, let t = portScanAt, Date().timeIntervalSince(t) < 86_400 { return }
        portScanAt = Date()
        let external = disks.filter { !$0.isInternal }.map { $0.name }
        PortProbe.scan(externalDisks: external) { [weak self] items in
            self?.ports = items
        }
    }

    /// 本机 TCP 监听端口（按端口平铺）；5 分钟内不重复采集，打开面板时顺带刷新
    @Published var netPorts: [NetPortRow] = []
    /// 上次采集耗时（毫秒）与采集时间，用于面板头部展示
    var netPortElapsedMs: Int?
    var netPortTime: Date?
    private var netPortScanAt: Date?
    private var netPortCollecting = false
    /// 采集进行中又被要求刷新：结束后补跑一轮，不并发叠加 lsof/ps
    private var netPortPending = false
    /// force 的最短间隔：右键连点只复用已有结果，不再每次触发全量扫描
    private static let forceMinimumGap: TimeInterval = 60

    func refreshNetPortsIfNeeded(force: Bool = false) {
        let age = netPortScanAt.map { Date().timeIntervalSince($0) } ?? .infinity
        if !force, age < 300 { return }
        // force 也只是「提前到 60 秒」而不是无条件重扫：右键面板反复开关时不重复烧 lsof + ps
        if force, age < Self.forceMinimumGap { return }
        // 采集进行中一律不并发（force 也一样），只登记需要在结束后补跑
        if netPortCollecting {
            netPortPending = true
            return
        }
        startNetPortScan()
    }

    private func startNetPortScan() {
        netPortScanAt = Date()
        netPortCollecting = true
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let t0 = Date()
            let (items, proc) = NetPortProbe.scan()
            // 应用列表枚举、父进程链追溯与图标读取一并放在后台队列，主线程只接收成品行
            let rows = NetPortRow.build(from: items, proc: proc)
            let ms = Int(Date().timeIntervalSince(t0) * 1000)
            DispatchQueue.main.async {
                guard let self else { return }
                self.netPorts = rows
                self.netPortElapsedMs = ms
                self.netPortTime = Date()
                self.netPortCollecting = false
                if self.netPortPending {
                    self.netPortPending = false
                    self.startNetPortScan()
                }
            }
        }
    }

    /// 能耗/磁盘/网络活动 Top10 榜单；5 分钟内不重复采集，打开面板时顺带刷新
    @Published var topApps: [TopAppRow] = []
    @Published var diskApps: [ActivityRow] = []
    @Published var netApps: [ActivityRow] = []
    private var activityScanAt: Date?
    private var activityCollecting = false
    /// 采集进行中又被要求刷新：结束后补跑一轮，避免多份 nettop/ps 并行
    private var activityPending = false

    func refreshTopAppsIfNeeded(force: Bool = false) {
        refreshActivityIfNeeded(force: force)
    }

    func refreshActivityIfNeeded(force: Bool = false) {
        let age = activityScanAt.map { Date().timeIntervalSince($0) } ?? .infinity
        if !force, age < 300 { return }
        // 同上：force 提前到 60 秒，不无条件重扫（这一轮是 ps + rusage×2 + nettop×2 + 2 秒采样）
        if force, age < Self.forceMinimumGap { return }
        if activityCollecting {
            activityPending = true
            return
        }
        startActivityScan()
    }

    private func startActivityScan() {
        activityScanAt = Date()
        activityCollecting = true
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let (energy, disk, net) = ActivityProbe.scanAll()
            DispatchQueue.main.async {
                guard let self else { return }
                self.topApps = energy
                self.diskApps = disk
                self.netApps = net
                self.activityCollecting = false
                if self.activityPending {
                    self.activityPending = false
                    self.startActivityScan()
                }
            }
        }
    }

    /// 合并调度定时器：以 10s 为基础粒度，按各自到期时间戳触发网络 / 统计 / 磁盘 / 电量任务
    private var schedulerTimer: Timer?
    private var lastNetTick = Date()
    private var lastStatsTick = Date()
    private var lastDiskTick = Date()
    private var lastBatteryTick = Date()
    var onTick: ((Double) -> Void)?
    var interval: TimeInterval = 10.0 {
        didSet { restart() }
    }

    var precision: DisplayPrecision = .integer {
        didSet {
            onTick?(watts)
        }
    }

    /// 液态玻璃强度：固定为 0（当前透明底效果），不再提供可调入口
    @Published var glassStrength: Double = 0.0

    /// 当前主题 id（预设 id 或 custom），持久化到本机
    @Published var themeId: String = ThemeManager.currentID {
        didSet { ThemeManager.applyPreset(themeId) }
    }

    /// 充电到 90% 拔充电器提醒开关，持久化到本机，默认开启
    @Published var chargeNotifyEnabled: Bool = true {
        didSet {
            UserDefaults.standard.set(chargeNotifyEnabled, forKey: "chargeNotifyEnabled")
        }
    }

    /// 本次充电会话已提醒过的设备 id（拔充/离线后清除，下次充电可再次提醒）；内存懒加载，变化时即时落盘
    private var notifiedChargeCache: Set<String>?
    private var notifiedChargeIDs: Set<String> {
        get {
            if let c = notifiedChargeCache { return c }
            let c = Set(UserDefaults.standard.stringArray(forKey: "chargeNotifiedIDs") ?? [])
            notifiedChargeCache = c
            return c
        }
        set { notifiedChargeCache = newValue; UserDefaults.standard.set(Array(newValue), forKey: "chargeNotifiedIDs") }
    }

    /// 电量低于 10% 及时充电提醒开关，持久化到本机，默认开启
    @Published var lowNotifyEnabled: Bool = true {
        didSet {
            UserDefaults.standard.set(lowNotifyEnabled, forKey: "lowNotifyEnabled")
        }
    }

    /// 自动更新开关，持久化到本机，默认关闭
    @Published var autoUpdateEnabled: Bool = false {
        didSet {
            UserDefaults.standard.set(autoUpdateEnabled, forKey: "autoUpdate")
        }
    }

    /// 开机自启动状态镜像（注册/注销后由控制器刷新），供右键面板开关实时回显
    @Published var loginOn: Bool = false

    /// 本次低电会话已提醒过的设备 id（电量回升/开始充电后清除，下次低电可再次提醒）；内存懒加载，变化时即时落盘
    private var notifiedLowCache: Set<String>?
    private var notifiedLowIDs: Set<String> {
        get {
            if let c = notifiedLowCache { return c }
            let c = Set(UserDefaults.standard.stringArray(forKey: "lowNotifiedIDs") ?? [])
            notifiedLowCache = c
            return c
        }
        set { notifiedLowCache = newValue; UserDefaults.standard.set(Array(newValue), forKey: "lowNotifiedIDs") }
    }

    /// 键鼠 / 耳机 / 手表低电（低于 20%）提醒开关，持久化到本机，默认开启
    @Published var peripheralNotifyEnabled: Bool = true {
        didSet {
            UserDefaults.standard.set(peripheralNotifyEnabled, forKey: "peripheralNotifyEnabled")
        }
    }

    /// 本轮外设低电已提醒过的设备 id（回升到 25% 以上解除，下次低电可再次提醒）；内存懒加载，变化时即时落盘
    private var notifiedPeripheralCache: Set<String>?
    private var notifiedPeripheralIDs: Set<String> {
        get {
            if let c = notifiedPeripheralCache { return c }
            let c = Set(UserDefaults.standard.stringArray(forKey: "peripheralNotifiedIDs") ?? [])
            notifiedPeripheralCache = c
            return c
        }
        set { notifiedPeripheralCache = newValue; UserDefaults.standard.set(Array(newValue), forKey: "peripheralNotifiedIDs") }
    }

    /// 磁盘剩余 / 内存压力 / 温度阈值告警开关，持久化到本机，默认开启
    @Published var systemAlertEnabled: Bool = true {
        didSet {
            UserDefaults.standard.set(systemAlertEnabled, forKey: "systemAlertEnabled")
        }
    }

    /// 本轮系统阈值告警已提醒过的标识（回到安全区间后解除，下次越界可再次提醒）；内存懒加载，变化时即时落盘
    private var notifiedSystemAlertCache: Set<String>?
    private var notifiedSystemAlertIDs: Set<String> {
        get {
            if let c = notifiedSystemAlertCache { return c }
            let c = Set(UserDefaults.standard.stringArray(forKey: "systemAlertedIDs") ?? [])
            notifiedSystemAlertCache = c
            return c
        }
        set { notifiedSystemAlertCache = newValue; UserDefaults.standard.set(Array(newValue), forKey: "systemAlertedIDs") }
    }

    func format(_ value: Double) -> String {
        String(format: precision.numberFormat, value) + " W"
    }

    /// 菜单栏用：用数字等宽的“figure space”把数值补成定长，
    /// 保证一位数 / 两位数 / 三位数时文本总宽一致，W 的位置不跳动
    func menuBarText(_ value: Double) -> String {
        let number = String(format: precision.numberFormat, value)
        let targetLength = precision == .integer ? 3 : 5
        let pad = String(repeating: "\u{2007}", count: max(0, targetLength - number.count))
        var prefix = ""
        // 充电功率排在实时功率左边；市电（无充电）时整块不显示
        if let charge = chargeWatts {
            prefix = String(format: precision.numberFormat, charge) + " W   "
        }
        return prefix + pad + number + " W"
    }

    func numberText(_ value: Double) -> String {
        String(format: precision.numberFormat, value)
    }

    private let smc = SMCReader()
    private var timer: Timer?
    /// 上次唤醒恢复定时器的时间戳：双唤醒通知在短时间内重复回调时，跳过重复采样积分
    private var lastResumeAt = Date.distantPast
    private var batteryCollecting = false
    /// 本轮采集开始时间，用于上一轮疑似卡死时强制解除占用，避免永久阻塞后续刷新
    private var batteryCollectingSince: Date?
    /// 采集进行中排队的完成回调（主线程访问），当前这轮结束后统一回调
    private var batteryPendingCompletions: [() -> Void] = []
    private var lastSample: Date?
    private let maxSamples = 180
    private let defaults = UserDefaults.standard

    /// 采样统计缓存：在 sample() 追加后重算一次，视图重绘直接读缓存，避免每次 body 都遍历 samples
    private var cachedAvg: Double = 0
    private var cachedPeak: Double = 0
    private var cachedMin: Double = 0

    /// todayWh 归属的自然日（yyyy-MM-dd），用于跨天判断：跨过 0 点先清零再积分
    private var energyDayStamp: String?
    /// 电量写盘节流计数：攒够若干次采样才落盘一次，退出/休眠由 flushEnergyNow 兜底
    private var energySaveTick = 0
    /// 磁盘 / 系统统计采集专用串行后台队列，避免慢 IO 卡主线程
    private let probeQueue = DispatchQueue(label: "com.shaonian.powerbar.probe", qos: .utility)
    /// 历史电量键回收节流时间戳（每天一次）
    private var lastPurgeTick = Date(timeIntervalSince1970: 0)
    /// 月度/历史汇总缓存：避免面板每次重绘都全量遍历 UserDefaults；跨天/回收才失效。
    /// 月度缓存剥离今日键（今日部分由 todayWh 实时叠加），今日电量落盘节流不再清缓存。
    private var cachedMonthBeforeToday: Double?
    private var cachedHistory: [(month: String, wh: Double)]?

    private static let dayFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd"
        return f
    }()
    private static let monthFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM"
        return f
    }()

    init() {
        let stored = UserDefaults.standard.double(forKey: "refreshInterval")
        if stored >= 0.5 && stored <= 120 { interval = stored }
        if let hidden = UserDefaults.standard.array(forKey: "widgetHiddenIDs") as? [String] {
            hiddenDeviceIDs = Set(hidden)
        }
        if let scheme = UserDefaults.standard.string(forKey: "widgetOrderScheme"),
           WidgetOrderScheme(rawValue: scheme) != nil {
            widgetOrderScheme = scheme
        }
        if let storedNotify = UserDefaults.standard.object(forKey: "chargeNotifyEnabled") as? Bool {
            chargeNotifyEnabled = storedNotify
        }
        if let storedLow = UserDefaults.standard.object(forKey: "lowNotifyEnabled") as? Bool {
            lowNotifyEnabled = storedLow
        }
        if let storedPeriph = UserDefaults.standard.object(forKey: "peripheralNotifyEnabled") as? Bool {
            peripheralNotifyEnabled = storedPeriph
        }
        if let storedSys = UserDefaults.standard.object(forKey: "systemAlertEnabled") as? Bool {
            systemAlertEnabled = storedSys
        }
        autoUpdateEnabled = UserDefaults.standard.bool(forKey: "autoUpdate")
        loginOn = SMAppService.mainApp.status == .enabled
        requestNotificationAuthorization()
        persistWidgetPrefs()
        loadTodayEnergy()
        purgePreCutoffEnergy()
        refreshSource()
        refreshDisks()
        refreshSystemStats()
        sample()
        restart()
        startScheduler()
        refreshPortsIfNeeded()
        // 端口占用 / 活动榜单都是重量级扫描（lsof、ps、nettop×2 + 2 秒采样），
        // 启动瞬间跑会和界面首次绘制、菜单栏首帧抢 CPU，延后 30 秒再采；
        // 期间用户先开面板会走 force 提前触发，不等延迟。
        DispatchQueue.main.asyncAfter(deadline: .now() + 30) { [weak self] in
            guard let self else { return }
            self.refreshNetPortsIfNeeded()
            self.refreshTopAppsIfNeeded()
        }
        // 恢复上次快照：App 被系统空闲回收后重新启动，先沿用旧设备，避免离线 Apple 设备被清空
        if let snap = SharedStore.load() { devices = snap.devices }
        refreshDevices()
        // 启动后 5 秒补采一次，让读写速度不必等到第一次 60 秒刷新才有数值
        Timer.scheduledTimer(withTimeInterval: 5, repeats: false) { [weak self] _ in
            self?.refreshDisks()
            self?.refreshSystemStats()
            if let watts = self?.watts { self?.onTick?(watts) }
        }
    }

    private var diskBaseline: [String: (read: UInt64, write: UInt64, at: Date)] = [:]

    func refreshDisks() {
        probeQueue.async { [weak self] in
            guard let self else { return }
            let now = Date()
            var current = DiskProbe.disks()
            for index in current.indices {
                let snapshot = DiskProbe.snapshot(bsd: current[index].bsdName)
                current[index].readTotal = snapshot.read
                current[index].writeTotal = snapshot.write
                current[index].smart = snapshot.smart
                if let base = self.diskBaseline[current[index].id] {
                    let elapsed = now.timeIntervalSince(base.at)
                    if elapsed >= 1 {
                        current[index].readSpeed = Double(snapshot.read &- base.read) / elapsed
                        current[index].writeSpeed = Double(snapshot.write &- base.write) / elapsed
                    }
                }
                self.diskBaseline[current[index].id] = (snapshot.read, snapshot.write, now)
            }
            let snapshot = current
            DispatchQueue.main.async {
                self.disks = snapshot
                self.evaluateSystemAlerts()
            }
        }
    }

    /// CPU / 内存占用，与硬盘同为每 1 分钟刷新；采集下沉后台队列，结果回主线程赋值
    func refreshSystemStats() {
        probeQueue.async { [weak self] in
            guard let self else { return }
            let cpu = SystemProbe.cpuLoad(fallback: self.cpuUsage)
            let memory = SystemProbe.memory()
            DispatchQueue.main.async {
                if self.cpuUsage != cpu { self.cpuUsage = cpu }
                if self.memoryUsed != memory.used { self.memoryUsed = memory.used }
                if self.memoryTotal != memory.total { self.memoryTotal = memory.total }
                self.evaluateSystemAlerts()
            }
        }
    }

    /// 网络速率每 10 秒刷新一次：拿到的是这 10 秒的平均流量
    /// 合并调度：10s 基础粒度，按各任务到期时间戳触发；统一挂 common mode，打开面板时也不停
    private func startScheduler() {
        schedulerTimer?.invalidate()
        let now = Date()
        lastNetTick = now
        lastStatsTick = now
        lastDiskTick = now
        lastBatteryTick = now
        schedulerTimer = Timer.scheduledTimer(withTimeInterval: 10, repeats: true) { [weak self] _ in
            self?.schedulerTick()
        }
        schedulerTimer?.tolerance = 2.0
        RunLoop.main.add(schedulerTimer!, forMode: .common)
    }

    private func schedulerTick() {
        let now = Date()
        if now.timeIntervalSince(lastNetTick) >= 10 {
            lastNetTick = now
            tickNetwork()
        }
        if now.timeIntervalSince(lastStatsTick) >= 60 {
            lastStatsTick = now
            tickStats()
        }
        if now.timeIntervalSince(lastDiskTick) >= 600 {
            lastDiskTick = now
            tickDisks()
        }
        if now.timeIntervalSince(lastBatteryTick) >= 120 {
            lastBatteryTick = now
            tickBattery()
        }
        if now.timeIntervalSince(lastPurgeTick) >= 86_400 {
            lastPurgeTick = now
            purgeOldEnergy()
        }
    }

    /// 网络速率：只有显示文本真的变了才发布 / 重绘，空闲时 0.0 MB/s 不会重画菜单栏
    private func tickNetwork() {
        let net = SystemProbe.networkRate()
        let upText = netText(net.up)
        let downText = netText(net.down)
        var changed = false
        if upText != netUpText { netUp = net.up; changed = true }
        if downText != netDownText { netDown = net.down; changed = true }
        if changed { onTick?(watts) }
    }

    private func tickStats() {
        refreshSystemStats()
        onTick?(watts)
    }

    private func tickDisks() {
        refreshDisks()
        onTick?(watts)
    }

    private func tickBattery() {
        refreshDevices()
    }

    /// 采集设备电量并与旧快照合并：Apple 设备/本机/键鼠触控板耳机本次未采到时，宽限期内保留上次电量，
    /// 超时才置离线（--）；条目保留图标，不再断开即移除。结果写入本地快照备份。
    /// - Parameter completion: 本轮采集（含合并、写盘、小组件刷新判定）完成后在主线程回调。
    ///   若采集正在进行，回调排队等当前这轮结束，不会被丢掉——「刷新小组件」据此避免刷到旧快照。
    func refreshDevices(completion: (() -> Void)? = nil) {
        if let completion { batteryPendingCompletions.append(completion) }
        // 上一轮采集超过 90 秒未返回（蓝牙/子进程瞬断卡死），强制解除占用，避免后续轮次一直被跳过
        if batteryCollecting,
           let since = batteryCollectingSince,
           Date().timeIntervalSince(since) > 90 {
            AppLogger.shared.warn("设备采集超过 90 秒未返回，强制解除占用（疑似蓝牙瞬断或子进程挂死）")
            batteryCollecting = false
            batteryCollectingSince = nil
        }
        guard !batteryCollecting else { return }
        batteryCollecting = true
        batteryCollectingSince = Date()
        let previous = devices
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let fresh = BatteryCollector.collect()
            let offlineGrace: TimeInterval = 1200
            let retainable: Set<BatteryDevice.Kind> = [.phone, .pad, .watch, .mac, .keyboard, .mouse, .trackpad, .headset]
            // 本轮条目在但电量为 nil（典型：手表经 iPhone 转发，该轮会话没返回电池字段），
            // 宽限期内沿用上次读到的电量与时间戳，避免一次瞬断就把环上电量刷成 --。
            // 用 uniquing 而不是 uniqueKeysWithValues：采集器兜底 id 撞车时后者会直接 trap 崩溃
            let previousByID = Dictionary(previous.map { ($0.id, $0) }, uniquingKeysWith: { _, last in last })
            let freshKept: [BatteryDevice] = fresh.map { entry in
                guard entry.level == nil,
                      let prev = previousByID[entry.id],
                      let prevLevel = prev.level,
                      Date().timeIntervalSince(prev.updatedAt) <= offlineGrace else { return entry }
                var kept = entry
                kept.level = prevLevel
                kept.updatedAt = prev.updatedAt
                kept.isCharging = prev.isCharging
                return kept
            }
            let byID = Dictionary(freshKept.map { ($0.id, $0) }, uniquingKeysWith: { _, last in last })
            var merged: [BatteryDevice] = freshKept
            for prev in previous {
                guard byID[prev.id] == nil else { continue }
                if retainable.contains(prev.kind) {
                    var offline = prev
                    offline.isCharging = false
                    let stale = Date().timeIntervalSince(prev.updatedAt)
                    if prev.level == nil || stale > offlineGrace {
                        offline.level = nil
                        offline.updatedAt = Date()
                    } else {
                        offline.updatedAt = prev.updatedAt
                    }
                    merged.append(offline)
                }
            }
            DispatchQueue.main.async {
                guard let self = self else { return }
                let signatureChanged = self.deviceSignature(merged) != self.deviceSignature(self.devices)
                self.devices = merged
                if merged.isEmpty && !previous.isEmpty {
                    AppLogger.shared.warn("本轮未采集到任何设备电量（上一轮 \(previous.count) 台）")
                }
                // 快照要写容器 + 本地备份共 3 份原子写，挪出主线程
                let snapshot = BatterySnapshot(devices: merged, updatedAt: Date())
                DispatchQueue.global(qos: .utility).async { SharedStore.save(snapshot) }
                if self.chargeNotifyEnabled {
                    self.evaluateChargeNotifications(merged)
                }
                if self.lowNotifyEnabled {
                    self.evaluateLowBatteryNotifications(merged)
                }
                if self.peripheralNotifyEnabled {
                    self.evaluatePeripheralLowNotifications(merged)
                }
                // 电量/充电态/设备列表无变化时不刷新小组件时间线，少唤醒一次 appex
                if signatureChanged {
                    WidgetCenter.shared.reloadTimelines(ofKind: "PowerBarBatteryWidget")
                }
                self.batteryCollecting = false
                self.batteryCollectingSince = nil
                let waiters = self.batteryPendingCompletions
                self.batteryPendingCompletions = []
                for waiter in waiters { waiter() }
            }
        }
    }

    /// 设备快照签名：仅纳入影响小组件展示的字段；updatedAt 每次宽限都会变，不参与比较
    private func deviceSignature(_ list: [BatteryDevice]) -> [String: String] {
        var dict: [String: String] = [:]
        for d in list {
            dict[d.id] = "\(d.level ?? -1)|\(d.isCharging)|\(d.kind.rawValue)"
        }
        return dict
    }

    /// 申请通知授权（仅在系统尚未决定时请求；已授权/已拒绝都不再打扰，避免每次升级重复弹窗）
    private func requestNotificationAuthorization() {
        let center = UNUserNotificationCenter.current()
        center.getNotificationSettings { settings in
            let status = settings.authorizationStatus
            AppLogger.shared.info("通知授权状态：\(status.rawValue)（0未决定 2允许 1拒绝）")
            guard status == .notDetermined else { return }
            center.requestAuthorization(options: [.alert, .sound]) { granted, error in
                AppLogger.shared.info("通知授权请求：granted=\(granted) error=\(error?.localizedDescription ?? "-")")
            }
        }
    }

    /// 充电到 90% 每台设备只提醒一次：达到 90% 且充电中时发一条；标记保留到电量回落至 80% 以下
    /// （进入新一轮充电）才解除，不因某一轮没读到充电态就清除，避免转发会话抖动导致重复推送。
    private func evaluateChargeNotifications(_ devices: [BatteryDevice]) {
        var notified = notifiedChargeIDs
        var changed = false
        for d in devices {
            // 电量已知且已回落到 80% 以下，视为新一轮充电，解除本次高电提醒标记
            if let level = d.level, level < 80 {
                if notified.remove(d.id) != nil { changed = true }
                continue
            }
            guard d.isCharging, let level = d.level, level >= 90 else { continue }
            if notified.contains(d.id) { continue }
            postChargeNotification(d, level: level)
            notified.insert(d.id)
            changed = true
        }
        if changed { notifiedChargeIDs = notified }
    }

    private func postChargeNotification(_ d: BatteryDevice, level: Int) {
        let content = UNMutableNotificationContent()
        content.title = "充电已到 90%"
        content.body = "「\(d.name)」电量 \(level)%，及时拔掉充电器"
        content.sound = .default
        AppLogger.shared.notify("充电已到 90%：「\(d.name)」\(level)%")
        let request = UNNotificationRequest(
            identifier: "charge90-\(d.id)-\(Int(Date().timeIntervalSince1970))",
            content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request) { error in
            if let error = error { AppLogger.shared.error("充电提醒推送失败：\(error)") }
        }
    }

    /// 电量低于 10% 每台设备只提醒一次：未充电且低于 10% 时发一条；标记保留到电量回升到 15% 以上
    /// （脱离低电）才解除，不因某一轮开始充电或没读到电量就清除，避免低电会话抖动导致重复推送。
    private func evaluateLowBatteryNotifications(_ devices: [BatteryDevice]) {
        var notified = notifiedLowIDs
        var changed = false
        for d in devices {
            // 电量已知且已回升到 15% 以上，脱离低电，解除本次低电提醒标记
            if let level = d.level, level >= 15 {
                if notified.remove(d.id) != nil { changed = true }
                continue
            }
            guard !d.isCharging, let level = d.level, level < 10 else { continue }
            if notified.contains(d.id) { continue }
            postLowBatteryNotification(d, level: level)
            notified.insert(d.id)
            changed = true
        }
        if changed { notifiedLowIDs = notified }
    }

    private func postLowBatteryNotification(_ d: BatteryDevice, level: Int) {
        let content = UNMutableNotificationContent()
        content.title = "电量不足 10%"
        content.body = "「\(d.name)」电量 \(level)%，及时充电"
        content.sound = .default
        AppLogger.shared.notify("电量不足 10%：「\(d.name)」\(level)%")
        let request = UNNotificationRequest(
            identifier: "low10-\(d.id)-\(Int(Date().timeIntervalSince1970))",
            content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request) { error in
            if let error = error { AppLogger.shared.error("低电提醒推送失败：\(error)") }
        }
    }

    /// 纳入外设低电提醒的类型：键盘 / 鼠标 / 触控板 / 耳机 / 手表
    private static let peripheralLowKind: Set<BatteryDevice.Kind> = [.keyboard, .mouse, .trackpad, .headset, .watch]

    /// 键鼠 / 耳机 / 手表低于 20% 每台只提醒一次：未充电且低于 20% 推一条；回升到 25% 以上解除标记
    private func evaluatePeripheralLowNotifications(_ devices: [BatteryDevice]) {
        var notified = notifiedPeripheralIDs
        var changed = false
        for d in devices {
            guard Self.peripheralLowKind.contains(d.kind) else { continue }
            if let level = d.level, level >= 25 {
                if notified.remove(d.id) != nil { changed = true }
                continue
            }
            guard !d.isCharging, let level = d.level, level < 20 else { continue }
            if notified.contains(d.id) { continue }
            postPeripheralLowNotification(d, level: level)
            notified.insert(d.id)
            changed = true
        }
        if changed { notifiedPeripheralIDs = notified }
    }

    private func postPeripheralLowNotification(_ d: BatteryDevice, level: Int) {
        let content = UNMutableNotificationContent()
        content.title = "外设电量不足 20%"
        content.body = "「\(d.name)」电量 \(level)%，及时充电"
        content.sound = .default
        AppLogger.shared.notify("外设电量不足 20%：「\(d.name)」\(level)%")
        let request = UNNotificationRequest(
            identifier: "periph20-\(d.id)-\(Int(Date().timeIntervalSince1970))",
            content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request) { error in
            if let error = error { AppLogger.shared.error("外设低电提醒推送失败：\(error)") }
        }
    }

    /// 系统阈值告警：磁盘剩余不足、内存压力过高、硬盘温度过高；各标识只提醒一次，回到安全区间解除
    private func evaluateSystemAlerts() {
        guard systemAlertEnabled else { return }
        var notified = notifiedSystemAlertIDs
        var changed = false
        let tenGB = Int64(10 * 1_073_741_824)

        // 磁盘：内置卷剩余 < 10% 且剩余 < 10 GB 视为不足；回升到 15% 以上解除
        for disk in disks where disk.isInternal {
            let alertID = "disk-\(disk.id)"
            if disk.freeRatio >= 0.15 {
                if notified.remove(alertID) != nil { changed = true }
                continue
            }
            let lowSpace = disk.freeRatio < 0.10 && disk.free < tenGB
            if lowSpace, !notified.contains(alertID) {
                postSystemAlert(title: "磁盘空间不足",
                                body: "「\(disk.name)」剩余 \(disk.freeText)，建议清理",
                                id: alertID)
                notified.insert(alertID)
                changed = true
            }
        }

        // 内存：占用 ≥ 90% 视为压力过高；回落到 85% 以下解除
        let memID = "memory-pressure"
        if memoryUsage < 0.85 {
            if notified.remove(memID) != nil { changed = true }
        } else if memoryUsage >= 0.90, !notified.contains(memID) {
            postSystemAlert(title: "内存压力过高",
                            body: "内存已用 \(String(format: "%.0f%%", memoryUsage * 100))，建议关闭部分应用",
                            id: memID)
            notified.insert(memID)
            changed = true
        }

        // 硬盘温度：SMART 温度 ≥ 70°C 视为过高；回落到 60°C 以下解除
        for disk in disks {
            guard let smart = disk.smart else { continue }
            let tempID = "temp-\(disk.id)"
            if smart.temperatureC < 60 {
                if notified.remove(tempID) != nil { changed = true }
                continue
            }
            if smart.temperatureC >= 70, !notified.contains(tempID) {
                postSystemAlert(title: "硬盘温度过高",
                                body: "「\(disk.name)」\(smart.temperatureC) °C，注意散热",
                                id: tempID)
                notified.insert(tempID)
                changed = true
            }
        }

        if changed { notifiedSystemAlertIDs = notified }
    }

    private func postSystemAlert(title: String, body: String, id: String) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        AppLogger.shared.notify("\(title)：\(body)")
        let request = UNNotificationRequest(
            identifier: "sys-\(id)-\(Int(Date().timeIntervalSince1970))",
            content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request) { error in
            if let error = error { AppLogger.shared.error("阈值告警推送失败：\(error)") }
        }
    }

    /// 持久化小组件显隐/排序偏好，并同步到共享容器供 appex 读取，随后刷新时间线
    private func persistWidgetPrefs() {
        UserDefaults.standard.set(Array(hiddenDeviceIDs), forKey: "widgetHiddenIDs")
        UserDefaults.standard.set(widgetOrderScheme, forKey: "widgetOrderScheme")
        SharedStore.savePrefs(WidgetPrefs(hiddenIDs: Array(hiddenDeviceIDs),
                                          orderScheme: widgetOrderScheme))
        WidgetCenter.shared.reloadTimelines(ofKind: "PowerBarBatteryWidget")
    }

    /// 切换某台设备在小组件中的显示/隐藏
    func toggleDeviceHidden(_ id: String) {
        if hiddenDeviceIDs.contains(id) {
            hiddenDeviceIDs.remove(id)
        } else {
            hiddenDeviceIDs.insert(id)
        }
        persistWidgetPrefs()
    }

    /// 切换小组件排序方案
    func setWidgetOrderScheme(_ raw: String) {
        guard WidgetOrderScheme(rawValue: raw) != nil else { return }
        widgetOrderScheme = raw
        persistWidgetPrefs()
    }

    /// 右键菜单「刷新小组件」：重采电量 → 等这一轮采集写盘完成 → 再刷新小组件时间线。
    /// 之前固定 +1 秒 reload，采集慢（有 iPhone 时一轮十几秒）或正在采集时会刷到旧快照。
    func refreshWidget() {
        refreshDevices { [weak self] in
            WidgetCenter.shared.reloadTimelines(ofKind: "PowerBarBatteryWidget")
            self?.objectWillChange.send()
        }
    }

    /// 息屏（显示器休眠）时停掉所有定时器，唤醒后再恢复，减少无谓唤醒
    func pauseTimers() {
        timer?.invalidate(); timer = nil
        schedulerTimer?.invalidate(); schedulerTimer = nil
    }

    func resumeTimers() {
        restart()
        startScheduler()
        let now = Date()
        // 距上次恢复过近（双唤醒通知重复回调）时跳过本轮采样，避免 todayWh 被重复积分
        if now.timeIntervalSince(lastResumeAt) >= 0.5 {
            lastResumeAt = now
            sample()
        }
    }

    private func refreshSource() {
        if smc.isOpen, smc.readFloat("PSTR") != nil {
            sourceLabel = "SMC 整机功耗传感器"
        } else if PowerProbe.batteryTelemetryWatts() != nil {
            sourceLabel = "电池电源遥测"
        } else if PowerProbe.batteryDischargeWatts() != nil {
            sourceLabel = "电池放电功率"
        } else {
            sourceLabel = "无法读取"
        }
    }

    func restart() {
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { [weak self] _ in
            self?.sample()
        }
        timer?.tolerance = min(1.0, interval * 0.1)
    }

    func sample() {
        guard let reading = readNow() else {
            sourceLabel = "无法读取功耗"
            return
        }

        watts = reading.value
        if !reading.source.isEmpty { sourceLabel = reading.source }

        // 电源状态跟随功耗采样刷新（默认 10 秒一次）
        let source = PowerSourceProbe.read()
        powerSourceText = source.text
        chargeWatts = source.chargingWatts

        samples.append(reading.value)
        if samples.count > maxSamples { samples.removeFirst(samples.count - maxSamples) }
        recomputeSampleStats()

        // 累计电量（按两次采样间隔积分）
        let now = Date()
        let todayKey = Self.dayFormatter.string(from: now)
        if let storedDay = energyDayStamp, storedDay != todayKey {
            // 跨天：昨日余额已随昨日键落盘，新一天从 0 起算，避免把昨日累计带入
            todayWh = 0
            invalidateEnergyCache()
        }
        energyDayStamp = todayKey
        if let last = lastSample {
            let dt = now.timeIntervalSince(last)
            // 上限按采样间隔自适应：间隔被设成 30/60 秒时，旧写死的 dt < 30 会把整段丢掉，
            // 导致今日/本月用电永远不累计（refreshInterval 仍可从 defaults 读到旧值）
            let maxGap = Swift.max(interval * 2.5, 30)
            if dt > 0, dt <= maxGap { todayWh += reading.value * dt / 3600.0 }
        }
        lastSample = now
        // 写盘节流：攒够 6 次采样（约 1 分钟）落盘一次；退出/休眠由 flushEnergyNow 兜底
        energySaveTick += 1
        if energySaveTick >= 6 {
            energySaveTick = 0
            saveTodayEnergy()
        }

        updatedAt = now
        onTick?(reading.value)
    }

    private func readNow() -> (value: Double, source: String)? {
        if let p = smc.readFloat("PSTR"), p > 0.05, p < 3000 {
            return (Double(p), "SMC 整机功耗传感器")
        }
        if let p = PowerProbe.batteryTelemetryWatts(), p > 0.05, p < 3000 {
            return (p, "电池电源遥测")
        }
        if let p = PowerProbe.batteryDischargeWatts(), p > 0.05, p < 3000 {
            return (p, "电池放电功率")
        }
        return nil
    }

    /// 最近一分钟窗口（按采样间隔换算条数）
    var averageWatts: Double { cachedAvg }
    var peakWatts: Double { cachedPeak }
    var minWatts: Double { cachedMin }

    /// 采样追加 / 滑窗后重算一次平均、高峰、最低，结果存缓存供视图读取
    private func recomputeSampleStats() {
        guard !samples.isEmpty else {
            cachedAvg = 0; cachedPeak = 0; cachedMin = 0
            return
        }
        let count = max(1, Int((60.0 / interval).rounded()))
        let tail = samples.suffix(count)
        // 一次遍历同时求总和、高峰、最低，避免 reduce / max / min 扫三遍
        var sum = 0.0
        var peak = -Double.infinity
        var min = Double.infinity
        for v in tail {
            sum += v
            peak = Swift.max(peak, v)
            min = Swift.min(min, v)
        }
        cachedAvg = sum / Double(tail.count)
        cachedPeak = peak.isFinite ? peak : 0
        cachedMin = min.isFinite ? min : 0
    }

    // MARK: 今日电量持久化

    /// 历史用电统计起始月份（yyyy-MM），早于该月的记录不参与本月累计与历史汇总
    private static let energyStartMonth = "2026-12"

    private var energyKey: String {
        "energy." + Self.dayFormatter.string(from: Date())
    }

    private static func energyMonth(of key: String) -> String {
        String(key.replacingOccurrences(of: "energy.", with: "").prefix(7))
    }

    private static func isWithinEnergyRange(_ key: String) -> Bool {
        energyMonth(of: key) >= energyStartMonth
    }

    private func loadTodayEnergy() {
        todayWh = defaults.double(forKey: energyKey)
        energyDayStamp = Self.dayFormatter.string(from: Date())
    }

    /// 清除早于统计起始月份的历史电量记录，避免旧月份进入历史用电汇总
    private func purgePreCutoffEnergy() {
        for (key, _) in defaults.dictionaryRepresentation() where key.hasPrefix("energy.") {
            if !Self.isWithinEnergyRange(key) {
                defaults.removeObject(forKey: key)
            }
        }
        invalidateEnergyCache()
    }

    /// 回收超过保留窗口（最近 keepMonths 个月）的历史电量键，避免 UserDefaults 只增不减
    private func purgeOldEnergy(keepMonths: Int = 6) {
        let cal = Calendar.current
        let cutoffDate = cal.date(byAdding: DateComponents(month: -keepMonths), to: Date()) ?? Date()
        let cutoffMonth = Self.monthFormatter.string(from: cal.dateInterval(of: .month, for: cutoffDate)?.start ?? cutoffDate)
        for (key, _) in defaults.dictionaryRepresentation() where key.hasPrefix("energy.") {
            let date = key.replacingOccurrences(of: "energy.", with: "")
            guard date.count == 10, Self.isWithinEnergyRange(key) else { continue }
            if String(date.prefix(7)) < cutoffMonth {
                defaults.removeObject(forKey: key)
            }
        }
        invalidateEnergyCache()
    }

    private func saveTodayEnergy() {
        defaults.set(todayWh, forKey: energyKey)
        // 今日电量已由 monthWh 实时叠加 todayWh，落盘节流不清月度/历史缓存，避免反复全量遍历
    }

    /// 强制把今日电量落盘（退出 / 休眠前调用，避免节流窗口内累计值丢失）
    func flushEnergyNow() {
        saveTodayEnergy()
        energySaveTick = 0
    }

    static func whText(_ wh: Double) -> String {
        if wh >= 1000 {
            return String(format: "%.2f kWh", wh / 1000)
        }
        return String(format: "%.0f Wh", wh)
    }

    var todayWhText: String { Self.whText(todayWh) }

    /// 本月累计：本月各天已落盘电量（不含今日键，今日用 todayWh 实时叠加）+ 今日累计（带缓存）
    var monthWh: Double {
        if let cached = cachedMonthBeforeToday { return cached + todayWh }
        let prefix = "energy." + Self.monthFormatter.string(from: Date())
        let todayKey = energyKey
        var sum = 0.0
        for (key, _) in defaults.dictionaryRepresentation() where key.hasPrefix(prefix) && Self.isWithinEnergyRange(key) {
            if key == todayKey { continue }   // 今日未满月，统一由 todayWh 叠加，避免与持久化今日键重复
            sum += defaults.double(forKey: key)
        }
        cachedMonthBeforeToday = sum
        return sum + todayWh
    }

    var monthWhText: String { Self.whText(monthWh) }

    /// 历史用电：按月份汇总（仅统计起始月份及以后），最近的在前（带缓存）
    func energyHistory(limit: Int = 6) -> [(month: String, wh: Double)] {
        if let cached = cachedHistory { return Array(cached.prefix(limit)) }
        var byMonth: [String: Double] = [:]
        for (key, _) in defaults.dictionaryRepresentation() where key.hasPrefix("energy.") {
            let date = key.replacingOccurrences(of: "energy.", with: "")
            guard date.count == 10, Self.isWithinEnergyRange(key) else { continue }
            let month = String(date.prefix(7))
            byMonth[month, default: 0] += defaults.double(forKey: key)
        }
        let result = byMonth.sorted { $0.key > $1.key }.map { (month: $0.key, wh: $0.value) }
        cachedHistory = result
        return Array(result.prefix(limit))
    }

    /// 电量汇总缓存失效：跨天重置、历史键回收、起始月份剔除后调用
    private func invalidateEnergyCache() {
        cachedMonthBeforeToday = nil
        cachedHistory = nil
    }
}

// MARK: - 电源（充电功率 / 市电）


// MARK: - 设备电量展示辅助

extension BatteryDevice {
    var levelText: String {
        level.map { "\($0)%" } ?? "--"
    }
}
