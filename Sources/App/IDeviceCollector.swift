import Foundation

/// 通过捆绑的 libimobiledevice 读取 iPhone / iPad / 配对 Apple Watch 电量。
/// 仅在主 App（非沙盒）中运行；依赖 Resources/libimobiledevice 下的工具链。
enum IDeviceCollector {

    private static let binDir: String? = {
        Bundle.main.resourcePath?.appending("/libimobiledevice/bin")
    }()

    // MARK: - 采集入口

    static func collect() -> [BatteryDevice] {
        guard let binDir else { return [] }
        var result: [BatteryDevice] = []

        let udids = Set(enumerateUDIDs(flag: "-n") + enumerateUDIDs(flag: "-l"))
        for udid in udids {
            guard let device = readDevice(udid: udid, binDir: binDir) else { continue }
            result.append(device)
            // 从 iPhone 侧读取配对的 Apple Watch
            result.append(contentsOf: readWatch(udid: udid, binDir: binDir))
        }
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

    private static func readDevice(udid: String, binDir: String) -> BatteryDevice? {
        let info = run(path: "\(binDir)/ideviceinfo", arguments: ["-n", "-u", udid]) ?? ""
        let name = value(of: "DeviceName", in: info)
        let deviceClass = value(of: "DeviceClass", in: info)
        guard let name, !name.isEmpty else { return nil }

        let battery = run(path: "\(binDir)/ideviceinfo",
                          arguments: ["-n", "-u", udid, "-q", "com.apple.mobile.battery"]) ?? ""
        let level = Int(value(of: "BatteryCurrentCapacity", in: battery) ?? "")
        let charging = value(of: "BatteryIsCharging", in: battery) == "true"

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

    private static func readWatch(udid: String, binDir: String) -> [BatteryDevice] {
        guard let out = run(path: "\(binDir)/comptest", arguments: [udid]) else { return [] }
        let watchID = out.components(separatedBy: .newlines)
            .first(where: { $0.contains("Checking watch") })?
            .components(separatedBy: " ").last
        guard let watchID, !watchID.isEmpty else { return [] }

        let name = value(of: "DeviceName", in: out)
        let level = Int(value(of: "BatteryCurrentCapacity", in: out) ?? "")
        let charging = value(of: "BatteryIsCharging", in: out) == "true"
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

    private static func run(path: String, arguments: [String], timeout: Int = 12) -> String? {
        let task = Process()
        task.launchPath = path
        task.arguments = arguments
        let pipe = Pipe()
        task.standardOutput = pipe
        task.standardError = Pipe()

        DispatchQueue.global().asyncAfter(deadline: .now() + .seconds(timeout)) {
            if task.isRunning { task.terminate() }
        }
        do {
            try task.run()
        } catch {
            return nil
        }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        return String(decoding: data, as: UTF8.self)
    }
}
