import Combine
import CoreBluetooth
import Foundation
import Security

struct DiscoveredDevice: Identifiable, Equatable {
    let id: UUID
    var name: String?
    var rssi: Int
    var advertisedServices: [String]

    var modelLabel: String? {
        VehicleModelCatalog.displayName(forAdvertisedName: name)
    }

    var isCandidate: Bool {
        VehicleModelCatalog.isVehicleCandidate(advertisedName: name)
    }

    var isNavigationChannel: Bool {
        name?.hasPrefix("NBNavi") == true
    }
}

struct VehicleIdentity: Equatable {
    let savedKeyOnVehicle: Bool
    let authParameter: Data
    let serialBytes: Data
    let serial: String
}

/// BFG battery-metering module state (module 0x10).
struct BfgState: Equatable {
    var profile: UInt8
    var soc: UInt8
    var capacityMah: Int
    var disVoltageConfig: Int?
}

/// BFG profile byte encoding: (capacity index << 4) | voltage code,
/// voltage code 0=72V, 1=60V, 2=48V. Table transcribed from the
/// MIT-licensed NinebotDebug-web bfg.ts (see NOTICE.md).
enum BfgProfile {
    static let capacityTableMah: [Int] = [
        20000, 10500, 18000, 36000,
        10500, 26000, 14000, 38000,
        13000, 22000, 39000, 45000,
        46000, 55000, 52000, 18000
    ]

    static func voltageCode(of profile: UInt8) -> Int {
        Int(profile & 0x0F)
    }

    static func capacityIndex(of profile: UInt8) -> Int {
        Int(profile >> 4)
    }

    static func voltageLabel(code: Int) -> String {
        switch code {
        case 0: return "72V"
        case 1: return "60V"
        case 2: return "48V"
        default: return "未知电压码 \(code)"
        }
    }

    static func capacityMah(index: Int, voltageCode: Int) -> Int? {
        guard capacityTableMah.indices.contains(index), voltageCode <= 2 else {
            return nil
        }
        // Firmware special case: index 5 at 48V means 24.5Ah.
        if index == 5 && voltageCode == 2 { return 24500 }
        return capacityTableMah[index]
    }

    static func capacityMah(of profile: UInt8) -> Int? {
        capacityMah(index: capacityIndex(of: profile), voltageCode: voltageCode(of: profile))
    }

    static func encode(index: Int, voltageCode: Int) -> UInt8 {
        UInt8(((index & 0x0F) << 4) | (voltageCode & 0x0F))
    }

    static func describe(_ profile: UInt8) -> String {
        let hex = String(format: "0x%02X", profile)
        let voltage = voltageLabel(code: voltageCode(of: profile))
        if let mah = capacityMah(of: profile) {
            return "\(hex)（\(voltage) · \(String(format: "%.1f", Double(mah) / 1000))Ah）"
        }
        return "\(hex)（\(voltage) · 容量档未知）"
    }
}

/// BLE client: read-only identity/diagnostics plus BFG battery-capacity
/// calibration.
///
/// Scope is deliberately narrow: scan, connect, discover services,
/// Encryption2 identity read (precomm), authentication with a saved key or
/// a user-confirmed temporary pairing, standard Device Information reads,
/// BFG metering-module profile read/write (capacity calibration, UI
/// confirmed), logging and disconnect. There is intentionally no firmware,
/// IAP, speed, lighting or power control code in this target.
final class BluetoothManager: NSObject, ObservableObject {
    enum ConnectionState: Equatable {
        case idle
        case scanning
        case connecting
        case discovering
        case readingIdentity
        case identityReady
        case authenticating
        case authenticated
        case disconnected(String)
    }

    @Published private(set) var bluetoothStateText = "蓝牙状态未知"
    @Published private(set) var connectionState: ConnectionState = .idle
    @Published private(set) var devices: [DiscoveredDevice] = []
    @Published private(set) var identity: VehicleIdentity?
    @Published private(set) var deviceInformation: [(label: String, value: String)] = []
    @Published private(set) var logs: [String] = []
    @Published private(set) var connectedName: String?
    @Published private(set) var hasSavedKey = false
    @Published private(set) var bfgState: BfgState?
    @Published private(set) var originalBfgProfile: UInt8?
    @Published private(set) var isBfgBusy = false

    var isScanning: Bool { connectionState == .scanning }
    var isAuthenticated: Bool { connectionState == .authenticated }
    var isBusy: Bool {
        switch connectionState {
        case .connecting, .discovering, .readingIdentity, .authenticating:
            return true
        default:
            return false
        }
    }

    private var central: CBCentralManager!
    private var peripherals: [UUID: CBPeripheral] = [:]
    private var peripheral: CBPeripheral?
    private var advertisedName: String?
    private var txCharacteristic: CBCharacteristic?
    private var rxCharacteristic: CBCharacteristic?
    private var deviceInfoCharacteristics: [CBCharacteristic] = []
    private var encryption: Encryption2?
    private var receiveBuffer = FrameBuffer()
    private var counter = 2
    private var highestReceived = -1
    private var pending: PendingRequest?
    private var scanTimeout: DispatchWorkItem?

    private static let nordicService = CBUUID(string: "6E400001-B5A3-F393-E0A9-E50E24DCCA9E")
    private static let nordicTX = CBUUID(string: "6E400002-B5A3-F393-E0A9-E50E24DCCA9E")
    private static let nordicRX = CBUUID(string: "6E400003-B5A3-F393-E0A9-E50E24DCCA9E")
    private static let ninebotService = CBUUID(string: "6E400001-0000-0000-006E-696E65626F74")
    private static let ninebotTX = CBUUID(string: "6E400002-0000-0000-006E-696E65626F74")
    private static let ninebotRX = CBUUID(string: "6E400003-0000-0000-006E-696E65626F74")
    private static let deviceInfoService = CBUUID(string: "180A")
    private static let deviceInfoLabels: [String: String] = [
        "2A29": "制造商",
        "2A24": "型号",
        "2A25": "序列号（GATT）",
        "2A26": "固件版本（GATT）",
        "2A27": "硬件版本（GATT）",
        "2A28": "软件版本（GATT）"
    ]

    override init() {
        super.init()
        central = CBCentralManager(delegate: self, queue: .main)
    }

    // MARK: - Public actions

    func startScan() {
        guard central.state == .poweredOn else {
            log("蓝牙未开启或未授权，当前状态：\(bluetoothStateText)")
            return
        }
        disconnectInternal(reason: nil, notify: false)
        devices.removeAll()
        peripherals.removeAll()
        connectionState = .scanning
        log("开始扫描 BLE 广播（8 秒）…")
        central.scanForPeripherals(
            withServices: nil,
            options: [CBCentralManagerScanOptionAllowDuplicatesKey: true]
        )
        scanTimeout?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.stopScan()
        }
        scanTimeout = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 8, execute: work)
    }

    func stopScan() {
        scanTimeout?.cancel()
        scanTimeout = nil
        if central.isScanning {
            central.stopScan()
        }
        if connectionState == .scanning {
            connectionState = .idle
            log("扫描结束，共发现 \(devices.count) 个设备")
        }
    }

    func connect(to device: DiscoveredDevice) {
        guard let target = peripherals[device.id] else {
            log("设备已不在扫描列表中，请重新扫描")
            return
        }
        guard let name = device.name, !name.isEmpty else {
            log("该设备没有广播名，无法派生 Encryption2 初始密钥，不能连接")
            return
        }
        if device.isNavigationChannel {
            log("警告：NBNavi 是仪表导航通道，不是车辆主蓝牙，握手大概率失败")
        }
        stopScan()
        if peripheral != nil {
            disconnectInternal(reason: nil, notify: false)
        }
        peripheral = target
        advertisedName = name
        connectedName = name
        identity = nil
        deviceInformation.removeAll()
        bfgState = nil
        originalBfgProfile = nil
        hasSavedKey = KeychainStore.load(peripheralID: target.identifier, advertisedName: name) != nil
        target.delegate = self
        connectionState = .connecting
        log("正在连接 \(name) …")
        central.connect(target, options: nil)
    }

    func disconnect() {
        disconnectInternal(reason: "已断开车辆连接", notify: true)
    }

    func clearLogs() {
        logs.removeAll()
    }

    var logText: String {
        logs.joined(separator: "\n")
    }

    func deleteSavedKey() {
        guard let peripheral, let advertisedName else { return }
        KeychainStore.delete(peripheralID: peripheral.identifier, advertisedName: advertisedName)
        hasSavedKey = false
        log("已删除本机保存的配对密钥")
    }

    /// Authenticate with the key previously saved in Keychain.
    func loginWithSavedKey() {
        guard let identity, let peripheral, let advertisedName else {
            log("尚未读取到车辆身份")
            return
        }
        guard identity.savedKeyOnVehicle else {
            log("车辆没有已保存的 BLE 密码，请先临时配对")
            return
        }
        guard let key = KeychainStore.load(
            peripheralID: peripheral.identifier,
            advertisedName: advertisedName
        ) else {
            log("本机 Keychain 里没有这个车辆的配对密钥")
            return
        }
        connectionState = .authenticating
        Task { @MainActor in
            do {
                try self.establishSession(password: key, auth: identity.authParameter)
                try await self.authenticate(serialBytes: identity.serialBytes)
                self.connectionState = .authenticated
                self.log("使用已保存密钥认证成功")
            } catch {
                self.fail("认证失败：\(error.localizedDescription)")
            }
        }
    }

    /// Temporary pairing. This is an authentication handshake only, but it
    /// does update the vehicle's stored BLE pairing key; the UI asks for
    /// explicit confirmation before calling this.
    func pair() {
        guard let identity else {
            log("尚未读取到车辆身份")
            return
        }
        connectionState = .authenticating
        Task { @MainActor in
            do {
                let key = try await self.performPairing(identity: identity)
                if let peripheral = self.peripheral, let advertisedName = self.advertisedName {
                    do {
                        try KeychainStore.save(
                            key: key,
                            peripheralID: peripheral.identifier,
                            advertisedName: advertisedName
                        )
                        self.hasSavedKey = true
                        self.log("配对密钥已保存到 Keychain")
                    } catch {
                        self.log("配对密钥保存失败：\(error.localizedDescription)")
                    }
                }
                self.connectionState = .authenticated
                self.log("临时配对及车辆认证成功")
            } catch {
                self.fail("配对失败：\(error.localizedDescription)")
            }
        }
    }

    func rereadDeviceInformation() {
        guard let peripheral else { return }
        for characteristic in deviceInfoCharacteristics
        where characteristic.properties.contains(.read) {
            peripheral.readValue(for: characteristic)
        }
        if deviceInfoCharacteristics.isEmpty {
            log("该车辆没有暴露标准 Device Information 服务（180A）")
        }
    }

    // MARK: - BFG battery-capacity calibration

    func readBfg() {
        guard isAuthenticated else {
            log("请先完成车辆认证，再读取电量校准状态")
            return
        }
        guard !isBfgBusy else { return }
        isBfgBusy = true
        Task { @MainActor in
            defer { self.isBfgBusy = false }
            do {
                let state = try await self.readBfgState()
                self.bfgState = state
                if self.originalBfgProfile == nil {
                    self.originalBfgProfile = state.profile
                }
                self.log("BFG 读取：profile=\(BfgProfile.describe(state.profile)) SOC=\(state.soc)% 实测容量=\(state.capacityMah)mAh")
            } catch {
                self.log("BFG 读取失败：\(error.localizedDescription)（计量模块可能未通讯，20 故障时常见）")
            }
        }
    }

    /// Write a new BFG profile. The UI confirms with the user first.
    /// Mirrors the web tool: send the write, wait, then verify by reading
    /// back instead of trusting a write ACK.
    func writeBfgProfile(_ value: UInt8) {
        guard isAuthenticated else {
            log("请先完成车辆认证，再写入电量校准档位")
            return
        }
        guard !isBfgBusy else { return }
        isBfgBusy = true
        Task { @MainActor in
            defer { self.isBfgBusy = false }
            do {
                if self.originalBfgProfile == nil {
                    self.originalBfgProfile = self.bfgState?.profile
                }
                let before = self.bfgState.map { BfgProfile.describe($0.profile) } ?? "未知"
                self.log("BFG 写入：\(before) → \(BfgProfile.describe(value))")
                let plain = Data([0x5A, 0xA5, 0x01, 0x3E, 0x10, 0x02, 0x00, value])
                try self.sendEncryptedNoWait(plain: plain)
                try await Task.sleep(nanoseconds: 2_400_000_000)
                let readback = try await self.readRegister(module: 0x10, index: 0x00, length: 1)
                guard let actual = readback.first else {
                    throw BleError.rejected("BFG 回读为空")
                }
                if var state = self.bfgState {
                    state.profile = actual
                    self.bfgState = state
                }
                if actual == value {
                    self.log("BFG 写入成功，回读校验一致：\(BfgProfile.describe(actual))")
                } else {
                    self.log("BFG 回读不一致：目标 \(BfgProfile.describe(value))，实际 \(BfgProfile.describe(actual))，请勿重复写入，先截图日志")
                }
            } catch {
                self.log("BFG 写入失败：\(error.localizedDescription)")
            }
        }
    }

    func restoreOriginalBfgProfile() {
        guard let originalBfgProfile else {
            log("尚无原始档位记录，请先读取")
            return
        }
        log("恢复原始 BFG 档位 \(BfgProfile.describe(originalBfgProfile))")
        writeBfgProfile(originalBfgProfile)
    }

    private func readBfgState() async throws -> BfgState {
        let profile = try await readRegister(module: 0x10, index: 0x00, length: 1)
        let soc = try await readRegister(module: 0x10, index: 0x02, length: 1)
        let capacity = try await readRegister(module: 0x10, index: 0x1C, length: 2)
        var disVoltageConfig: Int?
        do {
            let raw = try await readRegister(module: 0x01, index: 0x92, length: 2)
            if raw.count >= 2 {
                disVoltageConfig = Int(raw[0]) | (Int(raw[1]) << 8)
            }
        } catch {
            log("DIS 0x92 电压配置读取失败：\(error.localizedDescription)")
        }
        return BfgState(
            profile: profile.first ?? 0,
            soc: soc.first ?? 0,
            capacityMah: capacity.count >= 2
                ? Int(capacity[0]) | (Int(capacity[1]) << 8)
                : 0,
            disVoltageConfig: disVoltageConfig
        )
    }

    /// Register read: plain [5A A5 01 3E module 01 index length];
    /// reply cmd 0x04 from the module, payload starting at byte 7.
    /// A timeout here must not tear down the authenticated session —
    /// an absent metering module (error 20) simply does not answer.
    private func readRegister(module: UInt8, index: UInt8, length: Int) async throws -> Data {
        let plain = Data([0x5A, 0xA5, 0x01, 0x3E, module, 0x01, index, UInt8(length)])
        let frame = try await sendEncryptedAndWait(
            plain: plain,
            ignoreMacMismatch: false,
            timeout: 4,
            disconnectOnTimeout: false,
            predicate: { frame in
                frame.count >= 7 + length
                    && frame[3] == module
                    && frame[4] == 0x3E
                    && frame[5] == 0x04
                    && frame[6] == index
            },
            interim: nil
        )
        return frame.subdata(in: 7..<(7 + length))
    }

    // MARK: - Handshake steps

    private func startHandshake() {
        guard let advertisedName else {
            fail("广播名不可用，无法初始化 Encryption2")
            return
        }
        do {
            encryption = try Encryption2(bluetoothName: advertisedName)
        } catch {
            fail("Encryption2 初始化失败：\(error.localizedDescription)")
            return
        }
        connectionState = .readingIdentity
        log("蓝牙通道已连接，正在识别车辆…")
        Task { @MainActor in
            do {
                let identity = try await self.precomm()
                self.identity = identity
                self.connectionState = .identityReady
                self.log("车辆身份：SN=\(identity.serial)，车辆已保存密钥=\(identity.savedKeyOnVehicle ? "是" : "否")")
                if let model = VehicleModelCatalog.displayName(forAdvertisedName: identity.serial) {
                    self.log("车型表匹配：\(model)")
                } else {
                    self.log("车型表未匹配（未知 SN 前缀，不影响连接与电量校准）")
                }
            } catch {
                self.fail("读取车辆身份失败：\(error.localizedDescription)")
            }
        }
    }

    private func precomm() async throws -> VehicleIdentity {
        guard var encryption else { throw BleError.notConnected }
        let plain = Data(hexString: "5AA5003E045B00")!
        let wire = try encryption.encryptInitial(plainFrame: plain)
        self.encryption = encryption
        let frame = try await sendAndWait(
            wire: wire,
            plainForLog: plain,
            initial: true,
            ignoreMacMismatch: false,
            timeout: 6,
            predicate: { frame in
                frame.count >= 37 && frame[3] == 0x04 && frame[5] == 0x5B
            },
            interim: nil
        )
        let savedKey = frame[6] != 0
        let authParameter = frame.subdata(in: 7..<23)
        let serialBytes = frame.subdata(in: 23..<37)
        let serial = String(bytes: serialBytes, encoding: .ascii)?
            .replacingOccurrences(of: "\0", with: "")
            .trimmingCharacters(in: .whitespaces)
            .uppercased() ?? ""
        let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789")
        guard serial.count == 14,
              serial.unicodeScalars.allSatisfy({ allowed.contains($0) }) else {
            throw BleError.invalidSerial(serial)
        }
        return VehicleIdentity(
            savedKeyOnVehicle: savedKey,
            authParameter: authParameter,
            serialBytes: serialBytes,
            serial: serial
        )
    }

    private func establishSession(password: Data, auth: Data) throws {
        guard var encryption else { throw BleError.notConnected }
        try encryption.establish(password16: password, auth16: auth)
        self.encryption = encryption
        counter = 2
        highestReceived = -1
        receiveBuffer.reset()
    }

    private func authenticate(serialBytes: Data) async throws {
        let plain = Data(hexString: "5AA50E3E045D00")! + serialBytes
        let frame = try await sendEncryptedAndWait(
            plain: plain,
            ignoreMacMismatch: true,
            timeout: 6,
            predicate: { frame in
                frame.count >= 7 && frame[3] == 0x04 && frame[5] == 0x5D
            },
            interim: nil
        )
        guard frame[6] == 1 else {
            throw BleError.rejected("车辆拒绝认证")
        }
    }

    private func performPairing(identity: VehicleIdentity) async throws -> Data {
        var secret = Data(count: 32)
        let status = secret.withUnsafeMutableBytes { buffer in
            SecRandomCopyBytes(kSecRandomDefault, 32, buffer.baseAddress!)
        }
        guard status == errSecSuccess else {
            throw BleError.rejected("无法生成随机配对密钥")
        }
        let key = secret.subdata(in: 0..<16)

        // Three authentication frames with the new secret, 510 ms apart,
        // mirroring the Android pairing sequence.
        try establishSession(password: key, auth: identity.authParameter)
        let authPlain = Data(hexString: "5AA50E3E045D00")! + identity.serialBytes
        log("正在准备临时配对…")
        for _ in 0..<3 {
            try sendEncryptedNoWait(plain: authPlain)
            try await Task.sleep(nanoseconds: 510_000_000)
        }

        guard var encryption else { throw BleError.notConnected }
        try encryption.establishPairing(auth16: identity.authParameter)
        self.encryption = encryption
        receiveBuffer.reset()
        highestReceived = -1

        let pairPlain = Data(hexString: "5AA5203E045C00")! + secret
        log("配对请求已发送，请在车辆按键上确认（最多等待 60 秒）…")
        let reply = try await sendEncryptedAndWait(
            plain: pairPlain,
            plainForLog: Data(hexString: "5AA5203E045C00")!,
            redactPlainLog: true,
            ignoreMacMismatch: true,
            timeout: 60,
            predicate: { frame in
                frame.count >= 7 && frame[3] == 0x04 && frame[5] == 0x5C && frame[6] != 0
            },
            interim: { [weak self] frame in
                if frame.count >= 7, frame[6] == 0 {
                    self?.log("车辆等待按键确认配对…")
                }
            }
        )
        guard reply[6] == 1 else {
            throw BleError.rejected("车辆拒绝临时配对")
        }

        guard var established = self.encryption else { throw BleError.notConnected }
        try established.establish(password16: key, auth16: identity.authParameter)
        self.encryption = established
        receiveBuffer.reset()
        try await authenticate(serialBytes: identity.serialBytes)
        return key
    }

    // MARK: - Frame transport

    private func sendEncryptedNoWait(plain: Data) throws {
        guard var encryption else { throw BleError.notConnected }
        let requestCounter = try nextCounter()
        let wire = try encryption.encryptFrame(counter: requestCounter, plainFrame: plain)
        self.encryption = encryption
        log("TX plain=\(plain.hexString) counter=\(requestCounter)")
        log("TX wire =\(wire.hexString)")
        try writeWire(wire)
    }

    private func sendEncryptedAndWait(
        plain: Data,
        plainForLog: Data? = nil,
        redactPlainLog: Bool = false,
        ignoreMacMismatch: Bool,
        timeout: TimeInterval,
        disconnectOnTimeout: Bool = true,
        predicate: @escaping (Data) -> Bool,
        interim: ((Data) -> Void)?
    ) async throws -> Data {
        guard var encryption else { throw BleError.notConnected }
        let requestCounter = try nextCounter()
        let wire = try encryption.encryptFrame(counter: requestCounter, plainFrame: plain)
        self.encryption = encryption
        if redactPlainLog {
            log("TX plain=\((plainForLog ?? plain).hexString)…（配对密钥已脱敏）counter=\(requestCounter)")
        } else {
            log("TX plain=\(plain.hexString) counter=\(requestCounter)")
        }
        log("TX wire =\(wire.hexString)")
        return try await waitForReply(
            initial: false,
            ignoreMacMismatch: ignoreMacMismatch,
            timeout: timeout,
            disconnectOnTimeout: disconnectOnTimeout,
            predicate: predicate,
            interim: interim,
            send: { try self.writeWire(wire) }
        )
    }

    private func sendAndWait(
        wire: Data,
        plainForLog: Data,
        initial: Bool,
        ignoreMacMismatch: Bool,
        timeout: TimeInterval,
        predicate: @escaping (Data) -> Bool,
        interim: ((Data) -> Void)?
    ) async throws -> Data {
        log("TX plain=\(plainForLog.hexString) (initial)")
        log("TX wire =\(wire.hexString)")
        return try await waitForReply(
            initial: initial,
            ignoreMacMismatch: ignoreMacMismatch,
            timeout: timeout,
            predicate: predicate,
            interim: interim,
            send: { try self.writeWire(wire) }
        )
    }

    private func waitForReply(
        initial: Bool,
        ignoreMacMismatch: Bool,
        timeout: TimeInterval,
        disconnectOnTimeout: Bool = true,
        predicate: @escaping (Data) -> Bool,
        interim: ((Data) -> Void)?,
        send: () throws -> Void
    ) async throws -> Data {
        guard pending == nil else {
            throw BleError.rejected("上一条 BLE 请求尚未完成")
        }
        return try await withCheckedThrowingContinuation { continuation in
            let request = PendingRequest(
                initial: initial,
                ignoreMacMismatch: ignoreMacMismatch,
                predicate: predicate,
                interim: interim,
                continuation: continuation
            )
            pending = request
            request.timeoutWork = DispatchWorkItem { [weak self] in
                guard let self, self.pending === request else { return }
                self.pending = nil
                request.continuation.resume(throwing: BleError.timeout)
                if disconnectOnTimeout {
                    self.disconnectInternal(reason: "车辆响应超时，已断开连接", notify: true)
                }
            }
            if let timeoutWork = request.timeoutWork {
                DispatchQueue.main.asyncAfter(deadline: .now() + timeout, execute: timeoutWork)
            }
            do {
                try send()
            } catch {
                if pending === request {
                    pending = nil
                }
                request.timeoutWork?.cancel()
                continuation.resume(throwing: error)
            }
        }
    }

    private func handleNotification(_ value: Data) {
        log("RX notify=\(value.hexString)")
        for wire in receiveBuffer.append(value) {
            dispatchFrame(wire)
        }
    }

    private func dispatchFrame(_ wire: Data) {
        guard let request = pending, var encryption else {
            log("RX wire =\(wire.hexString)（无等待中的请求，忽略）")
            return
        }
        log("RX wire =\(wire.hexString)")
        do {
            let plain: Data
            if request.initial {
                plain = try encryption.decryptInitial(encryptedFrame: wire)
            } else {
                let decoded = try encryption.decryptFrame(encryptedFrame: wire)
                if !decoded.macValid {
                    if request.ignoreMacMismatch {
                        log("忽略配对/切换密钥期间的旧会话响应帧（MAC 不匹配）")
                        return
                    }
                    throw BleError.rejected("车辆响应 MAC 校验失败")
                }
                if decoded.counter <= highestReceived {
                    log("忽略重复/旧计数器帧 counter=\(decoded.counter)")
                    return
                }
                highestReceived = decoded.counter
                counter = max(counter, decoded.counter + 1)
                plain = decoded.plain
            }
            self.encryption = encryption
            guard plain.count >= 7, plain.count == Int(plain[2]) + 7 else {
                throw BleError.rejected("车辆响应长度字段不一致")
            }
            log("RX plain=\(plain.hexString)")
            if request.predicate(plain) {
                pending = nil
                request.timeoutWork?.cancel()
                request.continuation.resume(returning: plain)
            } else {
                request.interim?(plain)
            }
        } catch {
            pending = nil
            request.timeoutWork?.cancel()
            request.continuation.resume(throwing: error)
        }
    }

    private func nextCounter() throws -> Int {
        let value = counter
        counter += 1
        guard value <= 0xFFFF else {
            throw BleError.rejected("Encryption2 计数器耗尽")
        }
        return value
    }

    private func writeWire(_ wire: Data) throws {
        guard let peripheral, let txCharacteristic else {
            throw BleError.notConnected
        }
        let type: CBCharacteristicWriteType =
            txCharacteristic.properties.contains(.writeWithoutResponse)
            ? .withoutResponse
            : .withResponse
        let maxLength = peripheral.maximumWriteValueLength(for: type)
        if wire.count <= maxLength {
            peripheral.writeValue(wire, for: txCharacteristic, type: type)
            return
        }
        log("帧长 \(wire.count) 超过单次写入上限 \(maxLength)，分片发送")
        var offset = 0
        while offset < wire.count {
            let end = min(offset + maxLength, wire.count)
            peripheral.writeValue(
                wire.subdata(in: offset..<end),
                for: txCharacteristic,
                type: type
            )
            offset = end
        }
    }

    // MARK: - Lifecycle helpers

    private func fail(_ message: String) {
        log(message)
        disconnectInternal(reason: message, notify: true)
    }

    private func disconnectInternal(reason: String?, notify: Bool) {
        scanTimeout?.cancel()
        scanTimeout = nil
        if central.isScanning {
            central.stopScan()
        }
        if let request = pending {
            pending = nil
            request.timeoutWork?.cancel()
            request.continuation.resume(throwing: BleError.disconnected)
        }
        if let peripheral {
            central.cancelPeripheralConnection(peripheral)
        }
        peripheral = nil
        txCharacteristic = nil
        rxCharacteristic = nil
        deviceInfoCharacteristics.removeAll()
        encryption = nil
        receiveBuffer.reset()
        counter = 2
        highestReceived = -1
        identity = nil
        connectedName = nil
        hasSavedKey = false
        bfgState = nil
        originalBfgProfile = nil
        isBfgBusy = false
        if notify, let reason {
            connectionState = .disconnected(reason)
            log(reason)
        } else if connectionState != .scanning {
            connectionState = .idle
        }
    }

    private func log(_ message: String) {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        let line = "[\(formatter.string(from: Date()))] \(message)"
        logs.append(line)
        if logs.count > 500 {
            logs.removeFirst(logs.count - 500)
        }
    }

    enum BleError: Error, LocalizedError {
        case notConnected
        case timeout
        case disconnected
        case invalidSerial(String)
        case rejected(String)

        var errorDescription: String? {
            switch self {
            case .notConnected: return "蓝牙未连接"
            case .timeout: return "车辆响应超时"
            case .disconnected: return "蓝牙已断开"
            case .invalidSerial(let serial): return "车辆未返回有效的 14 字节序列号：\(serial)"
            case .rejected(let message): return message
            }
        }
    }

    private final class PendingRequest {
        let initial: Bool
        let ignoreMacMismatch: Bool
        let predicate: (Data) -> Bool
        let interim: ((Data) -> Void)?
        let continuation: CheckedContinuation<Data, Error>
        var timeoutWork: DispatchWorkItem?

        init(
            initial: Bool,
            ignoreMacMismatch: Bool,
            predicate: @escaping (Data) -> Bool,
            interim: ((Data) -> Void)?,
            continuation: CheckedContinuation<Data, Error>
        ) {
            self.initial = initial
            self.ignoreMacMismatch = ignoreMacMismatch
            self.predicate = predicate
            self.interim = interim
            self.continuation = continuation
        }
    }
}

// MARK: - CBCentralManagerDelegate

extension BluetoothManager: CBCentralManagerDelegate {
    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        switch central.state {
        case .poweredOn: bluetoothStateText = "蓝牙已开启"
        case .poweredOff: bluetoothStateText = "蓝牙已关闭"
        case .unauthorized: bluetoothStateText = "蓝牙权限未授权"
        case .unsupported: bluetoothStateText = "此设备不支持 BLE"
        case .resetting: bluetoothStateText = "蓝牙正在重置"
        case .unknown: bluetoothStateText = "蓝牙状态未知"
        @unknown default: bluetoothStateText = "蓝牙状态未知"
        }
        log("蓝牙状态：\(bluetoothStateText)")
    }

    func centralManager(
        _ central: CBCentralManager,
        didDiscover peripheral: CBPeripheral,
        advertisementData: [String: Any],
        rssi RSSI: NSNumber
    ) {
        let advertised = advertisementData[CBAdvertisementDataLocalNameKey] as? String
        let name = (advertised?.isEmpty == false ? advertised : peripheral.name)?
            .trimmingCharacters(in: .whitespaces)
        let services = (advertisementData[CBAdvertisementDataServiceUUIDsKey] as? [CBUUID] ?? [])
            .map { $0.uuidString }
        peripherals[peripheral.identifier] = peripheral
        if let index = devices.firstIndex(where: { $0.id == peripheral.identifier }) {
            if devices[index].name == nil || devices[index].name?.isEmpty == true {
                devices[index].name = name
            }
            devices[index].rssi = RSSI.intValue
            if !services.isEmpty {
                devices[index].advertisedServices = services
            }
        } else {
            devices.append(
                DiscoveredDevice(
                    id: peripheral.identifier,
                    name: name,
                    rssi: RSSI.intValue,
                    advertisedServices: services
                )
            )
        }
        devices.sort { lhs, rhs in
            if lhs.isCandidate != rhs.isCandidate {
                return lhs.isCandidate && !rhs.isCandidate
            }
            let lhsNamed = lhs.name?.isEmpty == false
            let rhsNamed = rhs.name?.isEmpty == false
            if lhsNamed != rhsNamed {
                return lhsNamed && !rhsNamed
            }
            return lhs.rssi > rhs.rssi
        }
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        guard peripheral === self.peripheral else { return }
        connectionState = .discovering
        log("GATT 已连接，正在发现服务…")
        peripheral.discoverServices(nil)
    }

    func centralManager(
        _ central: CBCentralManager,
        didFailToConnect peripheral: CBPeripheral,
        error: Error?
    ) {
        guard peripheral === self.peripheral else { return }
        fail("GATT 连接失败：\(error?.localizedDescription ?? "未知错误")")
    }

    func centralManager(
        _ central: CBCentralManager,
        didDisconnectPeripheral peripheral: CBPeripheral,
        error: Error?
    ) {
        guard peripheral === self.peripheral else { return }
        let reason = error.map { "车辆蓝牙已断开：\($0.localizedDescription)" }
            ?? "车辆蓝牙已断开"
        // Avoid re-entering cancelPeripheralConnection on an already
        // disconnected peripheral by clearing state first.
        self.peripheral = nil
        disconnectInternal(reason: reason, notify: true)
    }
}

// MARK: - CBPeripheralDelegate

extension BluetoothManager: CBPeripheralDelegate {
    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        guard peripheral === self.peripheral else { return }
        if let error {
            fail("服务发现失败：\(error.localizedDescription)")
            return
        }
        let services = peripheral.services ?? []
        for service in services {
            log("GATT service \(service.uuid.uuidString)")
        }
        let vehicleService = services.first {
            $0.uuid == Self.nordicService || $0.uuid == Self.ninebotService
        }
        guard let vehicleService else {
            fail("该设备没有 Ninebot GATT 服务，可能是选错 BLE 设备，未发送握手")
            return
        }
        log("匹配 Ninebot service=\(vehicleService.uuid.uuidString)")
        for service in services {
            peripheral.discoverCharacteristics(nil, for: service)
        }
    }

    func peripheral(
        _ peripheral: CBPeripheral,
        didDiscoverCharacteristicsFor service: CBService,
        error: Error?
    ) {
        guard peripheral === self.peripheral else { return }
        if let error {
            log("特征发现失败 \(service.uuid.uuidString)：\(error.localizedDescription)")
            return
        }
        let characteristics = service.characteristics ?? []
        for characteristic in characteristics {
            log("  char \(characteristic.uuid.uuidString) properties=0x\(String(characteristic.properties.rawValue, radix: 16))")
        }

        if service.uuid == Self.deviceInfoService {
            deviceInfoCharacteristics = characteristics.filter {
                Self.deviceInfoLabels[$0.uuid.uuidString] != nil
            }
            for characteristic in deviceInfoCharacteristics
            where characteristic.properties.contains(.read) {
                peripheral.readValue(for: characteristic)
            }
            return
        }

        let isNordic = service.uuid == Self.nordicService
        let isNinebot = service.uuid == Self.ninebotService
        guard isNordic || isNinebot else { return }
        let txUUID = isNordic ? Self.nordicTX : Self.ninebotTX
        let rxUUID = isNordic ? Self.nordicRX : Self.ninebotRX
        txCharacteristic = characteristics.first { $0.uuid == txUUID }
        rxCharacteristic = characteristics.first { $0.uuid == rxUUID }
        guard txCharacteristic != nil, let rxCharacteristic else {
            fail("Ninebot GATT 服务存在，但没有预期的写入/通知特征")
            return
        }
        log("启用车辆通知…")
        peripheral.setNotifyValue(true, for: rxCharacteristic)
    }

    func peripheral(
        _ peripheral: CBPeripheral,
        didUpdateNotificationStateFor characteristic: CBCharacteristic,
        error: Error?
    ) {
        guard peripheral === self.peripheral else { return }
        if let error {
            fail("启用车辆通知失败：\(error.localizedDescription)")
            return
        }
        if characteristic.uuid == rxCharacteristic?.uuid, characteristic.isNotifying {
            startHandshake()
        }
    }

    func peripheral(
        _ peripheral: CBPeripheral,
        didUpdateValueFor characteristic: CBCharacteristic,
        error: Error?
    ) {
        guard peripheral === self.peripheral else { return }
        if let error {
            log("读取特征失败 \(characteristic.uuid.uuidString)：\(error.localizedDescription)")
            return
        }
        guard let value = characteristic.value else { return }
        if characteristic.uuid == rxCharacteristic?.uuid {
            handleNotification(value)
            return
        }
        if let label = Self.deviceInfoLabels[characteristic.uuid.uuidString] {
            let text = String(bytes: value, encoding: .utf8)?
                .replacingOccurrences(of: "\0", with: "")
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? value.hexString
            if let index = deviceInformation.firstIndex(where: { $0.label == label }) {
                deviceInformation[index] = (label: label, value: text)
            } else {
                deviceInformation.append((label: label, value: text))
            }
            log("Device Information \(label)：\(text)")
        }
    }

    func peripheral(
        _ peripheral: CBPeripheral,
        didWriteValueFor characteristic: CBCharacteristic,
        error: Error?
    ) {
        if let error {
            log("GATT write 失败：\(error.localizedDescription)")
        }
    }
}
