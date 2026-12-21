import Foundation

/// 通过捆绑的 libimobiledevice 读取 iPhone / iPad / 配对 Apple Watch 电量。
/// 仅在主 App（非沙盒）中运行；依赖 Resources/libimobiledevice 下的工具链。
///
/// 机制说明：走 Wi-Fi 配对的 iOS 设备，在 usbmuxd 里不会一开始就出现在实时枚举中，
/// 需要先用一个“等待并建立会话”的连接（comptest）把设备挂到 usbmuxd 上，
/// 之后 `idevice_id` / `ideviceinfo` 才能读到。因此采集流程为：
/// 1. 汇总候选 UDID：实时枚举 ∪ 历史缓存；
/// 2. 对每个候选先做一次连接预热（comptest，有超时），再读设备信息与电量；
/// 3. 本次读到的 UDID 持久化，下次刷新继续按缓存直连。
enum IDeviceCollector {

    private static let binDir: String? = {
        Bundle.main.resourcePath?.appending("/libimobiledevice/bin")
    }()

    private static let defaultsUDIDsKey = "powerbar.knownIDeviceUDIDs"

    private static let logURL: URL = {
        let dir = NSHomeDirectory() + "/Library/Application Support/PowerBar"
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        return URL(fileURLWithPath: dir).appendingPathComponent("idevice.log")
    }()

    // MARK: - 采集入口

    static func collect() -> [BatteryDevice] {
        guard let binDir else {
            log("collect: binDir 为空")
            return []
        }

        let live = enumerateUDIDs(flag: "-n") + enumerateUDIDs(flag: "-l")
        let persisted = Set(UserDefaults.standard.stringArray(forKey: defaultsUDIDsKey) ?? [])
        let candidates = Set(live).union(persisted)

        var result: [BatteryDevice] = []
        var learned: [String] = []

        for udid in candidates {
            // 连接预热：让设备挂到 usbmuxd；同时拿到配对 Watch 的输出
            let connectOut = run(path: "\(binDir)/comptest", arguments: [udid], timeout: 6)

            // 重新枚举，预热后设备可能才出现
            let enumerated = Set(enumerateUDIDs(flag: "-n") + enumerateUDIDs(flag: "-l"))
            if let device = readDevice(udid: udid, binDir: binDir, enumerated: enumerated) {
                result.append(device)
                learned.append(udid)
            }

            // 从 iPhone 侧读取配对的 Apple Watch
            if let connectOut {
                result.append(contentsOf: readWatch(udid: udid, binDir: binDir, connectOut: connectOut))
            }
        }

        UserDefaults.standard.set(Array(persisted.union(learned)), forKey: defaultsUDIDsKey)
        log("collect: live=\(Set(live)) persisted=\(persisted.count) learned=\(learned) result=\(result.map { "\($0.name)(\($0.kind.rawValue), \(String(describing: $0.level)))" })")
        return result
    }

    // MARK: - 枚举设备

    private static func enumerateUDIDs(flag: String) -> [String] {
        guard let binDir else { return [] }
        guard let out = run(path: "\(binDir)/idevice_id", arguments: [flag]) else { return [] }
        return out.components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && $0 != "-n" && $0 != "-l" }
    }

    // MARK: - 读 iPhone / iPad

    private static func readDevice(udid: String, binDir: String, enumerated: Set<String>) -> BatteryDevice? {
        let info = run(path: "\(binDir)/ideviceinfo", arguments: ["-n", "-u", udid]) ?? ""
        let name = value(of: "DeviceName", in: info)
        let deviceClass = value(of: "DeviceClass", in: info)
        guard let name, !name.isEmpty else {
            // 设备未在当前枚举里时，记录为离线占位，避免从缓存里彻底消失
            if enumerated.contains(udid) { log("readDevice \(udid.prefix(8)): 无 DeviceName") }
            return nil
        }

        let battery = run(path: "\(binDir)/ideviceinfo",
                          arguments: ["-n", "-u", udid, "-q", "com.apple.mobile.battery"]) ?? ""
        let level = Int(value(of: "BatteryCurrentCapacity", in: battery) ?? "")
        let charging = chargingState(battery: battery)

        let kind: BatteryDevice.Kind
        switch deviceClass {
        case "iPhone": kind = .phone
        case "iPad": kind = .pad
        case "Watch": kind = .watch
        default: kind = .other
        }

        return BatteryDevice(
            id: udid,
            name: name,
            kind: kind,
            level: level,
            isCharging: charging,
            transport: "USB / 网络",
            updatedAt: Date())
    }

    // MARK: - 读配对 Watch（经 iPhone 通道）

    private static func readWatch(udid: String, binDir: String, connectOut: String) -> [BatteryDevice] {
        let watchID = connectOut.components(separatedBy: .newlines)
            .first(where: { $0.contains("Checking watch") })?
            .components(separatedBy: " ").last
        guard let watchID, !watchID.isEmpty else { return [] }

        let name = value(of: "DeviceName", in: connectOut)
        let level = Int(value(of: "BatteryCurrentCapacity", in: connectOut) ?? "")
        let charging = chargingState(battery: connectOut)
        guard let name, !name.isEmpty else { return [] }

        return [BatteryDevice(
            id: watchID,
            name: name,
            kind: .watch,
            level: level,
            isCharging: charging,
            transport: "经 \(udid.prefix(8))",
            updatedAt: Date())]
    }

    // MARK: - 工具

    private static func value(of key: String, in text: String) -> String? {
        let line = text.components(separatedBy: .newlines)
            .first(where: { $0.hasPrefix("\(key):") })
        return line?.components(separatedBy: ": ").dropFirst().joined(separator: ": ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// 充电判定：`BatteryIsCharging` / `IsCharging` / `ExternalConnected` 任一为 true 即视为充电中。
    /// 说明：iOS 在涓流补电或优化充电阶段，`BatteryIsCharging` 可能为 false，只要线已连接（ExternalConnected）
    /// 系统状态栏仍显示充电闪电，因此把线连接也纳入充电态，避免小组件漏显充电状态。
    private static func chargingState(battery: String) -> Bool {
        let keys = ["BatteryIsCharging", "IsCharging", "ExternalConnected"]
        return keys.contains { value(of: $0, in: battery) == "true" }
    }

    private static func run(path: String, arguments: [String], timeout: Int = 8) -> String? {
        let task = Process()
        task.launchPath = path
        task.arguments = arguments
        let pipe = Pipe()
        let errPipe = Pipe()
        task.standardOutput = pipe
        task.standardError = errPipe

        DispatchQueue.global().asyncAfter(deadline: .now() + .seconds(timeout)) {
            if task.isRunning { task.terminate() }
        }
        do {
            try task.run()
        } catch {
            log("run 失败: \(path) \(arguments) — \(error.localizedDescription)")
            return nil
        }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        _ = errPipe.fileHandleForReading.readDataToEndOfFile()
        return String(decoding: data, as: UTF8.self)
    }

    private static func log(_ message: String) {
        let line = "[\(Date())] \(message)\n"
        guard let data = line.data(using: .utf8) else { return }
        if FileManager.default.fileExists(atPath: logURL.path) {
            if let fh = try? FileHandle(forWritingTo: logURL) {
                fh.seekToEndOfFile()
                fh.write(data)
                fh.closeFile()
            }
        } else {
            try? data.write(to: logURL)
        }
    }
}
