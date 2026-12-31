# 天鹰 TS150C 实验输出

最新复核见 [1.5.0 JPEG 协商、首帧与实车验证](tianying-ts150c-1.5.0.md)。此前的 [1.4.1 自动连接、首帧与锁屏对照表](tianying-ts150c-1.4.1.md) 和下文按开发阶段保留。

CarWithin 公开 `xmz28/CarWithin` 的 `65c7096` 是本次开发基线。该仓库不包含旧会话提到的本地提交 `c4127a7` 和两份逆向产物。本次从小米应用商店下载到完整 Android APK，直接检查了包内实现。应用清单为 `com.btcl.tianying`、`versionName 4.2.8`、`versionCode 428`，共 453,489,087 字节，所有 ZIP 条目通过 CRC 校验。APK 的 SHA-256 为 `6921f13059eff0c6614a3106faf36e6daf8c17e9afc45462eba8f50154d4cd8b`。[小米应用商店](https://m.app.mi.com/details?id=com.btcl.tianying) · [CarWithin 开发基线](https://github.com/xmz28/CarWithin/tree/65c7096f8605b5b5042aa7e0bbfc79676fad5350)

实车证据来自此前 TS150C 在 CarWithin 上的失败日志。仪表 `192.168.4.1` 回应 `0x70000011`，随后回连 `10922` 和 `10921`，并发送 PXC 1.0.2 身份及空载荷的 `0x00010450`。这次日志没有出现成功媒体配置、`10920` 视频首帧或仪表出画。Android SDK 静态行为与实车日志一致到这一阶段。APK 中的多个协议分支需要通过原厂成功会话确认实际选路。[此前实车日志](chatgpt-conversation://6b115a7c-c68c-83e8-8469-bb66fb8f6f79)

## 1.4.0（32）天鹰 PXC 复核与断线恢复

本轮复核了同一份 4.2.8 APK 和反编译产物。车主反馈这台 TS150C 选「凯越 625X」能出画，锁屏后断开。625X 使用 Yunmo（TCP 8200，JPEG），本档使用 EasyConn/PXC。两条路径需要分别验证。当前证据还不能解释 625X 的锁屏断连，也未证实天鹰 PXC 能在实车上完成出画。

- 原厂的 `ECP_C2P_CLIENT_INFO` 读取 `socketTimeoutPeriodWifi`。`PXCBasePair.startNewReverseControlThread` 创建反向通道时，`ReverseServerCtrlExecuteConnection.getTimeout` 读取当时已知的正整数秒数，乘 1000 设为毫秒。天鹰档在回应 P2C 选通道前记录本次读超时，覆盖状态、镜像通知、空闲探测和心跳。身份晚到时不追改。没有可用值时保留 9 秒。为限制异常等待，本地只接受 1 至 180 秒。这个范围属于 CarWithin 的保护措施。独立的 C2P、媒体、视频和整体握手计时不变。
- `ReverseServerCtrlExecuteConnection.run` 每处理完队列命令就重置空闲计数。前后台状态或进入镜像通知之后，下一次空闲先发一次可选探测，再发六次心跳，每次空闲等待 2 秒。
- 首次连接仍按 1.5、3、5 秒最多重试三次。已经发过非空首帧的会话遇到传输中断后，本地采用最长 180 秒的重试启动窗口，第三次之后每 5 秒等待一次，已开始的连接有自己的超时。显式不支持的协议仍停止尝试。重新开流时保留解码器，清除旧图并请求关键帧，首张新图发送成功才重置退避。手动停止会取消重试。
- 模拟仪表用 1 秒和默认 9 秒两种超时，检查前后台及镜像后的空闲探测、断开视频 TCP 后完整重连、旧画面隔离、新 H.264 关键帧解码。重试窗口通过模拟时间检查。

停车后在「天鹰 → 天鹰 TS150C（实验）」先试前台投屏，确认画面持续变化。单独测试退到主屏、锁屏和退出再进入仪表互联页。记录哪一步停止、断开时是否退回仪表菜单、解锁后是否自行更新。复现后通过「设置 → 反馈与建议 → 一键导出日志」保留从启动到恢复的记录。关注 P2C 读超时、状态应答、媒体开流、首个非空关键帧以及重连后首帧。需要定位 Yunmo 时另外提供一次 625X 档的日志。锁屏专用指令、会话内换通道与特殊鉴权仍待实车证据。

## 协议对照

| 阶段 | APK 内可定位的实现 | 现有 PXC 与天鹰实验档 |
| --- | --- | --- |
| 发现与探测 | `classes2.dex` → `EcSdkManager.startPxcListener`、`MDNSClient`、`ParallelConnect.tryConnectDevice`。SDK 浏览 `_EasyConn._tcp.local.`，也会用二维码或缓存地址连接 `10930`。`0x70000010` 带 `phoneType` 和调用方包名，`0x70000011` 的 `status` 为真后关掉探测连接。 | 复用 EasyConn 的服务发现、`.1` 地址推导、PXC 帧格式和底层套接字。手填地址优先，留空先尝试 mDNS，之后试本机网段 `.1:10930`。探测沿用 SDK 的 Android 类型，填 CarWithin 自己的包名。需观察仪表是否校验包名。Android 的 Wi-Fi Direct、蓝牙配网和并行发现仍需实车确认。 |
| TCP、通道与状态 | `PXCService.startListener`、`ServerCtrlThread.handleConnect`、`MediaProjectService.startListener`。手机监听 `10922` 控制、`10921` 媒体控制、`10920` 视频。`0x10000` 建立 C2P，`0x20000` 建立 P2C。选通道沿用请求头，命令加一。一般命令用新头回应，偏移 12 的 4 字节归零。 | 实验档按首帧区分通道，接受来自目标地址的多个 C2P 连接。P2C 建立、C2P 身份往返、媒体验证和开流、视频回连齐备后才开始视频。原先 `PxcConnection` 的春风状态机维持原样。 |
| 身份和授权 | `classes2.dex` → `ECP_C2P_CLIENT_INFO.reply`、`ReceiveCmdProcessor`。`0x10010` → `0x10011`，使用 PXC 1.0.2、当前 App/设备信息、公钥、`encryptedHUID`、能力和令牌。`classes3.dex` → `RSAUtil` 生成并持久化 1024 位密钥，以 RSA PKCS#1 type 1 处理 HUID，线上公钥为 X.509 SPKI。`ECP_C2P_CHECK_SN` 将激活交给回调。 | 独立的天鹰 Keychain 身份，使用 CarWithin 自己的设备和应用字段。媒体签名必须能用本机公钥验证当前 HUID。未验证的能力位报 0。收到 SN 激活或 TLS 升级会结束尝试并记录原因。明文媒体应答的令牌为 0。 |
| 时间 | `ECP_C2P_QUERY_TIME.process`。`0x00010450` → `0x00010451`，JSON 含 UTC 毫秒 `time`、加当前时区偏移的毫秒 `currentTime`、时区 ID `currentTimeZone`。身份声明 `supportSyncCorrectTime` 后补 `dateTime`。频道 `21312`、`21313` 用 `dd:MM:yyyy HH:mm:ss:SSS`，其余用 `dd.MM.yyyy HH:mm:ss:SSS`。 | 春风标准分支在此前日志把该命令记为未命名。天鹰按实际收到的频道和能力独立应答，应用的时区和当日夏令时偏移参与计算。 |
| 媒体协商 | `classes3.dex` → `Protocol.ReqBase`、`ReqConfigCapture`、`RlyConfigCapture`、`MediaProjectServerCtrlExecuteThread.processRequest`。8 字节媒体头。`48→49` 版本为 LE `5002,1`，`64→65` 空心跳，`16→17` 采集配置，`96→97` 扩展，`112→113` 开流。采集配置的宽高、帧率、编码、码率偏移为 `0/2/4/8/20`。扩展头为 32 字节，之后可能是 Base64 签名。SDK 普通路径按 16 像素对齐，响应体 8 字节，有非零扩展标志时为 9 字节。媒体应答令牌为 0。 | 使用仪表请求的单屏 H.264（编码字段 `2`）和尺寸、帧率、码率。普通扩展采用 APK 的应答结构，包括视区状态应答。电影模式、实际视区布局、特殊屏形、多显示器或替代编码留待抓包。App 内部预览仍使用现有摩托车通用画布 `1280×720@30`。这是 CarPlay 输入，仪表尺寸完全由媒体请求决定。 |
| 视频 | `MediaProjectServerDataExecuteThread.receiveFirstCmd`、`runAsNormalMode` 和帧写入方法。普通模式 `wantFps=0` 时每条 `114` 拉一帧，有数据时写 LE32 长度加 H.264，缺帧时写 4 字节零。非零时普通模式按帧率推送。电影和调试路径有额外 8 字节时间戳等变体。 | 天鹰实现两条普通视频路径，首帧要求关键帧。`wantFps=0` 时本机 H.264 默认 25 FPS，码率为 0 时本机用 3 Mbit/s。属于 CarWithin 编码默认值，具体仪表持续收帧、SPS/PPS 及裁切仍待实测。春风继续使用现有逐帧逻辑。 |
| 心跳、超时和重连 | `PXCBasePair.getHeartBeatFrequency`、`ECP_RECEIVE_HEART_BEAT`、`ReverseServerCtrlExecuteConnection.run`。C2P 收到 `0x70000000` 回 `0x70000001`，P2C 默认空闲 2 秒后发送。反向空闲循环还周期性探测不支持指令的应答。SDK 超时随传输和分支变化。 | 天鹰响应 C2P 和媒体心跳，在 P2C 每 2 秒发心跳。握手总等待 20 秒，初始读包、半包、拉帧模式的首帧等待及 P2C 默认应答保留 9 秒限制（仪表指定超时见上文）。推帧等待首个图像期间按协商帧率发零长度记录。断线会关闭本次所有监听和数据连接，以 1.5、3、5 秒间隔重试，首个图像发出后重置重试计数。 |

原厂 Flutter 的 `startPXC` 在 `classes6.dex` 进入 `com.btcl.tianying.MainActivity`，调用 `EcManager.startPXC` 和 `DisplayService.startListen`，确认 Java SDK 路径有实际应用入口。APK 还包含 `libEPSDK.so`、`libJNICodec.so`、`libhud_protocol.so` 等原生库。已检查 arm64 库的 JNI 和符号，确认 `libEPSDK.so` 含独立 EasyConn 配置与连接实现，`libJNICodec.so` 含编码器入口。静态存在只能确认 APK 打包了这些路径。当前证据不足以确定原厂 App 在 TS150C 上何时走 Java、原生、TLS 或 MCU 路径，以及实际认证回调、密钥来源、仪表功能位和切镜像指令。应用内部分 SDK 的身份日志含敏感标识，本次报告只记录字段结构。

## 原厂手机投屏与 Apple CarPlay

复查了同一份 APK 的 11 个 DEX 字符串表、各架构原生库中的相关标记，以及 `assets/pxc_rv.zip` 和内嵌主题包。可追溯的天鹰应用入口是 `startPXC`、`openNavigation` 和 `openMirrorControl`。`openNavigation` 打开 EasyConn 的 `EcActivity`，镜像入口在 PXC 连接后调用 `requestMirrorProjection`，SDK 获取 Android `MediaProjection` 权限并创建虚拟显示。`DisplayService` 的投屏入口还读取 EasyConn Wi-Fi 开关。此前仪表实车日志里的 `0x70000011` 和 `10922/10921` 回连也符合这条 PXC 路径。天鹰官网的 27 款 TS150C 配置表列有「手机投屏」。[天鹰官方配置](https://tymotor.cc/aspx/main/product.aspx?id=131)

`classes7.dex` 的 `EPTypes.EPProductType` 定义了 `EP_PRODUCT_TYPE_REVERSE_CARPLAY = 1`。`EPSDKConfig.productType` 默认是 `0`，可定位的 `EcMcuManager.init` 把默认配置传给 `EPSDK.initialize`，天鹰应用入口未发现切换到 `1` 的调用。检出的 `enterCarPlayMode`、`exitCarPlayMode` 等名称属于地图 SDK 渲染路径。`classes2.dex` 另有 AirPlay 连接能力常量，静态证据未确认该仪表宣告或启用了这些能力。APK 复查未找出可归到 TS150C 的原生 CarPlay 配对、iAP2 和投屏链路。

CarWithin 当前在 iPhone 上启动本机 CarPlay，接收画面并通过 PXC/EasyConn 将 H.264 发送到仪表。协议与 TCP 回环测试已通过，实车出画待验证。仪表固件是否另带原生 CarPlay 需独立确认。停车后先停止 CarWithin 并退出两个 App，在仪表开启配对，用 iPhone 的 **设置 → 通用 → CarPlay 车载** 检查该仪表能否直接配对并实际启动 CarPlay。[Apple 配对说明](https://support.apple.com/en-ie/108415)

## 第二轮协议复核

原有实车日志已经证明 iPhone 本机一侧完成 CarPlay iAP2 认证、会话建立和 H.264 收帧。该次测试用春风档驱动天鹰仪表，对端只走到探测、`10922` 控制连接和 `10921` 媒体回连。TS150C 自报 PXC 1.0.2、频道 `21343`、`transportType=2`、`supportConnect=768`、`supportFunction=128`。APK 将 `768` 定义为 Android Wi-Fi 与 iPhone Wi-Fi 能力之和，`128` 则是 Wi-Fi 二维码连接能力。新档位的身份应答只回显已核实的 `128` 位，仍使用 CarWithin 自己的身份。[实车日志](chatgpt-conversation://6b115a7c-c68c-83e8-8469-bb66fb8f6f79)

| 第二轮对照 | 原厂行为和天鹰档处理 |
| --- | --- |
| 控制通道 | `ReceiveCmdProcessor` 对 `0x10460` 仪表信息和 `0x10470` 支持命令回空应答，`ServerCtrlExecuteThread` 对未注册命令回 `0x80000010`。天鹰档补齐两类应答，P2C 也会在空闲时发送 APK 的 `0x00000000` 探测与心跳。`0x10450 → 0x10451` 校时沿用第一轮逐字段对照。 |
| 媒体连接 | `MediaProjectService.addControlThread` 在收到采集配置后才登记媒体连接。可先在一个 TCP 上查版本，再到另一连接协商。天鹰档按此延迟占用。Java 明文媒体处理器忽略传入的头部令牌，`AbstractSocket.sendData` 固定回零。RSA 身份回显错误仍拒绝，并返回 `0x7f03 VerifyFail`。 |
| 扩展和视频 | `96 → 97` 普通分支回显扩展标志，有 `viewAreaConfig` 时按 APK 返回 `state=0`。电影模式会切换数据与时间戳格式，运行时单独报出。普通 `114` 首包可以带主显示编号和帧计数，后续附加数据可忽略。天鹰档在编码器初始化成功后才发送 `113`，失败回 `0x7f01`。 |

`EcSdkManager.triggerMirror` 的 `0x20590` 需要仪表设置 `0x40000000` 能力位。现有 TS150C 日志只报告 `128`，未证实需要该指令。当前仍缺原厂在这块仪表上的成功协商与出画包，无法确认实车所选的尺寸、编码、认证与扩展分支，也无法仅靠模拟仪表确认出画。修订后的测试用例覆盖分开的媒体查询／配置连接、非零输入头部令牌、控制协商应答、媒体扩展、认证拒绝和编码器初始化失败，并用 VideoToolbox 真实产生含 SPS、PPS 和 IDR 的 H.264 首帧验证 TCP 推送与拉取。

## 第三轮复核

- `NetServerSocket` 创建 `NetSocket` 时只保存 `SoTimeout` 配置对象。`ServerCtrlExecuteThread` 的明文 C2P 没设置默认 9 秒读超时，`MediaProjectServerCtrlExecuteThread` 和数据线程只在缺少 PXC 身份等分支设置回退超时。天鹰档允许已建立的 C2P、已配置的媒体控制和投屏拉帧通道在包之间空闲。握手、首帧等待、已开始读取的半包和 P2C 心跳仍保持超时。P2C 的可选探测只在完全没收到应答时继续心跳，半包超时后重新建连。
- `PXCService.ServerCtrlThread.handleConnect` 拒绝无法识别的首个控制命令时只关闭那条新连接。天鹰档已按此处理，保留正运行的投屏。自动发现收到同网段的 mDNS 地址后，如果该地址未完成探测，天鹰回退到推导的仪表网关 `10930`。探测明确返回失败时允许按原有退避重试。手填 IP 直接使用。
- macOS 的探测拒绝、无效额外控制连接、P2C 存活时其他通道空闲超过 9 秒后恢复，以及分段读 P2C 探测响应的回归用例均已通过。

同一会话内仍需实车验证的行为。

| 项目 | 原厂证据与当前进度 |
| --- | --- |
| 会话内换通道 | APK 的 `startNewReverseControlThread`、`addControlThread` 和 `quitDataThread` 可按同设备或显示编号替换 TCP 通道。天鹰档在现有主通道掉线时会整套重连，暂未支持同会话同时换媒体连接、分辨率或视频连接。成功会话的断线恢复及界面切换可以确认实际是否需要。 |
| 鉴权与媒体分支 | 普通单屏 H.264 路径有模拟仪表覆盖。原厂 App 和固件对包名、设备身份、SN 验证、TLS、MCU、JPEG／MP4、电影模式、视区布局、触控和音频的实际使用仍需实车证据。`96` 的普通应答和实际按视区裁切是不同阶段。 |

## 第四轮 P2C 投屏状态

- 天鹰机车 Android 4.2.8 的 `ECP_P2C_APPSTATUS_FOREGROUND` 用 `0x20020`，`ECP_P2C_APPSTATUS_BACKGROUND` 用 `0x20030`。两者使用相同的 JSON 字段。APK 的 `setMode(2)` 将 `displayRotation` 设为 0，按短边、长边填入手机屏幕像素尺寸。天鹰档采用 APK 的普通分屏模式 `2`，使用 iPhone 屏幕的实际像素，`enableAccessibility` 和 `enableAOAHid` 都为 `false`，并省略 `mirrorOverlayPos`。输出视频尺寸仍由仪表的媒体配置确定。
- APK 的 MCU Lite 连接回调直接调用 `sendCurrentStateToCar()`。普通 PXC 也能由 `AppStackChecker` 和应用恢复事件触发。天鹰档在 `10922` 的 P2C 选通道应答 `0x20001` 后发送当前状态，投屏会话保持运行时按 iOS 前后台变化更新，重连重新通知当前状态。同一 P2C 循环串行处理状态与心跳，状态等待对应的 `0x20021` 或 `0x20031`。按 APK 的 `ReverseServerCtrlExecuteConnection.handleResponse`，`0x80000010` 和 `0x80000020` 记入日志并继续，非预期应答或读超时结束这次尝试并走原有重连。
- 模拟仪表等到收到状态并发送应答，才打开 `10921` 请求版本、采集配置与开流。测试包括前后台切换、同一 P2C 上的请求顺序、两种通用错误应答后继续协商、错误应答编号、未应答超时，以及 `10920` 的 H.264 首帧推送和拉取。

还需从原厂成功会话确认以下内容。

1. 首条状态相对 `0x20001`、C2P 身份交换 `0x10010/11`、校时 `0x10450/51` 以及 `10921` 媒体请求的顺序。记录仪表对两条状态的实际应答、时延，以及切换前后台是否需要重发同一状态。
2. 仪表固件实际使用的 `mode`、`displayRotation`、手机尺寸、能力字段和 `mirrorOverlayPos`。记录是否另外发送 `0x20590` 切镜像或锁屏通知，以及它们与出画的时序。
3. 完整的媒体版本、配置、扩展和开流往返，以及 `10920` 的首帧和视频节奏。这样可以判断状态应答后是否还要经过鉴权、换通道或其他媒体分支。

## 第五轮媒体尺寸与诊断日志

- 按 APK 的 `ReqConfigCapture.getCarDisplay` 和 `useAreaCalculate` 对齐普通单屏、默认缩放下的尺寸。宽高分别按 16 像素对齐，余数在 0 到 8 时向下取整，9 到 15 时向上取整。模拟仪表请求 `810×490` 时，应答和 H.264 编码使用 `816×496`。原厂按手机编码能力选取上限的分支仍需实车数据。
- `10921` 日志分别记录收到和回应版本 `48/49`、采集配置 `16/17`、扩展协商 `96/97`。采集配置记录原始请求尺寸、实际应答尺寸、帧率和码率。扩展仅记录本机生成的应答字段。遇到加载中或黑屏时，可从应用日志查看最后一条请求和应答。

## 第六轮视频出画诊断

- 拉帧模式记录 `10920` 就绪到首个 `114` 的时间。首个 CarPlay 源画面记录解码尺寸和耗时，首个发往仪表的 H.264 关键帧记录媒体就绪到发送、解码到发送、缩放编码和 TCP 写入的耗时。推帧模式按约定直接发送视频。
- 继续发送视频时，如果 3 秒没有解出新源画面，天鹰档记录一次停更并请求新的 CarPlay 关键帧。成功解出新画面后记录恢复，并重新允许下一次停更触发。空闲拉帧通道保持原有等待行为。
- 完整视频回归从天鹰输出正常的 H.264 输入入口喂入 `320×240` 测试画面，经过实际解码、缩放、重编码与 TCP 发送。模拟仪表解码收到的 `816×496` 首帧，并检查停更时只请求一次关键帧和恢复日志。

## 进入镜像与推帧首帧迟到

天鹰机车 4.2.8 的 `MainActivity.openMirrorControl` 进入 `EcManager.requestMirrorProjection`。取得镜像源并已连接 PXC 时，原厂提交 `0x20400`，内容为 `{"page":101,"status":1,"type":2048}`。如果此时媒体尚未投影，`PXCForCar.switchEc2Front` 提交空载荷 `0x201D0`。已知频道为 `5414`、`5417` 或 `5418` 时跳过切前台。频道身份尚未到达时，原厂允许切前台。此处的“已投影”以视频通道处理过首条数据为依据，零长度记录也计入。

天鹰档用 iPhone 已通过鉴权的 CarPlay 屏幕流 SETUP 成功表示镜像源就绪。它与仪表 P2C 可以按任意顺序就绪。通知在同一 P2C 通道上依次发送并读取应答。重复 SETUP 会合并；屏幕流结束会撤销仍在等待的入镜请求，随后重新建立屏幕流可以再次通知仪表。P2C 日志会记录两条命令的发送、应答及跳过切前台的原因。

普通推帧模式（`wantFps > 0`）已开流但首个关键帧尚未就绪时，手机按协商帧率发送四字节全零。首个零长度记录与首个 H.264 关键帧各记一次日志。连接健康时，首帧即使晚于 9 秒也可沿用原连接发送。实车验证可从“已回应媒体配置 17”查看推拉模式，再对照 P2C 应答、零长度帧和 H.264 首帧日志以及仪表实际画面。

## 验证与构建

- 提交 `9c61bf2` 通过 Xcode 26.6 iPhone Release 构建、天鹰协议与 TCP 模拟仪表回归，以及原有 PXC 和春风回归。推帧用例在同一条 TCP 连接上等待超过 9 秒，期间仪表读到零长度帧并保持心跳，随后成功解码 `816×496` 首个关键帧。实车出画待验证。未签名 IPA 的 SHA-256 为 `327009749d7166f3f845fa7dc53362c616c12e4efc54e41ee616d462a9c23dc8`。[镜像进入与首帧迟到的构建记录](https://github.com/suooduo/CarWithin/actions/runs/47284598686)

- 第六轮提交 `5f581b7` 已通过 Xcode 26.6 的 iPhone Release 构建、天鹰协议单测、TCP 模拟仪表、完整视频链路和原有 PXC 回归。未签名 IPA 的 SHA-256 为 `400af4523c73961d01ac87961fb8f727b8442e65ca940826a454e24ab824af2c`，ZIP 完整性、arm64 App、小组件及包内诊断日志均已核对。[第六轮构建与测试](https://github.com/suooduo/CarWithin/actions/runs/47280873736)
- 第五轮提交 `cbbaded` 已通过 Xcode 26.6 的 iPhone Release 构建、天鹰协议单测、TCP 模拟仪表和原有 PXC 回归。测试核对了 `810×490 → 816×496` 的实际媒体应答、`10921` 三组请求与应答日志，以及 H.264 首帧。新未签名 IPA 的 SHA-256 为 `8e49516207bf42fb3a23522f70d10ce5d9b1cd488988e27ab28bfa4f08c54032`。[第五轮构建与测试](https://github.com/suooduo/CarWithin/actions/runs/47278331598)
- 第四轮提交 `b5a4798` 已通过 Xcode 26.6 的 iPhone Release 构建、天鹰协议单测、TCP 模拟仪表和原有 PXC 回归。模拟仪表收到投屏状态后完成媒体配置、开流和 H.264 首帧推送、拉取。新未签名 IPA 的 SHA-256 为 `384b0ea1df645c5c39fae7d6154fdbcce75862012808e4f10115d03353f12d54`，ZIP 完整性、arm64 App 和小组件均已核对。[第四轮构建与测试](https://github.com/suooduo/CarWithin/actions/runs/47273317136)
- 第三轮提交 `8d7f85c` 已用 Xcode 26.6 编译生成未签名 IPA。天鹰协议单测、真实 VideoToolbox／TCP 模拟仪表测试和原有 PXC 回归均通过。ZIP 完整性、arm64 和小组件校验通过，SHA-256 为 `83a3e4ea4d6c4a73ad4c72e5c82c251f8b354a409d11b9109301a9ac3a53d53e`。[第三轮构建与测试](https://github.com/suooduo/CarWithin/actions/runs/47266613210)
- 第二轮提交 `2d24a9f` 已在 Xcode 26.6 编译并生成新的未签名 IPA。SHA-256 为 `54ec4abb77aa97b37d91f235b07d88593acbc365c45e7be1b3b151cee759f954`，ZIP 完整性、arm64 App 和小组件均已核对。协议单测、真实 VideoToolbox／TCP 模拟仪表测试及 `Tools/test_tailing.sh` 的既有 PXC 回归均通过，包括春风媒体协商用例。[第二轮构建与测试](https://github.com/suooduo/CarWithin/actions/runs/47260994063)
- Swift 6.2.4 已执行协议单测，覆盖时间应答、探测、控制帧、媒体参数与视频打包，以及重连退避和重置。
- 第一轮 macOS 26 Intel 构建机已通过 `bash Tools/test_tianying_ts150c.sh`，用真实 TCP 回环和 Security.framework 测试通道建立、RSA 握手、独立 C2P 时间查询、媒体配置、P2C 心跳、超时、无效媒体身份、视频拉帧，以及断线后新会话推帧。此前 Windows 上的内存模拟也通过。
- 所有 iOS App Swift 源码、测试的语法检查、Xcode 工程和本地化资源检查已通过。`PxcConnection`、`CfmotoOutput` 和现有套接字及身份实现与基线逐字一致，旧 6.2 寸代码和输出编号回归检查通过。
- GitHub Actions 已用 Xcode 26.6 构建第一轮 `CarWithin-1.0.9-21-TS150C-unsigned.ipa`。本地核对了 SHA-256、ZIP 完整性、arm64 可执行文件和小组件。最低安装版本为 iOS 16.0。iPhone 安装需另行签名，本机 CarPlay 需要有效配件身份。iPhone 上的编解码、身份持久化和仪表实际出画仍需实测。[第一轮构建与测试](https://github.com/suooduo/CarWithin/actions/runs/47257204115)
- 重新打包可在 Fork 的 **Actions → Build iOS IPA → Run workflow** 启动。构建成功后从运行页的 **Artifacts** 下载 `CarWithin-TS150C-unsigned`。GitHub 构建机有 `macos-26` 和 `macos-26-intel` 两个选项，IPA 的目标均为 arm64 iPhone。

## 选择与首次实测

1. 使用与当前提交对应的 IPA 并用自己的签名方式安装到 iPhone，或在 macOS 用 Xcode 从源码构建和签名。确认本机 CarPlay 能使用有效配件身份启动。[源码构建和身份导入说明](../SOURCE-BUILD.md)
2. 停车后打开仪表 **手机互联**，用 iPhone 加入仪表 Wi-Fi。退出原厂天鹰机车 App，允许 CarWithin 使用本地网络。
3. 在 CarWithin 选 **设置 → 当前输出 → 天鹰 → 天鹰 TS150C（实验）**。在 **输出设置** 查看仪表 IP。可留空走发现，已知地址时直接填写。此前那台仪表是 `192.168.4.1`。
4. 启动本机 CarPlay，保持前台。记录 `0x70000011`、C2P/P2C、身份应答、`0x00010451`、P2C 状态 `0x20020` 及仪表应答、媒体配置、开流和首帧发送。以仪表实际出画并持续刷新作为通过标准。首次成功后，可在投屏能在后台保持时切前后台，再断开及重新加入仪表 Wi-Fi 验证恢复。
5. 通过 **设置 → 诊断与实验 → 日志** 导出此次日志，注明车型、仪表固件、iOS 版本、是否出画和出画时间。

需要一份**原厂 App 实际成功出画**的双向 PCAP/PCAPNG。从连接前开始，覆盖 mDNS 和 `10930/10922/10921/10920` 的 TCP 建连与载荷、首次可见画面后至少 10 秒，以及一次断开与重连。请标注原厂 App 版本、手机系统、仪表固件和出画时间。重点核对两条控制连接首帧、身份能力和实际授权分支、时区和 `dateTime` 分支、完整媒体采集配置、媒体序列号与令牌、是否需要切镜像指令、H.264 帧节奏和心跳。若使用加密，记录握手边界即可，私钥和账号凭证不属于抓包交付物。
