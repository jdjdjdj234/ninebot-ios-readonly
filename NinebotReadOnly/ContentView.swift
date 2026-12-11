import SwiftUI
import UIKit

struct ContentView: View {
    @StateObject private var bluetooth = BluetoothManager()
    @State private var showAllDevices = false
    @State private var showPairingConfirmation = false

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
        case .authenticated: return "认证成功（只读）"
        case .disconnected(let reason): return reason
        }
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Label(
                        "只读版：只扫描、连接、认证并读取身份与日志，不写固件、不改设置。",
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
                    Text("F90M 不在上游车型表中，可能不会标为候选车辆；请按广播名（通常是车辆 SN）手动选择，避开 NBNavi 开头的导航通道。")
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
                            LabeledContent("车型表匹配", value: "未匹配（F90M 属正常）")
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

                    Section("认证（只读）") {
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
        }
    }
}
