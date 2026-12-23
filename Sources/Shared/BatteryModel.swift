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
    var vendorID: Int?      // USB / Bluetooth 厂商 ID，用于跨采集器合并
    var productID: Int?    // 产品 ID，用于跨采集器合并
    var updatedAt: Date
}

extension BatteryDevice.Kind {
    var symbol: String {
        switch self {
        case .mac: return "laptopcomputer"
        case .keyboard: return "keyboard"
        case .mouse: return "magicmouse"
        case .trackpad: return "rectangle.split.2x1"
        case .headset: return "headphones"
        case .phone: return "iphone"
        case .pad: return "ipad"
        case .watch: return "applewatch"
        case .other: return "questionmark"
        }
    }
}

/// 整份电量快照（本地备份，供 App 被系统回收后恢复上次电量）
struct BatterySnapshot: Codable, Equatable {
    var devices: [BatteryDevice]
    var updatedAt: Date
}

enum SharedStore {
    static let mainBundleID = "com.shaonian.powerbar"

    /// 本地备份目录（Application Support）
    static let backupDir = NSHomeDirectory() + "/Library/Application Support/PowerBar"

    /// 本地备份快照
    static var snapshotURL: URL {
        URL(fileURLWithPath: backupDir).appendingPathComponent("snapshot.json")
    }

    static func load() -> BatterySnapshot? {
        if let data = try? Data(contentsOf: snapshotURL),
           let snap = try? JSONDecoder().decode(BatterySnapshot.self, from: data) {
            return snap
        }
        return nil
    }

    static func save(_ snapshot: BatterySnapshot) {
        guard let data = try? JSONEncoder().encode(snapshot) else { return }
        try? FileManager.default.createDirectory(atPath: backupDir, withIntermediateDirectories: true)
        try? data.write(to: snapshotURL, options: .atomic)
    }
}
