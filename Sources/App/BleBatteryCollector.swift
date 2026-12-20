import Foundation
import CoreBluetooth

/// 通过 CoreBluetooth GATT 电池服务（Service `0x180F` / Characteristic `0x2A19`）
/// 读取已连接 BLE 键盘 / 鼠标等外设的剩余电量。
///
/// 说明：HID-over-GATT 设备可能被系统蓝牙栈独占，第三方中心连不上；
/// 此时本采集器返回空，由上层 HID 注册表采集兜底（可能读不到电量）。
enum BleBatteryCollector {
    static func collect() -> [BatteryDevice] {
        BleCentral.shared.readConnectedBatteryLevels(timeout: 4.0)
    }
}

private final class BleCentral: NSObject, CBCentralManagerDelegate, CBPeripheralDelegate {
    static let shared = BleCentral()

    private let queue = DispatchQueue(label: "com.shaonian.powerbar.ble")
    private var manager: CBCentralManager!

    private let batteryService = CBUUID(string: "180F")
    private let batteryLevelChar = CBUUID(string: "2A19")

    private var pending: [UUID: DispatchSemaphore] = [:]
    private var results: [UUID: BatteryDevice] = [:]
    private var overall: DispatchSemaphore?
    private var pendingCount = 0

    private override init() {
        super.init()
        manager = CBCentralManager(
            delegate: self,
            queue: queue,
            options: [CBCentralManagerOptionShowPowerAlertKey: true])
    }

    /// 同步等待已连接外设的电量读取；超时后按已读到的结果返回。
    func readConnectedBatteryLevels(timeout: TimeInterval) -> [BatteryDevice] {
        queue.sync {
            guard manager.state == .poweredOn else { return }
            let peripherals = manager.retrieveConnectedPeripherals(withServices: [batteryService])
            guard !peripherals.isEmpty else { return }

            results.removeAll()
            pending.removeAll()
            pendingCount = peripherals.count
            overall = DispatchSemaphore(value: 0)

            for peripheral in peripherals {
                peripheral.delegate = self
                let sem = DispatchSemaphore(value: 0)
                pending[peripheral.identifier] = sem
                manager.connect(peripheral, options: nil)
            }
        }
        _ = overall?.wait(timeout: .now() + timeout)
        return queue.sync { Array(results.values) }
    }

    // MARK: - CBCentralManagerDelegate

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        // 状态由下一次采集周期读取；未上电时本次直接返回空。
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        peripheral.discoverServices([batteryService])
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        complete(peripheral.identifier)
    }

    // MARK: - CBPeripheralDelegate

    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        guard let services = peripheral.services else {
            complete(peripheral.identifier); return
        }
        for service in services where service.uuid == batteryService {
            peripheral.discoverCharacteristics([batteryLevelChar], for: service)
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        guard let characteristics = service.characteristics else {
            complete(peripheral.identifier); return
        }
        for characteristic in characteristics where characteristic.uuid == batteryLevelChar {
            peripheral.readValue(for: characteristic)
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        defer { complete(peripheral.identifier) }
        guard characteristic.uuid == batteryLevelChar,
              let data = characteristic.value, let byte = data.first else { return }
        let level = Int(byte)
        guard (0...100).contains(level) else { return }

        let name = peripheral.name ?? "蓝牙设备"
        results[peripheral.identifier] = BatteryDevice(
            id: "ble-\(peripheral.identifier.uuidString)",
            name: name,
            kind: Self.kind(for: name),
            level: level,
            isCharging: false,
            transport: "BLE",
            updatedAt: Date())
    }

    // MARK: - 工具

    private func complete(_ id: UUID) {
        pending[id]?.signal()
        pending[id] = nil
        pendingCount -= 1
        if pendingCount <= 0 { overall?.signal() }
    }

    private static func kind(for name: String) -> BatteryDevice.Kind {
        let lower = name.lowercased()
        if lower.contains("mouse") || name.contains("鼠标") { return .mouse }
        if lower.contains("keyboard") || name.contains("键盘") { return .keyboard }
        return .other
    }
}
