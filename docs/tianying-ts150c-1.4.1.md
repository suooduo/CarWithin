# 天鹰 TS150C 与 CarWithin iOS 1.4.1（33）

对照范围为[上游主线 d58dee9](https://github.com/xmz28/CarWithin/commit/d58dee9d3e5617e211aa46b878d9ea53ef73f559)、天鹰独立实现 `669a27c` 和天鹰机车 Android 4.2.8（428）。复查了[上次记录的 APK](tianying-ts150c.md) 的 SHA-256、ZIP 完整性，核对了 7 份缓存 DEX 原件。下文中的 Java 行号来自本次使用的 JADX 反编译结果，可按类名和方法名复查。

**先区分两条链路。** 天鹰档使用 EasyConn/PXC。旧实车日志在借用春风档时见到了 10930 探测成功、10922 身份和校时、10921 回连，未证实 10920 成功出画。车主另一次用凯越 625X 档出画，锁屏后断连，走的是 Yunmo（TCP 8200、JPEG）。[上游 #214](https://github.com/xmz28/CarWithin/issues/214) 的出画反馈针对 TX250F。两种链路要分别验收。

## 按影响顺序排查

| 现象 | 原厂依据 | 当前实现与判断 |
|---|---|---|
| 连上 Wi-Fi 后没有自动启动 | `MainActivity.startPXC` 分支进入 `EcManager.startPXC`。SDK 的 `EcSdkManager.startPxcListener`、`ParallelConnect.tryConnectDevice` 有初始地址、缓存设备和 mDNS 路径。 | [自动启动入口](../App/ReceiverViewController.swift)依赖 `supportsInstrumentAutoStart`。[车型映射](../App/MotorcycleProfile.swift)里的天鹰和 625X 都没有通用 PXC 自动启动资格。天鹰是在启动之后才按手填 IP，或 mDNS 再同网段网关的顺序尝试连接。[发现代码](../App/TianyingTS150CNetwork.swift) |
| 校时后未进入媒体协商 | `PXCService.ServerCtrlThread.handleConnect` 区分控制方向。`PXCBasePair.startNewReverseControlThread` 支持有条件地替换反向连接。 | [天鹰连接](../App/TianyingTS150CConnection.swift)已有 0x10450 → 0x10451、状态和镜像入口。启动要求身份、P2C、配置、开流和视频连接齐全。总协商等待 20 秒。重复连接不能一律解释为换通道。重点看超时摘要中的 P2C、媒体配置、开流和视频四项。 |
| 有 10921 连接却没有 10920 首帧 | `MediaProjectServerCtrlExecuteThread.handleConfigCapture` 有编码 1、2、4 分支，`handleConfigCaptureExtend` 能切电影模式。数据线程区分 JPEG、普通视频和电影模式。 | [媒体解析](../App/TianyingTS150CProtocol.swift)只支持普通单屏 H.264 编码 2，要求有效的媒体身份回显。可以回复常规扩展，但未按特殊视区裁切。配置改变、换媒体连接和视频连接替换未在原会话内完成。仍需确认真车请求的 16/17、96/97、112/113 以及 10920 的推拉方式。 |
| 进入镜像无响应 | `EcSdkManager.triggerMirror` 仅在 `isSupportPhoneControlMirror` 成立时发 0x20590，能力掩码为 0x40000000。 | 当前已按条件发送 0x20400、0x201D0。按旧记录的 supportFunction=128（0x80），未置该位。不能据此认定缺发 0x20590 导致黑屏。 |
| 锁屏、解锁后停帧或退出 | `DisplayService.whenScreenOff` 在处理器存在时发 0x20040。`whenScreenUserPresent` 通常延迟 600 ms 发送 0x20050，另有车型分支。 | 天鹰只把进入后台和返回前台映射为 0x20030、0x20020。退到桌面也会进入后台，不能直接当作锁屏。缺少 TS150C 对专用锁屏命令的需求证据。该组 PXC 指令也不能解释 625X 的 8200 断开。 |
| 回连成功但画面不更新 | 原厂可按显示编号管理控制和视频线程。 | [天鹰输出](../App/TianyingTS150COutput.swift)已支持发帧后限时重连、丢弃旧图和请求关键帧。[接收端](../App/NativeReceiver.swift)的 Yunmo 重协商会触发 `watchVideoAfterReconnect`，天鹰专用重连尚未直接触发该回调。要区分手机停止产生新帧和仪表 TCP 中断。 |

特殊认证、同会话换通道、锁屏指令和替代编码在这次同步中保持原状。没有拿到相应的实车请求，不能把 SDK 支持的所有分支当作 TS150C 的必选项。

## 上游改动对这台车的实际意义

1. [随车自动化](https://github.com/xmz28/CarWithin/blob/d58dee9d3e5617e211aa46b878d9ea53ef73f559/docs/ios-instrument-automation.md)适用于本机 Wi-Fi 仪表。只有后台保持在播放、音频未被占用、收到源首帧至少 30 秒，且用户开启选项时，才允许系统按设置休眠。源首帧来自 CarPlay 或兼容模式渲染器，不能据此判断仪表已收到图像。手动锁屏仍可提前发生。
2. 「断电后停止仪表投屏」在先充电、再断电时生效。5、10、30、60 秒可选，恢复供电会取消。通电启动仍依赖系统快捷指令。不要把因断电停止误判成网络掉线。
3. 「反馈与建议」新增投屏阶段、音频中断和路由摘要。天鹰独立输出还没有把每个阶段接入通用 `instrumentProgress`，要结合日志正文。上游没有调整 iOS Yunmo 核心、天鹰 PXC 握手或锁屏通知。本轮安卓预览、界面和荣 250 蓝牙改动不能直接应用于 iPhone。

## 停车时的最小实测

进入「设置 → 后台与自动化」，打开「锁屏与后台继续运行」。在「随车自动化」先关闭自动锁屏和断电停止。使用本机 CarPlay 时确认系统允许锁定时使用。保持供电和同一网络，退出其他投屏 App。每次只改变一个条件。

1. 先复现已能出画的 625X 档。用「兼容模式 → 动态测试画面」退到桌面，观察画面，再单独锁屏 120 秒。解锁后先观察是否恢复，保留这次日志。再用相同档位换成本机 CarPlay 重测，选有实际变化的画面。
2. 切到「天鹰 → 天鹰 TS150C（实验）」，先手动启动并保持前台。若 Wi-Fi 网关仍为 192.168.4.1，可在发现失败后手填对照。先观察持续出画，再单独试退后台和锁屏。未出画时先定位到最后一个成功的协议阶段。
3. 每轮从「设置 → 反馈与建议 → 一键导出日志」保存。备注档位、画面来源、固件、锁屏到异常的秒数、是否退出互联页，以及解锁是否恢复。625X 看首个 JPEG ACK、确认超时、主动退出、是否等待重连。天鹰看 P2C 读超时、状态应答、10921 配置和开流、10920 首个非空关键帧与恢复日志。记录 `后台保持`、`无新帧` 和 `手机断电` 附近的时间。

若日志仍无法确定仪表要求，才需要原厂成功会话的脱敏命令时序，覆盖初连、出画、锁屏、解锁及回连。保留命令、方向、端口、相对时间、尺寸和能力位。排除私钥、身份令牌、设备标识及画面内容。
