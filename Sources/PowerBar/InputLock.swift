//
//  InputLock.swift
//  小电表 · 锁定输入法
//
//  开启后后台轮询当前输入源：一旦被切到别的输入法，自动切回所选；
//  「地址栏 / 密码框也锁定」关闭时，聚焦在搜索框 / 密码框等特殊输入框上不强制切回。
//
//  输入源枚举与切换走 Carbon/HIToolbox 的 TIS（Text Input Sources）API；
//  特殊框识别走无障碍（辅助功能）AX（未授权时按普通框处理）。

import AppKit
import Carbon
import Foundation
import SwiftUI

/// 一个本机已启用的键盘输入源（输入法 / 键盘布局）
struct InputSourceItem: Identifiable, Hashable {
    let id: String
    let name: String
}

final class InputLockManager: NSObject, ObservableObject {

    // MARK: - 持久化设置

    /// 总开关：开启后后台监测并把输入源固定为所选
    @Published var enabled: Bool {
        didSet {
            UserDefaults.standard.set(enabled, forKey: Self.enabledKey)
            syncTimer()
        }
    }

    /// 选中的锁定输入源 ID（空字符串表示未指定）
    @Published var selectedID: String {
        didSet {
            UserDefaults.standard.set(selectedID, forKey: Self.selectedKey)
            syncTimer()
        }
    }

    /// 地址栏 / 密码框等特殊框是否也强制锁定（关闭时这些框保持系统默认）
    @Published var specialFieldsLocked: Bool {
        didSet { UserDefaults.standard.set(specialFieldsLocked, forKey: Self.specialKey) }
    }

    /// 本机已启用的键盘输入源列表
    @Published private(set) var sources: [InputSourceItem] = []

    /// 无障碍（辅助功能）是否已授权（用于识别聚焦的特殊输入框）
    @Published private(set) var axTrusted: Bool = AXIsProcessTrusted()

    /// 当前系统对该权限项的中文名称：macOS 27 起为「无障碍」，更早为「辅助功能」
    static var axPermissionName: String {
        ProcessInfo.processInfo.operatingSystemVersion.majorVersion >= 27 ? "无障碍" : "辅助功能"
    }

    private static let enabledKey = "inputLock.enabled"
    private static let selectedKey = "inputLock.selectedID"
    private static let specialKey = "inputLock.specialFieldsLocked"

    private var timer: Timer?
    private var refs: [String: TISInputSource] = [:]

    override init() {
        let def = UserDefaults.standard
        enabled = def.bool(forKey: Self.enabledKey)
        selectedID = def.string(forKey: Self.selectedKey) ?? ""
        specialFieldsLocked = def.bool(forKey: Self.specialKey)
        super.init()
        reloadSources()
    }

    func start() {
        syncTimer()
    }

    func stop() {
        timer?.invalidate()
        timer = nil
    }

    /// 按开关状态惰性启停轮询定时器：只有总开关开启且已选定输入源时才起 1s 轮询，
    /// 关闭或未选源时停掉定时器，避免常驻空轮询。
    private func syncTimer() {
        let shouldRun = enabled && !selectedID.isEmpty
        if shouldRun && timer == nil {
            timer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
                self?.poll()
            }
            // 挂到 common mode：右键面板 / 菜单 / 滑杆拖动等事件追踪期间定时器也照常推进，
            // 否则切输入法后要等菜单收起才纠正（功耗调度器已这么做，这里原先漏了）
            if let timer { RunLoop.main.add(timer, forMode: .common) }
            poll()
        } else if !shouldRun, timer != nil {
            timer?.invalidate()
            timer = nil
        }
    }

    /// 重新枚举本机已启用的键盘输入源（打开面板或系统输入法变化时调用）
    func reloadSources() {
        guard let listRaw = TISCreateInputSourceList(nil, false) else { return }
        // Create 接口返回 +1 引用，takeRetainedValue 交由 ARC 释放，避免 CFArray 泄漏
        let list = listRaw.takeRetainedValue() as CFArray
        var items: [InputSourceItem] = []
        var refs: [String: TISInputSource] = [:]
        for i in 0..<CFArrayGetCount(list) {
            guard let p = CFArrayGetValueAtIndex(list, i) else { continue }
            let ref = Unmanaged<TISInputSource>.fromOpaque(p).takeUnretainedValue()
            guard let id = propString(ref, kTISPropertyInputSourceID) else { continue }
            guard let type = propString(ref, kTISPropertyInputSourceType), Self.isKeyboardType(type) else { continue }
            let name = propString(ref, kTISPropertyLocalizedName) ?? id
            items.append(InputSourceItem(id: id, name: name))
            refs[id] = ref
        }
        items.sort { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        self.sources = items
        self.refs = refs
        if !selectedID.isEmpty && refs[selectedID] == nil {
            selectedID = ""
        }
    }

    /// 选择锁定的输入源
    func select(id: String) {
        selectedID = id
    }

    /// 发起无障碍（辅助功能）授权请求：带系统弹框提示，把本应用记入系统权限列表，并刷新授权状态
    func requestAccessibility() {
        let promptKey = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        let opts: [String: Any] = [promptKey: true]
        _ = AXIsProcessTrustedWithOptions(opts as CFDictionary)
        axTrusted = AXIsProcessTrusted()
    }

    /// 打开系统设置 → 隐私与安全性 → 无障碍 / 辅助功能
    func openAccessibilitySettings() {
        guard let url = URL(string: "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?Privacy_Accessibility") else { return }
        NSWorkspace.shared.open(url)
    }

    // MARK: - 后台轮询

    private func poll() {
        let trusted = AXIsProcessTrusted()
        if axTrusted != trusted { axTrusted = trusted }
        guard enabled, !selectedID.isEmpty, let target = refs[selectedID] else { return }
        guard let currentRaw = TISCopyCurrentKeyboardInputSource() else { return }
        // Copy 接口返回 +1 引用，takeRetainedValue 交由 ARC 释放，避免输入源引用泄漏
        let current = currentRaw.takeRetainedValue()
        guard let curID = propString(current, kTISPropertyInputSourceID) else { return }
        guard curID != selectedID else { return }
        // 关闭「特殊框也锁定」且当前聚焦在搜索框 / 密码框时，跳过本次切回
        if !specialFieldsLocked, focusedInSpecialField(trusted: trusted) { return }
        _ = TISSelectInputSource(target)
    }

    // MARK: - 辅助功能：识别聚焦的特殊输入框

    private func focusedInSpecialField(trusted: Bool) -> Bool {
        guard trusted else { return false }
        let system = AXUIElementCreateSystemWide()
        var focused: AnyObject?
        guard AXUIElementCopyAttributeValue(system, "AXFocusedUIElement" as CFString, &focused) == .success,
              let el = focused as! AXUIElement? else { return false }
        var subrole: AnyObject?
        AXUIElementCopyAttributeValue(el, "AXSubrole" as CFString, &subrole)
        guard let sub = subrole as? String else { return false }
        return sub == "AXPasswordTextField" || sub == "AXSecureTextField" || sub == "AXSearchField"
    }

    // MARK: - TIS 取值

    private func propString(_ ref: TISInputSource, _ key: CFString) -> String? {
        guard let p = TISGetInputSourceProperty(ref, key) else { return nil }
        return Unmanaged<CFString>.fromOpaque(UnsafeRawPointer(p)).takeUnretainedValue() as String
    }

    private static func isKeyboardType(_ type: String) -> Bool {
        type == (kTISTypeKeyboardLayout as String) ||
        type == (kTISTypeKeyboardInputMethodWithoutModes as String) ||
        type == (kTISTypeKeyboardInputMethodModeEnabled as String)
    }
}

// MARK: - 二级面板视图

struct InputLockSidePanelView: View {
    /// 只取玻璃强度，不订阅 PowerModel：面板不随功耗每秒刷新重绘
    let glassStrength: Double
    @ObservedObject var manager: InputLockManager

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .center, spacing: 6) {
                Text("锁定输入法")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.secondary)
                Spacer(minLength: 8)
            }
            Divider()

            Toggle("锁定输入法", isOn: $manager.enabled)

            Menu {
                ForEach(manager.sources) { item in
                    Button {
                        manager.select(id: item.id)
                    } label: {
                        HStack(spacing: 7) {
                            Text(item.name)
                            Spacer()
                            if manager.selectedID == item.id {
                                Image(systemName: "checkmark")
                                    .font(.system(size: 11, weight: .semibold))
                            }
                        }
                    }
                }
            } label: {
                HStack(spacing: 8) {
                    Text(selectedName)
                        .foregroundStyle(manager.selectedID.isEmpty ? .secondary : .primary)
                    Spacer()
                    Image(systemName: "chevron.down")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(Capsule().fill(Color.primary.opacity(0.07)))
            }
            .disabled(!manager.enabled)
            .buttonStyle(.plain)
            .noFocusEffect()

            Toggle("地址栏、密码框也锁定", isOn: $manager.specialFieldsLocked)
                .disabled(!manager.enabled)

            if !manager.axTrusted {
                Text("识别地址栏 / 密码框需要\(InputLockManager.axPermissionName)权限：系统设置 → 隐私与安全性 → \(InputLockManager.axPermissionName)，允许小电表。未授权时这些输入框不参与识别。")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(4)
                Button("在系统设置中授权") {
                    manager.requestAccessibility()
                    manager.openAccessibilitySettings()
                }
                .font(.system(size: 11.5))
            }
        }
        .padding(14)
        .frame(width: 330)
        .background(LiquidGlassBackground(strength: glassStrength))
    }

    private var selectedName: String {
        manager.sources.first { $0.id == manager.selectedID }?.name ?? "选择输入法"
    }
}
