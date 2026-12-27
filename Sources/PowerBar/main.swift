import AppKit
import Darwin

// MARK: - 单实例进程锁（flock）
// 拿不到非阻塞独占锁说明已有实例在跑，第二实例直接退出；不依赖"查同名包再 terminate"，避免双开竞态。
private var instanceLockHandle: FileHandle?

@discardableResult
private func acquireInstanceLock() -> Bool {
    let dir = NSHomeDirectory() + "/Library/Application Support/PowerBar"
    try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
    let url = URL(fileURLWithPath: dir).appendingPathComponent("instance.lock")
    if !FileManager.default.fileExists(atPath: url.path) {
        FileManager.default.createFile(atPath: url.path, contents: nil)
    }
    guard let fh = try? FileHandle(forWritingTo: url) else { return true }
    let fd = fh.fileDescriptor
    // 短暂重试：旧实例正在退出、释放 flock 的瞬间，避免第二实例被误退
    for _ in 0..<10 {
        if flock(fd, LOCK_EX | LOCK_NB) == 0 {
            instanceLockHandle = fh
            return true
        }
        usleep(50_000)
    }
    fh.closeFile()
    return false
}

// MARK: - 入口（main.swift 为工程顶层语句所在文件）

let dumpMode = CommandLine.arguments.contains("--dump")

if dumpMode {
    let reader = SMCReader()
    print("AppleSMC open: \(reader.isOpen)")
    for i in 1...5 {
        let p = reader.readFloat("PSTR")
        let t = PowerProbe.batteryTelemetryWatts()
        print(String(format: "sample %d  PSTR=%@  telemetry=%d mW", i,
                     p.map { String(format: "%.2f W", $0) } ?? "nil",
                     Int((t ?? 0) * 1000)))
        fflush(stdout)
        sleep(1)
    }
    exit(0)
}

// 单实例：拿不到锁说明已有实例在运行，直接退出
if !acquireInstanceLock() {
    exit(0)
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
