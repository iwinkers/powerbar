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


// MARK: - 显示精度

enum DisplayPrecision: String {
    case oneDecimal
    case integer

    var numberFormat: String { self == .integer ? "%.0f" : "%.1f" }
    var title: String { self == .integer ? "个位数" : "一位小数" }
}

// MARK: - 硬盘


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



    // 格式化器在主线程视图路径串行使用，静态复用避免每次渲染新建 ByteCountFormatter / NumberFormatter
    private static let decimalByteFormatter: ByteCountFormatter = {
        let f = ByteCountFormatter()
        f.countStyle = .decimal
        f.includesUnit = true
        f.isAdaptive = false
        return f
    }()
    private static let binaryByteFormatter: ByteCountFormatter = {
        let f = ByteCountFormatter()
        f.countStyle = .binary
        f.isAdaptive = false
        return f
    }()
    private static let numberFormatter: NumberFormatter = {
        let f = NumberFormatter()
        f.numberStyle = .decimal
        return f
    }()

    static func format(_ bytes: Int64) -> String {
        decimalByteFormatter.allowedUnits = bytes >= 1_000_000_000 ? .useGB : .useMB
        return decimalByteFormatter.string(fromByteCount: bytes)
    }

    /// 大容量（TB / GB / MB 自适应）
    static func memoryString(_ bytes: UInt64) -> String {
        binaryByteFormatter.allowedUnits = bytes >= 1_099_511_627_776 ? .useTB : .useGB
        return binaryByteFormatter.string(fromByteCount: Int64(min(bytes, UInt64(Int64.max))))
    }

    static func size(_ bytes: UInt64) -> String {
        let value = Int64(min(bytes, UInt64(Int64.max)))
        if value >= 1_000_000_000_000 {
            decimalByteFormatter.allowedUnits = .useTB
        } else if value >= 1_000_000_000 {
            decimalByteFormatter.allowedUnits = .useGB
        } else {
            decimalByteFormatter.allowedUnits = .useMB
        }
        return decimalByteFormatter.string(fromByteCount: value)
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
        numberFormatter.string(from: NSNumber(value: value)) ?? "\(value)"
    }

}

// MARK: - 数据模型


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
        let errPipe = Pipe()
        process.standardOutput = pipe
        process.standardError = errPipe
        // stderr 独立并发读取，避免错误输出塞满管道缓冲区导致等待 stdout 死锁
        DispatchQueue.global(qos: .utility).async {
            _ = errPipe.fileHandleForReading.readDataToEndOfFile()
        }
        do { try process.run() } catch { return nil }
        // 6 秒超时兜底：system_profiler 偶发挂住时强制终止，避免永久卡住端口扫描队列
        let deadline = DispatchTime.now() + .seconds(6)
        while process.isRunning {
            if DispatchTime.now() > deadline { process.terminate(); break }
            Thread.sleep(forTimeInterval: 0.05)
        }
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
        let errPipe = Pipe()
        process.standardOutput = pipe
        process.standardError = errPipe
        // stderr 独立并发读取，避免错误输出塞满管道缓冲区导致等待 stdout 死锁
        DispatchQueue.global(qos: .utility).async {
            _ = errPipe.fileHandleForReading.readDataToEndOfFile()
        }
        do { try process.run() } catch { return [] }
        // 5 秒超时兜底：超时强制终止，避免 ioreg 挂住卡住扫描队列
        let deadline = DispatchTime.now() + .seconds(5)
        while process.isRunning {
            if DispatchTime.now() > deadline { process.terminate(); break }
            Thread.sleep(forTimeInterval: 0.05)
        }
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
        let outPipe = Pipe()
        let errPipe = Pipe()
        process.standardOutput = outPipe
        process.standardError = errPipe
        // stderr 独立并发读取，避免错误输出塞满管道缓冲区导致 waitUntilExit 死锁
        DispatchQueue.global(qos: .utility).async {
            _ = errPipe.fileHandleForReading.readDataToEndOfFile()
        }
        do { try process.run() } catch { return "" }
        // 5 秒超时兜底，超时强制终止，避免子进程挂住把采集队列永久卡住
        let deadline = DispatchTime.now() + 5
        while process.isRunning {
            if DispatchTime.now() > deadline { process.terminate(); break }
            Thread.sleep(forTimeInterval: 0.05)
        }
        process.waitUntilExit()
        let data = outPipe.fileHandleForReading.readDataToEndOfFile()
        return String(decoding: data, as: UTF8.self)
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


/// 监听端口分组行：同一应用（解析后的名称/图标/兜底符号）聚合到一组，端口号升序排列；优先取所属 App 本地化中文名，无 bundle 的系统进程回退进程名
struct NetPortRow: Identifiable {
    let id: String          // 分组键：名称 + 兜底符号
    let name: String
    let icon: NSImage?
    /// icon 为空时回退的 SF Symbol 名称
    let symbol: String?
    let ports: [Int]
    /// 该行全部监听进程 PID
    let pids: [Int32]
    /// 其中可正常退出的第三方 App 运行实例 PID（系统守护、自家进程不在内）
    let appPids: [Int32]

    /// 是否允许在面板上提供「停用/退出」操作：仅第三方用户态 App 可停止
    var stoppable: Bool { !appPids.isEmpty }

    private struct Resolved {
        let name: String
        let icon: NSImage?
        let symbol: String?
        let port: Int
        let pid: Int32
        /// 归属的可停止第三方 App 实例 PID 集合（宿主主 App + 包内 helper）；空表示不可停止
        let stopPids: [Int32]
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
            let stop = stopPids(forPid: it.pid, execPath: it.execPath, args: it.args,
                                proc: proc, appByPid: appByPid)
            resolved.append(Resolved(name: r.name, icon: r.icon, symbol: r.symbol, port: it.port,
                                     pid: Int32(it.pid), stopPids: stop))
        }

        // 按应用聚合：同名同兜底符号归为一组；图标取首个非空
        var groups: [String: (name: String, icon: NSImage?, symbol: String?, ports: [Int],
                              pids: [Int32], appPids: [Int32])] = [:]
        var order: [String] = []
        for r in resolved {
            let key = "\(r.name)|\(r.symbol ?? "")"
            if groups[key] == nil {
                groups[key] = (r.name, r.icon, r.symbol, [], [], [])
                order.append(key)
            }
            groups[key]!.ports.append(r.port)
            groups[key]!.pids.append(r.pid)
            for sp in r.stopPids where !groups[key]!.appPids.contains(sp) {
                groups[key]!.appPids.append(sp)
            }
            if groups[key]!.icon == nil, let ic = r.icon {
                groups[key]!.icon = ic
            }
        }

        return order.map { key in
            let g = groups[key]!
            return NetPortRow(id: key, name: g.name, icon: g.icon, symbol: g.symbol,
                              ports: g.ports.sorted(),
                              pids: g.pids, appPids: g.appPids)
        }
    }

    /// 返回可停止该进程归属的第三方 App 实例 PID 集合（宿主主 App + 包内 helper）；系统守护、自家进程返回空
    private static func stopPids(forPid pid: Int, execPath: String, args: String,
                                 proc: [Int: NetPortProbe.ProcInfo],
                                 appByPid: [Int32: NSRunningApplication]) -> [Int32] {
        guard pid > 0 else { return [] }
        // 1. 直接命中运行中的 GUI 实例
        if let app = appByPid[Int32(pid)] {
            guard let bid = app.bundleIdentifier, !bid.isEmpty else { return [] }
            if bid == Bundle.main.bundleIdentifier { return [] }
            if isSystemAppPath(app.bundleURL?.path ?? "") { return [] }
            return [Int32(pid)]
        }
        // 2. 包内 helper / 插件（不在 runningApplications）：从可执行路径/命令行追溯外层归属 .app
        let text = execPath + " " + args
        guard let outer = outermostAppBundle(in: text), !isSystemAppPath(outer) else { return [] }
        if outer == Bundle.main.bundleURL.path { return [] }
        var result: [Int32] = []
        for app in appByPid.values {
            if app.bundleURL?.path == outer {
                result.append(app.processIdentifier)
                break
            }
        }
        result.append(Int32(pid))
        return result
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
