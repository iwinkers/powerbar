import SwiftUI
import AVFoundation
import Accelerate

/// 分贝仪：用当前输入设备（默认麦克风）实时测量声压级估算值。
///
/// 口径说明：
/// - 采集：`AVAudioEngine` 输入节点 installTap，2048 帧一块，只取第 0 声道。
/// - 换算：先算块内 RMS，再 `dBFS = 20·log10(rms)`，最后 `估算 SPL = dBFS + 校准偏移`（默认 100 dB）。
///   Mac 内建麦的绝对灵敏度拿不到，偏移是可调的估算基准，不声称达到声级计精度。
/// - 平滑：上升快、回落慢（attack 0.6 / release 0.15），避免数字抖动。
/// - 发布：音频线程只累积，主线程按 5 Hz 节流刷新；history 每 0.5 秒一个点，保留 60 点（30 秒）。
final class DecibelMeter: ObservableObject {
    @Published private(set) var isRunning = false
    @Published private(set) var denied = false
    @Published private(set) var level: Double = 0          // 平滑后的估算 SPL
    @Published private(set) var peak: Double = 0
    @Published private(set) var average: Double = 0
    @Published private(set) var history: [Double] = []

    /// 估算偏移（dBFS → dB SPL），可校准并持久化
    @Published var offset: Double = 100 {
        didSet { UserDefaults.standard.set(offset, forKey: "decibelOffset") }
    }

    private let engine = AVAudioEngine()
    /// 音频线程（consume）与主线程（begin/resetStats）共享统计量，读写都走这把锁
    private let stateLock = NSLock()

    // 音频线程共享状态，全部在 stateLock 保护下读写
    private var smoothedRaw: Double = 0
    private var peakRaw: Double = 0
    private var energySum: Double = 0      // 线性能量累加，用于平均
    private var blockCount: Int = 0
    private var lastSampleAt: Date = .distantPast
    private var publishTick: Int = 0

    private static let rmsFloor: Float = 1e-7
    private static let minSpl: Double = 20

    init() {
        let saved = UserDefaults.standard.object(forKey: "decibelOffset") as? Double
        offset = saved ?? 100
    }

    deinit {
        if engine.isRunning { engine.stop() }
    }

    // MARK: - 生命周期

    func start() {
        guard !isRunning else { return }
        denied = false
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized:
            begin()
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .audio) { [weak self] granted in
                DispatchQueue.main.async {
                    guard let self else { return }
                    if granted {
                        self.begin()
                    } else {
                        self.denied = true
                        AppLogger.shared.error("分贝仪：麦克风未授权")
                    }
                }
            }
        default:
            denied = true
            AppLogger.shared.error("分贝仪：麦克风权限被拒绝或受限")
        }
    }

    func stop() {
        guard isRunning else { return }
        isRunning = false
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        AppLogger.shared.update("分贝仪：停止监听")
    }

    func toggle() {
        isRunning ? stop() : start()
    }

    /// 重置峰值与平均（不打断采集）
    func resetStats() {
        // 音频线程 consume() 也在写这几个量，必须用同一把锁互斥；
        // 原来用 queue.sync 只挡住了调用方自己，挡不住音频线程，会读到半更新值
        stateLock.lock()
        peakRaw = 0
        energySum = 0
        blockCount = 0
        stateLock.unlock()
        peak = 0
        average = 0
        history.removeAll(keepingCapacity: true)
    }

    // MARK: - 采集

    private func begin() {
        guard !isRunning else { return }
        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else {
            AppLogger.shared.error("分贝仪：当前没有可用的输入设备")
            return
        }

        // 先摘旧 tap 再清计数：否则旧 tap 还在回调时清零会被覆盖回旧值
        input.removeTap(onBus: 0)
        stateLock.lock()
        smoothedRaw = 0
        peakRaw = 0
        energySum = 0
        blockCount = 0
        lastSampleAt = .distantPast
        publishTick = 0
        stateLock.unlock()

        input.installTap(onBus: 0, bufferSize: 2048, format: format) { [weak self] buffer, _ in
            self?.consume(buffer)
        }
        do {
            engine.prepare()
            try engine.start()
            isRunning = true
            level = 0
            peak = 0
            average = 0
            history.removeAll(keepingCapacity: true)
            AppLogger.shared.update("分贝仪：开始监听（输入 \(Int(format.sampleRate)) Hz / \(format.channelCount) 声道，校准偏移 +\(Int(offset)) dB）")
        } catch {
            input.removeTap(onBus: 0)
            AppLogger.shared.error("分贝仪：启动音频引擎失败 \(error.localizedDescription)")
            denied = false
        }
    }

    /// 音频线程：算一块的 RMS → 平滑 → 累积能量，按 5 Hz 交给主线程刷新
    private func consume(_ buffer: AVAudioPCMBuffer) {
        guard let channels = buffer.floatChannelData, buffer.frameLength > 0 else { return }
        let n = vDSP_Length(buffer.frameLength)
        var rms: Float = 0
        vDSP_rmsqv(channels[0], 1, &rms, n)

        let dbfs = 20 * log10(Double(max(rms, Self.rmsFloor)))
        let spl = max(Self.minSpl, dbfs + offset)

        stateLock.lock()
        smoothedRaw = spl > smoothedRaw
            ? smoothedRaw * 0.4 + spl * 0.6
            : smoothedRaw * 0.85 + spl * 0.15
        peakRaw = max(peakRaw, smoothedRaw)
        energySum += pow(10, spl / 10)
        blockCount += 1

        let now = Date()
        let shouldPublish = now.timeIntervalSince(lastSampleAt) >= 0.2
        if shouldPublish { lastSampleAt = now }

        let levelNow = smoothedRaw
        let peakNow = peakRaw
        let avgNow = energySum > 0 && blockCount > 0
            ? 10 * log10(energySum / Double(blockCount))
            : 0
        publishTick += 1
        let appendPoint = publishTick % 3 == 0
        stateLock.unlock()

        guard shouldPublish else { return }

        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.level = levelNow
            self.peak = peakNow
            self.average = max(Self.minSpl, avgNow)
            if appendPoint {
                self.history.append(levelNow)
                if self.history.count > 60 {
                    self.history.removeFirst(self.history.count - 60)
                }
            }
        }
    }
}

/// 分贝仪二级面板：大数字 + 电平条 + 走势 + 峰值/平均 + 校准
struct DecibelSidePanelView: View {
    /// 只取玻璃强度，不订阅 PowerModel：面板不随功耗每秒刷新重绘
    let glassStrength: Double
    @ObservedObject var meter: DecibelMeter
    @Environment(\.colorScheme) private var scheme

    private var isDark: Bool { scheme == .dark }

    /// 电平条与走势的显示量程
    private let rangeLow: Double = 30
    private let rangeHigh: Double = 110

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .center, spacing: 6) {
                Text("分贝仪")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .fixedSize()
                Spacer(minLength: 6)
                Text(hint)
                    .font(.system(size: 10.5))
                    .foregroundStyle(meter.denied ? AnyShapeStyle(Color.orange) : AnyShapeStyle(.secondary))
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            Divider()

            if meter.denied {
                permissionBlock
            } else {
                readoutBlock
                levelBar
                Sparkline(samples: meter.history.isEmpty ? [meter.level] : meter.history)
                    .frame(height: 56)
                statsBlock
                calibrationBlock
                actionButton
                Text("数值由麦克风相对满量程换算所得，未经声级计校准，仅供日常参考。")
                    .font(.system(size: 10))
                    .foregroundStyle(.tertiary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(14)
        .frame(width: 330)
        .background(LiquidGlassBackground(strength: glassStrength))
    }

    // MARK: - 区块

    private var permissionBlock: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("需要麦克风权限才能测量音量")
                .font(.system(size: 11.5, weight: .medium))
            Text("系统设置 → 隐私与安全性 → 麦克风，勾选「小电表」后回到这里重新打开面板。")
                .font(.system(size: 10.5))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 8) {
                Button {
                    if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone") {
                        NSWorkspace.shared.open(url)
                    }
                } label: {
                    HStack {
                        Text("打开系统设置")
                        Spacer()
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(Capsule().fill(Color.primary.opacity(0.07)))
                }
                .buttonStyle(.plain)
                .noFocusEffect()

                Button {
                    meter.start()
                } label: {
                    Text("重新检测")
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(Capsule().fill(Color.primary.opacity(0.07)))
                }
                .buttonStyle(.plain)
                .noFocusEffect()
                .help("在系统设置里勾选小电表后，点这里重新申请权限")
            }
        }
    }

    private var readoutBlock: some View {
        HStack(alignment: .firstTextBaseline, spacing: 4) {
            Text(meter.isRunning ? String(format: "%.1f", meter.level) : "--")
                .font(.system(size: 40, weight: .semibold, design: .rounded))
                .monospacedDigit()
                .foregroundStyle(meter.isRunning ? AnyShapeStyle(.primary) : AnyShapeStyle(.tertiary))
            Text("dB SPL")
                .font(.system(size: 11.5, weight: .medium, design: .rounded))
                .foregroundStyle(.secondary)
            Spacer(minLength: 0)
        }
    }

    private var levelBar: some View {
        VStack(alignment: .leading, spacing: 3) {
            GeometryReader { geo in
                let width = geo.size.width
                let ratio = clamp((meter.level - rangeLow) / (rangeHigh - rangeLow))
                let peakX = width * CGFloat(clamp((meter.peak - rangeLow) / (rangeHigh - rangeLow)))

                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(Color.primary.opacity(0.08))
                    Capsule()
                        .fill(LinearGradient(colors: [.green, .yellow, .orange, .red],
                                             startPoint: .leading, endPoint: .trailing))
                        .mask(alignment: .leading) {
                            Capsule().frame(width: max(2, width * CGFloat(ratio)))
                        }
                    // 峰值刻线
                    if meter.peak > rangeLow {
                        Rectangle()
                            .fill(Color.primary.opacity(isDark ? 0.55 : 0.45))
                            .frame(width: 1.5, height: geo.size.height + 2)
                            .offset(x: peakX - 0.75)
                    }
                }
            }
            .frame(height: 10)

            HStack(spacing: 0) {
                Text("30").font(.system(size: 9)).foregroundStyle(.tertiary)
                Spacer()
                Text("70").font(.system(size: 9)).foregroundStyle(.tertiary)
                Spacer()
                Text("110 dB").font(.system(size: 9)).foregroundStyle(.tertiary)
            }
        }
    }

    private var statsBlock: some View {
        HStack(spacing: 10) {
            statCell(title: "峰值", value: meter.peak > 0 ? String(format: "%.1f", meter.peak) : "--")
            statCell(title: "平均", value: meter.average > 0 ? String(format: "%.1f", meter.average) : "--")
            statCell(title: "校准", value: "+\(Int(meter.offset))")
        }
    }

    private func statCell(title: String, value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
                .font(.system(size: 10))
                .foregroundStyle(.secondary)
            Text(value)
                .font(.system(size: 13, weight: .medium, design: .rounded))
                .monospacedDigit()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 9)
        .padding(.vertical, 6)
        .background(RoundedRectangle(cornerRadius: 7, style: .continuous)
            .fill(Color.primary.opacity(0.07)))
    }

    private var calibrationBlock: some View {
        HStack(spacing: 8) {
            Text("校准偏移")
                .font(.system(size: 10.5))
                .foregroundStyle(.secondary)
            Spacer(minLength: 6)
            Button("−5") { meter.offset = max(60, meter.offset - 5) }
                .buttonStyle(.plain)
                .font(.system(size: 10.5, weight: .medium))
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(Capsule().fill(Color.primary.opacity(0.07)))
                .noFocusEffect()
            Text("+\(Int(meter.offset)) dB")
                .font(.system(size: 10.5, design: .rounded))
                .monospacedDigit()
                .foregroundStyle(.secondary)
            Button("+5") { meter.offset = min(140, meter.offset + 5) }
                .buttonStyle(.plain)
                .font(.system(size: 10.5, weight: .medium))
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(Capsule().fill(Color.primary.opacity(0.07)))
                .noFocusEffect()
        }
    }

    private var actionButton: some View {
        HStack(spacing: 8) {
            Button {
                meter.toggle()
            } label: {
                HStack {
                    Text(meter.isRunning ? "暂停" : "开始监听")
                    Spacer()
                }
                .frame(maxWidth: .infinity)
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(Capsule().fill(Color.primary.opacity(0.07)))
            }
            .buttonStyle(.plain)
            .noFocusEffect()

            Button {
                meter.resetStats()
            } label: {
                Text("清零")
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(Capsule().fill(Color.primary.opacity(0.07)))
            }
            .buttonStyle(.plain)
            .noFocusEffect()
            .help("清空峰值、平均与走势")
        }
    }

    private var hint: String {
        if meter.denied { return "未授权" }
        return meter.isRunning ? "实时监听中" : "已暂停"
    }

    private func clamp(_ v: Double) -> Double {
        Swift.min(1, Swift.max(0, v))
    }
}
