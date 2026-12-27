import Cocoa
import SwiftUI
import Combine
import ServiceManagement
import IOKit
import WidgetKit
import UserNotifications

// MARK: - SMC 读取（整机功耗，无需管理员权限）

final class SMCReader {
    private var conn: io_connect_t = 0
    private var service: io_service_t = 0
    private(set) var isOpen = false

    init() {
        service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSMC"))
        guard service != 0 else { return }
        let kr = IOServiceOpen(service, mach_task_self_, 0, &conn)
        isOpen = (kr == kIOReturnSuccess)
    }

    deinit {
        if isOpen { IOServiceClose(conn) }
        if service != 0 { IOObjectRelease(service) }
    }

    private func keyCode(_ key: String) -> UInt32 {
        var value: UInt32 = 0
        for byte in Array(key.utf8).prefix(4) {
            value = (value << 8) | UInt32(byte)
        }
        return value
    }

    func read(_ key: String) -> (size: UInt32, type: UInt32, bytes: [UInt8])? {
        guard isOpen else { return nil }

        var input = [UInt8](repeating: 0, count: 80)
        var output = [UInt8](repeating: 0, count: 80)
        let code = keyCode(key)

        // key @0
        input.replaceSubrange(0..<4, with: withUnsafeBytes(of: code) { Array($0) })
        // data8 @42 = kSMCGetKeyInfo (9)
        input[42] = 9

        var outSize = 80
        let kr1: kern_return_t = input.withUnsafeBytes { inPtr in
            output.withUnsafeMutableBytes { outPtr -> kern_return_t in
                IOConnectCallStructMethod(conn, 2, inPtr.baseAddress, 80, outPtr.baseAddress, &outSize)
            }
        }
        guard kr1 == kIOReturnSuccess else { return nil }

        let dataSize = UInt32(output[28]) | (UInt32(output[29]) << 8) | (UInt32(output[30]) << 16) | (UInt32(output[31]) << 24)
        let dataType = UInt32(output[32]) | (UInt32(output[33]) << 8) | (UInt32(output[34]) << 16) | (UInt32(output[35]) << 24)
        guard dataSize > 0, dataSize <= 32 else { return nil }

        // 第二次调用读取字节
        var in2 = [UInt8](repeating: 0, count: 80)
        var out2 = [UInt8](repeating: 0, count: 80)
        in2.replaceSubrange(0..<4, with: withUnsafeBytes(of: code) { Array($0) })
        in2[42] = 5 // kSMCReadBytes
        in2.replaceSubrange(28..<32, with: withUnsafeBytes(of: dataSize) { Array($0) })
        out2.replaceSubrange(28..<32, with: withUnsafeBytes(of: dataSize) { Array($0) })

        var outSize2 = 80
        let kr2: kern_return_t = in2.withUnsafeBytes { inPtr in
            out2.withUnsafeMutableBytes { outPtr -> kern_return_t in
                IOConnectCallStructMethod(conn, 2, inPtr.baseAddress, 80, outPtr.baseAddress, &outSize2)
            }
        }
        guard kr2 == kIOReturnSuccess else { return nil }

        let bytes = Array(out2[48..<(48 + Int(dataSize))])
        return (dataSize, dataType, bytes)
    }

    /// 'flt ' 类型：小端 IEEE754 单精度
    func readFloat(_ key: String) -> Float? {
        guard let r = read(key), r.size == 4 else { return nil }
        let bits = UInt32(r.bytes[0]) | (UInt32(r.bytes[1]) << 8) | (UInt32(r.bytes[2]) << 16) | (UInt32(r.bytes[3]) << 24)
        let value = Float(bitPattern: bits)
        guard value.isFinite else { return nil }
        return value
    }
}

// MARK: - 备用数据源（电池遥测 / 电池放电）

enum PowerProbe {

    /// AppleSmartBattery 的 PowerTelemetryData，SystemPowerIn 单位为毫瓦
    static func batteryTelemetryWatts() -> Double? {
        let svc = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSmartBattery"))
        guard svc != 0 else { return nil }
        defer { IOObjectRelease(svc) }

        guard let prop = IORegistryEntryCreateCFProperty(svc, "PowerTelemetryData" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? [String: Any] else { return nil }

        if let num = prop["SystemPowerIn"] as? NSNumber, num.doubleValue > 0 {
            return num.doubleValue / 1000.0
        }
        if let num = prop["BatteryPower"] as? NSNumber, num.doubleValue > 0 {
            return num.doubleValue / 1000.0
        }
        return nil
    }

    /// 笔记本电池放电功率（mV × mA）
    static func batteryDischargeWatts() -> Double? {
        let svc = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSmartBattery"))
        guard svc != 0 else { return nil }
        defer { IOObjectRelease(svc) }

        func intProp(_ key: String) -> Double? {
            guard let num = IORegistryEntryCreateCFProperty(svc, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? NSNumber else { return nil }
            return num.doubleValue
        }

        guard let volt = intProp("Voltage"), let amp = intProp("Amperage"), volt > 0, amp != 0 else { return nil }
        let watts = abs(volt * amp) / 1_000_000.0
        return watts > 0.1 ? watts : nil
    }
}

// MARK: - CPU / 内存

enum SystemProbe {
    private static var lastTicks: [UInt64] = []

    /// 与上次采样对比得到的 CPU 占用（0~1）；首次调用没有基线时返回 fallback
    static func cpuLoad(fallback: Double) -> Double {
        var info = host_cpu_load_info()
        // HOST_CPU_LOAD_INFO = 3（mach/host_info.h），计数为结构体整数个数
        var count = host_flavor_t(MemoryLayout<host_cpu_load_info_data_t>.size / MemoryLayout<integer_t>.size)
        let kr = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { raw in
                host_statistics(mach_host_self(), 3, raw, &count)
            }
        }
        guard kr == KERN_SUCCESS else { return fallback }

        let ticks = [UInt64(info.cpu_ticks.0), UInt64(info.cpu_ticks.1),
                     UInt64(info.cpu_ticks.2), UInt64(info.cpu_ticks.3)]
        let previous = lastTicks
        lastTicks = ticks
        guard previous.count == 4 else { return fallback }

        // tick 计数器是 32 位，按 32 位取差避免回绕
        let deltas = zip(ticks, previous).map { Int64(($0 - $1) & 0xFFFF_FFFF) }
        let total = deltas.reduce(0, +)
        guard total > 0 else { return fallback }
        let idle = deltas[2]
        return min(1, max(0, 1 - Double(idle) / Double(total)))
    }

    /// 内存占用：应用内存（internal）+ 有线内存 + 压缩内存，口径接近活动监视器的“已使用内存”
    static func memory() -> (used: UInt64, total: UInt64) {
        let total = ProcessInfo.processInfo.physicalMemory
        var stats = vm_statistics64()
        // HOST_VM_INFO64 = 4（mach/host_info.h）
        var count = host_flavor_t(MemoryLayout<vm_statistics64_data_t>.size / MemoryLayout<integer_t>.size)
        let kr = withUnsafeMutablePointer(to: &stats) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { raw in
                host_statistics64(mach_host_self(), 4, raw, &count)
            }
        }
        guard kr == KERN_SUCCESS else { return (0, total) }
        let page = UInt64(getpagesize())
        let used = (UInt64(stats.internal_page_count)
                    + UInt64(stats.wire_count)
                    + UInt64(stats.compressor_page_count)) * page
        return (min(used, total), total)
    }

    /// 网络速率（字节/秒）：C 侧记录每块 en* 网卡的 32 位计数器，按位取差后除以真实间隔
    static func networkRate() -> (up: Double, down: Double) {
        var up = 0.0
        var down = 0.0
        pb_net_rate(&up, &down)
        return (max(0, up), max(0, down))
    }
}

// MARK: - 显示精度

enum DisplayPrecision: String {
    case oneDecimal
    case integer

    var numberFormat: String { self == .integer ? "%.0f" : "%.1f" }
    var title: String { self == .integer ? "个位数" : "一位小数" }
}

// MARK: - 硬盘

struct DiskSMART: Equatable {
    let criticalWarning: UInt8
    let temperatureC: Int
    let healthPercent: Int
    let availableSpare: Int
    let powerCycles: UInt64
    let powerOnHours: UInt64
    let unsafeShutdowns: UInt64
    let lifetimeRead: UInt64        // 出厂至今累计读取
    let lifetimeWritten: UInt64     // 出厂至今累计写入

    /// NVMe 关键警告位，0 表示无
    var warningText: String {
        guard criticalWarning != 0 else { return "无" }
        var parts: [String] = []
        if criticalWarning & 0x01 != 0 { parts.append("备用空间低") }
        if criticalWarning & 0x02 != 0 { parts.append("温度超限") }
        if criticalWarning & 0x04 != 0 { parts.append("可靠性下降") }
        if criticalWarning & 0x08 != 0 { parts.append("已转只读") }
        if criticalWarning & 0x10 != 0 { parts.append("备份设备异常") }
        if parts.isEmpty { parts.append(String(format: "0x%02X", criticalWarning)) }
        return parts.joined(separator: "、")
    }
}

struct DiskInfo: Identifiable, Equatable {
    let id: String          // 卷路径，天然唯一
    let name: String        // 卷名
    let total: Int64
    let free: Int64
    let isInternal: Bool
    let bsdName: String     // 例如 disk3s1s1

    var readTotal: UInt64 = 0        // 本次开机累计
    var writeTotal: UInt64 = 0
    var readSpeed: Double = -1       // 字节/秒，-1 表示尚无基线
    var writeSpeed: Double = -1
    var smart: DiskSMART?

    var freeRatio: Double {
        total > 0 ? min(max(Double(free) / Double(total), 0), 1) : 0
    }
    var usedRatio: Double { 1 - freeRatio }
    var freeText: String { DiskProbe.format(free) }
    var totalText: String { DiskProbe.format(total) }
}

// MARK: - 主题配色
struct Theme: Equatable {
    let id: String
    let name: String
    let lightAccent: NSColor
    let darkAccent: NSColor
    let low: NSColor
    let mid: NSColor
    let high: NSColor

    func accent(forDark dark: Bool) -> NSColor { dark ? darkAccent : lightAccent }
}

enum ThemeManager {
    static let presets: [Theme] = [
        Theme(id: "mint", name: "薄荷绿",
              lightAccent: NSColor(red: 0.22, green: 0.55, blue: 0.51, alpha: 1),
              darkAccent: NSColor(red: 0.45, green: 0.78, blue: 0.72, alpha: 1),
              low: NSColor(red: 0.30, green: 0.62, blue: 0.56, alpha: 1),
              mid: NSColor(red: 0.85, green: 0.63, blue: 0.36, alpha: 1),
              high: NSColor(red: 0.86, green: 0.40, blue: 0.36, alpha: 1)),
        Theme(id: "lavender", name: "薰衣草紫",
              lightAccent: NSColor(red: 0.50, green: 0.40, blue: 0.74, alpha: 1),
              darkAccent: NSColor(red: 0.74, green: 0.66, blue: 0.90, alpha: 1),
              low: NSColor(red: 0.62, green: 0.56, blue: 0.84, alpha: 1),
              mid: NSColor(red: 0.78, green: 0.56, blue: 0.74, alpha: 1),
              high: NSColor(red: 0.88, green: 0.44, blue: 0.54, alpha: 1)),
        Theme(id: "peach", name: "蜜桃粉",
              lightAccent: NSColor(red: 0.80, green: 0.38, blue: 0.45, alpha: 1),
              darkAccent: NSColor(red: 0.96, green: 0.66, blue: 0.70, alpha: 1),
              low: NSColor(red: 0.93, green: 0.78, blue: 0.45, alpha: 1),
              mid: NSColor(red: 0.90, green: 0.55, blue: 0.55, alpha: 1),
              high: NSColor(red: 0.88, green: 0.36, blue: 0.44, alpha: 1)),
        Theme(id: "babyblue", name: "婴儿蓝",
              lightAccent: NSColor(red: 0.24, green: 0.50, blue: 0.76, alpha: 1),
              darkAccent: NSColor(red: 0.62, green: 0.80, blue: 0.96, alpha: 1),
              low: NSColor(red: 0.35, green: 0.70, blue: 0.60, alpha: 1),
              mid: NSColor(red: 0.35, green: 0.62, blue: 0.88, alpha: 1),
              high: NSColor(red: 0.88, green: 0.46, blue: 0.48, alpha: 1)),
        Theme(id: "sun", name: "暖阳黄",
              lightAccent: NSColor(red: 0.76, green: 0.52, blue: 0.20, alpha: 1),
              darkAccent: NSColor(red: 0.95, green: 0.74, blue: 0.42, alpha: 1),
              low: NSColor(red: 0.85, green: 0.68, blue: 0.32, alpha: 1),
              mid: NSColor(red: 0.80, green: 0.55, blue: 0.30, alpha: 1),
              high: NSColor(red: 0.84, green: 0.38, blue: 0.34, alpha: 1)),
    ]

    static var currentID: String {
        "babyblue"
    }

    static var current: Theme {
        let id = currentID
        if id == "custom", let c = customColor() { return customTheme(c) }
        return presets.first { $0.id == id } ?? presets[3]
    }

    static func applyPreset(_ id: String) {
        UserDefaults.standard.set(id, forKey: "themeId")
    }

    static func customColor() -> NSColor? {
        guard let arr = UserDefaults.standard.array(forKey: "customAccent") as? [Double],
              arr.count == 3 else { return nil }
        return NSColor(red: CGFloat(arr[0]), green: CGFloat(arr[1]), blue: CGFloat(arr[2]), alpha: 1)
    }

    static func applyCustom(_ color: NSColor) {
        let rgb = color.usingColorSpace(.sRGB) ?? color
        UserDefaults.standard.set([Double(rgb.redComponent), Double(rgb.greenComponent), Double(rgb.blueComponent)],
                                 forKey: "customAccent")
        UserDefaults.standard.set("custom", forKey: "themeId")
    }

    private static func customTheme(_ color: NSColor) -> Theme {
        let mid = blend(color, NSColor(red: 1, green: 0.85, blue: 0.55, alpha: 1), 0.35)
        return Theme(id: "custom", name: "自定义",
                     lightAccent: color, darkAccent: color,
                     low: color, mid: mid,
                     high: NSColor(red: 0.88, green: 0.36, blue: 0.44, alpha: 1))
    }

    private static func blend(_ a: NSColor, _ b: NSColor, _ f: CGFloat) -> NSColor {
        let ar = a.redComponent, ag = a.greenComponent, ab = a.blueComponent
        let br = b.redComponent, bg = b.greenComponent, bb = b.blueComponent
        return NSColor(red: ar + (br - ar) * f, green: ag + (bg - ag) * f, blue: ab + (bb - ab) * f, alpha: 1)
    }

    /// 按“已占用比例”分级配色，颜色随当前主题
    static func levelColor(usedRatio: Double) -> NSColor {
        let t = current
        if usedRatio >= 0.90 { return t.high }
        if usedRatio >= 0.75 { return t.mid }
        return t.low
    }
}

enum DiskProbe {

    static func levelColor(usedRatio: Double) -> NSColor {
        ThemeManager.levelColor(usedRatio: usedRatio)
    }
    private static let keys: Set<URLResourceKey> = [
        .volumeNameKey,
        .volumeTotalCapacityKey,
        .volumeAvailableCapacityForImportantUsageKey,
        .volumeAvailableCapacityKey,
        .volumeIsInternalKey,
        .volumeIsLocalKey,
        .volumeIsBrowsableKey,
        .volumeIsReadOnlyKey
    ]

    /// 枚举本机所有“用户可见”的磁盘：内置盘 + 已挂载的外置盘。
    /// 会自然排除磁盘映像（DMG）、Recovery 分区、隐藏的系统卷和网络卷。
    static func disks() -> [DiskInfo] {
        guard let urls = FileManager.default.mountedVolumeURLs(
            includingResourceValuesForKeys: Array(keys),
            options: [.skipHiddenVolumes]) else { return [] }

        var result: [DiskInfo] = []
        for url in urls {
            guard let values = try? url.resourceValues(forKeys: keys) else { continue }
            guard values.volumeIsLocal == true, values.volumeIsBrowsable == true else { continue }
            guard let total = values.volumeTotalCapacity, total > 0 else { continue }
            // 只读的挂载卷基本是 DMG / 安装镜像，不计入
            if values.volumeIsReadOnly == true, url.path != "/" { continue }

            let free64 = values.volumeAvailableCapacityForImportantUsage
                ?? Int64(values.volumeAvailableCapacity ?? 0)
            let name = values.volumeName ?? url.lastPathComponent
            let internalDisk = values.volumeIsInternal == true || url.path == "/"

            result.append(DiskInfo(id: url.path,
                                   name: name,
                                   total: Int64(total),
                                   free: max(0, free64),
                                   isInternal: internalDisk,
                                   bsdName: bsdName(path: url.path)))
        }

        result.sort { lhs, rhs in
            if lhs.isInternal != rhs.isInternal { return lhs.isInternal }
            return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
        }
        return result
    }

    /// 挂载路径 → BSD 设备名（realpath 之后取 mount-from）
    static func bsdName(path: String) -> String {
        var info = statfs()
        let real = path.isEmpty ? "/" : path
        guard statfs(real, &info) == 0 else { return "" }
        let device = withUnsafePointer(to: &info.f_mntfromname) { ptr in
            ptr.withMemoryRebound(to: CChar.self, capacity: 1024) { String(cString: $0) }
        }
        return device.hasPrefix("/dev/") ? String(device.dropFirst(5)) : ""
    }

    /// 一块物理盘的读写计数与 SMART 详情
    static func snapshot(bsd: String) -> (read: UInt64, write: UInt64, smart: DiskSMART?) {
        guard !bsd.isEmpty else { return (0, 0, nil) }
        var raw = PBDiskInfo()
        guard pb_disk_info(bsd, &raw) == 0 else { return (0, 0, nil) }
        let smart: DiskSMART? = raw.hasSMART != 0 ? DiskSMART(
            criticalWarning: raw.criticalWarning,
            temperatureC: Int(raw.temperatureKelvin) - 273,
            healthPercent: max(0, min(100, 100 - Int(raw.percentageUsed))),
            availableSpare: Int(raw.availableSpare),
            powerCycles: raw.powerCycles,
            powerOnHours: raw.powerOnHours,
            unsafeShutdowns: raw.unsafeShutdowns,
            lifetimeRead: raw.dataReadBytes,
            lifetimeWritten: raw.dataWrittenBytes
        ) : nil
        return (raw.bytesRead, raw.bytesWritten, smart)
    }



    static func format(_ bytes: Int64) -> String {
        let formatter = ByteCountFormatter()
        formatter.allowedUnits = bytes >= 1_000_000_000 ? .useGB : .useMB
        formatter.countStyle = .decimal
        formatter.includesUnit = true
        formatter.isAdaptive = false
        return formatter.string(fromByteCount: bytes)
    }

    /// 大容量（TB / GB / MB 自适应）
    static func memoryString(_ bytes: UInt64) -> String {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .binary
        formatter.isAdaptive = false
        formatter.allowedUnits = bytes >= 1_099_511_627_776 ? .useTB : .useGB
        return formatter.string(fromByteCount: Int64(min(bytes, UInt64(Int64.max))))
    }

    static func size(_ bytes: UInt64) -> String {
        let value = Int64(min(bytes, UInt64(Int64.max)))
        let formatter = ByteCountFormatter()
        formatter.countStyle = .decimal
        formatter.includesUnit = true
        formatter.isAdaptive = false
        if value >= 1_000_000_000_000 {
            formatter.allowedUnits = .useTB
        } else if value >= 1_000_000_000 {
            formatter.allowedUnits = .useGB
        } else {
            formatter.allowedUnits = .useMB
        }
        return formatter.string(fromByteCount: value)
    }

    /// 读写速度
    static func speed(_ bytesPerSecond: Double) -> String {
        if bytesPerSecond < 0 { return "—" }
        if bytesPerSecond < 1024 { return String(format: "%.0f B/s", bytesPerSecond) }
        if bytesPerSecond < 1_048_576 { return String(format: "%.0f KB/s", bytesPerSecond / 1024) }
        if bytesPerSecond < 1_073_741_824 { return String(format: "%.1f MB/s", bytesPerSecond / 1_048_576) }
        return String(format: "%.2f GB/s", bytesPerSecond / 1_073_741_824)
    }

    static func number(_ value: UInt64) -> String {
        let formatter = NumberFormatter()
        formatter.numberStyle = .decimal
        return formatter.string(from: NSNumber(value: value)) ?? "\(value)"
    }

}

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

    func refreshNetPortsIfNeeded(force: Bool = false) {
        if !force, let t = netPortScanAt, Date().timeIntervalSince(t) < 300 { return }
        // 普通调用若正在采集中则跳过；force 可打断上一次未完成的扫描，避免首次扫描卡死导致后续永远不刷新
        if !force, netPortCollecting { return }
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
            }
        }
    }

    /// 能耗/磁盘/网络活动 Top10 榜单；5 分钟内不重复采集，打开面板时顺带刷新
    @Published var topApps: [TopAppRow] = []
    @Published var diskApps: [ActivityRow] = []
    @Published var netApps: [ActivityRow] = []
    private var activityScanAt: Date?
    private var activityCollecting = false

    func refreshTopAppsIfNeeded(force: Bool = false) {
        refreshActivityIfNeeded(force: force)
    }

    func refreshActivityIfNeeded(force: Bool = false) {
        if !force, let t = activityScanAt, Date().timeIntervalSince(t) < 300 { return }
        if !force, activityCollecting { return }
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

    /// 本次充电会话已提醒过的设备 id（拔充/离线后清除，下次充电可再次提醒）
    private var notifiedChargeIDs: Set<String> {
        get { Set(UserDefaults.standard.stringArray(forKey: "chargeNotifiedIDs") ?? []) }
        set { UserDefaults.standard.set(Array(newValue), forKey: "chargeNotifiedIDs") }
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

    /// 本次低电会话已提醒过的设备 id（电量回升/开始充电后清除，下次低电可再次提醒）
    private var notifiedLowIDs: Set<String> {
        get { Set(UserDefaults.standard.stringArray(forKey: "lowNotifiedIDs") ?? []) }
        set { UserDefaults.standard.set(Array(newValue), forKey: "lowNotifiedIDs") }
    }

    /// 键鼠 / 耳机 / 手表低电（低于 20%）提醒开关，持久化到本机，默认开启
    @Published var peripheralNotifyEnabled: Bool = true {
        didSet {
            UserDefaults.standard.set(peripheralNotifyEnabled, forKey: "peripheralNotifyEnabled")
        }
    }

    /// 本轮外设低电已提醒过的设备 id（回升到 25% 以上解除，下次低电可再次提醒）
    private var notifiedPeripheralIDs: Set<String> {
        get { Set(UserDefaults.standard.stringArray(forKey: "peripheralNotifiedIDs") ?? []) }
        set { UserDefaults.standard.set(Array(newValue), forKey: "peripheralNotifiedIDs") }
    }

    /// 磁盘剩余 / 内存压力 / 温度阈值告警开关，持久化到本机，默认开启
    @Published var systemAlertEnabled: Bool = true {
        didSet {
            UserDefaults.standard.set(systemAlertEnabled, forKey: "systemAlertEnabled")
        }
    }

    /// 本轮系统阈值告警已提醒过的标识（回到安全区间后解除，下次越界可再次提醒）
    private var notifiedSystemAlertIDs: Set<String> {
        get { Set(UserDefaults.standard.stringArray(forKey: "systemAlertedIDs") ?? []) }
        set { UserDefaults.standard.set(Array(newValue), forKey: "systemAlertedIDs") }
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
    private var batteryCollecting = false
    /// 本轮采集开始时间，用于上一轮疑似卡死时强制解除占用，避免永久阻塞后续刷新
    private var batteryCollectingSince: Date?
    private var lastSample: Date?
    private let maxSamples = 180
    private let defaults = UserDefaults.standard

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
        refreshNetPortsIfNeeded()
        refreshTopAppsIfNeeded()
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
        let now = Date()
        var current = DiskProbe.disks()
        for index in current.indices {
            let snapshot = DiskProbe.snapshot(bsd: current[index].bsdName)
            current[index].readTotal = snapshot.read
            current[index].writeTotal = snapshot.write
            current[index].smart = snapshot.smart
            if let base = diskBaseline[current[index].id] {
                let elapsed = now.timeIntervalSince(base.at)
                if elapsed >= 1 {
                    current[index].readSpeed = Double(snapshot.read &- base.read) / elapsed
                    current[index].writeSpeed = Double(snapshot.write &- base.write) / elapsed
                }
            }
            diskBaseline[current[index].id] = (snapshot.read, snapshot.write, now)
        }
        disks = current
        evaluateSystemAlerts()
    }

    /// CPU / 内存占用，与硬盘同为每 1 分钟刷新
    func refreshSystemStats() {
        cpuUsage = SystemProbe.cpuLoad(fallback: cpuUsage)
        let memory = SystemProbe.memory()
        memoryUsed = memory.used
        memoryTotal = memory.total
        evaluateSystemAlerts()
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
    func refreshDevices() {
        // 上一轮采集超过 90 秒未返回（蓝牙/子进程瞬断卡死），强制解除占用，避免后续轮次一直被跳过
        if batteryCollecting,
           let since = batteryCollectingSince,
           Date().timeIntervalSince(since) > 90 {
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
            let previousByID = Dictionary(uniqueKeysWithValues: previous.map { ($0.id, $0) })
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
            var byID = Dictionary(uniqueKeysWithValues: freshKept.map { ($0.id, $0) })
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
                self.devices = merged
                SharedStore.save(BatterySnapshot(devices: merged, updatedAt: Date()))
                if self.chargeNotifyEnabled {
                    self.evaluateChargeNotifications(merged)
                }
                if self.lowNotifyEnabled {
                    self.evaluateLowBatteryNotifications(merged)
                }
                if self.peripheralNotifyEnabled {
                    self.evaluatePeripheralLowNotifications(merged)
                }
                // 快照更新后立即刷新桌面小组件时间线，避免等下一个 900 秒轮询周期
                WidgetCenter.shared.reloadTimelines(ofKind: "PowerBarBatteryWidget")
                self.batteryCollecting = false
                self.batteryCollectingSince = nil
            }
        }
    }

    /// 申请通知授权（首次进入或被系统重置后触发；拒绝则静默跳过）
    private func requestNotificationAuthorization() {
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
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
        let request = UNNotificationRequest(
            identifier: "charge90-\(d.id)-\(Int(Date().timeIntervalSince1970))",
            content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request) { error in
            if let error = error { print("充电提醒推送失败：\(error)") }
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
        let request = UNNotificationRequest(
            identifier: "low10-\(d.id)-\(Int(Date().timeIntervalSince1970))",
            content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request) { error in
            if let error = error { print("低电提醒推送失败：\(error)") }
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
        let request = UNNotificationRequest(
            identifier: "periph20-\(d.id)-\(Int(Date().timeIntervalSince1970))",
            content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request) { error in
            if let error = error { print("外设低电提醒推送失败：\(error)") }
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
        let request = UNNotificationRequest(
            identifier: "sys-\(id)-\(Int(Date().timeIntervalSince1970))",
            content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request) { error in
            if let error = error { print("阈值告警推送失败：\(error)") }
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

    /// 右键菜单「刷新小组件」：立即重采电量，再刷新小组件时间线
    func refreshWidget() {
        refreshDevices()
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
            WidgetCenter.shared.reloadTimelines(ofKind: "PowerBarBatteryWidget")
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
        sample()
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

        // 累计电量（按两次采样间隔积分）
        let now = Date()
        if let last = lastSample {
            let dt = now.timeIntervalSince(last)
            if dt > 0, dt < 30 { todayWh += reading.value * dt / 3600.0 }
        }
        lastSample = now
        saveTodayEnergy()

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
    var averageWatts: Double {
        guard !samples.isEmpty else { return 0 }
        let count = max(1, Int((60.0 / interval).rounded()))
        let tail = samples.suffix(count)
        return tail.reduce(0, +) / Double(tail.count)
    }

    var peakWatts: Double { samples.max() ?? 0 }
    var minWatts: Double { samples.min() ?? 0 }

    // MARK: 今日电量持久化

    /// 历史用电统计起始月份（yyyy-MM），早于该月的记录不参与本月累计与历史汇总
    private static let energyStartMonth = "2026-12"

    private var energyKey: String {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd"
        return "energy." + f.string(from: Date())
    }

    private static func energyMonth(of key: String) -> String {
        String(key.replacingOccurrences(of: "energy.", with: "").prefix(7))
    }

    private static func isWithinEnergyRange(_ key: String) -> Bool {
        energyMonth(of: key) >= energyStartMonth
    }

    private func loadTodayEnergy() {
        todayWh = defaults.double(forKey: energyKey)
    }

    /// 清除早于统计起始月份的历史电量记录，避免旧月份进入历史用电汇总
    private func purgePreCutoffEnergy() {
        for (key, _) in defaults.dictionaryRepresentation() where key.hasPrefix("energy.") {
            if !Self.isWithinEnergyRange(key) {
                defaults.removeObject(forKey: key)
            }
        }
    }

    private func saveTodayEnergy() {
        defaults.set(todayWh, forKey: energyKey)
    }

    static func whText(_ wh: Double) -> String {
        if wh >= 1000 {
            return String(format: "%.2f kWh", wh / 1000)
        }
        return String(format: "%.0f Wh", wh)
    }

    var todayWhText: String { Self.whText(todayWh) }

    /// 本月累计：把 energy.yyyy-MM-dd 里属于当前月份、且不早于统计起始月份的记录加起来
    var monthWh: Double {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM"
        let prefix = "energy." + f.string(from: Date())
        var sum = 0.0
        for (key, _) in defaults.dictionaryRepresentation() where key.hasPrefix(prefix) && Self.isWithinEnergyRange(key) {
            sum += defaults.double(forKey: key)
        }
        return sum
    }

    var monthWhText: String { Self.whText(monthWh) }

    /// 历史用电：按月份汇总（仅统计起始月份及以后），最近的在前
    func energyHistory(limit: Int = 6) -> [(month: String, wh: Double)] {
        var byMonth: [String: Double] = [:]
        for (key, _) in defaults.dictionaryRepresentation() where key.hasPrefix("energy.") {
            let date = key.replacingOccurrences(of: "energy.", with: "")
            guard date.count == 10, Self.isWithinEnergyRange(key) else { continue }
            let month = String(date.prefix(7))
            byMonth[month, default: 0] += defaults.double(forKey: key)
        }
        return byMonth.sorted { $0.key > $1.key }.prefix(limit).map { (month: $0.key, wh: $0.value) }
    }
}

// MARK: - 电源（充电功率 / 市电）

struct PowerSourceInfo {
    let text: String
    let chargingWatts: Double?
}

enum PowerSourceProbe {
    /// 有电池：显示实时充电功率与电量；无电池（如 Mac mini）：显示「市电」
    static func read() -> PowerSourceInfo {
        let service = IOServiceGetMatchingService(kIOMainPortDefault,
                                                  IOServiceMatching("AppleSmartBattery"))
        guard service != 0 else { return PowerSourceInfo(text: "市电", chargingWatts: nil) }
        defer { IOObjectRelease(service) }

        func number(_ key: String) -> Int {
            guard let value = IORegistryEntryCreateCFProperty(service, key as CFString, kCFAllocatorDefault, 0)?
                .takeRetainedValue() as? NSNumber else { return 0 }
            return value.intValue
        }

        let maxCapacity = number("MaxCapacity")
        guard maxCapacity > 0 else { return PowerSourceInfo(text: "市电", chargingWatts: nil) }   // 无电池的机型

        let current = number("CurrentCapacity")
        let percent = max(0, min(100, Int(round(Double(current) / Double(maxCapacity) * 100))))
        let external = number("ExternalConnected") != 0
        let voltage = number("Voltage")      // mV
        let amperage = number("Amperage")    // mA，充电为正

        // 电流符号在不同机型上不一致，统一取绝对值；Amperage 为 0 时退回瞬时电流
        var amps = amperage
        if amps == 0 { amps = number("InstantAmperage") }
        let watts = abs(Double(voltage) / 1000.0 * Double(amps) / 1000.0)

        if external {
            // 接了外接电源就一直给出充电功率（电池充满、旁路供电时为 0 W）
            if watts >= 0.5 {
                return PowerSourceInfo(text: String(format: "充电 %d W", Int(round(watts))),
                                       chargingWatts: watts)
            }
            let full = number("FullyCharged") != 0 || percent >= 100
            return PowerSourceInfo(text: full ? "外接电源 · 已充满" : "外接电源",
                                   chargingWatts: 0)
        }
        return PowerSourceInfo(text: "电池供电", chargingWatts: nil)
    }
}

// MARK: - 接口与设备

struct PortItem: Identifiable {
    let id = UUID()
    let icon: String
    let title: String
    let detail: String
    let active: Bool
}

enum PortProbe {
    /// 通过 system_profiler 读雷雳 / USB / 显示器，再补上有线网口与外置存储
    static func scan(externalDisks: [String], completion: @escaping ([PortItem]) -> Void) {
        DispatchQueue.global(qos: .utility).async {
            var items: [PortItem] = []

            let profiler = runProfiler()
            if let root = profiler {
                items.append(contentsOf: thunderboltItems(root))
            }

            let usbRows = usbItems(externalDisks: externalDisks)
            items.append(contentsOf: usbRows)

            if let root = profiler {
                items.append(contentsOf: displayItems(root))
                items.append(contentsOf: printerItems(root))
            }

            if let row = networkRow() {
                items.append(row)
            }
            // USB 硬盘盒已经占了一行，就不再单独重复列「外置存储」
            if !usbRows.contains(where: { $0.title == "移动硬盘盒" }) {
                for name in externalDisks {
                    items.append(PortItem(icon: "externaldrive",
                                          title: "外置存储",
                                          detail: name,
                                          active: true))
                }
            }
            DispatchQueue.main.async { completion(dedupePrinters(items)) }
        }
    }

    private static func runProfiler() -> [String: Any]? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/sbin/system_profiler")
        process.arguments = ["-json", "SPThunderboltDataType", "SPDisplaysDataType", "SPPrintersDataType"]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = Pipe()
        do { try process.run() } catch { return nil }
        process.waitUntilExit()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    private static func thunderboltItems(_ root: [String: Any]) -> [PortItem] {
        guard let buses = root["SPThunderboltDataType"] as? [[String: Any]] else { return [] }
        var rows: [(Int, String, String, Bool)] = []
        for bus in buses {
            for (key, value) in bus where key.hasPrefix("receptacle_") {
                guard let tag = value as? [String: Any] else { continue }
                let rawID = tag["receptacle_id_key"] as? String ?? "?"
                let status = tag["receptacle_status_key"] as? String ?? ""
                let speed = tag["current_speed_key"] as? String ?? ""
                let empty = status.contains("no_device")
                rows.append((Int(rawID) ?? 99, rawID,
                             empty ? "空闲 · \(speed)" : "已连接 · \(speed)", !empty))
            }
        }
        rows.sort { $0.0 < $1.0 }
        return rows.map { PortItem(icon: "bolt.fill", title: "雷雳 / USB‑C 接口 \($0.1)",
                                   detail: $0.2, active: $0.3) }
    }

    /// USB 设备：本机 system_profiler 的 SPUSBDataType 返回空，改用 ioreg 直接枚举
    private static func usbItems(externalDisks: [String]) -> [PortItem] {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/sbin/ioreg")
        process.arguments = ["-c", "IOUSBHostDevice", "-r", "-d", "1", "-w", "0"]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = Pipe()
        do { try process.run() } catch { return [] }
        process.waitUntilExit()
        let text = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""

        var products: [String] = []
        var vendors: [String: String] = [:]
        var speeds: [String: Int] = [:]
        for block in text.components(separatedBy: "+-o ").dropFirst() {
            let name = block.split(separator: "@").first.map(String.init)?.trimmingCharacters(in: .whitespaces) ?? ""
            if name.isEmpty || name == "Root" { continue }
            if !products.contains(name) {
                products.append(name)
                vendors[name] = usbVendor(block)
                speeds[name] = usbLinkSpeed(block)
            }
        }

        // 一个 USB 外设都没有时不显示任何行，不留占位行
        if products.isEmpty { return [] }

        // 按类型归类，同类设备合并成一行
        var order: [String] = []
        var grouped: [String: [String]] = [:]
        for product in products {
            let label = usbLabel(product)
            if grouped[label] == nil { order.append(label); grouped[label] = [] }
            grouped[label]?.append(product)
        }
        return order.map { label in
            let names = grouped[label] ?? []
            let named = names.map { name -> String in
                let vendor = vendors[name] ?? ""
                if vendor.isEmpty || vendor == "Apple" { return name }
                return vendor + " \u{00B7} " + name
            }
            let detail = named.count > 1 ? named.joined(separator: "、") : named[0]
            var detailText = detail
            if label == "移动硬盘盒", !externalDisks.isEmpty {
                detailText = detailText + " \u{00B7} " + externalDisks.joined(separator: "、")
            }
            let groupSpeeds = names.compactMap { speeds[$0] }
            if let maxSpeed = groupSpeeds.max(), maxSpeed > 0 {
                detailText += " \u{00B7} " + usbSpeedText(maxSpeed)
            }
            let icon: String
            switch label {
            case "打印机": icon = "printer"
            case "移动硬盘盒": icon = "externaldrive"
            case "USB 音频设备": icon = "headphones"
            case "键盘": icon = "keyboard"
            case "鼠标": icon = "computermouse"
            case "摄像头": icon = "camera"
            case "麦克风": icon = "mic"
            case "耳机": icon = "headphones"
            case "iPhone", "iPad": icon = "iphone"
            default: icon = "cable.connector"
            }
            return PortItem(icon: icon, title: label,
                            detail: detailText, active: true)
        }
    }

    /// 从 ioreg 块解析 USB Vendor Name（厂商名），取不到返回空串
    private static func usbVendor(_ block: String) -> String {
        guard let range = block.range(of: "\"USB Vendor Name\" = ") else { return "" }
        let tail = block[range.upperBound...].split(separator: "\n").first.map(String.init) ?? ""
        var s = tail.trimmingCharacters(in: .whitespaces)
        if s.hasPrefix("\"") {
            s = String(s.dropFirst())
            if let end = s.firstIndex(of: "\"") { s = String(s.prefix(upTo: end)) }
        }
        return s.trimmingCharacters(in: .whitespaces)
    }

    /// 从 ioreg 块解析 UsbLinkSpeed（bps），取不到返回 0
    private static func usbLinkSpeed(_ block: String) -> Int {
        guard let range = block.range(of: "\"UsbLinkSpeed\" = "),
              let tail = block[range.upperBound...].split(separator: "\n").first else { return 0 }
        let digits = tail.filter { $0.isNumber }
        return Int(digits) ?? 0
    }

    /// bps → 可读 USB 链路速率
    private static func usbSpeedText(_ bps: Int) -> String {
        if bps >= 10_000_000_000 { return "10 Gbps" }
        if bps >= 5_000_000_000 { return "5 Gbps" }
        if bps >= 480_000_000 { return "480 Mbps" }
        if bps >= 12_000_000 { return "12 Mbps" }
        return "1.5 Mbps"
    }

    /// 同一台打印机既被 USB 枚举、又出现在 CUPS/网络列表时，只保留一条（USB 实体行优先）
    private static func dedupePrinters(_ items: [PortItem]) -> [PortItem] {
        let printers = items.filter { $0.icon == "printer" }
        let rest = items.filter { $0.icon != "printer" }
        var kept: [PortItem] = []
        for p in printers {
            let core = printerCore(p)
            let dupIndex = kept.firstIndex { existing in
                let other = printerCore(existing)
                return !core.isEmpty && !other.isEmpty && (other.contains(core) || core.contains(other))
            }
            guard let idx = dupIndex else { kept.append(p); continue }
            // 已存的是网络离线队列、新条目是 USB 实体行时，换成实体行
            let existing = kept[idx]
            if existing.detail.hasPrefix("网络连接"), !p.detail.hasPrefix("网络连接") {
                kept[idx] = p
            }
        }
        return rest + kept
    }

    /// 打印机型号核心：去掉品牌、状态、速率等噪音词与序列号数字，仅留型号用于比对
    private static func printerCore(_ item: PortItem) -> String {
        let stop: Set<String> = ["printer", "network", "connection", "offline", "idle",
            "printing", "stopped", "connected", "usb", "serial", "local", "huawei", "hp",
            "canon", "epson", "brother", "xerox", "dell", "samsung", "lenovo", "mbps",
            "gbps", "audio", "hub", "laserjet", "deskjet"]
        let raw = (item.title + " " + item.detail).lowercased()
        let words = raw.components(separatedBy: CharacterSet.alphanumerics.inverted)
        var tokens: [String] = []
        for var w in words {
            w = w.filter { $0.isASCII && ($0.isLetter || $0.isNumber) }
            while let last = w.last, last.isNumber { w.removeLast() }
            if w.count >= 2, !stop.contains(w) { tokens.append(w) }
        }
        return tokens.joined()
    }

    private static func usbLabel(_ product: String) -> String {
        let name = product.lowercased()
        if name.contains("pixlab") || name.contains("printer") || name.contains("laserjet")
            || name.contains("deskjet") || name.contains("epson") || name.contains("brother")
            || name.contains("canon") { return "打印机" }
        if name.contains("hub") { return "USB 集线器" }
        if name.contains("audio") || name.contains("dac") || name.contains("sound") { return "USB 音频设备" }
        if name.contains("box") || name.contains("ssd") || name.contains("storage")
            || name.contains("nvme") { return "移动硬盘盒" }
        if name.contains("keyboard") { return "键盘" }
        if name.contains("mouse") || name.contains("trackpad") { return "鼠标" }
        if name.contains("camera") || name.contains("webcam") { return "摄像头" }
        if name.contains("microphone") { return "麦克风" }
        if name.contains("headset") || name.contains("headphone") { return "耳机" }
        if name.contains("iphone") { return "iPhone" }
        if name.contains("ipad") { return "iPad" }
        if name.contains("ethernet") || name.contains("lan") { return "USB 网卡" }
        return "USB 设备"
    }

    /// 网络打印机（USB 打印机已归到 USB 那一行，这里只列网络打印机）
    private static func printerItems(_ root: [String: Any]) -> [PortItem] {
        guard let printers = root["SPPrintersDataType"] as? [[String: Any]] else { return [] }
        var items: [PortItem] = []
        for printer in printers {
            guard let name = printer["_name"] as? String else { continue }
            let uri = printer["uri"] as? String ?? ""
            if uri.hasPrefix("usb://") { continue }
            let status = printer["status"] as? String ?? ""
            let statusText: String
            switch status {
            case "printing": statusText = "正在打印"
            case "idle": statusText = "空闲"
            case "stopped": statusText = "已停机"
            default: statusText = status.isEmpty ? "已连接" : status
            }
            var display = name
            if display.hasPrefix("HUAWEI ") { display = "华为 " + display.replacingOccurrences(of: "HUAWEI ", with: "") }
            items.append(PortItem(icon: "printer", title: "打印机 \u{00B7} " + display,
                                  detail: "网络连接 \u{00B7} " + statusText, active: true))
        }
        return items
    }

    private static func displayItems(_ root: [String: Any]) -> [PortItem] {
        guard let gpus = root["SPDisplaysDataType"] as? [[String: Any]] else { return [] }
        var items: [PortItem] = []
        for gpu in gpus {
            for display in gpu["spdisplays_ndrvs"] as? [[String: Any]] ?? [] {
                guard display["spdisplays_online"] as? String == "spdisplays_yes",
                      let name = display["_name"] as? String else { continue }
                var parts: [String] = []
                if let pixels = display["_spdisplays_pixels"] as? String, !pixels.isEmpty {
                    parts.append(pixels)
                }
                if let hz = refreshRate(display) { parts.append("\(hz) Hz") }
                items.append(PortItem(icon: "display", title: "显示器 \u{00B7} " + name,
                                      detail: parts.joined(separator: " \u{00B7} "), active: true))
            }
        }
        return items
    }

    /// 从分辨率串（如 "1920 x 1080 @ 60.00Hz"）提取刷新率整数值
    /// 注：`@` 后带前导空格，不能用 prefix(while:)（会被空格卡在空前缀），改为 filter 抽取数字与小数点
    private static func refreshRate(_ display: [String: Any]) -> Int? {
        let candidates = [display["spdisplays_resolution"], display["_spdisplays_resolution"]]
        for case let res as String in candidates {
            guard let at = res.range(of: "@") else { continue }
            let digits = String(res[at.upperBound...].filter { $0.isNumber || $0 == "." })
            guard let value = Double(digits) else { continue }
            return Int(value.rounded())
        }
        return nil
    }

    private static func run(_ path: String, _ args: [String]) -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = args
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = Pipe()
        do { try process.run() } catch { return "" }
        process.waitUntilExit()
        return String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
    }

    /// 设备号 → 硬件端口名（Ethernet / Wi‑Fi / Thunderbolt Bridge …）
    /// 笔记本上 Wi‑Fi 往往就是 en0，只看 en0 会把它误当成有线网口
    private static func hardwarePorts() -> [String: String] {
        let text = run("/usr/sbin/networksetup", ["-listallhardwareports"])
        var map: [String: String] = [:]
        var current = ""
        for line in text.components(separatedBy: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("Hardware Port:") {
                current = String(trimmed.dropFirst("Hardware Port:".count)).trimmingCharacters(in: .whitespaces)
            } else if trimmed.hasPrefix("Device:"), !current.isEmpty {
                let device = String(trimmed.dropFirst("Device:".count)).trimmingCharacters(in: .whitespaces)
                map[device] = current
            }
        }
        return map
    }

    private static func defaultRoute() -> (iface: String, gateway: String)? {
        let text = run("/sbin/route", ["-n", "get", "default"])
        var gateway = ""
        var iface = ""
        for line in text.components(separatedBy: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("gateway:") { gateway = String(trimmed.dropFirst("gateway:".count)).trimmingCharacters(in: .whitespaces) }
            if trimmed.hasPrefix("interface:") { iface = String(trimmed.dropFirst("interface:".count)).trimmingCharacters(in: .whitespaces) }
        }
        guard !iface.isEmpty else { return nil }
        return (iface, gateway)
    }

    /// 只显示真实在用的物理网络：以太网 → 「有线网口」，Wi‑Fi → 「Wi‑Fi」
    /// 没有对应硬件端口的机器（以及雷雳桥接 / VPN 这类虚拟口）不显示该行
    private static func networkRow() -> PortItem? {
        guard let route = defaultRoute() else { return nil }
        let port = hardwarePorts()[route.iface] ?? ""
        let lower = port.lowercased()
        let isWiFi = lower.contains("wi-fi") || lower.contains("airport")
        let isWired = lower.contains("ethernet") || lower.contains("lan")

        if isWiFi {
            var parts: [String] = ["已连接"]
            if let peer = peerName(gateway: route.gateway) { parts.append(peer) }
            if let rate = wifiRate(route.iface) { parts.append(rate) }
            return PortItem(icon: "wifi", title: "Wi-Fi",
                            detail: parts.joined(separator: " · "), active: true)
        }

        if isWired {
            guard ifaceActive(route.iface) else {
                return PortItem(icon: "cable.connector", title: "有线网口", detail: "未连接", active: false)
            }
            var parts: [String] = ["已连接"]
            if let peer = peerName(gateway: route.gateway) { parts.append(peer) }
            if let speed = mediaSpeed(route.iface) { parts.append(speed) }
            if let ip = ifaceIP(route.iface) { parts.append(ip) }
            return PortItem(icon: "cable.connector", title: "有线网口",
                            detail: parts.joined(separator: " \u{00B7} "), active: true)
        }

        return nil
    }

    private static func ifaceActive(_ iface: String) -> Bool {
        run("/sbin/ifconfig", [iface]).contains("status: active")
    }

    /// 取接口首个 IPv4 地址，取不到返回 nil
    private static func ifaceIP(_ iface: String) -> String? {
        let text = run("/sbin/ifconfig", [iface])
        for line in text.components(separatedBy: "\n") {
            let tokens = line.trimmingCharacters(in: .whitespaces).components(separatedBy: " ")
            if tokens.first == "inet", tokens.count > 1, tokens[1].contains(".") {
                return tokens[1]
            }
        }
        return nil
    }

    /// 从 ifconfig 的 media 行取链路速率，如 1000baseT
    private static func mediaSpeed(_ iface: String) -> String? {
        let text = run("/sbin/ifconfig", [iface])
        guard let range = text.range(of: "media: ") else { return nil }
        let rest = text[range.upperBound...].split(separator: "\n").first.map(String.init) ?? ""
        if let open = rest.firstIndex(of: "("), let close = rest.firstIndex(of: ")"), open < close {
            let inside = String(rest[rest.index(after: open)..<close])
            let token = inside.components(separatedBy: " ").first ?? inside
            if token.lowercased().contains("base") || token.lowercased().contains("mbps") { return token }
            return nil
        }
        let word = rest.components(separatedBy: " ").first ?? ""
        return word == "autoselect" || word.isEmpty ? nil : word
    }

    /// Wi‑Fi 当前协商速率，来自 system_profiler 的当前网络信息
    private static func wifiRate(_ iface: String) -> String? {
        let text = run("/usr/sbin/system_profiler", ["-json", "SPAirPortDataType"])
        guard let data = text.data(using: .utf8),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let cards = root["SPAirPortDataType"] as? [[String: Any]] else { return nil }
        for card in cards {
            guard let interfaces = card["spairport_airport_interfaces"] as? [[String: Any]] else { continue }
            for itf in interfaces where (itf["_name"] as? String) == iface {
                guard let current = itf["spairport_current_network_information"] as? [String: Any] else { continue }
                for (key, value) in current where key.lowercased().contains("rate") {
                    if let n = value as? Int, n > 0 { return "\(n) Mbps" }
                    if let s = value as? String, let n = Int(s), n > 0 { return "\(n) Mbps" }
                }
            }
        }
        return nil
    }

    /// 通过默认网关反查主机名，识别对面接的是什么设备
    private static func peerName(gateway: String) -> String? {
        guard !gateway.isEmpty else { return nil }
        let host = run("/usr/bin/dscacheutil", ["-q", "host", "-a", "ip_address", gateway])
        var name = ""
        for line in host.components(separatedBy: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("name:") { name = String(trimmed.dropFirst("name:".count)).trimmingCharacters(in: .whitespaces); break }
        }
        guard !name.isEmpty, name != gateway else { return nil }
        return chinesePeerName(name)
    }

    private static func chinesePeerName(_ host: String) -> String {
        let lower = host.lowercased()
        if lower.contains("xiaoqiang") || lower.contains("miwifi") || lower.contains("xiaomi") { return "小米路由器" }
        if lower.contains("huawei") || lower.contains("honor") || lower.contains("hilink") { return "华为设备" }
        if lower.contains("tplink") || lower.contains("tp-link") { return "TP-Link 路由器" }
        if lower.contains("asus") { return "华硕路由器" }
        if lower.contains("netgear") { return "网件路由器" }
        if lower.contains("tenda") { return "腾达路由器" }
        if lower.contains("mercury") { return "水星路由器" }
        if lower.contains("linksys") { return "Linksys 路由器" }
        if lower.contains("unifi") || lower.contains("ubnt") || lower.contains("ubiquiti") { return "Ubiquiti 设备" }
        if lower.contains("synology") { return "群晖 NAS" }
        if lower.contains("qnap") { return "威联通 NAS" }
        if lower.contains("openwrt") || lower.contains("lede") { return "OpenWrt 路由器" }
        if lower.contains("h3c") { return "H3C 设备" }
        if lower.contains("cisco") { return "思科设备" }
        if lower.contains("zte") { return "中兴设备" }
        if lower.contains("apple") { return "Apple 设备" }
        return host
    }
}

// MARK: - 网络端口占用

struct NetPortItem: Identifiable, Equatable {
    let id: String          // "\(pid):\(port)"
    let port: Int
    let process: String
    let pid: Int
    let ppid: Int
    let execPath: String
    let args: String
}

/// 监听端口分组行：同一应用（解析后的名称/图标/兜底符号）聚合到一组，端口号升序排列；优先取所属 App 本地化中文名，无 bundle 的系统进程回退进程名
struct NetPortRow: Identifiable {
    let id: String          // 分组键：名称 + 兜底符号
    let name: String
    let icon: NSImage?
    /// icon 为空时回退的 SF Symbol 名称
    let symbol: String?
    let ports: [Int]

    private struct Resolved {
        let name: String
        let icon: NSImage?
        let symbol: String?
        let port: Int
    }

    /// 解析后的应用身份：名称、图标、兜底符号；供端口占用与能耗榜单复用
    struct AppResolved {
        let name: String
        let icon: NSImage?
        let symbol: String?
    }

    static func build(from items: [NetPortItem], proc: [Int: NetPortProbe.ProcInfo]) -> [NetPortRow] {
        var appByPid: [Int32: NSRunningApplication] = [:]
        for app in NSWorkspace.shared.runningApplications {
            appByPid[app.processIdentifier] = app
        }

        var resolved: [Resolved] = []
        for it in items {
            let r = resolve(process: it.process, pid: it.pid, ppid: it.ppid,
                            execPath: it.execPath, args: it.args,
                            appByPid: appByPid, proc: proc)
            resolved.append(Resolved(name: r.name, icon: r.icon, symbol: r.symbol, port: it.port))
        }

        // 按应用聚合：同名同兜底符号归为一组；图标取首个非空
        var groups: [String: (name: String, icon: NSImage?, symbol: String?, ports: [Int])] = [:]
        var order: [String] = []
        for r in resolved {
            let key = "\(r.name)|\(r.symbol ?? "")"
            if groups[key] == nil {
                groups[key] = (r.name, r.icon, r.symbol, [])
                order.append(key)
            }
            groups[key]!.ports.append(r.port)
            if groups[key]!.icon == nil, let ic = r.icon {
                groups[key]!.icon = ic
            }
        }

        return order.map { key in
            let g = groups[key]!
            return NetPortRow(id: key, name: g.name, icon: g.icon, symbol: g.symbol,
                              ports: g.ports.sorted())
        }
    }

    static func resolve(process: String, pid: Int, ppid: Int, execPath: String, args: String,
                        appByPid: [Int32: NSRunningApplication],
                        proc: [Int: NetPortProbe.ProcInfo]) -> AppResolved {
        // 0. 自家 Python 电量服务：优先识别，避免被 Python 框架所在的 Xcode.app 抢走图标，统一用小电表自身图标
        let selfScript = args.contains("remote_battery_server.py")
            || execPath.contains("remote_battery_server.py")
            || (args.contains("/PowerBar/") && args.hasSuffix(".py"))
        if selfScript {
            let name = Bundle.main.localizedInfoDictionary?["CFBundleDisplayName"] as? String
                ?? Bundle.main.infoDictionary?["CFBundleDisplayName"] as? String ?? "小电表"
            return AppResolved(name: name, icon: NSApplication.shared.applicationIconImage, symbol: nil)
        }
        // 1. 直接命中 GUI 应用
        if let app = appByPid[Int32(pid)], !isSystemAppPath(app.bundleURL?.path ?? "") {
            return AppResolved(name: app.localizedName ?? process,
                               icon: appIcon(fallback: app), symbol: nil)
        }
        // 2. 辅助进程：逐级向上追溯父进程链，找到归属的用户 .app 后继承其主程序图标（helper / 内嵌 bundle / .appex 插件均归到最外层主 App）
        var cursor = pid
        for _ in 0..<16 {
            if let app = appByPid[Int32(cursor)], !isSystemAppPath(app.bundleURL?.path ?? "") {
                return AppResolved(name: app.localizedName ?? process,
                                   icon: appIcon(fallback: app), symbol: nil)
            }
            let info = proc[cursor]
            if let text = info?.args ?? info?.execPath,
               let bundle = outermostAppBundle(in: text),
               !isSystemAppPath(bundle) {
                let img = NSWorkspace.shared.icon(forFile: bundle)
                return AppResolved(name: bundleDisplayName(bundle) ?? process,
                                   icon: img, symbol: nil)
            }
            guard let info = info, info.ppid != cursor, info.ppid > 1 else { break }
            cursor = info.ppid
        }
        // 2b. 沙箱化网络扩展/后台进程：ps 暴露不出可执行路径，仅留下 bundle id（如 io.tailscale.ipn），按 id 反查归属 App
        if let bid = bundleIdCandidate(args: args, process: process),
           let matched = appForBundleId(bid), !isSystemAppPath(matched.url.path) {
            let img = NSWorkspace.shared.icon(forFile: matched.url.path)
            return AppResolved(name: matched.name, icon: img, symbol: nil)
        }
        // 3. 系统守护进程（launchd 领养或位于系统目录）：通用齿轮符号
        if isSystemDaemon(ppid: ppid, execPath: execPath) {
            return AppResolved(name: fallbackBinaryName(process: process, execPath: execPath, args: args), icon: nil, symbol: "gearshape")
        }
        // 4. 其余未知进程：问号兜底
        return AppResolved(name: fallbackBinaryName(process: process, execPath: execPath, args: args), icon: nil, symbol: "questionmark")
    }

    /// 注册 App 图标为空时，按 bundleURL 回取一次图标，避免落到问号兜底
    private static func appIcon(fallback app: NSRunningApplication) -> NSImage? {
        if let icon = app.icon { return icon }
        guard let url = app.bundleURL else { return nil }
        return NSWorkspace.shared.icon(forFile: url.path)
    }

    /// 从路径/命令行中提取归属的最外层主程序 .app bundle 路径；路径含空格不误切，.appex 插件向上回溯到外层 .app；嵌套 helper .app 一律归到最外层主 App
    private static func outermostAppBundle(in text: String) -> String? {
        guard let slash = text.firstIndex(of: "/") else { return nil }
        let path = String(text[slash...])
        let segments = path.split(separator: "/", omittingEmptySubsequences: true)
        var appIndex: Int?
        for i in segments.indices where segments[i].hasSuffix(".app") { appIndex = i; break }
        if appIndex == nil {
            for i in segments.indices where segments[i].hasSuffix(".appex") {
                for j in stride(from: i - 1, through: 0, by: -1) {
                    if segments[j].hasSuffix(".app") { appIndex = j; break }
                }
                if appIndex != nil { break }
            }
        }
        guard let ai = appIndex else { return nil }
        return "/" + segments[0...ai].joined(separator: "/")
    }

    /// 系统自带 App / 框架内程序：不作为辅助进程的归属主程序，图标走系统守护齿轮或兜底
    private static func isSystemAppPath(_ path: String) -> Bool {
        guard !path.isEmpty else { return false }
        let systemPrefixes = ["/System/", "/usr/", "/Library/Apple/", "/System/Library/CoreServices/"]
        return systemPrefixes.contains { path.hasPrefix($0) }
    }

    /// 从 args/comm 中提取纯 bundle id 候选（无路径、点分标识符，去掉外层括号）
    private static func bundleIdCandidate(args: String, process: String) -> String? {
        let tokens = [args.split(separator: " ").first.map(String.init) ?? "", process]
        for raw in tokens {
            let t = raw.trimmingCharacters(in: CharacterSet(charactersIn: "()[]\"'"))
            guard !t.contains("/"), t.contains("."),
                  t.range(of: "^[A-Za-z0-9-]+(\\.[A-Za-z0-9-]+)+$", options: .regularExpression) != nil
            else { continue }
            return t
        }
        return nil
    }

    private static var appByIdCache: [String: (url: URL, name: String)] = [:]

    /// 按 bundle id 前缀反查 /Applications 下的归属 App（结果缓存，避免每次扫描磁盘）
    private static func appForBundleId(_ bundleId: String) -> (url: URL, name: String)? {
        if let cached = appByIdCache[bundleId] { return cached }
        let dirs = ["/Applications", "/Applications/Utilities", "/System/Applications",
                    NSHomeDirectory() + "/Applications"]
        for dir in dirs {
            guard let entries = try? FileManager.default.contentsOfDirectory(atPath: dir) else { continue }
            for entry in entries where entry.hasSuffix(".app") {
                let appPath = dir + "/" + entry
                guard let b = Bundle(path: appPath),
                      let ident = b.infoDictionary?["CFBundleIdentifier"] as? String else { continue }
                let match = ident == bundleId
                    || ident.hasPrefix(bundleId + ".")
                    || bundleId.hasPrefix(ident + ".")
                guard match else { continue }
                let name = b.localizedInfoDictionary?["CFBundleDisplayName"] as? String
                    ?? b.infoDictionary?["CFBundleDisplayName"] as? String
                    ?? entry.replacingOccurrences(of: ".app", with: "")
                let result = (URL(fileURLWithPath: appPath), name)
                appByIdCache[bundleId] = result
                return result
            }
        }
        return nil
    }

    private static func bundleDisplayName(_ bundle: String) -> String? {
        guard let b = Bundle(path: bundle) else { return nil }
        if let name = b.localizedInfoDictionary?["CFBundleDisplayName"] as? String { return name }
        if let name = b.infoDictionary?["CFBundleDisplayName"] as? String { return name }
        return bundle.components(separatedBy: "/").last?.replacingOccurrences(of: ".app", with: "")
    }

    private static func isSystemDaemon(ppid: Int, execPath: String) -> Bool {
        if ppid == 1 { return true }
        let systemPrefixes = ["/System/", "/usr/libexec/", "/usr/sbin/", "/sbin/", "/usr/bin/", "/Library/Apple/", "/System/Cryptexes/"]
        return systemPrefixes.contains { execPath.hasPrefix($0) }
    }

    /// 兜底显示名：优先取命令行完整路径最后一段二进制名（如 rapportd、secd），避免显示 ps comm 截断路径；路径取不到时回退 comm 名
    private static func fallbackBinaryName(process: String, execPath: String, args: String) -> String {
        let tokens = [execPath, args.split(separator: " ").first.map(String.init) ?? ""]
        for tok in tokens {
            let t = tok.trimmingCharacters(in: .whitespaces)
            guard t.hasPrefix("/") else { continue }
            let parts = t.split(separator: "/")
            if let last = parts.last, !last.isEmpty { return String(last) }
        }
        return process.isEmpty ? "未知进程" : process
    }
}

enum NetPortProbe {
    /// 单个进程的父进程 PID、可执行路径、命令行与 comm 名
    struct ProcInfo {
        let ppid: Int
        let commName: String
        let execPath: String
        let args: String
    }

    /// 列出本机 TCP 监听端口及所属进程；无需 root，读不到的系统进程不显示
    static func scan() -> (items: [NetPortItem], proc: [Int: ProcInfo]) {
        let text = run("/usr/sbin/lsof", ["-nP", "-iTCP", "-sTCP:LISTEN"])
        var proc = processMap()
        var seen = Set<String>()
        var items: [NetPortItem] = []
        for line in text.split(separator: "\n").dropFirst() {
            let cols = line.split(separator: " ", omittingEmptySubsequences: true)
            guard cols.count >= 9, let pid = Int(cols[1]) else { continue }
            // NAME 段形如 TCP *:50300 (LISTEN) 或 TCP 127.0.0.1:14013 (LISTEN)
            let name = cols[8...].joined(separator: " ")
            guard let port = extractPort(name) else { continue }
            let key = "\(pid):\(port)"
            guard seen.insert(key).inserted else { continue }
            // 全局 ps 偶发漏掉监听 PID：按 PID 单查一次补全 ppid/comm/命令行，避免系统守护与自家服务落到问号兜底
            if proc[pid] == nil, let info = lookup(pid: pid) {
                proc[pid] = info
            }
            let info = proc[pid]
            items.append(NetPortItem(id: key, port: port,
                process: info?.commName ?? String(cols[0]),
                pid: pid, ppid: info?.ppid ?? 1,
                execPath: info?.execPath ?? "", args: info?.args ?? ""))
        }
        items.sort { $0.port != $1.port ? $0.port < $1.port : $0.pid < $1.pid }
        return (items, proc)
    }

    private static func extractPort(_ name: String) -> Int? {
        let cleaned = name.replacingOccurrences(of: "(LISTEN)", with: "")
        guard let hostPort = cleaned.split(separator: " ").last else { return nil }
        let hp = String(hostPort)
        guard let colon = hp.lastIndex(of: ":") else { return nil }
        let portText = hp[hp.index(after: colon)...]
        return Int(portText)
    }

    /// 单次 ps 取全部进程的 ppid / comm / 命令行，避免此前两次 ps 分别取 comm 与 command
    static func processMap() -> [Int: ProcInfo] {
        let text = run("/bin/ps", ["-axo", "pid=,ppid=,comm=,command="])
        var map: [Int: ProcInfo] = [:]
        for line in text.split(separator: "\n") {
            if let (pid, info) = parsePsLine(String(line)) { map[pid] = info }
        }
        return map
    }

    /// 全局 ps 漏掉某 PID 时的单进程兜底查询，补全该进程的 ppid / comm / 命令行
    static func lookup(pid: Int) -> ProcInfo? {
        let text = run("/bin/ps", ["-p", String(pid), "-o", "pid=,ppid=,comm=,command="])
        for line in text.split(separator: "\n") {
            if let (p, info) = parsePsLine(String(line)), p == pid { return info }
        }
        return nil
    }

    private static func parsePsLine(_ line: String) -> (Int, ProcInfo)? {
        let tokens = line.split(separator: " ", omittingEmptySubsequences: true)
        guard tokens.count >= 3, let pid = Int(tokens[0]), let ppid = Int(tokens[1]) else { return nil }
        let comm = tokens[2].trimmingCharacters(in: CharacterSet(charactersIn: "()"))
        let command = tokens.count >= 4 ? tokens[3...].joined(separator: " ") : String(comm)
        let execPath = command.components(separatedBy: " ").first ?? String(comm)
        return (pid, ProcInfo(ppid: ppid, commName: comm, execPath: execPath, args: command))
    }

    static func run(_ path: String, _ args: [String]) -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = args
        let outPipe = Pipe()
        let errPipe = Pipe()
        process.standardOutput = outPipe
        process.standardError = errPipe
        // stderr 独立并发读取，避免错误输出塞满管道缓冲区导致 waitUntilExit 死锁
        DispatchQueue.global(qos: .utility).async {
            _ = errPipe.fileHandleForReading.readDataToEndOfFile()
        }
        do { try process.run() } catch { return "" }
        // 5 秒超时兜底，超时强制终止，避免子进程挂住把采集标志永久卡住
        let deadline = DispatchTime.now() + 5
        while process.isRunning {
            if DispatchTime.now() > deadline { process.terminate(); break }
            Thread.sleep(forTimeInterval: 0.05)
        }
        process.waitUntilExit()
        let data = outPipe.fileHandleForReading.readDataToEndOfFile()
        // UTF-8 容错解码：comm 列被截断成不完整多字节字符时（如中文 .app 名），整段不至于解码失败变空；非法字节替换为 �，其余进程行照常解析
        return String(decoding: data, as: UTF8.self)
    }
}

// MARK: - 活动 Top10（能耗/磁盘/网络）

/// 聚合后的单条能耗榜单：按应用归属，按官方 pmenergy 权重本地估算瞬时能耗分（相对指标，非瓦特）
struct TopAppRow: Identifiable {
    let id: String
    let name: String
    let icon: NSImage?
    let symbol: String?
    let energy: Double

    /// 本地估算的相对能耗分（代理分，非实测瓦特），对齐活动监视器「对能耗的影响」只显示数值、不写单位
    var energyText: String { String(format: "%.1f", energy) }
}

/// 通用活动榜单行（磁盘/网络）：右侧为已格式化的速率文本
struct ActivityRow: Identifiable {
    let id: String
    let name: String
    let icon: NSImage?
    let symbol: String?
    let text: String
}

enum ActivityProbe {
    /// 两次采样间隔（秒），用进程计数器差值估算瞬时活动
    private static let interval = 2.0

    /// 官方 pmenergy 权重（/usr/share/pmenergy/default.plist）
    private static let kcpuTime = 1.0
    private static let kcpuWakeups = 0.0002
    private static let kdiskRead = 4.5e-10
    private static let kdiskWrite = 2.4e-10

    /// 一次性采集能耗 / 磁盘 / 网络三个 Top10；无需 root，读不到的系统进程不显示
    static func scanAll() -> (energy: [TopAppRow], disk: [ActivityRow], net: [ActivityRow]) {
        let proc = NetPortProbe.processMap()
        var appByPid: [Int32: NSRunningApplication] = [:]
        for app in NSWorkspace.shared.runningApplications {
            appByPid[app.processIdentifier] = app
        }

        let r1 = rusageMap()
        let n1 = nettopMap()
        Thread.sleep(forTimeInterval: interval)
        let r2 = rusageMap()
        let n2 = nettopMap()
        let tickToSec = machTickToSecond()

        var groups: [String: Group] = [:]
        var order: [String] = []

        // 能耗 + 磁盘 IO（rusage 两次采样差值）
        for (pid, b) in r2 {
            guard let a = r1[pid] else { continue }
            let dCpu = Double(delta(b.cpuTicks, a.cpuTicks)) * tickToSec
            let dWake = Double(delta(b.wakeups, a.wakeups))
            let dRead = Double(delta(b.diskRead, a.diskRead))
            let dWrite = Double(delta(b.diskWrite, a.diskWrite))
            let energyScore = (dCpu * kcpuTime + dWake * kcpuWakeups + dRead * kdiskRead + dWrite * kdiskWrite) * 100.0 / interval
            var diskRate = (dRead + dWrite) / interval
            if diskRate > maxBytesPerSec { diskRate = 0 } // 超物理上限视为脏数据，本轮丢弃
            guard energyScore > 0.01 || diskRate > 0 else { continue }
            let g = resolve(pid: Int32(pid), proc: proc, appByPid: appByPid)
            let key = "\(g.name)|\(g.symbol ?? "")"
            if groups[key] == nil {
                groups[key] = Group(name: g.name, icon: g.icon, symbol: g.symbol)
                order.append(key)
            }
            if energyScore > 0.01 { groups[key]!.energy += energyScore }
            if diskRate > 0 { groups[key]!.disk += diskRate }
            if groups[key]!.icon == nil, let ic = g.icon { groups[key]!.icon = ic }
        }

        // 网络活动（nettop 两次采样字节差值）
        for (pid, b) in n2 {
            guard let a = n1[pid] else { continue }
            let dIn = Double(delta(b.in, a.in))
            let dOut = Double(delta(b.out, a.out))
            let netRate = (dIn + dOut) / interval
            guard netRate > 0, netRate <= maxBytesPerSec else { continue }
            let g = resolve(pid: pid, proc: proc, appByPid: appByPid)
            let key = "\(g.name)|\(g.symbol ?? "")"
            if groups[key] == nil {
                groups[key] = Group(name: g.name, icon: g.icon, symbol: g.symbol)
                order.append(key)
            }
            groups[key]!.net += netRate
            if groups[key]!.icon == nil, let ic = g.icon { groups[key]!.icon = ic }
        }

        let energy = order.map { groups[$0]! }
            .sorted { $0.energy > $1.energy }
            .prefix(10)
            .enumerated()
            .map { TopAppRow(id: "\($0.offset)", name: $0.element.name,
                             icon: $0.element.icon, symbol: $0.element.symbol,
                             energy: $0.element.energy) }
        let disk = order.map { groups[$0]! }
            .sorted { $0.disk > $1.disk }
            .prefix(10)
            .enumerated()
            .map { ActivityRow(id: "\($0.offset)", name: $0.element.name,
                               icon: $0.element.icon, symbol: $0.element.symbol,
                               text: byteRateText($0.element.disk)) }
        let net = order.map { groups[$0]! }
            .sorted { $0.net > $1.net }
            .prefix(10)
            .enumerated()
            .map { ActivityRow(id: "\($0.offset)", name: $0.element.name,
                               icon: $0.element.icon, symbol: $0.element.symbol,
                               text: byteRateText($0.element.net)) }
        return (Array(energy), Array(disk), Array(net))
    }

    private struct Group {
        var name: String
        var icon: NSImage?
        var symbol: String?
        var energy: Double = 0
        var disk: Double = 0
        var net: Double = 0
    }

    private static func resolve(pid: Int32, proc: [Int: NetPortProbe.ProcInfo],
                                appByPid: [Int32: NSRunningApplication]) -> NetPortRow.AppResolved {
        let info = proc[Int(pid)]
        return NetPortRow.resolve(process: info?.commName ?? "", pid: Int(pid),
                                  ppid: info?.ppid ?? 1, execPath: info?.execPath ?? "",
                                  args: info?.args ?? "", appByPid: appByPid, proc: proc)
    }

    /// 单进程速率物理上限兜底：2 GB/s，超过即判定为两次采样错位/计数器回退等脏数据，本轮丢弃
    private static let maxBytesPerSec = 2_147_483_648.0

    /// 计数器差值：later < earlier（进程重启 / PID 复用 / 连接重置 / 两次采样命中不同连接导致累计值回退）时按 0，禁止 UInt64 环绕下溢成天文数字
    private static func delta(_ later: UInt64, _ earlier: UInt64) -> UInt64 {
        later >= earlier ? later - earlier : 0
    }

    /// 字节速率格式化：B/s、KB/s、MB/s
    private static func byteRateText(_ bytesPerSec: Double) -> String {
        if bytesPerSec >= 1_048_576 { return String(format: "%.1f MB/s", bytesPerSec / 1_048_576) }
        if bytesPerSec >= 1_024 { return String(format: "%.1f KB/s", bytesPerSec / 1_024) }
        return String(format: "%.0f B/s", bytesPerSec)
    }

    private static func nettopMap() -> [Int32: (in: UInt64, out: UInt64)] {
        let text = NetPortProbe.run("/usr/bin/nettop",
                                    ["-P", "-L", "1", "-x", "-j", "bytes_in,bytes_out", "-n"])
        var map: [Int32: (UInt64, UInt64)] = [:]
        for line in text.split(separator: "\n") {
            if line.hasPrefix("time") { continue }
            let cols = line.split(separator: ",")
            guard cols.count >= 6 else { continue }
            let tag = String(cols[1])
            guard let dot = tag.lastIndex(of: ".") else { continue }
            let pidText = tag[tag.index(after: dot)...]
            guard let pid = Int32(pidText), let bin = UInt64(cols[4]), let bout = UInt64(cols[5]) else { continue }
            map[pid] = (bin, bout)
        }
        return map
    }

    private static func machTickToSecond() -> Double {
        var tb = mach_timebase_info(numer: 0, denom: 0)
        mach_timebase_info(&tb)
        return Double(tb.numer) / Double(tb.denom) / 1_000_000_000.0
    }

    private static func rusageMap() -> [Int: RusageSample] {
        let count = proc_listallpids(nil, 0)
        var pids = [Int32](repeating: 0, count: Int(count))
        _ = proc_listallpids(&pids, Int32(MemoryLayout<Int32>.size) * Int32(pids.count))
        var map: [Int: RusageSample] = [:]
        for pid in pids {
            guard let s = rusage(pid) else { continue }
            map[Int(pid)] = s
        }
        return map
    }

    private static func rusage(_ pid: Int32) -> RusageSample? {
        var buf = Data(count: MemoryLayout<rusage_info_v4>.size)
        let rc = buf.withUnsafeMutableBytes { bp in
            proc_pid_rusage(pid, 4, bp.baseAddress!.assumingMemoryBound(to: Optional<UnsafeMutableRawPointer>.self))
        }
        guard rc == 0 else { return nil }
        let r = buf.withUnsafeBytes { $0.load(as: rusage_info_v4.self) }
        return RusageSample(cpuTicks: r.ri_user_time + r.ri_system_time,
                            wakeups: r.ri_interrupt_wkups + r.ri_pkg_idle_wkups,
                            diskRead: r.ri_diskio_bytesread,
                            diskWrite: r.ri_diskio_byteswritten)
    }

    private struct RusageSample {
        var cpuTicks: UInt64
        var wakeups: UInt64
        var diskRead: UInt64
        var diskWrite: UInt64
    }
}

// MARK: - 图表

struct Sparkline: View {
    let samples: [Double]

    var body: some View {
        GeometryReader { geo in
            let maxV = max(samples.max() ?? 1, 1)
            let minV = min(samples.min() ?? 0, maxV)
            let span = max(maxV - minV, 1)
            ZStack {
                RoundedRectangle(cornerRadius: 8)
                    .fill(Color(nsColor: .textBackgroundColor).opacity(0.35))

                if samples.count <= 1 {
                    Text("采样中…")
                        .font(.system(size: 10))
                        .foregroundStyle(.tertiary)
                }

                if samples.count > 1 {
                    Path { path in
                        for (i, v) in samples.enumerated() {
                            let x = geo.size.width * CGFloat(i) / CGFloat(samples.count - 1)
                            let y = geo.size.height - geo.size.height * CGFloat((v - minV) / span) * 0.9 - geo.size.height * 0.05
                            if i == 0 { path.move(to: CGPoint(x: x, y: y)) } else { path.addLine(to: CGPoint(x: x, y: y)) }
                        }
                    }
                    .stroke(Color.accentColor, style: StrokeStyle(lineWidth: 1.4, lineCap: .round))

                    Path { path in
                        for (i, v) in samples.enumerated() {
                            let x = geo.size.width * CGFloat(i) / CGFloat(samples.count - 1)
                            let y = geo.size.height - geo.size.height * CGFloat((v - minV) / span) * 0.9 - geo.size.height * 0.05
                            if i == 0 { path.move(to: CGPoint(x: x, y: y)) } else { path.addLine(to: CGPoint(x: x, y: y)) }
                        }
                        path.addLine(to: CGPoint(x: geo.size.width, y: geo.size.height))
                        path.addLine(to: CGPoint(x: 0, y: geo.size.height))
                        path.closeSubpath()
                    }
                    .fill(LinearGradient(colors: [Color.accentColor.opacity(0.22), Color.accentColor.opacity(0.02)],
                                         startPoint: .top, endPoint: .bottom))
                }
            }
        }
    }
}

// MARK: - 详情面板

extension View {
    @ViewBuilder
    func noFocusEffect() -> some View {
        if #available(macOS 14.0, *) {
            self.focusEffectDisabled()
        } else {
            self
        }
    }
}

// MARK: - 液态玻璃

/// 原生毛玻璃底层（macOS 26/27 液态玻璃的材质基底）
struct VisualEffectLayer: NSViewRepresentable {
    var material: NSVisualEffectView.Material = .popover
    var blending: NSVisualEffectView.BlendingMode = .behindWindow

    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = material
        view.blendingMode = blending
        view.state = .active
        view.isEmphasized = true
        return view
    }

    func updateNSView(_ nsView: NSVisualEffectView, context: Context) {
        nsView.material = material
        nsView.blendingMode = blending
    }
}

/// 主面板玻璃底：毛玻璃 + 角部柔光 + 顶部镜面高光
struct LiquidGlassBackground: View {
    @Environment(\.colorScheme) private var scheme
    var strength: Double = 1.0

    private var isDark: Bool { scheme == .dark }

    /// 玻璃强度缩放各层叠加透明度
    private func o(_ v: Double) -> Double { v * strength }

    var body: some View {
        ZStack {
            // 不再铺材质，靠 popover 自身的背景，尽量不压白
            Color.clear

            // 玻璃厚度：左上受光、右下积影
            LinearGradient(
                colors: isDark
                    ? [Color.white.opacity(o(0.07)), Color.white.opacity(o(0.01)), Color.clear, Color.black.opacity(o(0.10))]
                    : [Color.white.opacity(o(0.30)), Color.white.opacity(o(0.08)), Color.clear, Color.black.opacity(o(0.05))],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )

            // 斜向镜面条 —— 液态玻璃那道流动反光
            GeometryReader { geo in
                LinearGradient(
                    colors: [Color.white.opacity(o(0)), Color.white.opacity(isDark ? o(0.07) : o(0.16)), Color.white.opacity(o(0))],
                    startPoint: .leading,
                    endPoint: .trailing
                )
                .frame(width: geo.size.width * 0.62, height: geo.size.height * 1.8)
                .rotationEffect(.degrees(24))
                .offset(x: -geo.size.width * 0.18, y: -geo.size.height * 0.34)
                .blur(radius: 20)
            }
            .blendMode(.plusLighter)
            .allowsHitTesting(false)

            // 顶部高光带
            VStack(spacing: 0) {
                LinearGradient(colors: [Color.white.opacity(isDark ? o(0.12) : o(0.40)), Color.white.opacity(0)],
                               startPoint: .top, endPoint: .bottom)
                    .frame(height: 100)
                Spacer(minLength: 0)
            }
            .blendMode(.plusLighter)
            .allowsHitTesting(false)

            // 底部内反射
            VStack(spacing: 0) {
                Spacer(minLength: 0)
                LinearGradient(colors: [Color.white.opacity(0), Color.white.opacity(isDark ? o(0.05) : o(0.14))],
                               startPoint: .top, endPoint: .bottom)
                    .frame(height: 64)
            }
            .blendMode(.plusLighter)
            .allowsHitTesting(false)
        }
    }
}

/// 玻璃卡片：半透明叠加 + 高光描边 + 极轻投影
struct GlassCard: ViewModifier {
    var radius: CGFloat = 12
    @Environment(\.colorScheme) private var scheme

    private var isDark: Bool { scheme == .dark }

    func body(content: Content) -> some View {
        content
            .background(
                RoundedRectangle(cornerRadius: radius, style: .continuous)
                    .fill(Color.white.opacity(isDark ? 0.06 : 0.28))
                    .overlay(
                        // 内顶光：模拟玻璃上沿的受光
                        RoundedRectangle(cornerRadius: radius, style: .continuous)
                            .fill(
                                LinearGradient(colors: [Color.white.opacity(isDark ? 0.07 : 0.20), Color.white.opacity(0)],
                                               startPoint: .top, endPoint: .bottom)
                            )
                            .blendMode(.plusLighter)
                            .allowsHitTesting(false)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: radius, style: .continuous)
                            .strokeBorder(
                                LinearGradient(
                                    colors: [Color.white.opacity(isDark ? 0.26 : 0.70),
                                             Color.white.opacity(isDark ? 0.06 : 0.26),
                                             Color.white.opacity(isDark ? 0.02 : 0.14)],
                                    startPoint: .top,
                                    endPoint: .bottom
                                ),
                                lineWidth: 1
                            )
                    )
                    .shadow(color: Color.black.opacity(isDark ? 0.32 : 0.09), radius: 8, x: 0, y: 3)
            )
    }
}

extension View {
    func glassCard(radius: CGFloat = 10) -> some View {
        modifier(GlassCard(radius: radius))
    }
}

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

/// 右键弹出的自定义玻璃面板：菜条目走 SwiftUI，半透明毛玻璃液态底，操作回调给 AppDelegate
struct MenuPanelView: View {
    @ObservedObject var model: PowerModel
    let history: [(month: String, wh: Double)]
    let onToggleLogin: () -> Void
    let onCheckUpdate: () -> Void
    let onAbout: () -> Void
    let onQuit: () -> Void
    let onResize: () -> Void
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

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            // 端口占用（置顶）：点击后在右侧弹出二级端口面板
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

            Button("刷新小组件") { onRefreshWidget() }

            Divider()

            Toggle("充电到 90% 提醒", isOn: $model.chargeNotifyEnabled)
            Toggle("电量低于 10% 提醒", isOn: $model.lowNotifyEnabled)
            Toggle("外设电量低于 20% 提醒", isOn: $model.peripheralNotifyEnabled)
            Toggle("磁盘 / 内存 / 温度告警", isOn: $model.systemAlertEnabled)

            Toggle("开机自启动", isOn: Binding(get: { model.loginOn }, set: { _ in onToggleLogin() }))
            Button("检查更新") { onCheckUpdate() }
            Toggle("自动更新", isOn: $model.autoUpdateEnabled)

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

/// 端口占用右侧二级面板：按应用分组，同应用端口号流式排列、每行右对齐，一行放不下自动换行
struct PortSidePanelView: View {
    @ObservedObject var model: PowerModel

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
                        appIcon(row.icon, symbol: row.symbol)
                        Text(row.name)
                            .font(.system(size: 12.5, design: .rounded))
                            .lineLimit(1)
                        Spacer(minLength: 8)
                        PortFlow(ports: row.ports)
                    }
                }
            }
        }
        .padding(14)
        .frame(width: 330)
        .background(LiquidGlassBackground(strength: model.glassStrength))
    }

    @ViewBuilder
    private func appIcon(_ icon: NSImage?, symbol: String?) -> some View {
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
                        appIcon(row.icon, symbol: row.symbol)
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

    @ViewBuilder
    private func appIcon(_ icon: NSImage?, symbol: String?) -> some View {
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
                        appIcon(row.icon, symbol: row.symbol)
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

    @ViewBuilder
    private func appIcon(_ icon: NSImage?, symbol: String?) -> some View {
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

enum SpeedPhase: Equatable {
    case idle
    case latency
    case downloading
    case uploading
    case done
    case failed(String)
}

private enum SpeedStage {
    case probe, download, upload
}

/// 按需网速测试：先测延迟（多次小请求取最小），再下载固定字节测下行，最后 POST 固定字节测上行。
/// 端点为 Cloudflare 测速服务；结果为本次会话内相对带宽，不做长期持久化。
final class SpeedTestManager: NSObject, ObservableObject, URLSessionDataDelegate {
    @Published var phase: SpeedPhase = .idle
    @Published var downloadMbps: Double?
    @Published var uploadMbps: Double?
    @Published var latencyMs: Double?
    @Published var currentMbps: Double = 0
    @Published var progress: Double = 0

    private var session: URLSession?
    private var tasks: [URLSessionTask] = []
    private var stage: SpeedStage = .probe
    private var startAt: Date?
    private var totalBytes: Int64 = 0
    private var peakMbps: Double = 0
    private var cancelled = false
    private var latencySamples: [TimeInterval] = []
    private var latencyLeft = 0
    private var finishedCount = 0
    private var failedCount = 0
    private var lastSent: [Int: Int64] = [:]
    private var lastError: Error?
    private let stateLock = NSLock()

    private let downURL = "https://speed.cloudflare.com/__down?bytes=20000000"
    private let upURL = "https://speed.cloudflare.com/__up"
    private let probeURL = "https://speed.cloudflare.com/__down?bytes=0"
    private let downChunk: Int64 = 20_000_000
    private let upChunk: Int64 = 10_000_000
    private let concurrency = 5
    private let latencyRounds = 10

    private var downExpected: Int64 { downChunk * Int64(concurrency) }
    private var upExpected: Int64 { upChunk * Int64(concurrency) }

    private func makeSession() -> URLSession {
        let c = URLSessionConfiguration.ephemeral
        c.requestCachePolicy = .reloadIgnoringLocalCacheData
        c.timeoutIntervalForRequest = 30
        c.timeoutIntervalForResource = 60
        c.waitsForConnectivity = false
        // 回调串行执行：多任务 delegate 回调不并发，避免字典/计数器竞争导致野指针崩溃
        let q = OperationQueue()
        q.maxConcurrentOperationCount = 1
        q.qualityOfService = .utility
        return URLSession(configuration: c, delegate: self, delegateQueue: q)
    }

    var isTesting: Bool {
        switch phase {
        case .latency, .downloading, .uploading: return true
        default: return false
        }
    }

    func start() {
        teardown()
        cancelled = false
        DispatchQueue.main.async {
            self.downloadMbps = nil
            self.uploadMbps = nil
            self.latencyMs = nil
            self.currentMbps = 0
            self.progress = 0
            self.peakMbps = 0
            self.phase = .latency
        }
        session = makeSession()
        latencySamples = []
        latencyLeft = latencyRounds
        startProbe()
    }

    func cancel() {
        cancelled = true
        teardown()
        DispatchQueue.main.async {
            if case .failed = self.phase { } else { self.phase = .idle }
            self.progress = 0
            self.currentMbps = 0
        }
    }

    private func teardown() {
        tasks.forEach { $0.cancel() }
        tasks.removeAll()
        session?.invalidateAndCancel()
        session = nil
        lastSent.removeAll()
    }

    // MARK: 阶段推进

    private func startProbe() {
        guard !cancelled, let url = URL(string: probeURL) else { finishIdle(); return }
        stage = .probe
        totalBytes = 0
        startAt = Date()
        let t = session?.dataTask(with: url)
        tasks.append(t!)
        t?.resume()
    }

    private func startDownload() {
        guard !cancelled, let url = URL(string: downURL) else { finishIdle(); return }
        stage = .download
        tasks.removeAll()
        totalBytes = 0
        peakMbps = 0
        finishedCount = 0
        failedCount = 0
        lastSent.removeAll()
        lastError = nil
        startAt = Date()
        DispatchQueue.main.async { self.phase = .downloading; self.progress = 0; self.currentMbps = 0 }
        for _ in 0..<concurrency {
            let t = session?.dataTask(with: url)
            tasks.append(t!)
            t?.resume()
        }
    }

    private func startUpload() {
        guard !cancelled, let url = URL(string: upURL) else { finishIdle(); return }
        stage = .upload
        tasks.removeAll()
        totalBytes = 0
        peakMbps = 0
        finishedCount = 0
        failedCount = 0
        lastSent.removeAll()
        lastError = nil
        let payload = Data(count: Int(upChunk))
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        req.setValue("\(upChunk)", forHTTPHeaderField: "Content-Length")
        startAt = Date()
        DispatchQueue.main.async { self.phase = .uploading; self.progress = 0; self.currentMbps = 0 }
        for _ in 0..<concurrency {
            let t = session?.uploadTask(with: req, from: payload)
            tasks.append(t!)
            t?.resume()
        }
    }

    private func finishIdle() {
        teardown()
        DispatchQueue.main.async {
            self.phase = .idle
            self.progress = 0
        }
    }

    private func fail(_ message: String) {
        teardown()
        DispatchQueue.main.async {
            self.phase = .failed(message)
            self.progress = 0
        }
    }

    // MARK: delegate

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard stage == .download, !cancelled else { return }
        stateLock.lock()
        totalBytes += Int64(data.count)
        let total = totalBytes
        stateLock.unlock()
        updateSpeed(total: total, expected: downExpected)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didSendBodyData bytesSent: Int64, totalBytesSent: Int64, totalBytesExpectedToSend: Int64) {
        guard stage == .upload, !cancelled else { return }
        let id = task.taskIdentifier
        stateLock.lock()
        let prev = lastSent[id] ?? 0
        totalBytes += (totalBytesSent - prev)
        lastSent[id] = totalBytesSent
        let total = totalBytes
        stateLock.unlock()
        updateSpeed(total: total, expected: upExpected)
    }

    private func updateSpeed(total: Int64, expected: Int64) {
        guard let t0 = startAt else { return }
        let elapsed = Date().timeIntervalSince(t0)
        guard elapsed > 0.05 else { return }
        let mbps = Double(total) * 8 / 1_000_000 / elapsed
        if mbps > peakMbps { peakMbps = mbps }
        DispatchQueue.main.async {
            self.currentMbps = mbps
            self.progress = expected > 0 ? min(1, Double(total) / Double(expected)) : 0
        }
    }

    /// 阶段结果用「总字节 / 总耗时」的最终平均，不取进行中累计平均的峰值；
    /// 过滤字节缺失、耗时过短、NaN/Infinity 与物理上限脏数据。
    private func resultMbps(bytes: Int64, start: Date) -> Double? {
        let elapsed = Date().timeIntervalSince(start)
        guard elapsed >= 0.1, bytes > 0 else { return nil }
        var v = Double(bytes) * 8 / 1_000_000 / elapsed
        guard v.isFinite, v >= 0 else { return nil }
        if v > 10_000 { v = 10_000 }
        return v
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard !cancelled else { return }
        let http = (task.response as? HTTPURLResponse)?.statusCode
        switch stage {
        case .probe:
            let elapsed = Date().timeIntervalSince(startAt ?? Date())
            if error == nil, let http, http == 200 {
                latencySamples.append(elapsed)
            }
            latencyLeft -= 1
            if latencyLeft > 0 {
                startProbe()
            } else {
                let min = latencySamples.min()
                DispatchQueue.main.async { self.latencyMs = min.map { $0 * 1000 } }
                startDownload()
            }
        case .download, .upload:
            let httpOk = http == 200
            let ok = error == nil && httpOk
            stateLock.lock()
            if !ok {
                failedCount += 1
                if let e = error { lastError = e }
            }
            finishedCount += 1
            let finished = finishedCount
            let failed = failedCount
            let total = totalBytes
            let totalTaskCount = tasks.count
            let errText = lastError.map(nsErrorText)
            stateLock.unlock()
            guard finished >= totalTaskCount else { return }
            // 全部连接结束：全部失败才判定失败，部分成功则按成功贡献字节聚合
            if failed >= totalTaskCount {
                fail(errText ?? "服务器响应异常")
                return
            }
            let mb = resultMbps(bytes: total, start: startAt ?? Date())
            if stage == .download {
                DispatchQueue.main.async {
                    self.downloadMbps = mb
                    self.progress = 1
                }
                startUpload()
            } else {
                DispatchQueue.main.async {
                    self.uploadMbps = mb
                    self.progress = 1
                    self.phase = .done
                }
                teardown()
            }
        }
    }

    private func nsErrorText(_ error: Error) -> String {
        if let ue = error as? URLError {
            switch ue.code {
            case .notConnectedToInternet: return "无网络连接"
            case .timedOut: return "连接超时"
            case .cannotFindHost, .cannotConnectToHost: return "无法连接服务器"
            case .cancelled: return "已取消"
            default: return "网络错误"
            }
        }
        return "网络错误"
    }
}

/// 网速测试二级面板：下载 / 上传 / 延迟三行 + 开始/取消按钮，口径与其他侧面板一致
struct SpeedSidePanelView: View {
    @ObservedObject var model: PowerModel
    @ObservedObject var speed: SpeedTestManager
    @Environment(\.colorScheme) private var scheme

    private var isDark: Bool { scheme == .dark }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .center, spacing: 6) {
                Text("网速测试")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.secondary)
                Spacer(minLength: 8)
                Text(phaseHint)
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
            }
            Divider()

            speedRow(icon: "arrow.down.circle", label: "下载",
                     value: Self.mbps(speed.downloadMbps), active: speed.phase == .downloading)
            speedRow(icon: "arrow.up.circle", label: "上传",
                     value: Self.mbps(speed.uploadMbps), active: speed.phase == .uploading)
            speedRow(icon: "clock", label: "延迟",
                     value: Self.latency(speed.latencyMs), active: speed.phase == .latency)

            if speed.isTesting {
                ProgressView(value: speed.progress)
                    .controlSize(.small)
                Text(statusText)
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Button {
                if speed.isTesting { speed.cancel() } else { speed.start() }
            } label: {
                HStack {
                    Text(buttonTitle)
                    Spacer()
                }
                .frame(maxWidth: .infinity)
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(Capsule().fill(Color.primary.opacity(0.07)))
            }
            .buttonStyle(.plain)
            .noFocusEffect()
        }
        .padding(14)
        .frame(width: 330)
        .background(LiquidGlassBackground(strength: model.glassStrength))
    }

    private func speedRow(icon: String, label: String, value: String, active: Bool) -> some View {
        HStack(alignment: .center, spacing: 8) {
            Image(systemName: icon)
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(active ? Color.accentColor : Color.secondary)
                .frame(width: 20, height: 20)
                .background(RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(active ? Color.accentColor.opacity(isDark ? 0.22 : 0.15) : Color.primary.opacity(0.07)))
            Text(label)
                .font(.system(size: 11, design: .rounded))
            Spacer(minLength: 8)
            Text(value)
                .font(.system(size: 12, weight: .medium, design: .rounded))
                .foregroundStyle(.secondary)
                .monospacedDigit()
        }
    }

    private var phaseHint: String {
        switch speed.phase {
        case .idle: return "按需测速"
        case .latency: return "测量中"
        case .downloading: return "下载中"
        case .uploading: return "上传中"
        case .done: return "已完成"
        case .failed: return "失败"
        }
    }

    private var statusText: String {
        switch speed.phase {
        case .latency: return "正在测量延迟…"
        case .downloading: return "正在下载测速 · \(Self.mbps(speed.currentMbps))"
        case .uploading: return "正在上传测速 · \(Self.mbps(speed.currentMbps))"
        default: return ""
        }
    }

    private var buttonTitle: String {
        if speed.isTesting { return "取消" }
        if speed.downloadMbps != nil || speed.uploadMbps != nil { return "再次测速" }
        return "开始测速"
    }

    static func mbps(_ v: Double?) -> String {
        guard let v else { return "—" }
        if v >= 100 { return String(format: "%.0f Mbps", v) }
        return String(format: "%.1f Mbps", v)
    }

    static func latency(_ ms: Double?) -> String {
        guard let ms else { return "—" }
        return String(format: "%.0f ms", ms)
    }
}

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
private let manifestURLString = "https://4kqhmdv8xdwku.doubao.link/app/app_17kzgqj9j7k/latest.json"

struct RemoteRelease: Codable {
    let version: String
    let build: Int?
    let dmg: String
    let notes: String?
    let releasedAt: String?
}

func versionParts(_ s: String) -> [Int] {
    s.split(separator: ".").map { Int($0.trimmingCharacters(in: .whitespaces)) ?? 0 }
}

func versionNewer(_ remote: String, than local: String) -> Bool {
    let a = versionParts(remote)
    let b = versionParts(local)
    for i in 0..<max(a.count, b.count) {
        let x = i < a.count ? a[i] : 0
        let y = i < b.count ? b[i] : 0
        if x != y { return x > y }
    }
    return false
}

final class UpdateChecker {
    static let shared = UpdateChecker()
    private var task: URLSessionDataTask?

    enum UpdateError: Error { case invalidURL, badResponse }

    func check(completion: @escaping (Result<RemoteRelease, Error>) -> Void) {
        guard let url = URL(string: manifestURLString) else {
            completion(.failure(UpdateError.invalidURL)); return
        }
        var req = URLRequest(url: url)
        req.cachePolicy = .reloadIgnoringLocalCacheData
        req.timeoutInterval = 15
        task = URLSession.shared.dataTask(with: req) { data, _, error in
            DispatchQueue.main.async {
                if let error = error { completion(.failure(error)); return }
                guard let data = data,
                      let release = try? JSONDecoder().decode(RemoteRelease.self, from: data),
                      URL(string: release.dmg) != nil else {
                    completion(.failure(UpdateError.badResponse)); return
                }
                completion(.success(release))
            }
        }
        task?.resume()
    }
}

// MARK: - 一键下载覆盖

final class UpdateInstaller: NSObject, URLSessionDownloadDelegate {
    static let shared = UpdateInstaller()

    private static let appPath = "/Applications/小电表.app"
    private static let binaryName = "PowerBar"

    private var session: URLSession?
    private var release: RemoteRelease?
    private var loadingWindow: NSWindow?
    private var loadingLabel: NSTextField?
    private var bar: NSProgressIndicator?
    private var cancelButton: NSButton?
    private var running = false
    private var cancelled = false

    var isRunning: Bool { running }

    func begin(_ rel: RemoteRelease) {
        if running { return }
        running = true
        cancelled = false
        release = rel
        showLoading("正在下载 v\(rel.version)…")
        guard let url = URL(string: rel.dmg) else {
            fail("下载地址无效"); return
        }
        let cfg = URLSessionConfiguration.default
        cfg.timeoutIntervalForRequest = 30
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        let s = URLSession(configuration: cfg, delegate: self, delegateQueue: .main)
        session = s
        s.downloadTask(with: url).resume()
    }

    // MARK: 进度窗

    private func showLoading(_ text: String) {
        if loadingWindow == nil {
            let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 320, height: 132),
                             styleMask: [.borderless], backing: .buffered, defer: false)
            w.isOpaque = false
            w.backgroundColor = .clear
            w.hasShadow = true
            w.level = .modalPanel
            w.isReleasedWhenClosed = false

            let effect = NSVisualEffectView(frame: w.contentView?.bounds ?? .zero)
            effect.material = .hudWindow
            effect.blendingMode = .behindWindow
            effect.state = .active
            effect.wantsLayer = true
            effect.layer?.cornerRadius = 16
            effect.layer?.masksToBounds = true
            effect.autoresizingMask = [.width, .height]

            let label = NSTextField(labelWithString: text)
            label.font = .systemFont(ofSize: 13, weight: .medium)
            label.textColor = .labelColor
            label.frame = NSRect(x: 22, y: 84, width: 276, height: 20)
            label.autoresizingMask = [.width]

            let b = NSProgressIndicator(frame: NSRect(x: 22, y: 56, width: 276, height: 8))
            b.style = .bar
            b.isIndeterminate = false
            b.minValue = 0
            b.maxValue = 1
            b.doubleValue = 0
            b.controlSize = .small

            let cancel = NSButton(frame: NSRect(x: 214, y: 18, width: 84, height: 26))
            cancel.title = "取消"
            cancel.bezelStyle = .rounded
            cancel.controlSize = .small
            cancel.target = self
            cancel.action = #selector(cancelInstall)
            cancel.autoresizingMask = [.minXMargin]

            effect.addSubview(label)
            effect.addSubview(b)
            effect.addSubview(cancel)
            w.contentView = effect
            w.center()
            loadingWindow = w
            loadingLabel = label
            bar = b
            cancelButton = cancel
        }
        loadingLabel?.stringValue = text
        cancelButton?.isEnabled = true
        loadingWindow?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    private func closeLoading() {
        loadingWindow?.orderOut(nil)
        loadingWindow = nil
        loadingLabel = nil
        bar = nil
        cancelButton = nil
    }

    /// 取消下载：中止会话、关闭进度框，不弹失败提示
    @objc private func cancelInstall() {
        cancelled = true
        running = false
        session?.invalidateAndCancel()
        session = nil
        try? FileManager.default.removeItem(atPath: NSTemporaryDirectory() + "powerbar-update.dmg")
        closeLoading()
    }

    private func setProgress(_ v: Double) {
        bar?.doubleValue = max(0, min(1, v))
    }

    private func fail(_ message: String) {
        running = false
        cancelled = false
        session = nil
        closeLoading()
        let a = NSAlert()
        a.messageText = "更新失败"
        a.informativeText = message
        a.addButton(withTitle: "好")
        NSApp.activate(ignoringOtherApps: true)
        a.runModal()
    }

    // MARK: URLSession

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didWriteData bytesWritten: Int64, totalBytesWritten: Int64,
                    totalBytesExpectedToWrite: Int64) {
        guard totalBytesExpectedToWrite > 0 else { return }
        let p = Double(totalBytesWritten) / Double(totalBytesExpectedToWrite)
        setProgress(p)
        if let rel = release {
            loadingLabel?.stringValue = "正在下载 v\(rel.version)…  \(Int(p * 100))%"
        }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didFinishDownloadingTo location: URL) {
        let dmgPath = NSTemporaryDirectory() + "powerbar-update.dmg"
        try? FileManager.default.removeItem(atPath: dmgPath)
        do {
            try FileManager.default.moveItem(at: location, to: URL(fileURLWithPath: dmgPath))
        } catch {
            fail("保存安装包失败：\(error.localizedDescription)")
            return
        }
        loadingLabel?.stringValue = "正在校验安装包…"
        setProgress(1)
        install(dmgPath: dmgPath)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let error, running, !cancelled {
            fail("下载中断：\(error.localizedDescription)")
        }
    }

    // MARK: 覆盖安装

    @discardableResult
    private func runTool(_ path: String, _ args: [String]) -> Int32 {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = args
        do { try p.run() } catch { return -1 }
        p.waitUntilExit()
        return p.terminationStatus
    }

    private func install(dmgPath: String) {
        guard let rel = release else { return }
        let mountPoint = NSTemporaryDirectory() + "powerbar-update-mount"
        let stage = NSTemporaryDirectory() + "powerbar-update-app"

        try? FileManager.default.removeItem(atPath: mountPoint)
        try? FileManager.default.createDirectory(atPath: mountPoint, withIntermediateDirectories: true)
        try? FileManager.default.removeItem(atPath: stage)
        try? FileManager.default.createDirectory(atPath: stage, withIntermediateDirectories: true)

        // 进入解压/替换阶段后禁止取消，避免中途覆盖安装包
        cancelButton?.isEnabled = false
        loadingLabel?.stringValue = "正在解压安装包…"
        let st = runTool("/usr/bin/hdiutil", ["attach", "-nobrowse", "-quiet", "-mountpoint", mountPoint, dmgPath])
        guard st == 0 else {
            fail("无法挂载安装包（hdiutil \(st)）")
            return
        }

        let items = (try? FileManager.default.contentsOfDirectory(atPath: mountPoint)) ?? []
        guard let appName = items.first(where: { $0.hasSuffix(".app") }) else {
            runTool("/usr/bin/hdiutil", ["detach", mountPoint, "-quiet"])
            fail("安装包里没有找到 App")
            return
        }

        let srcApp = mountPoint + "/" + appName
        let stagedApp = stage + "/" + appName
        let copyStatus = runTool("/usr/bin/ditto", [srcApp, stagedApp])
        runTool("/usr/bin/hdiutil", ["detach", mountPoint, "-quiet"])
        guard copyStatus == 0 else {
            fail("复制安装包内容失败")
            return
        }

        // 校验解出来的版本号确实不低于当前版本
        let plistPath = stagedApp + "/Contents/Info.plist"
        let stagedVersion = (NSDictionary(contentsOfFile: plistPath)?["CFBundleShortVersionString"] as? String) ?? ""
        let currentVersion = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
        guard !stagedVersion.isEmpty, !versionNewer(currentVersion, than: stagedVersion) else {
            fail("安装包版本校验未通过（包内 v\(stagedVersion.isEmpty ? "未知" : stagedVersion)）")
            return
        }

        loadingLabel?.stringValue = "正在替换并重启…"
        let scriptPath = NSTemporaryDirectory() + "powerbar-update.sh"
        let script = """
        #!/bin/sh
        exec >>/tmp/powerbar-update.log 2>&1
        echo "=== 更新 $(date) ==="
        i=0
        while [ $i -lt 80 ]; do
          pgrep -f "\(Self.appPath)/Contents/MacOS/\(Self.binaryName)" >/dev/null || break
          sleep 0.25
          i=$((i+1))
        done
        rm -rf "\(Self.appPath).new"
        /usr/bin/ditto "\(stagedApp)" "\(Self.appPath).new" || { echo "复制失败"; exit 1; }
        rm -rf "\(Self.appPath)"
        mv "\(Self.appPath).new" "\(Self.appPath)" || exit 1
        /usr/bin/xattr -dr com.apple.quarantine "\(Self.appPath)" 2>/dev/null
        # 重新注册新包，避免 LaunchServices 仍指向被替换前的旧镜像
        /System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f -R -trusted "\(Self.appPath)" 2>/dev/null || true
        # 清掉旧小组件归档/快照缓存，强制 chronod 从新包重建时间线，不沿用旧归档层
        rm -rf "$HOME/Library/Containers/com.shaonian.powerbar.widget/Data/SystemData/com.apple.chrono" 2>/dev/null || true
        # 退出旧版小组件扩展与 chronod：覆盖安装后旧镜像驻留会把组件回退灰环占位，
        # 杀掉后 chronod 由 launchd 自动拉起，并从新包重建扩展会话与时间线。
        for pid in $(pgrep -f "PowerBarWidget.appex/Contents/MacOS" 2>/dev/null); do
          [ "$pid" != "$$" ] && kill -9 "$pid" 2>/dev/null
        done
        for pid in $(pgrep -f "ChronoCore.framework/Support/chronod" 2>/dev/null); do
          [ "$pid" != "$$" ] && kill -9 "$pid" 2>/dev/null
        done
        /usr/bin/open -a "\(Self.appPath)"
        rm -rf "\(stage)" "\(dmgPath)" "$0"
        exit 0
        """
        do {
            try script.write(to: URL(fileURLWithPath: scriptPath), atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: scriptPath)
        } catch {
            fail("写入更新脚本失败：\(error.localizedDescription)")
            return
        }

        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = [scriptPath]
        do {
            try p.run()
        } catch {
            fail("启动更新脚本失败：\(error.localizedDescription)")
            return
        }

        UserDefaults.standard.set(rel.version, forKey: "skippedUpdateVersion")
        // 让脚本接手：退出当前进程
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
            NSApp.terminate(nil)
        }
    }
}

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

final class AppDelegate: NSObject, NSApplicationDelegate {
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
    private var inputLockPopover: NSPopover!
    private var inputLockHost: NSHostingController<InputLockSidePanelView>!
    private var inputLockAnchor: NSView?
    private let inputLockManager = InputLockManager()
    private var cleanKeyboardPopover: NSPopover!
    private var cleanKeyboardHost: NSHostingController<KeyboardCleanSidePanelView>!
    private var cleanKeyboardAnchor: NSView?
    private let cleanKeyboardManager = KeyboardCleanManager()
    private let speedManager = SpeedTestManager()
    private let model = PowerModel()
    private var barOrder: [BarGroup] = BarGroup.load()
    private var appearanceObservation: NSKeyValueObservation?

    func applicationDidFinishLaunching(_ notification: Notification) {
        let others = NSRunningApplication.runningApplications(withBundleIdentifier: "com.shaonian.powerbar")
            .filter { $0 != NSRunningApplication.current }
        if !others.isEmpty {
            NSApp.terminate(nil)
            return
        }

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

        // 端口占用二级面板：从「端口占用」行右侧滑出
        portPopover = NSPopover()
        portPopover.behavior = .transient
        portHost = NSHostingController(rootView: makePortPanel())
        portPopover.contentViewController = portHost
        portHost.view.layoutSubtreeIfNeeded()
        portPopover.contentSize = portHost.view.fittingSize

        // 能耗二级面板：从对应菜单行右侧滑出
        powerPopover = NSPopover()
        powerPopover.behavior = .transient
        powerHost = NSHostingController(rootView: makeTopPanel())
        powerPopover.contentViewController = powerHost
        powerHost.view.layoutSubtreeIfNeeded()
        powerPopover.contentSize = powerHost.view.fittingSize

        // 磁盘活动二级面板：从「磁盘」行右侧滑出
        diskPopover = NSPopover()
        diskPopover.behavior = .transient
        diskHost = NSHostingController(rootView: makeDiskPanel())
        diskPopover.contentViewController = diskHost
        diskHost.view.layoutSubtreeIfNeeded()
        diskPopover.contentSize = diskHost.view.fittingSize

        // 网络活动二级面板：从「网络」行右侧滑出
        netPopover = NSPopover()
        netPopover.behavior = .transient
        netHost = NSHostingController(rootView: makeNetPanel())
        netPopover.contentViewController = netHost
        netHost.view.layoutSubtreeIfNeeded()
        netPopover.contentSize = netHost.view.fittingSize

        // 接口与设备二级面板：从「接口设备」行右侧滑出
        devicePopover = NSPopover()
        devicePopover.behavior = .transient
        deviceHost = NSHostingController(rootView: makeDevicePanel())
        devicePopover.contentViewController = deviceHost
        deviceHost.view.layoutSubtreeIfNeeded()
        devicePopover.contentSize = deviceHost.view.fittingSize

        // 网速测试二级面板：从「网速测试」行右侧滑出
        speedPopover = NSPopover()
        speedPopover.behavior = .transient
        speedHost = NSHostingController(rootView: makeSpeedPanel())
        speedPopover.contentViewController = speedHost
        speedHost.view.layoutSubtreeIfNeeded()
        speedPopover.contentSize = speedHost.view.fittingSize

        // 应用音量二级面板：从「应用音量」行右侧滑出
        volumePopover = NSPopover()
        volumePopover.behavior = .transient
        volumeHost = NSHostingController(rootView: makeVolumePanel())
        volumePopover.contentViewController = volumeHost
        volumeHost.view.layoutSubtreeIfNeeded()
        volumePopover.contentSize = volumeHost.view.fittingSize

        // 锁定输入法二级面板：从「锁定输入法」行右侧滑出
        inputLockPopover = NSPopover()
        inputLockPopover.behavior = .transient
        inputLockHost = NSHostingController(rootView: makeInputLockPanel())
        inputLockPopover.contentViewController = inputLockHost
        inputLockHost.view.layoutSubtreeIfNeeded()
        inputLockPopover.contentSize = inputLockHost.view.fittingSize

        // 清洁我的键盘二级面板：从「清洁我的键盘」行右侧滑出
        cleanKeyboardPopover = NSPopover()
        cleanKeyboardPopover.behavior = .transient
        cleanKeyboardHost = NSHostingController(rootView: makeCleanKeyboardPanel())
        cleanKeyboardPopover.contentViewController = cleanKeyboardHost
        cleanKeyboardHost.view.layoutSubtreeIfNeeded()
        cleanKeyboardPopover.contentSize = cleanKeyboardHost.view.fittingSize

        volumeEngine.start()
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
        model.pauseTimers()
    }

    @objc private func screenDidWake() {
        model.resumeTimers()
        updateStatusTitle()
    }

    @objc private func handleClick() {
        guard let event = NSApp.currentEvent else { return }
        if event.type == .rightMouseUp || event.modifierFlags.contains(.control) {
            showMenu()
        } else {
            togglePopover()
        }
    }

    // MARK: - 图标随外观切换

    @objc private func appearanceChanged() {
        updateAppIcon()
    }

    private func updateAppIcon() {
        // 保留空实现：图标交由 Assets.car 的 Aqua / DarkAqua 变体决定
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
            onToggleLogin: { [weak self] in self?.menuToggleLogin() },
            onCheckUpdate: { [weak self] in self?.checkUpdate(silent: false) },
            onAbout: { [weak self] in self?.menuAbout() },
            onQuit: { [weak self] in self?.menuQuit() },
            onResize: { [weak self] in self?.refitMenu() },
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
            onShowInputLock: { [weak self] in self?.toggleInputLockSide() },
            onInputLockAnchor: { [weak self] view in self?.inputLockAnchor = view },
            onShowCleanKeyboard: { [weak self] in self?.toggleCleanKeyboardSide() },
            onCleanKeyboardAnchor: { [weak self] view in self?.cleanKeyboardAnchor = view },
            onRefreshWidget: { [weak self] in self?.model.refreshWidget() },
            onToggleDevice: { [weak self] id in self?.model.toggleDeviceHidden(id) },
            onSetOrderScheme: { [weak self] raw in self?.model.setWidgetOrderScheme(raw) },
            onNewFile: { [weak self] kind in self?.menuNewFile(kind) }
        )
    }

    private func makePortPanel() -> PortSidePanelView {
        PortSidePanelView(model: model)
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
        SpeedSidePanelView(model: model, speed: speedManager)
    }

    private func makeVolumePanel() -> VolumeSidePanelView {
        VolumeSidePanelView(model: model, engine: volumeEngine)
    }

    private func makeInputLockPanel() -> InputLockSidePanelView {
        InputLockSidePanelView(model: model, manager: inputLockManager)
    }

    private func makeCleanKeyboardPanel() -> KeyboardCleanSidePanelView {
        KeyboardCleanSidePanelView(model: model, manager: cleanKeyboardManager)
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

    /// 应用音量二级面板：锚定在「应用音量」行右侧，再次点击收起
    private func toggleVolumeSide() {
        if volumePopover.isShown {
            volumePopover.performClose(nil)
            return
        }
        closeOtherSides(except: volumePopover)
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

    /// 关闭除指定面板外的其余二级浮层，保证同一时间只显示一个侧面板
    private func closeOtherSides(except active: NSPopover) {
        if portPopover !== active && portPopover.isShown { portPopover.performClose(nil) }
        if powerPopover !== active && powerPopover.isShown { powerPopover.performClose(nil) }
        if diskPopover !== active && diskPopover.isShown { diskPopover.performClose(nil) }
        if netPopover !== active && netPopover.isShown { netPopover.performClose(nil) }
        if devicePopover !== active && devicePopover.isShown { devicePopover.performClose(nil) }
        if speedPopover !== active && speedPopover.isShown { speedPopover.performClose(nil) }
        if volumePopover !== active && volumePopover.isShown { volumePopover.performClose(nil) }
        if inputLockPopover !== active && inputLockPopover.isShown { inputLockPopover.performClose(nil) }
        if cleanKeyboardPopover !== active && cleanKeyboardPopover.isShown { cleanKeyboardPopover.performClose(nil) }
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
        volumeEngine.stop()
        inputLockManager.stop()
        cleanKeyboardManager.stop()
    }

    @objc private func menuOpenDetail() { togglePopover() }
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

    @objc private func menuSetInterval(_ sender: NSMenuItem) {
        if let value = sender.representedObject as? Double {
            model.interval = value
            UserDefaults.standard.set(value, forKey: "refreshInterval")
        }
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
                } else {
                    self.promptUpdate(rel)
                }
            case .failure(let error):
                if !silent { self.showUpdateFail(error) }
            }
        }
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

    @objc private func menuToggleAutoUpdate() {
        model.autoUpdateEnabled.toggle()
    }

    private func openLoginItemsSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.LoginItems-Settings.extension") {
            NSWorkspace.shared.open(url)
        }
    }
}

// MARK: - 设备电量展示辅助

extension BatteryDevice {
    var levelText: String {
        level.map { "\($0)%" } ?? "--"
    }
}
