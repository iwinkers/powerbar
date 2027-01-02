//
//  AudioMixer.swift
//  小电表 · 应用音量（per-app volume）
//
//  通过 Core Audio process tap（macOS 14.2+）把指定应用的音频接管进私有 aggregate
//  设备，在实时回调里按设定增益回放；不再接管的应用交回系统直放。
//
//  实时线程约束：IO 回调只读写手动分配的 RenderState 原始内存，不分配、不加锁、
//  不引用计数、不打日志。所有 tap 的创建/销毁/增益切换都在主线程完成。

import AppKit
import CoreAudio
import Darwin
import Foundation
import SwiftUI

// MARK: - Core Audio 类型化访问器（主线程 / 后台队列，禁止进 IO 回调）

extension AudioObjectID {
    static let system = AudioObjectID(kAudioObjectSystemObject)
    static let unknown = AudioObjectID(kAudioObjectUnknown)

    var isValid: Bool { self != .unknown }

    func address(_ selector: AudioObjectPropertySelector,
                 _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
                 element: AudioObjectPropertyElement = kAudioObjectPropertyElementMain) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: element)
    }

    func has(_ selector: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
             element: AudioObjectPropertyElement = kAudioObjectPropertyElementMain) -> Bool {
        var addr = address(selector, scope, element: element)
        return AudioObjectHasProperty(self, &addr)
    }

    func read<T>(_ selector: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
                 element: AudioObjectPropertyElement = kAudioObjectPropertyElementMain, as _: T.Type = T.self) -> T? {
        var addr = address(selector, scope, element: element)
        var size = UInt32(MemoryLayout<T>.size)
        let value = UnsafeMutablePointer<T>.allocate(capacity: 1)
        defer { value.deallocate() }
        let err = AudioObjectGetPropertyData(self, &addr, 0, nil, &size, value)
        return err == noErr ? value.pointee : nil
    }

    func readArray<T>(_ selector: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
                      of type: T.Type = T.self) -> [T] {
        readList(selector, scope, of: type) ?? []
    }

    func readList<T>(_ selector: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
                     of _: T.Type = T.self) -> [T]? {
        var addr = address(selector, scope)
        let stride = MemoryLayout<T>.stride
        for _ in 0..<4 {
            var size: UInt32 = 0
            guard AudioObjectGetPropertyDataSize(self, &addr, 0, nil, &size) == noErr else { return nil }
            if size == 0 { return [] }
            let capacity = Int(size) / stride + 8
            let buffer = UnsafeMutablePointer<T>.allocate(capacity: capacity)
            defer { buffer.deallocate() }
            var read = UInt32(capacity * stride)
            guard AudioObjectGetPropertyData(self, &addr, 0, nil, &read, buffer) == noErr else { continue }
            let count = Int(read) / stride
            if count < capacity { return Array(UnsafeBufferPointer(start: buffer, count: count)) }
        }
        return nil
    }

    func readString(_ selector: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> String? {
        var addr = address(selector, scope)
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        var ref: Unmanaged<CFString>?
        guard AudioObjectGetPropertyData(self, &addr, 0, nil, &size, &ref) == noErr, let ref else { return nil }
        return ref.takeRetainedValue() as String
    }

    func addListener(_ selector: AudioObjectPropertySelector, handler: @escaping () -> Void) -> PropertyListener? {
        var addr = address(selector)
        let block: AudioObjectPropertyListenerBlock = { _, _ in handler() }
        guard AudioObjectAddPropertyListenerBlock(self, &addr, .main, block) == noErr else { return nil }
        return PropertyListener(object: self, address: addr, block: block)
    }

    func streamCount(_ scope: AudioObjectPropertyScope) -> Int {
        readArray(kAudioDevicePropertyStreams, scope, of: AudioStreamID.self).count
    }
}

/// 保留一个已注册的属性监听块，便于移除。
final class PropertyListener {
    let object: AudioObjectID
    var address: AudioObjectPropertyAddress
    let block: AudioObjectPropertyListenerBlock

    init(object: AudioObjectID, address: AudioObjectPropertyAddress, block: @escaping AudioObjectPropertyListenerBlock) {
        self.object = object
        self.address = address
        self.block = block
    }

    func remove() {
        AudioObjectRemovePropertyListenerBlock(object, &address, .main, block)
    }
}

// MARK: - 实时共享状态

/// 与 IO 回调共享的状态：手动分配的纯值内存，回调经裸指针读写。
struct RenderState {
    var targetGain: Float = 0      // 主线程写入
    var gain: Float = 0            // IO 回调向目标增益渐变
    var rampCoefficient: Float = 0.001
    var lastRenderHostTime: UInt64 = 0
    var renderCount: UInt64 = 0
}

// MARK: - 应用模型

/// 用户视角的一个发声应用：自身进程与 helper（浏览器渲染进程等）归并到同一最外层 .app。
struct AudioApp: Identifiable, Hashable {
    let id: String
    let name: String
    let pid: pid_t
    var processes: [AudioObjectID]
    var isPlaying: Bool
    var icon: NSImage

    static func == (lhs: AudioApp, rhs: AudioApp) -> Bool { lhs.id == rhs.id }
    func hash(into hasher: inout Hasher) { hasher.combine(id) }
}

// MARK: - 单个应用的 tap + aggregate + IOProc

@available(macOS 14.2, *)
final class AppTap {
    static let aggregateUIDPrefix = "com.shaonian.powerbar.aggregate."

    let appID: String
    let appName: String
    let pid: pid_t
    let outputUID: String
    let sampleRate: Double
    private(set) var processes: [AudioObjectID]
    private(set) var isRunning = false

    private let description: CATapDescription
    private var tapID = AudioObjectID.unknown
    private var aggregateID = AudioObjectID.unknown
    private var procID: AudioDeviceIOProcID?
    private let state: UnsafeMutablePointer<RenderState>

    init(app: AudioApp, outputUID: String, sampleRate: Double, gain: Float) throws {
        appID = app.id
        appName = app.name
        pid = app.pid
        self.outputUID = outputUID
        self.sampleRate = sampleRate
        processes = app.processes

        state = .allocate(capacity: 1)
        state.initialize(to: RenderState())

        description = CATapDescription(stereoMixdownOfProcesses: app.processes)
        description.uuid = UUID()
        description.name = "小电表 \(app.name)"
        description.isPrivate = true
        description.muteBehavior = .muted   // IO 回调跑起来前先静音，见 start() 说明

        try check(AudioHardwareCreateProcessTap(description, &tapID), "创建进程 tap")
        do {
            try buildAggregate(outputUID: outputUID)
            try installIOProc()
        } catch {
            teardown()
            state.deinitialize(count: 1)
            state.deallocate()
            throw error
        }
        let rate = Float(aggregateID.read(kAudioDevicePropertyNominalSampleRate, as: Float64.self) ?? 48_000)
        state.pointee.rampCoefficient = 1 - exp(-1 / (rate * 0.025))   // 约 25ms 音量渐变
        setGain(gain, immediately: true)
    }

    // MARK: 控制

    func setGain(_ gain: Float, immediately: Bool = false) {
        state.pointee.targetGain = gain
        if immediately { state.pointee.gain = gain }
    }

    var appIsAlive: Bool { kill(pid, 0) == 0 || errno == EPERM }

    func renderedRecently(within seconds: Double) -> Bool {
        let last = state.pointee.lastRenderHostTime
        guard last != 0 else { return false }
        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        let nanos = Double(mach_absolute_time() &- last) * Double(info.numer) / Double(info.denom)
        return nanos <= seconds * 1e9
    }

    func start() throws {
        guard !isRunning, let procID else { return }
        state.pointee.gain = state.pointee.targetGain
        try check(AudioDeviceStart(aggregateID, procID), "启动 IO")
        isRunning = true
        setMuteBehavior(.mutedWhenTapped)
    }

    func suspend() {
        guard isRunning, let procID else { return }
        setMuteBehavior(.muted)
        AudioDeviceStop(aggregateID, procID)
        isRunning = false
    }

    func updateProcesses(_ app: AudioApp) {
        guard Set(app.processes) != Set(processes) else { return }
        description.processes = app.processes
        if applyDescription() { processes = app.processes }
    }

    func invalidate() {
        teardown()
        state.deinitialize(count: 1)
        state.deallocate()
    }

    // MARK: 装配

    private func setMuteBehavior(_ behavior: CATapMuteBehavior) {
        description.muteBehavior = behavior
        applyDescription()
    }

    @discardableResult
    private func applyDescription() -> Bool {
        var addr = tapID.address(kAudioTapPropertyDescription)
        var ref: CATapDescription = description
        let err = withUnsafeMutablePointer(to: &ref) {
            AudioObjectSetPropertyData(tapID, &addr, 0, nil, UInt32(MemoryLayout<CATapDescription>.size), $0)
        }
        return err == noErr
    }

    private func buildAggregate(outputUID: String) throws {
        let description: [String: Any] = [
            kAudioAggregateDeviceNameKey: "小电表 \(appName)",
            kAudioAggregateDeviceUIDKey: Self.aggregateUIDPrefix + UUID().uuidString,
            kAudioAggregateDeviceMainSubDeviceKey: outputUID,
            kAudioAggregateDeviceClockDeviceKey: outputUID,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: outputUID]],
            kAudioAggregateDeviceTapListKey: [[
                kAudioSubTapUIDKey: self.description.uuid.uuidString,
                kAudioSubTapDriftCompensationKey: true,
            ]],
        ]
        try check(AudioHardwareCreateAggregateDevice(description as CFDictionary, &aggregateID), "创建聚合设备")
    }

    private func installIOProc() throws {
        let state = self.state
        let err = AudioDeviceCreateIOProcIDWithBlock(&procID, aggregateID, nil) { _, input, _, output, _ in
            AppTap.render(state, input, output)
        }
        try check(err, "创建 IOProc")
        disableHardwareInputs()
    }

    /// 聚合设备会带出真实输出设备的麦克风等输入流，标记为不用，避免误开蓝牙耳机通话通道。
    private func disableHardwareInputs() {
        guard let procID else { return }
        let inputs = aggregateID.streamCount(kAudioObjectPropertyScopeInput)
        guard inputs > 1 else { return }
        let header = MemoryLayout<UnsafeMutableRawPointer>.size + MemoryLayout<UInt32>.size
        let size = header + inputs * MemoryLayout<UInt32>.size
        let raw = UnsafeMutableRawPointer.allocate(byteCount: size, alignment: MemoryLayout<UnsafeMutableRawPointer>.alignment)
        defer { raw.deallocate() }
        raw.storeBytes(of: unsafeBitCast(procID, to: UnsafeMutableRawPointer.self), as: UnsafeMutableRawPointer.self)
        raw.storeBytes(of: UInt32(inputs), toByteOffset: MemoryLayout<UnsafeMutableRawPointer>.size, as: UInt32.self)
        for i in 0..<inputs {
            raw.storeBytes(of: UInt32(i == inputs - 1 ? 1 : 0), toByteOffset: header + i * MemoryLayout<UInt32>.size, as: UInt32.self)
        }
        var addr = aggregateID.address(kAudioDevicePropertyIOProcStreamUsage, kAudioObjectPropertyScopeInput)
        AudioObjectSetPropertyData(aggregateID, &addr, 0, nil, UInt32(size), raw)
    }

    private func teardown() {
        if let procID {
            if isRunning { AudioDeviceStop(aggregateID, procID) }
            AudioDeviceDestroyIOProcID(aggregateID, procID)
        }
        procID = nil
        isRunning = false
        if aggregateID.isValid { AudioHardwareDestroyAggregateDevice(aggregateID) }
        aggregateID = .unknown
        if tapID.isValid { AudioHardwareDestroyProcessTap(tapID) }
        tapID = .unknown
    }

    // MARK: 实时回放（IO 线程）

    /// 取最后一路输入流（tap 立体声 Float32），按渐变增益写到每一路输出流。
    nonisolated static func render(_ state: UnsafeMutablePointer<RenderState>,
                                   _ input: UnsafePointer<AudioBufferList>,
                                   _ output: UnsafeMutablePointer<AudioBufferList>) {
        let outs = UnsafeMutableAudioBufferListPointer(output)
        let ins = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input))
        state.pointee.lastRenderHostTime = mach_absolute_time()
        state.pointee.renderCount &+= 1

        guard ins.count > 0, let srcData = ins[ins.count - 1].mData else {
            for buf in outs { if let d = buf.mData { memset(d, 0, Int(buf.mDataByteSize)) } }
            return
        }
        let src = srcData.assumingMemoryBound(to: Float.self)
        let srcChannels = max(1, Int(ins[ins.count - 1].mNumberChannels))
        let srcFrames = Int(ins[ins.count - 1].mDataByteSize) / MemoryLayout<Float>.size / srcChannels

        let target = state.pointee.targetGain
        let coefficient = state.pointee.rampCoefficient
        let startGain = state.pointee.gain
        var endGain = startGain

        for buf in outs {
            guard let d = buf.mData else { continue }
            memset(d, 0, Int(buf.mDataByteSize))
            let dst = d.assumingMemoryBound(to: Float.self)
            let channels = max(1, Int(buf.mNumberChannels))
            let frames = min(srcFrames, Int(buf.mDataByteSize) / MemoryLayout<Float>.size / channels)
            var gain = startGain
            for f in 0..<frames {
                gain += (target - gain) * coefficient
                let left = src[f * srcChannels]
                let right = srcChannels > 1 ? src[f * srcChannels + 1] : left
                if channels == 1 {
                    dst[f] = (left + right) * 0.5 * gain
                } else {
                    dst[f * channels] = left * gain
                    dst[f * channels + 1] = right * gain
                }
            }
            endGain = gain
        }
        state.pointee.gain = endGain
    }
}

// MARK: - 错误与检查

struct AudioMixerError: LocalizedError {
    let what: String
    let status: OSStatus
    var errorDescription: String? { "\(what) 失败（\(status)）" }
}

private func check(_ status: OSStatus, _ what: String) throws {
    if status != noErr { throw AudioMixerError(what: what, status: status) }
}

// MARK: - Tap 句柄协议（隔离 14.2 受限的具体类型，供主线程引擎持有）

protocol TapHandle: AnyObject {
    var appID: String { get }
    var appName: String { get }
    var pid: pid_t { get }
    var isRunning: Bool { get }
    var processes: [AudioObjectID] { get }
    var appIsAlive: Bool { get }
    func setGain(_ gain: Float, immediately: Bool)
    func start() throws
    func suspend()
    func invalidate()
    func updateProcesses(_ app: AudioApp)
    func renderedRecently(within seconds: Double) -> Bool
}

@available(macOS 14.2, *)
extension AppTap: TapHandle {}

// MARK: - 音量引擎

/// 枚举发声应用、维护每应用音量规则与接管中的 tap，主线程调度。
final class VolumeEngine: NSObject, ObservableObject {
    @Published private(set) var apps: [AudioApp] = []
    @Published private(set) var problem: String?

    /// 系统是否支持进程 tap（14.2+）。
    let isSupported: Bool

    private static let rulesKey = "appVolume.v1"
    private var rules: [String: Float] = [:]
    private var taps: [String: TapHandle] = [:]
    private var listeners: [PropertyListener] = []
    private var timer: Timer?
    private var started = false
    private var stopped = false
    private var rulesSaveWork: DispatchWorkItem?
    private var dragBoxes: [String: VolumeDragBox] = [:]

    private var defaultUID: String?
    private var defaultRate: Double = 48_000

    /// 进程枚举（CoreAudio 查询 / NSRunningApplication 回溯 / 取图标）放到后台串行队列，
    /// 避免每秒一轮的枚举在主线程造成周期性掉帧；tap 的创建/销毁/增益仍留主线程。
    private let enumQueue = DispatchQueue(label: "com.shaonian.powerbar.volume-enum", qos: .utility)
    private var isEnumerating = false
    private var enumDirty = false
    private let genericIcon = NSWorkspace.shared.icon(for: .application)

    private let silentSuspendAfter: TimeInterval = 5
    private let missingGrace: TimeInterval = 3
    private var silentSince: [String: Date] = [:]
    private var missingSince: [String: Date] = [:]
    private let ownPID = ProcessInfo.processInfo.processIdentifier

    override init() {
        let v = ProcessInfo.processInfo.operatingSystemVersion
        isSupported = (v.majorVersion > 14) || (v.majorVersion == 14 && v.minorVersion >= 2)
        super.init()
        loadRules()
    }

    func start() {
        guard !started else { return }
        started = true
        stopped = false
        if #available(macOS 14.2, *) {
            if let l = AudioObjectID.system.addListener(kAudioHardwarePropertyProcessObjectList, handler: { [weak self] in
                self?.reconcile()
            }) {
                listeners.append(l)
            }
            if let l = AudioObjectID.system.addListener(kAudioHardwarePropertyDefaultOutputDevice, handler: { [weak self] in
                self?.reconcile()
            }) {
                listeners.append(l)
            }
        }
        // 兜底轮询放到 3 秒：进程列表变化、默认输出变化都已有监听即时 reconcile，
        // 这里只负责兜漏（系统偶发不派发属性通知），1 秒一轮等于每秒白枚举一次 CoreAudio
        timer = Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { [weak self] _ in
            self?.reconcile()
        }
        reconcile()
    }

    func stop() {
        stopped = true
        started = false
        enumDirty = false
        rulesSaveWork?.cancel()
        saveRules()
        timer?.invalidate()
        timer = nil
        for tap in taps.values { tap.invalidate() }
        taps.removeAll()
        for listener in listeners { listener.remove() }
        listeners.removeAll()
    }

    // MARK: 规则

    func volume(for appID: String) -> Float { rules[appID] ?? 1.0 }

    /// 每个应用一个固定的拖动盒子（缓存复用，行视图重绘时状态不丢）。
    func dragBox(for appID: String) -> VolumeDragBox {
        if let box = dragBoxes[appID] { return box }
        let box = VolumeDragBox()
        dragBoxes[appID] = box
        return box
    }

    func setVolume(_ volume: Float, for appID: String) {
        let clamped = min(max(volume, 0), 1)
        if clamped >= 1.0 {
            rules[appID] = nil
            scheduleSaveRules()
            // 拖动途中先只记规则：拆 tap 会动 CoreAudio 设备，拖到满刻度再拖回来容易反复拆建。
            // 松手后的 reconcile 会按 gain>=1 正常收口。
            if !isDragging, let tap = taps[appID] { remove(appID, tap, because: "恢复满音量") }
            return
        }
        rules[appID] = clamped
        scheduleSaveRules()
        if let tap = taps[appID] {
            tap.setGain(clamped, immediately: false)
        }
        // 无既有 tap 时不即时全量枚举重建，交给周期轮询/进程监听接管，避免拖动滑块阻塞主线程。
    }

    private func loadRules() {
        guard let dict = UserDefaults.standard.dictionary(forKey: Self.rulesKey) as? [String: Float] else { return }
        rules = dict
    }

    private func saveRules() {
        UserDefaults.standard.set(rules, forKey: Self.rulesKey)
    }

    /// 拖动滑块期间高频改动规则：延迟合并落盘，避免每档同步写盘阻塞主线程。
    private func scheduleSaveRules() {
        rulesSaveWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.saveRules() }
        rulesSaveWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3, execute: work)
    }

    // MARK: 主循环

    /// 用户正在拖动音量滑杆：这段时间暂停周期维护，避免每秒的 CoreAudio 查询 / 列表重赋打断拖动
    private(set) var isDragging = false

    /// 滑杆按下
    func beginInteraction() {
        isDragging = true
    }

    /// 滑杆松开：补一轮维护，把拖动期间攒下的变化一次收口
    func endInteraction() {
        guard isDragging else { return }
        isDragging = false
        reconcile()
    }

    /// 主线程入口：刷新默认输出设备，随后把进程枚举派到后台队列；枚举结果回到主线程再接管 tap。
    func reconcile() {
        guard #available(macOS 14.2, *) else { return }
        if isDragging { return }
        refreshDefaultOutput()
        if isEnumerating { enumDirty = true; return }
        isEnumerating = true
        enumQueue.async { [weak self] in
            let apps = self?.enumerateApps() ?? []
            DispatchQueue.main.async {
                guard let self else { return }
                self.isEnumerating = false
                self.applySnapshot(apps)
                if self.enumDirty {
                    self.enumDirty = false
                    self.reconcile()
                }
            }
        }
    }

    /// 主线程：应用后台枚举得到的应用快照，做列表 diff 与 tap 生命周期管理。
    private func applySnapshot(_ apps: [AudioApp]) {
        guard !stopped else { return }
        guard #available(macOS 14.2, *) else { return }
        let ids = apps.map(\.id)
        let prevIds = self.apps.map(\.id)
        // isPlaying 每秒都可能翻转，但它不参与 UI 展示；把它算进列表变化会让面板每秒整体重绘、
        // 把正在拖动的滑杆打断，所以这里只比较 id 与名称。
        let listChanged = ids != prevIds || zip(apps, self.apps).contains { $0.name != $1.name }
        if listChanged {
            self.apps = apps
            // 应用退出后它的拖动盒子不再需要，随列表变化一起回收，避免面板长期开着越攒越多
            let alive = Set(ids)
            if dragBoxes.count > alive.count {
                dragBoxes = dragBoxes.filter { alive.contains($0.key) }
            }
        }
        guard let defaultUID else {
            for (id, tap) in taps { remove(id, tap, because: "无可用输出设备") }
            return
        }

        let now = Date()
        let present = Dictionary(apps.map { ($0.id, $0) }, uniquingKeysWith: { _, last in last })

        // 已消失的应用：进程已退则拆除；进程还在但列表瞬时缺失给宽限。
        for (id, tap) in taps where present[id] == nil {
            if !tap.appIsAlive {
                remove(id, tap, because: "应用已退出")
                continue
            }
            let since = missingSince[id] ?? now
            missingSince[id] = since
            if now.timeIntervalSince(since) >= missingGrace {
                remove(id, tap, because: "音频进程缺失 \(Int(missingGrace))s")
            }
        }
        missingSince = missingSince.filter { present[$0.key] == nil && taps[$0.key] != nil }

        for app in apps {
            let gain = rules[app.id] ?? 1.0
            if gain >= 1.0 {
                if let tap = taps[app.id] { remove(app.id, tap, because: "直放") }
                continue
            }

            var tap = taps[app.id]
            if let existing = tap {
                existing.updateProcesses(app)
                existing.setGain(gain, immediately: false)
            } else {
                guard let made = makeTap(for: app, outputUID: defaultUID, rate: defaultRate, gain: gain) else { continue }
                taps[app.id] = made
                tap = made
            }
            guard let runningTap = tap else { continue }

            if app.isPlaying {
                silentSince[app.id] = nil
                if !runningTap.isRunning {
                    startTap(runningTap)
                } else if !runningTap.renderedRecently(within: 2) {
                    // 已在跑但不出声（设备静默掉线）：本轮拆除，下一轮重建。
                    remove(app.id, runningTap, because: "停止渲染")
                }
            } else if runningTap.isRunning {
                let since = silentSince[app.id] ?? now
                silentSince[app.id] = since
                if now.timeIntervalSince(since) >= silentSuspendAfter {
                    runningTap.suspend()
                }
            }
        }
    }

    private func refreshDefaultOutput() {
        guard let defaultID = AudioObjectID.system.read(kAudioHardwarePropertyDefaultOutputDevice, as: AudioObjectID.self) else {
            defaultUID = nil
            return
        }
        defaultUID = defaultID.readString(kAudioDevicePropertyDeviceUID)
        if let rate = defaultID.read(kAudioDevicePropertyNominalSampleRate, as: Float64.self), rate > 0 {
            defaultRate = rate
        }
    }

    // MARK: 进程枚举与分组

    private func enumerateApps() -> [AudioApp] {
        guard let objects = AudioObjectID.system.readList(kAudioHardwarePropertyProcessObjectList, of: AudioObjectID.self) else { return [] }
        var byApp: [String: AudioApp] = [:]
        // 本轮枚举内 pid → 运行实例缓存：上溯链与相邻进程可能命中同一 pid，避免重复构造 NSRunningApplication
        var appCache: [pid_t: NSRunningApplication] = [:]

        for object in objects {
            guard let pid = object.read(kAudioProcessPropertyPID, as: pid_t.self),
                  pid != ownPID, pid > 0, Self.belongsToUser(pid) else { continue }
            let isRunning = (object.read(kAudioProcessPropertyIsRunningOutput, as: UInt32.self) ?? 0) != 0
            guard let owner = Self.owningApp(of: pid, cache: &appCache), Self.isVisibleUserApp(owner) else { continue }
            let key = owner.bundleIdentifier ?? "pid:\(owner.processIdentifier)"

            var app = byApp[key] ?? AudioApp(
                id: key,
                name: owner.localizedName ?? key,
                pid: owner.processIdentifier,
                processes: [],
                isPlaying: false,
                icon: owner.icon ?? genericIcon)
            app.processes.append(object)
            app.isPlaying = app.isPlaying || isRunning
            byApp[key] = app
        }

        for key in byApp.keys { byApp[key]?.processes.sort() }
        return byApp.values.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    private static func owningApp(of pid: pid_t, cache: inout [pid_t: NSRunningApplication]) -> NSRunningApplication? {
        if let r = responsiblePID(pid), r != pid, let app = userApp(r, cache: &cache) { return app }
        var current = pid
        for _ in 0..<8 {
            if let app = userApp(current, cache: &cache) { return app }
            guard let parent = parentPID(current), parent > 1, parent != current else { break }
            current = parent
        }
        return NSRunningApplication(processIdentifier: pid)
    }

    private static func userApp(_ pid: pid_t, cache: inout [pid_t: NSRunningApplication]) -> NSRunningApplication? {
        if let cached = cache[pid] { return cached }
        guard let app = NSRunningApplication(processIdentifier: pid), app.bundleIdentifier != nil,
              app.activationPolicy != .prohibited,
              isVisibleUserApp(app) else { return nil }
        cache[pid] = app
        return app
    }

    /// 仅保留用户安装的可见应用；剔除系统守护进程、XPC 服务与扩展（.appex/.xpc/PlugIns）。
    private static func isVisibleUserApp(_ app: NSRunningApplication) -> Bool {
        guard let path = app.bundleURL?.path else { return false }
        if path.contains(".appex/") || path.contains(".xpc/") || path.contains("/PlugIns/") { return false }
        if path.hasPrefix("/System/") || path.hasPrefix("/usr/") || path.hasPrefix("/opt/") { return false }
        if path.hasPrefix("/Library/") { return false }
        return true
    }

    private static func processInfo(_ pid: pid_t) -> kinfo_proc? {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        guard sysctl(&mib, 4, &info, &size, nil, 0) == 0, size > 0 else { return nil }
        return info
    }

    private static func parentPID(_ pid: pid_t) -> pid_t? { processInfo(pid)?.kp_eproc.e_ppid }

    private static func belongsToUser(_ pid: pid_t) -> Bool {
        processInfo(pid)?.kp_eproc.e_ucred.cr_uid == getuid()
    }

    private typealias ResponsibleFn = @convention(c) (pid_t) -> pid_t
    private static let responsibleFn: ResponsibleFn? = {
        guard let sym = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "responsibility_get_pid_responsible_for_pid")
        else { return nil }
        return unsafeBitCast(sym, to: ResponsibleFn.self)
    }()

    private static func responsiblePID(_ pid: pid_t) -> pid_t? {
        guard let fn = responsibleFn else { return nil }
        let r = fn(pid)
        return r > 0 ? r : nil
    }

    // MARK: tap 装配与拆除

    @available(macOS 14.2, *)
    private func makeTap(for app: AudioApp, outputUID: String, rate: Double, gain: Float) -> TapHandle? {
        do {
            let tap = try AppTap(app: app, outputUID: outputUID, sampleRate: rate, gain: gain)
            problem = nil
            return tap
        } catch {
            problem = "无法接管 \(app.name)：\(error.localizedDescription)。请在系统设置 → 隐私与安全性 → 屏幕与系统音频录制中授权。"
            return nil
        }
    }

    private func startTap(_ tap: TapHandle) {
        do {
            try tap.start()
        } catch {
            if taps[tap.appID] === tap { taps[tap.appID] = nil }
            tap.invalidate()
            problem = "启动 \(tap.appName) 的音频接管失败：\(error.localizedDescription)"
        }
    }

    private func remove(_ appID: String, _ tap: TapHandle, because reason: String) {
        tap.invalidate()
        if taps[appID] === tap { taps[appID] = nil }
        silentSince[appID] = nil
        missingSince[appID] = nil
    }
}

// MARK: - 应用音量面板

struct VolumeSidePanelView: View {
    /// 只取玻璃强度这一个值：这个面板如果整体订阅 PowerModel，
    /// 主面板每秒刷新指标都会连带重绘整个面板并重建所有滑杆，拖动时明显发卡。
    let glassStrength: Double
    @ObservedObject var engine: VolumeEngine

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .center, spacing: 6) {
                Text("应用音量")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.secondary)
                Spacer(minLength: 8)
                if !engine.isSupported {
                    Text("需 macOS 14.2+")
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                }
            }
            Divider()

            if let problem = engine.problem {
                Text(problem)
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(3)
            }

            if engine.apps.isEmpty {
                Text("当前没有正在发声的应用")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
            } else {
                ForEach(engine.apps) { app in
                    VolumeRowView(engine: engine, drag: engine.dragBox(for: app.id), app: app)
                }
            }
        }
        .padding(14)
        .frame(width: 330)
        .background(LiquidGlassBackground(strength: glassStrength))
    }
}

/// 单行的拖动值：独立的小对象，只有这一行订阅它，
/// 拖动时不会带着整个面板一起重算。
final class VolumeDragBox: ObservableObject {
    @Published var value: Float?
}

/// 单行音量：拖动中的数值放在本行的 drag 盒子里，松手才把拖动标记交回引擎补一轮维护，
/// 这样滑杆不会被每秒的列表刷新或面板重绘打断。
private struct VolumeRowView: View {
    @ObservedObject var engine: VolumeEngine
    @ObservedObject var drag: VolumeDragBox
    let app: AudioApp

    private var value: Float { drag.value ?? engine.volume(for: app.id) }

    var body: some View {
        HStack(alignment: .center, spacing: 9) {
            Image(nsImage: app.icon)
                .resizable()
                .frame(width: 22, height: 22)
                .cornerRadius(5)
            VStack(alignment: .leading, spacing: 3) {
                Text(app.name)
                    .font(.system(size: 12, design: .rounded))
                    .lineLimit(1)
                Slider(
                    value: Binding(get: { value },
                                   set: { v in
                                       drag.value = v
                                       engine.setVolume(v, for: app.id)
                                   }),
                    in: 0...1,
                    onEditingChanged: { editing in
                        if editing {
                            engine.beginInteraction()
                        } else {
                            drag.value = nil
                            engine.endInteraction()
                        }
                    }
                )
                .controlSize(.small)
                .noFocusEffect()
            }
            Text("\(Int((value * 100).rounded()))%")
                .font(.system(size: 11.5, design: .rounded))
                .monospacedDigit()
                .foregroundStyle(.secondary)
                .frame(width: 42, alignment: .trailing)
        }
    }
}
