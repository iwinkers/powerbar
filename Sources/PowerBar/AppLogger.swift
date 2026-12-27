import Foundation

/// 本地轻量滚动日志：采集错误、通知触发、更新事件追加落盘，单文件超 512KB 时轮转保留一份 `.1`。
/// 所有文件操作在串行队列异步执行，不阻塞主线程；`flush()` 供退出前兜底落盘。
final class AppLogger {
    static let shared = AppLogger()

    enum Level: String {
        case info, warn, error, notify, update
    }

    private let queue = DispatchQueue(label: "com.shaonian.powerbar.logger", qos: .utility)
    private let maxBytes: UInt64 = 512 * 1024
    private let logDir: URL
    private let logFile: URL
    private let rotatedFile: URL

    /// 仅在日志串行队列内访问，天然串行安全；复用避免每条日志新建 DateFormatter。
    private let dateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH:mm:ss"
        f.locale = Locale(identifier: "en_US_POSIX")
        return f
    }()

    private init() {
        let appSupport = FileManager.default
            .urls(for: .libraryDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Application Support", isDirectory: true)
            .appendingPathComponent("PowerBar", isDirectory: true)
        logDir = appSupport.appendingPathComponent("logs", isDirectory: true)
        logFile = logDir.appendingPathComponent("app.log")
        rotatedFile = logDir.appendingPathComponent("app.log.1")
    }

    /// 日志文件位置（供面板在 Finder 中打开）
    func logFileURL() -> URL { logFile }

    func info(_ message: String) { write(.info, message) }
    func warn(_ message: String) { write(.warn, message) }
    func error(_ message: String) { write(.error, message) }
    func notify(_ message: String) { write(.notify, message) }
    func update(_ message: String) { write(.update, message) }

    /// 退出前同步等待队列排空，避免最后几条日志未落盘
    func flush() { queue.sync {} }

    private func write(_ level: Level, _ message: String) {
        queue.async { [weak self] in self?.append(level, message) }
    }

    private func append(_ level: Level, _ message: String) {
        let line = "[\(dateFormatter.string(from: Date()))] [\(level.rawValue)] \(message)\n"
        do {
            try FileManager.default.createDirectory(at: logDir, withIntermediateDirectories: true)
            if !FileManager.default.fileExists(atPath: logFile.path) {
                FileManager.default.createFile(atPath: logFile.path, contents: nil)
            }
            let existing = fileSize(logFile)
            if existing + UInt64(line.utf8.count) > maxBytes {
                rotate()
            }
            let handle = try FileHandle(forWritingTo: logFile)
            defer { handle.closeFile() }
            handle.seekToEndOfFile()
            if let data = line.data(using: .utf8) {
                handle.write(data)
            }
        } catch {
            // 日志自身失败不再回写，避免死循环；静默忽略
        }
    }

    private func rotate() {
        try? FileManager.default.removeItem(at: rotatedFile)
        if FileManager.default.fileExists(atPath: logFile.path) {
            try? FileManager.default.moveItem(at: logFile, to: rotatedFile)
        }
    }

    private func fileSize(_ url: URL) -> UInt64 {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let size = attrs[.size] as? NSNumber else { return 0 }
        return UInt64(size.uint64Value)
    }
}
