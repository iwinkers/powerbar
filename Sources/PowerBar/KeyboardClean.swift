//
//  KeyboardClean.swift
//  小电表 · 清洁我的键盘
//
//  开启「禁用键盘」后，通过全局 CGEventTap 拦截实体键盘的按键 / 修饰键事件，
//  使其不进入前台应用，便于清洁键盘时避免误触；关闭后解除拦截。
//  鼠标 / 触控板事件不在拦截范围内。开关为本次会话内存态，重启默认关闭。

import AppKit
import Foundation
import SwiftUI

final class KeyboardCleanManager: NSObject, ObservableObject {

    /// 禁用键盘开关（本次会话内存态，不持久化，重启默认关闭）
    @Published var disabled: Bool = false {
        didSet { applyTap() }
    }

    /// 无障碍（辅助功能）是否已授权（全局事件 tap 需要）
    @Published private(set) var axTrusted: Bool = AXIsProcessTrusted()

    private var tap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?

    override init() {
        super.init()
    }

    func start() {
        // 会话内开关默认关闭；无需恢复遗留拦截
    }

    func stop() {
        destroyTap()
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

    // MARK: - 事件 tap

    private func applyTap() {
        axTrusted = AXIsProcessTrusted()
        if disabled, axTrusted {
            installTap()
        } else {
            destroyTap()
        }
    }

    private func installTap() {
        guard tap == nil else { return }
        let eventsOfInterest: CGEventMask =
            (1 << CGEventType.keyDown.rawValue) |
            (1 << CGEventType.keyUp.rawValue) |
            (1 << CGEventType.flagsChanged.rawValue)

        let pointer = Unmanaged.passUnretained(self).toOpaque()
        guard let port = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: eventsOfInterest,
            callback: Self.callback,
            userInfo: pointer
        ) else {
            // 未授权或创建失败：回退关闭态，避免界面显示开启但实际未拦截
            DispatchQueue.main.async { [weak self] in
                self?.disabled = false
                self?.axTrusted = false
            }
            return
        }
        tap = port
        let source = CFMachPortCreateRunLoopSource(nil, port, 0)
        runLoopSource = source
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: port, enable: true)
    }

    private func destroyTap() {
        if let source = runLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
            runLoopSource = nil
        }
        if let port = tap {
            CGEvent.tapEnable(tap: port, enable: false)
            CFMachPortInvalidate(port)
            tap = nil
        }
    }

    private static let callback: CGEventTapCallBack = { _, type, event, userData in
        guard let raw = userData else { return Unmanaged.passUnretained(event) }
        let manager = Unmanaged<KeyboardCleanManager>.fromOpaque(raw).takeUnretainedValue()
        guard manager.disabled else { return Unmanaged.passUnretained(event) }
        // 仅拦截键盘按键 / 修饰键事件，其余事件原样放行
        if type == .keyDown || type == .keyUp || type == .flagsChanged {
            return nil
        }
        return Unmanaged.passUnretained(event)
    }
}

// MARK: - 二级面板视图

struct KeyboardCleanSidePanelView: View {
    @ObservedObject var model: PowerModel
    @ObservedObject var manager: KeyboardCleanManager

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .center, spacing: 6) {
                Text("清洁我的键盘")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.secondary)
                Spacer(minLength: 8)
            }
            Divider()

            Toggle("禁用键盘", isOn: $manager.disabled)

            Text("开启后实体键盘按键将被忽略，便于清洁键盘；鼠标与触控板不受影响。再次关闭开关即可恢复。")
                .font(.system(size: 10.5))
                .foregroundStyle(.secondary)
                .lineLimit(3)

            if !manager.axTrusted {
                Text("拦截键盘事件需要\(InputLockManager.axPermissionName)权限：系统设置 → 隐私与安全性 → \(InputLockManager.axPermissionName)，允许小电表。未授权时无法禁用键盘。")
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
        .background(LiquidGlassBackground(strength: model.glassStrength))
    }
}
