# 出处与许可证说明

本工程是 NinebotDebug 的 iOS 只读版重新实现，不是官方产品，与 Ninebot / 九号公司无关。

- 协议依据：EVWD1337/NinebotDebug（Android，versionName 2.8.4，commit `f58639e`），
  https://github.com/EVWD1337/NinebotDebug ，MIT License，Copyright (c) 2026 ReaWork。
- 从上游文本源码中提取并重新实现的协议细节包括：
  - Nordic UART 与 Ninebot 自定义 BLE 服务/特征 UUID；
  - Encryption2 算法（SHA-1 派生、AES 单块、计数器 XOR、4 字节 MAC、初始帧 XOR 与校验和）；
  - 身份读取帧（precomm）、认证帧、临时配对帧的字节布局与时序（配对前 3 帧间隔 510 ms、60 秒确认窗口）；
  - 通知分包重组规则（线缆长度 = 长度字节 + 13）；
  - 车型代号表（SN 前四位匹配）。
- 本工程的 Swift 代码为重新编写，未复制上游 Java 代码，未包含上游的任何固件 `.bin` 文件。
- 上游 MIT 许可证全文见本目录 `LICENSE`（含上游版权声明）。
- Ninebot 相关名称、协议与固件仍归各自权利人所有。

## 只读声明

本工程只实现：BLE 扫描、连接、服务发现、Encryption2 身份读取与认证握手、
标准 Device Information（180A）读取、日志显示/复制/导出、断开。

本工程**不包含**：固件写入、IAP、寄存器写入（认证握手必需帧除外）、解速、
灯光/功率设置等任何写入口。临时配对会更新车辆保存的 BLE 配对密钥，
这是认证握手的一部分，界面会在执行前要求确认。
