import Cocoa
import SwiftUI
import Combine
import ServiceManagement
import IOKit
import WidgetKit
import UserNotifications


// MARK: - 网速测试

enum SpeedPhase: Equatable {
    case idle
    case latency
    case downloading
    case uploading
    case done
    case failed(String)
}


private enum SpeedStage {
    case probe, download, upload
}

/// 按需网速测试：先测延迟（多次小请求取最小），再下载固定字节测下行，最后 POST 固定字节测上行。
/// 端点为 Cloudflare 测速服务；结果为本次会话内相对带宽，不做长期持久化。


/// 按需网速测试：先测延迟（多次小请求取最小），再下载固定字节测下行，最后 POST 固定字节测上行。
/// 端点为 Cloudflare 测速服务；结果为本次会话内相对带宽，不做长期持久化。
final class SpeedTestManager: NSObject, ObservableObject, URLSessionDataDelegate {
    @Published var phase: SpeedPhase = .idle
    @Published var downloadMbps: Double?
    @Published var uploadMbps: Double?
    @Published var latencyMs: Double?
    @Published var currentMbps: Double = 0
    @Published var progress: Double = 0

    private var session: URLSession?
    private var tasks: [URLSessionTask] = []
    private var stage: SpeedStage = .probe
    private var startAt: Date?
    private var totalBytes: Int64 = 0
    private var peakMbps: Double = 0
    private var cancelled = false
    private var latencySamples: [TimeInterval] = []
    private var latencyLeft = 0
    private var finishedCount = 0
    private var failedCount = 0
    private var lastSent: [Int: Int64] = [:]
    private var lastError: Error?
    private let stateLock = NSLock()

    private let downURL = "https://speed.cloudflare.com/__down?bytes=20000000"
    private let upURL = "https://speed.cloudflare.com/__up"
    private let probeURL = "https://speed.cloudflare.com/__down?bytes=0"
    private let downChunk: Int64 = 20_000_000
    private let upChunk: Int64 = 10_000_000
    private let concurrency = 5
    private let latencyRounds = 10

    private var downExpected: Int64 { downChunk * Int64(concurrency) }
    private var upExpected: Int64 { upChunk * Int64(concurrency) }

    private func makeSession() -> URLSession {
        let c = URLSessionConfiguration.ephemeral
        c.requestCachePolicy = .reloadIgnoringLocalCacheData
        c.timeoutIntervalForRequest = 30
        c.timeoutIntervalForResource = 60
        c.waitsForConnectivity = false
        // 回调串行执行：多任务 delegate 回调不并发，避免字典/计数器竞争导致野指针崩溃
        let q = OperationQueue()
        q.maxConcurrentOperationCount = 1
        q.qualityOfService = .utility
        return URLSession(configuration: c, delegate: self, delegateQueue: q)
    }

    var isTesting: Bool {
        switch phase {
        case .latency, .downloading, .uploading: return true
        default: return false
        }
    }

    func start() {
        teardown()
        cancelled = false
        DispatchQueue.main.async {
            self.downloadMbps = nil
            self.uploadMbps = nil
            self.latencyMs = nil
            self.currentMbps = 0
            self.progress = 0
            self.peakMbps = 0
            self.phase = .latency
        }
        session = makeSession()
        latencySamples = []
        latencyLeft = latencyRounds
        startProbe()
    }

    func cancel() {
        cancelled = true
        teardown()
        DispatchQueue.main.async {
            if case .failed = self.phase { } else { self.phase = .idle }
            self.progress = 0
            self.currentMbps = 0
        }
    }

    private func teardown() {
        tasks.forEach { $0.cancel() }
        tasks.removeAll()
        session?.invalidateAndCancel()
        session = nil
        lastSent.removeAll()
    }

    // MARK: 阶段推进

    private func startProbe() {
        guard !cancelled, let url = URL(string: probeURL) else { finishIdle(); return }
        stage = .probe
        totalBytes = 0
        startAt = Date()
        let t = session?.dataTask(with: url)
        guard let t else { finishIdle(); return }
        tasks.append(t)
        t.resume()
    }

    private func startDownload() {
        guard !cancelled, let url = URL(string: downURL) else { finishIdle(); return }
        stage = .download
        tasks.removeAll()
        totalBytes = 0
        peakMbps = 0
        finishedCount = 0
        failedCount = 0
        lastSent.removeAll()
        lastError = nil
        startAt = Date()
        DispatchQueue.main.async { self.phase = .downloading; self.progress = 0; self.currentMbps = 0 }
        for _ in 0..<concurrency {
            guard let t = session?.dataTask(with: url) else { break }
            tasks.append(t)
            t.resume()
        }
    }

    private func startUpload() {
        guard !cancelled, let url = URL(string: upURL) else { finishIdle(); return }
        stage = .upload
        tasks.removeAll()
        totalBytes = 0
        peakMbps = 0
        finishedCount = 0
        failedCount = 0
        lastSent.removeAll()
        lastError = nil
        let payload = Data(count: Int(upChunk))
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        req.setValue("\(upChunk)", forHTTPHeaderField: "Content-Length")
        startAt = Date()
        DispatchQueue.main.async { self.phase = .uploading; self.progress = 0; self.currentMbps = 0 }
        for _ in 0..<concurrency {
            guard let t = session?.uploadTask(with: req, from: payload) else { break }
            tasks.append(t)
            t.resume()
        }
    }

    private func finishIdle() {
        teardown()
        DispatchQueue.main.async {
            self.phase = .idle
            self.progress = 0
        }
    }

    private func fail(_ message: String) {
        teardown()
        DispatchQueue.main.async {
            self.phase = .failed(message)
            self.progress = 0
        }
    }

    // MARK: delegate

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard stage == .download, !cancelled else { return }
        stateLock.lock()
        totalBytes += Int64(data.count)
        let total = totalBytes
        stateLock.unlock()
        updateSpeed(total: total, expected: downExpected)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didSendBodyData bytesSent: Int64, totalBytesSent: Int64, totalBytesExpectedToSend: Int64) {
        guard stage == .upload, !cancelled else { return }
        let id = task.taskIdentifier
        stateLock.lock()
        let prev = lastSent[id] ?? 0
        totalBytes += (totalBytesSent - prev)
        lastSent[id] = totalBytesSent
        let total = totalBytes
        stateLock.unlock()
        updateSpeed(total: total, expected: upExpected)
    }

    private func updateSpeed(total: Int64, expected: Int64) {
        guard let t0 = startAt else { return }
        let elapsed = Date().timeIntervalSince(t0)
        guard elapsed > 0.05 else { return }
        let mbps = Double(total) * 8 / 1_000_000 / elapsed
        if mbps > peakMbps { peakMbps = mbps }
        DispatchQueue.main.async {
            self.currentMbps = mbps
            self.progress = expected > 0 ? min(1, Double(total) / Double(expected)) : 0
        }
    }

    /// 阶段结果用「总字节 / 总耗时」的最终平均，不取进行中累计平均的峰值；
    /// 过滤字节缺失、耗时过短、NaN/Infinity 与物理上限脏数据。
    private func resultMbps(bytes: Int64, start: Date) -> Double? {
        let elapsed = Date().timeIntervalSince(start)
        guard elapsed >= 0.1, bytes > 0 else { return nil }
        var v = Double(bytes) * 8 / 1_000_000 / elapsed
        guard v.isFinite, v >= 0 else { return nil }
        if v > 10_000 { v = 10_000 }
        return v
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard !cancelled else { return }
        let http = (task.response as? HTTPURLResponse)?.statusCode
        switch stage {
        case .probe:
            let elapsed = Date().timeIntervalSince(startAt ?? Date())
            if error == nil, let http, http == 200 {
                latencySamples.append(elapsed)
            }
            latencyLeft -= 1
            if latencyLeft > 0 {
                startProbe()
            } else {
                let min = latencySamples.min()
                DispatchQueue.main.async { self.latencyMs = min.map { $0 * 1000 } }
                startDownload()
            }
        case .download, .upload:
            let httpOk = http == 200
            let ok = error == nil && httpOk
            stateLock.lock()
            if !ok {
                failedCount += 1
                if let e = error { lastError = e }
            }
            finishedCount += 1
            let finished = finishedCount
            let failed = failedCount
            let total = totalBytes
            let totalTaskCount = tasks.count
            let errText = lastError.map(nsErrorText)
            stateLock.unlock()
            guard finished >= totalTaskCount else { return }
            // 全部连接结束：全部失败才判定失败，部分成功则按成功贡献字节聚合
            if failed >= totalTaskCount {
                fail(errText ?? "服务器响应异常")
                return
            }
            let mb = resultMbps(bytes: total, start: startAt ?? Date())
            if stage == .download {
                DispatchQueue.main.async {
                    self.downloadMbps = mb
                    self.progress = 1
                }
                startUpload()
            } else {
                DispatchQueue.main.async {
                    self.uploadMbps = mb
                    self.progress = 1
                    self.phase = .done
                }
                teardown()
            }
        }
    }

    private func nsErrorText(_ error: Error) -> String {
        if let ue = error as? URLError {
            switch ue.code {
            case .notConnectedToInternet: return "无网络连接"
            case .timedOut: return "连接超时"
            case .cannotFindHost, .cannotConnectToHost: return "无法连接服务器"
            case .cancelled: return "已取消"
            default: return "网络错误"
            }
        }
        return "网络错误"
    }
}

/// 网速测试二级面板：下载 / 上传 / 延迟三行 + 开始/取消按钮，口径与其他侧面板一致


/// 网速测试二级面板：下载 / 上传 / 延迟三行 + 开始/取消按钮，口径与其他侧面板一致
struct SpeedSidePanelView: View {
    @ObservedObject var model: PowerModel
    @ObservedObject var speed: SpeedTestManager
    @Environment(\.colorScheme) private var scheme

    private var isDark: Bool { scheme == .dark }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .center, spacing: 6) {
                Text("网速测试")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.secondary)
                Spacer(minLength: 8)
                Text(phaseHint)
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
            }
            Divider()

            speedRow(icon: "arrow.down.circle", label: "下载",
                     value: Self.mbps(speed.downloadMbps), active: speed.phase == .downloading)
            speedRow(icon: "arrow.up.circle", label: "上传",
                     value: Self.mbps(speed.uploadMbps), active: speed.phase == .uploading)
            speedRow(icon: "clock", label: "延迟",
                     value: Self.latency(speed.latencyMs), active: speed.phase == .latency)

            if speed.isTesting {
                ProgressView(value: speed.progress)
                    .controlSize(.small)
                Text(statusText)
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Button {
                if speed.isTesting { speed.cancel() } else { speed.start() }
            } label: {
                HStack {
                    Text(buttonTitle)
                    Spacer()
                }
                .frame(maxWidth: .infinity)
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(Capsule().fill(Color.primary.opacity(0.07)))
            }
            .buttonStyle(.plain)
            .noFocusEffect()
        }
        .padding(14)
        .frame(width: 330)
        .background(LiquidGlassBackground(strength: model.glassStrength))
    }

    private func speedRow(icon: String, label: String, value: String, active: Bool) -> some View {
        HStack(alignment: .center, spacing: 8) {
            Image(systemName: icon)
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(active ? Color.accentColor : Color.secondary)
                .frame(width: 20, height: 20)
                .background(RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(active ? Color.accentColor.opacity(isDark ? 0.22 : 0.15) : Color.primary.opacity(0.07)))
            Text(label)
                .font(.system(size: 11, design: .rounded))
            Spacer(minLength: 8)
            Text(value)
                .font(.system(size: 12, weight: .medium, design: .rounded))
                .foregroundStyle(.secondary)
                .monospacedDigit()
        }
    }

    private var phaseHint: String {
        switch speed.phase {
        case .idle: return "按需测速"
        case .latency: return "测量中"
        case .downloading: return "下载中"
        case .uploading: return "上传中"
        case .done: return "已完成"
        case .failed: return "失败"
        }
    }

    private var statusText: String {
        switch speed.phase {
        case .latency: return "正在测量延迟…"
        case .downloading: return "正在下载测速 · \(Self.mbps(speed.currentMbps))"
        case .uploading: return "正在上传测速 · \(Self.mbps(speed.currentMbps))"
        default: return ""
        }
    }

    private var buttonTitle: String {
        if speed.isTesting { return "取消" }
        if speed.downloadMbps != nil || speed.uploadMbps != nil { return "再次测速" }
        return "开始测速"
    }

    static func mbps(_ v: Double?) -> String {
        guard let v else { return "—" }
        if v >= 100 { return String(format: "%.0f Mbps", v) }
        return String(format: "%.1f Mbps", v)
    }

    static func latency(_ ms: Double?) -> String {
        guard let ms else { return "—" }
        return String(format: "%.0f ms", ms)
    }
}

/// 端口号流式布局：从左往右排列，每行靠右对齐，放不下自动换行
