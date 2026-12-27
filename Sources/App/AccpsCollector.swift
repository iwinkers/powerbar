import Foundation

/// 通过 `pmset -g accps -xml` 读取已连接蓝牙 / 无线键鼠等外设电量。
///
/// 说明：macOS 会把已配对外设的电量汇总进 pmset 的 accessory 电源源；
/// IOKit 注册表对部分第三方 BLE 键鼠不暴露 BatteryPercent，CoreBluetooth 中心
/// 又被系统蓝牙栈独占，因此这里改走 pmset 通道，不申请蓝牙权限。
enum AccpsCollector {

    static func collect() -> [BatteryDevice] {
        guard let output = runPmset() else { return [] }
        var result: [BatteryDevice] = []

        // 输出可能由多段 XML plist 拼接而成，逐段解析。
        let chunks = output.components(separatedBy: "<?xml")
        for chunk in chunks {
            let trimmed = chunk.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let xml = "<?xml" + chunk
            guard let data = xml.data(using: .utf8),
                  let dict = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else { continue }
            guard let name = dict["Name"] as? String, !name.isEmpty,
                  let capacity = dict["Current Capacity"] as? Int else { continue }

            let maxCapacity = dict["Max Capacity"] as? Int
            let level: Int? = {
                if let max = maxCapacity, max > 0 {
                    return Int((Double(capacity) / Double(max) * 100).rounded())
                }
                return capacity
            }()

            let category = dict["Accessory Category"] as? String ?? ""
            let vendorId = dict["Vendor ID"] as? Int
            let productId = dict["Product ID"] as? Int
            let transport = dict["Transport Type"] as? String ?? "Bluetooth"
            let accessoryId = dict["Accessory Identifier"] as? String ?? name

            let charging: Bool = Self.charging(dict: dict)

            result.append(BatteryDevice(
                id: "accps-\(accessoryId)",
                name: name,
                kind: Self.kind(category: category, name: name),
                level: level,
                isCharging: charging,
                transport: transport,
                vendorID: vendorId,
                productID: productId,
                updatedAt: Date()))
            _ = vendorId
            _ = productId
        }
        return result
    }

    /// 充电判定：兼容布尔 / 数值型充电标志与电源状态字符串，避免某一通道字段缺省时漏显充电态。
    private static func charging(dict: [String: Any]) -> Bool {
        for key in ["Is Charging", "Charging", "External Connected", "ExternalConnected"] {
            if let flag = dict[key] as? Bool { return flag }
            if let num = dict[key] as? Int, num != 0 { return true }
            if let num = dict[key] as? Double, num != 0 { return true }
        }
        if let state = dict["Power Source State"] as? String {
            let s = state.lowercased()
            return s == "ac power" || s == "charging" || s == "acpower"
        }
        return false
    }

    private static func kind(category: String, name: String) -> BatteryDevice.Kind {
        let lower = (category + " " + name).lowercased()
        if name.lowercased().contains("keyboard") || name.contains("键盘") || category.lowercased().contains("keyboard") { return .keyboard }
        if name.lowercased().contains("mouse") || name.contains("鼠标") || category.lowercased().contains("mouse") { return .mouse }
        if lower.contains("headset") || lower.contains("airpod") || lower.contains("audio") || name.contains("耳机") { return .headset }
        return .other
    }

    private static func runPmset() -> String? {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/pmset")
        task.arguments = ["-g", "accps", "-xml"]
        let pipe = Pipe()
        let errPipe = Pipe()
        task.standardOutput = pipe
        task.standardError = errPipe
        // stderr 独立并发读取，避免错误输出塞满管道缓冲区导致等待 stdout 死锁
        DispatchQueue.global(qos: .utility).async {
            _ = errPipe.fileHandleForReading.readDataToEndOfFile()
        }
        do {
            try task.run()
        } catch {
            return nil
        }
        // 6 秒超时兜底：超时强制终止，避免 pmset 挂住把采集队列永久卡住
        let deadline = DispatchTime.now() + .seconds(6)
        while task.isRunning {
            if DispatchTime.now() > deadline { task.terminate(); break }
            Thread.sleep(forTimeInterval: 0.05)
        }
        // 等待进程退出并回收句柄，避免残留子进程与管道未释放
        task.waitUntilExit()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        return String(decoding: data, as: UTF8.self)
    }
}
