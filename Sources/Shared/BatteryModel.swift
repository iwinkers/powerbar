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
        case .mouse: return "computermouse"
        case .trackpad: return "rectangle.split.2x1"
        case .headset: return "headphones"
        case .phone: return "iphone"
        case .pad: return "ipad"
        case .watch: return "applewatch"
        case .other: return "questionmark"
        }
    }
}

/// 主 App 写入、Widget 读取的整份快照
struct BatterySnapshot: Codable, Equatable {
    var devices: [BatteryDevice]
    var updatedAt: Date
}

/// 小组件排序方案：固定类型优先级可选，或按电量高低
enum WidgetOrderScheme: String, CaseIterable, Codable {
    case phoneWatchPad      // 手机 › 手表 › 平板 › 外设 › Mac › 其他
    case phonePadWatch      // 手机 › 平板 › 手表 › 外设 › Mac › 其他
    case batteryLevel       // 电量从高到低

    var label: String {
        switch self {
        case .phoneWatchPad: return "电脑 › 平板 › 手机 › 手表 › 外设"
        case .phonePadWatch: return "电脑 › 手机 › 平板 › 手表 › 外设"
        case .batteryLevel: return "按电量从高到低"
        }
    }

    var kindOrder: [BatteryDevice.Kind]? {
        switch self {
        case .phoneWatchPad:
            return [.mac, .pad, .phone, .watch, .keyboard, .mouse, .headset, .trackpad, .other]
        case .phonePadWatch:
            return [.mac, .phone, .pad, .watch, .keyboard, .mouse, .headset, .trackpad, .other]
        case .batteryLevel:
            return nil
        }
    }
}

/// 主 App 与小组件共享的展示偏好：隐藏的设备 id 列表 + 排序方案
struct WidgetPrefs: Codable, Equatable {
    var hiddenIDs: [String]
    var orderScheme: String

    static let `default` = WidgetPrefs(hiddenIDs: [], orderScheme: WidgetOrderScheme.phoneWatchPad.rawValue)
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

    /// 小组件偏好文件（与快照同目录，主 App 写、appex 读）
    static var prefsURL: URL {
        primaryDocs.deletingLastPathComponent().appendingPathComponent("prefs.json")
    }

    /// 主 App 本地备份偏好
    static var prefsBackupURL: URL {
        URL(fileURLWithPath: backupDir).appendingPathComponent("prefs.json")
    }

    static func loadPrefs() -> WidgetPrefs {
        if let data = try? Data(contentsOf: prefsURL),
           let prefs = try? JSONDecoder().decode(WidgetPrefs.self, from: data) {
            return prefs
        }
        if !isWidget,
           let data = try? Data(contentsOf: prefsBackupURL),
           let prefs = try? JSONDecoder().decode(WidgetPrefs.self, from: data) {
            return prefs
        }
        return .default
    }

    static func savePrefs(_ prefs: WidgetPrefs) {
        guard let data = try? JSONEncoder().encode(prefs) else { return }
        try? FileManager.default.createDirectory(at: prefsURL.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        try? data.write(to: prefsURL, options: .atomic)
        if !isWidget {
            try? FileManager.default.createDirectory(atPath: backupDir, withIntermediateDirectories: true)
            try? data.write(to: prefsBackupURL, options: .atomic)
        }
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
