import AppKit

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

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
