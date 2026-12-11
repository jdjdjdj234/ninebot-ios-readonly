# Ninebot 只读（iOS 原型）

面向九号车辆（以 F90M 为目标）的 iOS 只读 BLE 工具原型：扫描、连接、
Encryption2 身份读取与认证、标准设备信息读取、日志导出。

> **只读声明**：本应用不写固件、不做 IAP、不写寄存器（认证握手必需帧除外）、
> 不解速、不改灯光/功率设置，代码里没有这些入口。临时配对会更新车辆保存的
> BLE 配对密钥，执行前界面会要求确认，配对后官方 App 可能需要重新配对。

> **状态**：源码在 Linux 上编写，未经 Xcode 编译、未经真机/实车验证。
> GitHub Actions 云构建 workflow 已包含，但尚未实际跑通；首次运行请把它当作
> 编译检查，报错把日志发回来修。

## 功能

- BLE 扫描（8 秒），候选车辆优先排序；可切换显示全部设备（含无名设备）。
  - F90M 不在上游车型表中，可能不会标“候选车辆”，请按广播名（通常是车辆 SN）
    手动选择；避开 `NBNavi` 开头的仪表导航通道。
- 连接后自动发现 GATT 服务，匹配 Nordic UART
  （`6E400001-B5A3-F393-E0A9-E50E24DCCA9E`）或 Ninebot 自定义服务
  （`6E400001-0000-0000-006E-696E65626F74`），启用通知后自动读取车辆身份
  （SN、车辆是否已保存密钥、车型表匹配）。
- 认证两种方式：
  - 使用已保存密钥认证：配对密钥存 iOS Keychain（以 peripheral identifier +
    广播名为键，iOS 拿不到 MAC 地址）。
  - 临时配对认证：按上游时序发送配对请求，需在 60 秒内按车辆按键确认；
    成功后密钥保存到 Keychain。
- 标准 Device Information 服务（180A）只读读取：制造商、型号、序列号、
  固件/硬件/软件版本（车辆不暴露该服务时为空，属正常）。
- 日志：显示收发帧 hex（配对密钥脱敏），可复制、可通过分享导出、可清空。
  日志含车辆 SN，分享前请确认。
- 断开、删除本机保存的配对密钥。

## 构建未签名 IPA（GitHub Actions，推荐）

工程用 XcodeGen 生成 `.xcodeproj`（`project.yml` 是工程定义），
workflow 在 `.github/workflows/build-unsigned-ipa.yml`：

1. 把本目录推到你自己的 GitHub 仓库（保持 `.github/workflows/` 路径）。
2. 打开仓库 **Actions** 页，运行 **Build unsigned IPA**（也可 push 到 `main` 自动触发）。
3. workflow 在 macOS runner 上：`brew install xcodegen ldid` → 生成工程 →
   编译应用与单元测试（模拟器目标、免签名）→ Release 构建真机 `.app`
   （`CODE_SIGNING_ALLOWED=NO`）→ `ldid -S` 伪签名（无私有 entitlement，
   蓝牙只用 `NSBluetoothAlwaysUsageDescription`）→ 打包
   `Payload/NinebotReadOnly.app` 为 `NinebotReadOnly-unsigned.ipa` →
   上传为 artifact。
4. 在 workflow 运行页底部 **Artifacts** 下载
   `NinebotReadOnly-unsigned-ipa`，解压得到 `.ipa`，传到 iPhone。

注意：该 workflow 尚未实际跑通验证；若首次运行在编译步报错，
把 Actions 日志发回来，按报错修源码/工程配置。

## 安装：TrollStore（主）

未签名/伪签名 IPA 用 TrollStore 安装可永久使用、无 7 天过期：

1. 把 `NinebotReadOnly-unsigned.ipa` 传到 iPhone（隔空投送、文件 App、网盘等）。
2. 在文件 App 里长按 IPA → **共享** → 选择 **TrollStore**；或在 TrollStore 里
   点右上角 **+** → **Install IPA**，选中该文件。
3. 安装完成后桌面出现「Ninebot只读」，首次打开时允许蓝牙权限。
4. 若 TrollStore 提示签名/权限问题，确认 IPA 是 workflow 产出的伪签名包，
   不要用其它工具再签名。

## 安装：SideKite（备选）

没有 TrollStore 时可用 SideKite 以你的 Apple ID 重签名侧载：
导入 IPA → 用自己的 Apple ID 签名安装 → 在系统设置里信任开发者证书。
免费 Apple ID 签名约 **7 天过期**，到期需重新签名/刷新；
付费开发者账号通常为 1 年。

## 本地构建（有 Mac 时）

```bash
brew install xcodegen
xcodegen generate
open NinebotReadOnly.xcodeproj
```

在 Xcode 里选你的 iPhone 为运行目标，Signing & Capabilities 里选你的
Apple ID 团队（免费账号即可真机调试，7 天过期），运行即可。
单元测试在 `NinebotReadOnlyTests`，可用 ⌘U 运行；测试向量由
Python（hashlib）+ OpenSSL 独立复算，未运行上游 Java 代码。

## 首次连接操作步骤

1. 车辆仪表通电，手机靠近车辆，关闭官方 App 的蓝牙连接（避免占用）。
2. 打开「Ninebot只读」，允许蓝牙权限，点「扫描车辆」。
3. 在列表里选广播名与车辆 SN 一致的设备（避开 `NBNavi` 开头），点选连接。
4. 连接后自动读取身份：确认 SN 与车辆一致；日志里应能看到
   `TX plain=5AA5003E045B00` 与车辆响应帧。
5. 认证二选一：
   - 本机保存过密钥且车辆已保存密钥：点「使用已保存密钥认证」。
   - 否则点「临时配对认证」，确认弹窗后在 60 秒内按车辆按键确认。
6. 认证成功后界面显示「认证成功（只读）」。把日志复制/导出发回，
   用于核对协议与决定下一步。

## 已知限制

- 未编译、未实车验证：CoreBluetooth 的写入流控、广播名完整性、
  通知分包、MTU 行为都需实车确认；失败时日志是最重要的排查依据。
- F90M 不在上游车型表中，车型匹配可能为空，不影响连接与身份读取。
- iOS 扫描结果的广播名若被截断，Encryption2 初始密钥派生会失败；
  日志会记录选中的广播名。
- 配对密钥与 peripheral identifier 绑定；换手机或系统重置后 identifier
  变化，需要重新配对。
- Device Information（180A）取决于车辆是否暴露，可能为空。
- 本版不读 DIS/TFT 固件版本寄存器；版本类信息仅来自标准 GATT 180A
  与身份帧。确认协议稳定后再评估是否增加只读寄存器读取。
- 应用图标为空占位，桌面图标可能显示为默认样式。

## 工程结构

```text
project.yml                                  XcodeGen 工程定义
NinebotReadOnly/
  NinebotReadOnlyApp.swift                   App 入口
  ContentView.swift                          SwiftUI 界面
  BluetoothManager.swift                     CoreBluetooth 扫描/连接/握手/日志
  Encryption2.swift                          Encryption2 算法（Swift 重写）
  FrameBuffer.swift                          通知分包重组
  KeychainStore.swift                        配对密钥 Keychain 存储
  VehicleModelCatalog.swift                  车型代号表
  Info.plist                                 含 NSBluetoothAlwaysUsageDescription
  Assets.xcassets/                           图标占位
NinebotReadOnlyTests/
  Encryption2Tests.swift                     算法测试向量 + 分包测试
.github/workflows/build-unsigned-ipa.yml     云构建未签名 IPA
NOTICE.md                                    出处、许可证与只读声明
LICENSE                                      MIT（含上游版权声明）
```

协议依据与许可证见 `NOTICE.md`。
