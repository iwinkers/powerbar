import Foundation
import IOKit
import IOBluetooth

/// 采集本机与外设电量：内置电池、IOKit 可见 HID 外设、局域网内另一台 Mac。
/// Apple 移动设备（iPhone / iPad / Watch）见 IDeviceCollector。
enum BatteryCollector {

    /// 采集当前全部可读设备电量
    static func collect() -> [BatteryDevice] {
        let btNames = btDisplayNameMap()
        let hid = readHIDAccessories(btNames: btNames)
        let accps = AccpsCollector.collect()

        // 同名合并：pmset 通道读到电量后，覆盖 HID 注册表里读不到电量的空壳；
        // 标识沿用 HID 条目，保证快照连续性。改名后名称可能不一致，先用 VID-PID 兜底匹配。
        var byName: [String: BatteryDevice] = [:]
        var byVidPid: [String: BatteryDevice] = [:]
        for device in hid {
            byName[normalizeName(device.name)] = device
            if let v = device.vendorID, let p = device.productID {
                byVidPid["\(v)-\(p)"] = device
            }
        }
        for accpsDevice in accps {
            var match = byName[normalizeName(accpsDevice.name)]
            if match == nil, let v = accpsDevice.vendorID, let p = accpsDevice.productID {
                match = byVidPid["\(v)-\(p)"]
            }
            if let existing = match {
                var merged = existing
                if let level = accpsDevice.level { merged.level = level }
                merged.isCharging = accpsDevice.isCharging
                byName[normalizeName(merged.name)] = merged
                if let v = merged.vendorID, let p = merged.productID {
                    byVidPid["\(v)-\(p)"] = merged
                }
            } else {
                byName[normalizeName(accpsDevice.name)] = accpsDevice
            }
        }

        return readBuiltinBattery() + Array(byName.values) + IDeviceCollector.collect() + readRemoteDevice()
    }

    /// 系统蓝牙设置里的重命名显示名：MAC 地址（小写）→ 显示名。
    private static func btDisplayNameMap() -> [String: String] {
        guard let devices = IOBluetoothDevice.pairedDevices() as? [IOBluetoothDevice] else { return [:] }
        var map: [String: String] = [:]
        for d in devices {
            guard let addr = d.addressString?.lowercased(),
                  let name = d.name, !name.isEmpty else { continue }
            map[addr] = name
        }
        return map
    }

    /// 名称归一化：小写并去掉非字母数字字符，用于跨采集器同名匹配（空格 / 连字符差异忽略）。
    private static func normalizeName(_ name: String) -> String {
        name.lowercased().components(separatedBy: CharacterSet.alphanumerics.inverted).joined()
    }

    /// 读取局域网内另一台 Mac（MacBook）推送过来的电量。
    /// remote.json 由本机接收服务写入；超过 5 分钟未更新视为离线（--）。
    static func readRemoteDevice() -> [BatteryDevice] {
        let url = URL(fileURLWithPath: dirPath).appendingPathComponent("remote.json")
        guard let data = try? Data(contentsOf: url),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [] }
        guard let name = obj["name"] as? String, !name.isEmpty else { return [] }

        var level = obj["level"] as? Int
        let charging = obj["isCharging"] as? Bool ?? false
        if let ts = obj["updatedAt"] as? String,
           let date = Self.isoFormatter.date(from: ts),
           Date().timeIntervalSince(date) > 300 {
            level = nil
        }
        return [BatteryDevice(
            id: "remote-macbook",
            name: name,
            kind: .mac,
            level: level,
            isCharging: charging,
            transport: "局域网",
            updatedAt: Date())]
    }

    private static var dirPath: String {
        NSHomeDirectory() + "/Library/Application Support/PowerBar"
    }

    private static let isoFormatter = ISO8601DateFormatter()

    // MARK: - 本机内置电池

    static func readBuiltinBattery() -> [BatteryDevice] {
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault,
                                           IOServiceMatching("AppleSmartBattery"),
                                           &iterator) == KERN_SUCCESS else { return [] }
        defer { IOObjectRelease(iterator) }

        var result: [BatteryDevice] = []
        var entry = IOIteratorNext(iterator)
        while entry != 0 {
            let dict = props(entry)
            IOObjectRelease(entry)
            let current = dict["CurrentCapacity"] as? Int
            let max = dict["MaxCapacity"] as? Int
            // 充电态兼容 IsCharging 与 ExternalConnected：涓流/满电阶段 IsCharging 可能为 No，
            // 只要外接电源已连接即按充电态显示，避免漏显闪电。
            let charging = (dict["IsCharging"] as? Bool) ?? false
                || (dict["ExternalConnected"] as? Bool) ?? false
            let level: Int? = {
                guard let current, let max, max > 0 else { return current }
                return Int((Double(current) / Double(max) * 100).rounded())
            }()
            // 无内置电池的 Mac mini 等 CurrentCapacity=0，不展示空壳
            if let level, (max ?? 0) > 0 {
                result.append(BatteryDevice(
                    id: "builtin-battery",
                    name: "本机电池",
                    kind: .mac,
                    level: level,
                    isCharging: charging,
                    transport: "Built-in",
                    updatedAt: Date()))
            }
            entry = IOIteratorNext(iterator)
        }
        return result
    }

    // MARK: - HID 外设（键盘 / 鼠标 / 触控板 / 耳机）

    private static let batteryKeys = [
        "BatteryPercent", "BatteryPercentKey", "BatteryLevel",
        "batteryPercent", "BatteryPercentRemaining", "DeviceBatteryPercent"
    ]

    static func readHIDAccessories(btNames: [String: String] = [:]) -> [BatteryDevice] {
        var result: [BatteryDevice] = []
        let matchClasses = ["IOHIDDevice", "AppleBluetoothHIDDevice", "AppleUserHIDEventDriver"]
        for cls in matchClasses {
            var iterator: io_iterator_t = 0
            guard IOServiceGetMatchingServices(kIOMainPortDefault,
                                              IOServiceMatching(cls),
                                              &iterator) == KERN_SUCCESS else { continue }
            var entry = IOIteratorNext(iterator)
            while entry != 0 {
                if let dev = makeDevice(entry, btNames: btNames) { result.append(dev) }
                IOObjectRelease(entry)
                entry = IOIteratorNext(iterator)
            }
            IOObjectRelease(iterator)
        }
        // 去重：按 id
        var seen = Set<String>()
        return result.filter { seen.insert($0.id).inserted }
    }

    private static func makeDevice(_ entry: io_registry_entry_t, btNames: [String: String]) -> BatteryDevice? {
        let dict = props(entry)
        guard let product = dict["Product"] as? String, !product.isEmpty else { return nil }

        let transport = dict["Transport"] as? String ?? "Unknown"
        let usagePage = dict["PrimaryUsagePage"] as? Int ?? -1
        let usage = dict["PrimaryUsage"] as? Int ?? -1
        // 只保留通用桌面页（UsagePage 1）的键盘/鼠标/触控板；丢弃音频页、厂商/内部页与内部节点。
        guard usagePage == 1 else { return nil }
        let kind = classify(page: usagePage, usage: usage, name: product)

        var level: Int?
        for key in batteryKeys {
            if let v = dict[key] as? Int { level = v; break }
            if let v = dict[key] as? Double { level = Int(v.rounded()); break }
        }
        let serial = dict["SerialNumber"] as? String
        let vendor = dict["VendorID"] as? Int ?? 0
        let productId = dict["ProductID"] as? Int
        let address = (dict["DeviceAddress"] as? String)?.lowercased()
        // 优先用系统蓝牙设置里的重命名显示名，回退到 HID 原始产品名
        let displayName = address.flatMap { btNames[$0] } ?? product
        let id = serial ?? "\(transport)-\(vendor)-\(product)"

        return BatteryDevice(
            id: id,
            name: displayName,
            kind: kind,
            level: level,
            isCharging: false,
            transport: transport,
            vendorID: vendor,
            productID: productId,
            updatedAt: Date())
    }

    private static func classify(page: Int, usage: Int, name: String) -> BatteryDevice.Kind {
        if page == 1 {
            switch usage {
            case 6: return .keyboard
            case 2: return .mouse
            case 3, 4: return .trackpad
            default: break
            }
        }
        if name.lowercased().contains("mouse") || name.contains("鼠标") { return .mouse }
        if name.lowercased().contains("keyboard") || name.contains("键盘") { return .keyboard }
        if name.lowercased().contains("trackpad") || name.contains("触控板") { return .trackpad }
        if name.lowercased().contains("head") || name.lowercased().contains("airpod") || name.contains("耳机") { return .headset }
        return .other
    }

    // MARK: - 工具

    private static func props(_ entry: io_registry_entry_t) -> [String: Any] {
        var cf: Unmanaged<CFMutableDictionary>?
        guard IORegistryEntryCreateCFProperties(entry, &cf, kCFAllocatorDefault, 0) == KERN_SUCCESS,
              let dict = cf?.takeRetainedValue() as? [String: Any] else { return [:] }
        return dict
    }
}
