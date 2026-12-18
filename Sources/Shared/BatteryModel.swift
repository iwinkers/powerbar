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
    static let widgetBundleID = "com.shaonian.powerbar.widget"
    static let mainBundleID = "com.shaonian.powerbar"

    /// 当前进程是否为小组件 appex（沙盒）。主 App 非沙盒，home 是用户目录；
    /// appex 沙盒内 home 是容器 Data，路径必须分开处理，不能再套 Containers 前缀。
    static let isWidget = Bundle.main.bundleIdentifier == widgetBundleID

    /// 主 App 本地备份目录（Application Support）
    static let backupDir = NSHomeDirectory() + "/Library/Application Support/PowerBar"

    /// 主 App 视角：appex 容器 Documents 快照
    static var mainAppContainerDocs: URL {
        URL(fileURLWithPath: NSHomeDirectory())
            .appendingPathComponent("Library/Containers/\(widgetBundleID)/Data/Documents/snapshot.json")
    }

    /// appex 视角：自己容器 Documents（沙盒内 documentDirectory 即容器 Data/Documents）
    static var widgetDocs: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("snapshot.json")
    }

    /// 主 App 本地备份快照
    static var snapshotURL: URL {
        URL(fileURLWithPath: backupDir).appendingPathComponent("snapshot.json")
    }

    /// 各进程各自读写的主快照路径
    static var primaryDocs: URL { isWidget ? widgetDocs : mainAppContainerDocs }

    static func load() -> BatterySnapshot? {
        if let data = try? Data(contentsOf: primaryDocs),
           let snap = try? JSONDecoder().decode(BatterySnapshot.self, from: data) {
            return snap
        }
        if !isWidget,
           let data = try? Data(contentsOf: snapshotURL),
           let snap = try? JSONDecoder().decode(BatterySnapshot.self, from: data) {
            return snap
        }
        return nil
    }

    static func save(_ snapshot: BatterySnapshot) {
        guard let data = try? JSONEncoder().encode(snapshot) else { return }
        try? FileManager.default.createDirectory(at: primaryDocs.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        try? data.write(to: primaryDocs, options: .atomic)
        if !isWidget {
            try? FileManager.default.createDirectory(atPath: backupDir, withIntermediateDirectories: true)
            try? data.write(to: snapshotURL, options: .atomic)
        }
    }
}
