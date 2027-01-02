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
    /// 各 UDID 连续离线轮次计数（UDID → 未读到次数），超过阈值即从缓存剔除，避免长期离线设备拖慢每轮串行采集
    private static let defaultsStreakKey = "powerbar.iDeviceMissStreak"
    /// 连续多少轮未读到即剔除该缓存 UDID（每轮 120s，3 轮约 6 分钟宽限）
    private static let missLimit = 3
    /// 离线缓存的 UDID 不必每轮都探：comptest 6s + ideviceinfo 8s×2 串行下来，一个已拔线的设备
    /// 能把整轮采集拖到二十多秒。非实时枚举到的设备改成「最多每 5 分钟探一次」
    private static let staleProbeGap: TimeInterval = 300
    private static var lastStaleProbeAt: Date = .distantPast

    private static let logURL: URL = {
        let dir = NSHomeDirectory() + "/Library/Application Support/PowerBar"
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        return URL(fileURLWithPath: dir).appendingPathComponent("idevice.log")
    }()
    private static let rotatedLogURL = logURL.deletingLastPathComponent().appendingPathComponent("idevice.log.1")
    private static let maxLogBytes: UInt64 = 512 * 1024

    // MARK: - 采集入口

    static func collect() -> [BatteryDevice] {
        guard let binDir else {
            log("collect: binDir 为空")
            return []
        }

        let live = enumerateUDIDs(flag: "-n") + enumerateUDIDs(flag: "-l")
        let persisted = Set(UserDefaults.standard.stringArray(forKey: defaultsUDIDsKey) ?? [])
        let streak = UserDefaults.standard.dictionary(forKey: defaultsStreakKey) as? [String: Int] ?? [:]
        let liveSet = Set(live)
        // 实时枚举到的设备每轮必探；只在缓存里的（已拔线/离开 Wi-Fi）按 5 分钟节流探一次
        let stale = persisted.subtracting(liveSet)
        let now = Date()
        let probeStale = now.timeIntervalSince(lastStaleProbeAt) >= staleProbeGap
        if probeStale, !stale.isEmpty { lastStaleProbeAt = now }
        let candidates = liveSet.union(probeStale ? stale : [])

        var result: [BatteryDevice] = []
        var seen: Set<String> = []
        var enumerated = liveSet

        for udid in candidates {
            let isLive = liveSet.contains(udid)
            // 连接预热：让设备挂到 usbmuxd；同时拿到配对 Watch 的输出。
            // 只对实时枚举到的设备做：离线缓存设备没有会话可建，只会白等 6 秒超时
            let connectOut = isLive ? run(path: "\(binDir)/comptest", arguments: [udid], timeout: 6) : nil

            if let device = readDevice(udid: udid, binDir: binDir, enumerated: enumerated) {
                result.append(device)
                seen.insert(udid)
            }

            // 从 iPhone 侧读取配对的 Apple Watch
            if let connectOut {
                result.append(contentsOf: readWatch(udid: udid, binDir: binDir, connectOut: connectOut))
            }
        }

        // 离线衰减：本轮读到的 UDID 计数清零保留；未读到的累计，超阈值剔除；实时枚举到的设备重新纳入
        var nextPersisted: [String] = []
        var nextStreak: [String: Int] = [:]
        for udid in persisted {
            if seen.contains(udid) {
                nextPersisted.append(udid)
                nextStreak[udid] = 0
                continue
            }
            // 这一轮到底探没探它：实时枚举到的每轮都探；离线缓存只在节流窗口到点那一轮探。
            // 没探的轮次不该算 miss，否则节流反而会更快把还能回来的设备剔掉。
            let probed = liveSet.contains(udid) || probeStale
            guard probed else {
                nextPersisted.append(udid)
                nextStreak[udid] = streak[udid] ?? 0
                continue
            }
            let s = (streak[udid] ?? 0) + 1
            if s < missLimit {
                nextPersisted.append(udid)
                nextStreak[udid] = s
            } else {
                log("collect: 连续 \(missLimit) 轮离线，剔除缓存 UDID \(udid.prefix(8))")
            }
        }
        for udid in live where !seen.contains(udid) && !nextPersisted.contains(udid) {
            nextPersisted.append(udid)
            nextStreak[udid] = 0
        }
        UserDefaults.standard.set(nextPersisted, forKey: defaultsUDIDsKey)
        UserDefaults.standard.set(nextStreak, forKey: defaultsStreakKey)
        log("collect: live=\(Set(live)) persisted=\(persisted.count) kept=\(nextPersisted.count) result=\(result.map { "\($0.name)(\($0.kind.rawValue), \(String(describing: $0.level)))" })")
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
        task.executableURL = URL(fileURLWithPath: path)
        task.arguments = arguments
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
            log("run 失败: \(path) \(arguments) — \(error.localizedDescription)")
            return nil
        }
        // 超时兜底：同步轮询 deadline，超时强制终止；随后 waitUntilExit 回收进程与管道句柄，避免残留子进程
        let deadline = DispatchTime.now() + .seconds(timeout)
        while task.isRunning {
            if DispatchTime.now() > deadline { task.terminate(); break }
            Thread.sleep(forTimeInterval: 0.05)
        }
        task.waitUntilExit()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        return String(decoding: data, as: UTF8.self)
    }

    private static func log(_ message: String) {
        let line = "[\(Date())] \(message)\n"
        guard let data = line.data(using: .utf8) else { return }
        do {
            // 超 512KB 轮转保留一份 .1，避免只增不减
            if let size = fileSize(logURL), size + UInt64(data.count) > maxLogBytes {
                try? FileManager.default.removeItem(at: rotatedLogURL)
                if FileManager.default.fileExists(atPath: logURL.path) {
                    try FileManager.default.moveItem(at: logURL, to: rotatedLogURL)
                }
            }
            if FileManager.default.fileExists(atPath: logURL.path) {
                if let fh = try? FileHandle(forWritingTo: logURL) {
                    fh.seekToEndOfFile()
                    fh.write(data)
                    fh.closeFile()
                }
            } else {
                try data.write(to: logURL)
            }
        } catch {
            // 日志自身失败静默忽略，避免回写死循环
        }
    }

    private static func fileSize(_ url: URL) -> UInt64? {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let size = attrs[.size] as? NSNumber else { return nil }
        return UInt64(size.uint64Value)
    }
}
