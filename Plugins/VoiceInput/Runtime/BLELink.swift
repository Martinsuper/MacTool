@preconcurrency import CoreBluetooth
import Foundation

/// One connection attempt per instance. All callbacks and continuations belong to queue.
final class BLELink: NSObject, VoiceConnection, @unchecked Sendable {
    static let serviceUUID = CBUUID(string: "df56f852-4348-4fe0-925f-803909a5ad09")
    static let streamUUID = CBUUID(string: "df56f852-4348-4fe0-925f-803909a5ad0a")
    static let cmdUUID = CBUUID(string: "df56f852-4348-4fe0-925f-803909a5ad0b")
    enum Phase { case bluetoothOff(String), scanning, connecting, subscribed(String), lost }
    private let queue = DispatchQueue(label: "aivoice.ble")
    private var central: CBCentralManager!
    private var peripheral: CBPeripheral?
    private var streamChar: CBCharacteristic?
    private var cmdChar: CBCharacteristic?
    private let onEvent: (Data) -> Void
    private let onAudio: (Data) -> Void
    private let onLinkLost: () -> Void
    private let onPhase: (Phase) -> Void
    /// 期望的广播名（配置 bleName）：广播名非空且不匹配时不连接该设备。
    /// 固件无应用层认证，这是抬高伪造门槛的第一道校验，不替代已绑定设备 ID 校验。
    private let expectedDeviceName: String?
    private var assembler = VoiceFrameAssembler()
    private var setup: CheckedContinuation<Void, Error>?
    private var write: CheckedContinuation<Void, Error>?
    private var writeTag: UInt64 = 0
    private var stageTag: UInt64 = 0
    private var closed = false
    private var scanning = false
    private var waitingPower = false
    private var knownAttempt = false
    private var scanAfterCancellation = false
    static let lastPeripheralKey = "ble.lastSubscribedPeripheral"
    private let identityLock = NSLock()
    private var subscribedIdentifier: String?
    var deviceIdentifier: String? {
        identityLock.lock(); defer { identityLock.unlock() }
        return subscribedIdentifier
    }

    private var subscribeAttempts = 0
    private var scanTimeout: TimeInterval = 10
    private(set) var deviceInfo = "" /* 名称 + 发现时 RSSI，供面板展示 */

    init(onEvent: @escaping (Data) -> Void, onAudio: @escaping (Data) -> Void,
         onLinkLost: @escaping () -> Void, onPhase: @escaping (Phase) -> Void,
         expectedDeviceName: String? = nil) {
        self.onEvent = onEvent; self.onAudio = onAudio
        self.onLinkLost = onLinkLost; self.onPhase = onPhase
        self.expectedDeviceName = expectedDeviceName
        super.init()
        central = CBCentralManager(delegate: self, queue: queue)
    }

    func connectAndSubscribe(scanTimeout: TimeInterval = 10) async throws {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                queue.async { [self] in
                    guard !closed else { cont.resume(throwing: BLEError.cancelled); return }
                    guard setup == nil else { cont.resume(throwing: BLEError.busy); return }
                    setup = cont; self.scanTimeout = scanTimeout
                    queue.asyncAfter(deadline: .now() + 60) { [weak self] in
                        guard let self, self.setup != nil else { return }
                        self.terminate(BLEError.setupTimeout("连接总超时"))
                    }
                    switch central.state {
                    case .poweredOn: beginReconnect()
                    case .unknown, .resetting:
                        waitingPower = true
                        armTimeout("蓝牙初始化", seconds: 15)
                    default:
                        terminate(BLEError.bluetooth(BLEError.stateName(central.state)),
                                  phase: .bluetoothOff(BLEError.stateName(central.state)))
                    }
                }
            }
        } onCancel: { self.shutdown() }
    }

    private func armTimeout(_ stage: String, seconds: TimeInterval) {
        stageTag &+= 1
        let tag = stageTag
        queue.asyncAfter(deadline: .now() + seconds) { [weak self] in
            guard let self, !self.closed, self.setup != nil, self.stageTag == tag else { return }
            self.terminate(BLEError.setupTimeout(stage))
        }
    }

    private func beginScan() {
        waitingPower = false; scanning = true
        onPhase(.scanning)
        central.scanForPeripherals(withServices: [Self.serviceUUID])
        Log.line("[ble] 开始扫描")
        armTimeout("扫描设备", seconds: scanTimeout)
    }

    private func beginReconnect() {
        waitingPower = false
        guard let saved = UserDefaults.standard.string(forKey: Self.lastPeripheralKey),
              let id = UUID(uuidString: saved),
              let known = central.retrievePeripherals(withIdentifiers: [id]).first else {
            beginScan(); return
        }
        knownAttempt = true
        peripheral = known; known.delegate = self
        deviceInfo = known.name ?? "passport-voice"
        onPhase(.connecting)
        Log.line("[ble] 直接重连已知设备 \(id)")
        stageTag &+= 1
        let tag = stageTag
        central.connect(known)
        queue.asyncAfter(deadline: .now() + 2) { [weak self] in
            guard let self, !self.closed, self.setup != nil,
                  self.knownAttempt, self.stageTag == tag else { return }
            self.fallBackToScan()
        }
    }

    private func fallBackToScan() {
        knownAttempt = false
        guard let peripheral, peripheral.state != .disconnected else {
            resumeScan(); return
        }
        // Wait for cancellation before scanning: late callbacks from the old
        // connection must never terminate a newly discovered connection.
        scanAfterCancellation = true
        armTimeout("取消直接重连", seconds: 3)
        let tag = stageTag
        central.cancelPeripheralConnection(peripheral)
        if peripheral.state == .disconnected {
            resumeScan(); return
        }
        // Cancelling a pending (.connecting) request on macOS may transition to
        // .disconnected without delivering didDisconnectPeripheral/didFailToConnect.
        queue.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            guard let self, !self.closed, self.setup != nil,
                  self.scanAfterCancellation, self.stageTag == tag,
                  self.peripheral?.state == .disconnected else { return }
            self.resumeScan()
        }
    }

    private func resumeScan() {
        peripheral?.delegate = nil; peripheral = nil
        scanAfterCancellation = false
        Log.line("[ble] 直接重连未就绪，回退扫描")
        beginScan()
    }

    func writeCMD(_ data: Data) async throws {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                queue.async { [self] in
                    guard !closed, let peripheral, let cmdChar, peripheral.state == .connected else {
                        cont.resume(throwing: BLEError.notConnected); return
                    }
                    guard write == nil else { cont.resume(throwing: BLEError.busy); return }
                    write = cont; writeTag &+= 1
                    let tag = writeTag
                    peripheral.writeValue(data, for: cmdChar, type: .withResponse)
                    queue.asyncAfter(deadline: .now() + 5) { [weak self] in
                        guard let self, self.write != nil, self.writeTag == tag else { return }
                        // Do not reuse this ATT write slot after a timed-out acknowledgement.
                        self.terminate(BLEError.writeTimeout)
                    }
                }
            }
        } onCancel: { self.shutdown() }
    }

    func shutdown() { queue.async { [self] in terminate(BLEError.cancelled) } }

    private func terminate(_ error: Error, phase: Phase = .lost) {
        guard !closed else { return }
        closed = true; scanning = false; waitingPower = false; stageTag &+= 1
        identityLock.lock(); subscribedIdentifier = nil; identityLock.unlock()
        central.stopScan()
        if let peripheral {
            peripheral.delegate = nil
            if peripheral.state != .disconnected { central.cancelPeripheralConnection(peripheral) }
        }
        assembler.reset(); streamChar = nil; cmdChar = nil
        let pendingSetup = setup; setup = nil
        let pendingWrite = write; write = nil
        pendingSetup?.resume(throwing: error)
        pendingWrite?.resume(throwing: error)
        Log.line("[ble] 链路终止：\(error)")
        onPhase(phase); onLinkLost()
        central.delegate = nil
    }

    private func current(_ p: CBPeripheral) -> Bool { !closed && peripheral === p }
    private func attemptSubscribe() {
        guard !closed, setup != nil, let peripheral, let streamChar else { return }
        subscribeAttempts += 1
        peripheral.setNotifyValue(true, for: streamChar)
    }
}

extension BLELink: CBCentralManagerDelegate {
    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        guard !closed else { return }
        if central.state == .poweredOn {
            if waitingPower && setup != nil { beginReconnect() }
        } else if central.state != .unknown && central.state != .resetting {
            terminate(BLEError.bluetooth(BLEError.stateName(central.state)),
                      phase: .bluetoothOff(BLEError.stateName(central.state)))
        }
    }

    func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
                        advertisementData: [String: Any], rssi RSSI: NSNumber) {
        guard scanning, !closed else { return }
        let name = (advertisementData[CBAdvertisementDataLocalNameKey] as? String)
            ?? peripheral.name ?? "BLE 设备"
        if let expectedDeviceName, !expectedDeviceName.isEmpty, name != "BLE 设备",
           !name.hasPrefix(expectedDeviceName) {
            Log.line("[ble] 发现非预期设备 \(peripheral.identifier.uuidString) name=\(name)，不连接")
            return
        }
        scanning = false; central.stopScan()
        Log.line("[ble] 发现设备 \(peripheral.identifier.uuidString) rssi=\(RSSI)")
        deviceInfo = "\(name) · \(RSSI) dBm"
        self.peripheral = peripheral; peripheral.delegate = self
        onPhase(.connecting); armTimeout("连接设备", seconds: 12)
        central.connect(peripheral)
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        guard current(peripheral) else { return }
        if scanAfterCancellation { central.cancelPeripheralConnection(peripheral); return }
        knownAttempt = false
        Log.line("[ble] 已连接，发现服务")
        armTimeout("发现服务", seconds: 10)
        peripheral.discoverServices([Self.serviceUUID])
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        guard current(peripheral) else { return }
        if scanAfterCancellation { resumeScan(); return }
        if knownAttempt { fallBackToScan(); return }
        Log.line("[ble] 连接失败：\(String(describing: error))")
        terminate(error ?? BLEError.notConnected)
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        guard current(peripheral) else { return }
        if scanAfterCancellation { resumeScan(); return }
        Log.line("[ble] 断开连接：\(String(describing: error))")
        terminate(error ?? BLEError.notConnected)
    }
}

extension BLELink: CBPeripheralDelegate {
    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        guard current(peripheral) else { return }
        guard error == nil, let service = peripheral.services?.first(where: { $0.uuid == Self.serviceUUID }) else {
            terminate(error ?? BLEError.setupTimeout("服务发现失败")); return
        }
        armTimeout("发现特征", seconds: 10)
        peripheral.discoverCharacteristics([Self.streamUUID, Self.cmdUUID], for: service)
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        guard current(peripheral) else { return }
        guard error == nil,
              let stream = service.characteristics?.first(where: { $0.uuid == Self.streamUUID }),
              let cmd = service.characteristics?.first(where: { $0.uuid == Self.cmdUUID }) else {
            terminate(error ?? BLEError.setupTimeout("特征发现失败")); return
        }
        streamChar = stream; cmdChar = cmd
        armTimeout("订阅音频", seconds: 45)
        attemptSubscribe()
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic, error: Error?) {
        guard current(peripheral), characteristic.uuid == Self.streamUUID else { return }
        guard setup != nil else {
            if error != nil || !characteristic.isNotifying {
                terminate(error ?? BLEError.notConnected)
            }
            return
        }
        if error == nil && characteristic.isNotifying {
            identityLock.lock(); subscribedIdentifier = peripheral.identifier.uuidString; identityLock.unlock()
            UserDefaults.standard.set(peripheral.identifier.uuidString, forKey: Self.lastPeripheralKey)
            stageTag &+= 1
            let cont = setup; setup = nil
            Log.line("[ble] 订阅成功")
            onPhase(.subscribed(deviceInfo)); cont?.resume()
        } else if subscribeAttempts < 15 {
            Log.line("[ble] 订阅未就绪，3 秒后重试（\(subscribeAttempts)/15）")
            queue.asyncAfter(deadline: .now() + 3) { [weak self] in self?.attemptSubscribe() }
        } else { terminate(BLEError.subscribeFailed(subscribeAttempts)) }
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        guard current(peripheral), error == nil, characteristic.uuid == Self.streamUUID,
              let data = characteristic.value, let frame = assembler.consume(data) else { return }
        if frame.type == 2 { onEvent(frame.payload) }
        else { onAudio(Data([frame.sequence, 0x80]) + frame.payload) }
    }

    func peripheral(_ peripheral: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic, error: Error?) {
        guard current(peripheral), characteristic.uuid == Self.cmdUUID, let cont = write else { return }
        write = nil
        if let error { cont.resume(throwing: error) } else { cont.resume() }
    }
}

enum BLEError: Error, CustomStringConvertible {
    case busy, bluetooth(String), setupTimeout(String), subscribeFailed(Int), notConnected, writeTimeout, cancelled
    static func stateName(_ state: CBManagerState) -> String {
        switch state {
        case .poweredOff: return "蓝牙已关闭"
        case .unauthorized: return "蓝牙权限未授予"
        case .unsupported: return "设备不支持 BLE"
        case .resetting: return "蓝牙重置中"
        case .unknown: return "蓝牙初始化中"
        default: return "蓝牙不可用"
        }
    }

    var description: String {
        switch self {
        case .busy: return "蓝牙操作进行中"
        case .bluetooth(let message): return message
        case .setupTimeout(let stage): return "\(stage)超时或失败，将自动重连"
        case .subscribeFailed(let count): return "订阅失败（已重试 \(count) 次）"
        case .notConnected: return "设备未连接"
        case .writeTimeout: return "下行写入无确认"
        case .cancelled: return "链路已关闭"
        }
    }
}
