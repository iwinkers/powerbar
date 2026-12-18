import Foundation

/// 一个被监控设备的电量快照
struct BatteryDevice: Codable, Identifiable, Equatable {
    enum Kind: String, Codable {
        case mac            // 本机电池 / 另一台 Mac
        case keyboard       // 键盘
        case mouse          // 鼠标
        case trackpad       // 触控板
        case headset        // 耳机 / 头戴
        case phone          // iPhone
        case pad            // iPad
        case watch          // Apple Watch
        case other
    }

    let id: String          // 稳定标识（串口 / 地址 / 固定名）
    var name: String
    var kind: Kind
    var level: Int?         // 0...100，nil 表示读不到
    var isCharging: Bool
    var transport: String   // Bluetooth / USB / BLE / Built-in / 局域网
    var updatedAt: Date
}

/// 主 App 写入、Widget 读取的整份快照
struct BatterySnapshot: Codable, Equatable {
    var devices: [BatteryDevice]
    var updatedAt: Date
}

enum SharedStore {
    /// Widget appex 的 bundle id；个人免费团队无法申请 App Group，
    /// 快照落到 appex 自身容器 Documents，沙盒进程读自己容器默认放行。
    static let widgetBundleID = "com.shaonian.powerbar.widget"

    /// 应用本地留档目录（Application Support）
    static let dirPath = NSHomeDirectory() + "/Library/Application Support/PowerBar"

    /// Widget 容器内快照：主 App（非沙盒）写入，沙盒 Appex 读取
    static var containerDocsURL: URL {
        URL(fileURLWithPath: NSHomeDirectory())
            .appendingPathComponent("Library/Containers/\(widgetBundleID)/Data/Documents")
            .appendingPathComponent("snapshot.json")
    }

    /// 主 App 本地备份
    static var snapshotURL: URL {
        URL(fileURLWithPath: dirPath).appendingPathComponent("snapshot.json")
    }

    static func load() -> BatterySnapshot? {
        if let data = try? Data(contentsOf: containerDocsURL),
           let snap = try? JSONDecoder().decode(BatterySnapshot.self, from: data) {
            return snap
        }
        if let data = try? Data(contentsOf: snapshotURL),
           let snap = try? JSONDecoder().decode(BatterySnapshot.self, from: data) {
            return snap
        }
        return nil
    }

    static func save(_ snapshot: BatterySnapshot) {
        let encoder = JSONEncoder()
        guard let data = try? encoder.encode(snapshot) else { return }
        try? FileManager.default.createDirectory(at: containerDocsURL.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        try? data.write(to: containerDocsURL, options: .atomic)
        try? FileManager.default.createDirectory(atPath: dirPath, withIntermediateDirectories: true)
        try? data.write(to: snapshotURL, options: .atomic)
    }
}
