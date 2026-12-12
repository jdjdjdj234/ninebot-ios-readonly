import SwiftUI
import UIKit

struct ContentView: View {
    @StateObject private var bluetooth = BluetoothManager()
    @State private var showAllDevices = false
    @State private var showPairingConfirmation = false
    @State private var selectedCapacityIndex: Int?
    @State private var showBfgWriteConfirmation = false
    @State private var showBfgRestoreConfirmation = false

    private var bfgVoltageCode: Int? {
        guard let state = bluetooth.bfgState else { return nil }
        let code = BfgProfile.voltageCode(of: state.profile)
        return code <= 2 ? code : nil
    }

    private var bfgTargetProfile: UInt8? {
        guard let index = selectedCapacityIndex, let code = bfgVoltageCode else {
            return nil
        }
        return BfgProfile.encode(index: index, voltageCode: code)
    }

    private var visibleDevices: [DiscoveredDevice] {
        if showAllDevices {
            return bluetooth.devices
        }
        return bluetooth.devices.filter { device in
            guard let name = device.name, !name.isEmpty else { return false }
            return true
        }
    }

    private var statusText: String {
        switch bluetooth.connectionState {
        case .idle: return "等待扫描"
        case .scanning: return "扫描中，请让车辆仪表保持通电…"
        case .connecting: return "正在连接…"
        case .discovering: return "正在发现 GATT 服务…"
        case .readingIdentity: return "正在读取车辆身份…"
        case .identityReady: return "已读取车辆身份，尚未认证"
        case .authenticating: return "正在认证…"
        case .authenticated: return "认证成功"
        case .disconnected(let reason): return reason
        }
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Label(
                        "扫描、连接、认证、读取身份与日志，并可做电池电量校准（写入前二次确认）。不写固件、不刷速度包。",
                        systemImage: "eye"
                    )
                    .font(.subheadline)
                    Text(bluetooth.bluetoothStateText)
                        .foregroundStyle(.secondary)
                    Text(statusText)
                        .font(.headline)
                    if let name = bluetooth.connectedName {
                        Text("已连接：\(name)")
                            .foregroundStyle(.secondary)
                    }
                }

                Section("扫描车辆") {
                    HStack {
                        Button(bluetooth.isScanning ? "停止扫描" : "扫描车辆") {
                            if bluetooth.isScanning {
                                bluetooth.stopScan()
                            } else {
                                bluetooth.startScan()
                            }
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(bluetooth.isBusy)

                        if bluetooth.connectedName != nil {
                            Button("断开", role: .destructive) {
                                bluetooth.disconnect()
                            }
                            .buttonStyle(.bordered)
                        }
                    }
                    Toggle("显示全部 BLE 设备（含无名设备）", isOn: $showAllDevices)
                        .font(.subheadline)
                    Text("按广播名（通常是车辆 SN）选择车辆，F90M（N9DF 开头）已可识别；避开 NBNavi 开头的导航通道。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }

                if !visibleDevices.isEmpty {
                    Section("附近设备（\(visibleDevices.count)）") {
                        ForEach(visibleDevices) { device in
                            Button {
                                bluetooth.connect(to: device)
                            } label: {
                                VStack(alignment: .leading, spacing: 4) {
                                    HStack {
                                        Text(device.name ?? "(无广播名)")
                                            .font(.body)
                                            .foregroundStyle(.primary)
                                        if device.isCandidate {
                                            Text("候选车辆")
                                                .font(.caption)
                                                .padding(.horizontal, 6)
                                                .padding(.vertical, 2)
                                                .background(Color.green.opacity(0.2))
                                                .clipShape(Capsule())
                                        }
                                        if device.isNavigationChannel {
                                            Text("导航通道")
                                                .font(.caption)
                                                .padding(.horizontal, 6)
                                                .padding(.vertical, 2)
                                                .background(Color.orange.opacity(0.2))
                                                .clipShape(Capsule())
                                        }
                                        Spacer()
                                        Text("\(device.rssi) dBm")
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                    }
                                    if let model = device.modelLabel {
                                        Text(model)
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                    }
                                    if !device.advertisedServices.isEmpty {
                                        Text(device.advertisedServices.joined(separator: ", "))
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                            .lineLimit(2)
                                    }
                                }
                            }
                            .disabled(bluetooth.isBusy || device.name == nil)
                        }
                    }
                }

                if let identity = bluetooth.identity {
                    Section("车辆身份") {
                        LabeledContent("SN", value: identity.serial)
                        if let model = VehicleModelCatalog.displayName(
                            forAdvertisedName: identity.serial
                        ) {
                            LabeledContent("车型表匹配", value: model)
                        } else {
                            LabeledContent("车型表匹配", value: "未匹配")
                        }
                        LabeledContent(
                            "车辆已保存密钥",
                            value: identity.savedKeyOnVehicle ? "是" : "否"
                        )
                        LabeledContent(
                            "本机已保存密钥",
                            value: bluetooth.hasSavedKey ? "是" : "否"
                        )
                    }

                    Section("认证") {
                        Button("使用已保存密钥认证") {
                            bluetooth.loginWithSavedKey()
                        }
                        .disabled(
                            bluetooth.isBusy
                                || bluetooth.isAuthenticated
                                || !bluetooth.hasSavedKey
                                || !identity.savedKeyOnVehicle
                        )

                        Button("临时配对认证") {
                            showPairingConfirmation = true
                        }
                        .disabled(bluetooth.isBusy || bluetooth.isAuthenticated)

                        if bluetooth.hasSavedKey {
                            Button("删除本机保存的配对密钥", role: .destructive) {
                                bluetooth.deleteSavedKey()
                            }
                        }
                        Text("临时配对会更新车辆保存的 BLE 配对密钥，之后官方 App 可能需要重新配对。配对时请按车辆按键确认。")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }

                Section("电池电量校准（BFG 计量模块）") {
                    if let state = bluetooth.bfgState {
                        LabeledContent(
                            "当前 profile",
                            value: BfgProfile.describe(state.profile)
                        )
                        LabeledContent("SOC", value: "\(state.soc)%")
                        LabeledContent("实测容量", value: "\(state.capacityMah) mAh")
                        if let config = state.disVoltageConfig {
                            LabeledContent(
                                "仪表电压配置（DIS 0x92）",
                                value: String(format: "0x%04X", config)
                            )
                        }
                        if let original = bluetooth.originalBfgProfile {
                            LabeledContent(
                                "原始档位（已记录）",
                                value: BfgProfile.describe(original)
                            )
                        }
                    } else {
                        Text("认证成功后点读取，查看当前容量档。计量模块未通讯（报 20）时读取会超时，不影响连接。")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }

                    Button(bluetooth.isBfgBusy ? "处理中…" : "读取当前档位") {
                        bluetooth.readBfg()
                    }
                    .disabled(!bluetooth.isAuthenticated || bluetooth.isBfgBusy)

                    if let code = bfgVoltageCode {
                        Picker("目标容量档", selection: $selectedCapacityIndex) {
                            Text("请选择（不预选）").tag(Int?.none)
                            ForEach(
                                Array(BfgProfile.capacityTableMah.indices),
                                id: \.self
                            ) { index in
                                if let mah = BfgProfile.capacityMah(
                                    index: index,
                                    voltageCode: code
                                ) {
                                    Text(
                                        "\(String(format: "%.1f", Double(mah) / 1000))Ah · \(mah)mAh"
                                    )
                                    .tag(Optional(index))
                                }
                            }
                        }
                        Text("电压档跟随当前 profile（\(BfgProfile.voltageLabel(code: code))），不会改电压。档位表没有 30Ah 这一档，最接近 26Ah 与 36Ah，请确认后再选。")
                            .font(.footnote)
                            .foregroundStyle(.secondary)

                        Button("写入目标档位") {
                            showBfgWriteConfirmation = true
                        }
                        .disabled(
                            !bluetooth.isAuthenticated
                                || bluetooth.isBfgBusy
                                || bfgTargetProfile == nil
                                || bfgTargetProfile == bluetooth.bfgState?.profile
                        )
                    } else if bluetooth.bfgState != nil {
                        Text("当前 profile 电压码未知，不能选档写入，请截图日志确认。")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }

                    if let original = bluetooth.originalBfgProfile,
                       let current = bluetooth.bfgState?.profile,
                       original != current {
                        Button("恢复原档位 \(BfgProfile.describe(original))") {
                            showBfgRestoreConfirmation = true
                        }
                        .disabled(!bluetooth.isAuthenticated || bluetooth.isBfgBusy)
                    }
                }

                Section("设备信息（GATT 180A，只读）") {
                    if bluetooth.deviceInformation.isEmpty {
                        Text("尚未读取到标准 Device Information；部分车辆不暴露该服务。")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(bluetooth.deviceInformation, id: \.label) { item in
                            LabeledContent(item.label, value: item.value)
                        }
                    }
                    Button("重新读取设备信息") {
                        bluetooth.rereadDeviceInformation()
                    }
                    .disabled(bluetooth.connectedName == nil)
                }

                Section("日志") {
                    HStack {
                        Button("复制日志") {
                            UIPasteboard.general.string = bluetooth.logText
                        }
                        .disabled(bluetooth.logs.isEmpty)
                        ShareLink(item: bluetooth.logText) {
                            Text("导出日志")
                        }
                        .disabled(bluetooth.logs.isEmpty)
                        Spacer()
                        Button("清空", role: .destructive) {
                            bluetooth.clearLogs()
                        }
                        .disabled(bluetooth.logs.isEmpty)
                    }
                    if bluetooth.logs.isEmpty {
                        Text("暂无日志")
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(Array(bluetooth.logs.enumerated()), id: \.offset) { _, line in
                            Text(line)
                                .font(.system(.caption2, design: .monospaced))
                                .textSelection(.enabled)
                        }
                    }
                    Text("日志含车辆 SN 与收发帧 hex，分享前请确认；配对密钥已脱敏，不会写入日志。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
            .navigationTitle("Ninebot 只读")
            .confirmationDialog(
                "确认临时配对？",
                isPresented: $showPairingConfirmation,
                titleVisibility: .visible
            ) {
                Button("开始配对") {
                    bluetooth.pair()
                }
                Button("取消", role: .cancel) {}
            } message: {
                Text("配对会更新车辆保存的 BLE 配对密钥。请在 60 秒内按下车辆按键确认。")
            }
            .confirmationDialog(
                "确认写入电量校准档位？",
                isPresented: $showBfgWriteConfirmation,
                titleVisibility: .visible
            ) {
                Button("确认写入", role: .destructive) {
                    if let target = bfgTargetProfile {
                        bluetooth.writeBfgProfile(target)
                    }
                }
                Button("取消", role: .cancel) {}
            } message: {
                Text(
                    "当前档 \(bluetooth.bfgState.map { BfgProfile.describe($0.profile) } ?? "未知") → 目标档 \(bfgTargetProfile.map { BfgProfile.describe($0) } ?? "未选择")。档位写错会让电量、续航与充电显示失真；原始档位已记录，可一键恢复。写入后会自动回读校验。"
                )
            }
            .confirmationDialog(
                "确认恢复原档位？",
                isPresented: $showBfgRestoreConfirmation,
                titleVisibility: .visible
            ) {
                Button("确认恢复") {
                    bluetooth.restoreOriginalBfgProfile()
                }
                Button("取消", role: .cancel) {}
            } message: {
                Text(
                    "当前档 \(bluetooth.bfgState.map { BfgProfile.describe($0.profile) } ?? "未知") → 原始档 \(bluetooth.originalBfgProfile.map { BfgProfile.describe($0) } ?? "未知")。写入后会自动回读校验。"
                )
            }
        }
    }
}
