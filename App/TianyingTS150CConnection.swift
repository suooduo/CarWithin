import Foundation

/// One TS150C attempt. A fresh instance owns all sockets and protocol state after a disconnect.
final class TianyingTS150CConnection: @unchecked Sendable {
    private typealias Wire = TianyingTS150CProtocol
    struct Ports {
        var control: UInt16 = 10922
        var media: UInt16 = 10921
        var video: UInt16 = 10920
        var probe: UInt16 = 10930
    }

    struct ProbeFailure: LocalizedError {
        let cause: Error
        var errorDescription: String? { cause.localizedDescription }
    }

    private let localIP: String
    private let targetIP: String
    private let phone: Wire.Phone
    private let ports: Ports
    private let identity: TailingIdentity
    private let prepareVideo: (Wire.Media) throws -> Void
    private let log: (String) -> Void
    private let condition = NSCondition()
    private var sockets: [TailingSocket] = []
    private var closed = false
    private var failure: Error?
    private var identitySocket: TailingSocket?
    private var reverse: TailingSocket?
    private var reverseReady = false
    private var appDisplay: Wire.AppDisplay
    private var appStatusReply: String?
    private var mediaSocket: TailingSocket?
    private var video: TailingSocket?
    private var peer: Wire.Peer?
    private var media: Wire.Media?
    private var started = false
    private var projectionConnected = false
    private var mirrorRequested = false
    private var pendingMirrorEntry: (alreadyProjecting: Bool, channel: String?)?
    private var timeReplied = false
    private var pulls = 0

    init(localIP: String, targetIP: String, phone: TianyingTS150CProtocol.Phone,
         appDisplay: TianyingTS150CProtocol.AppDisplay, ports: Ports = Ports(),
         identity: TailingIdentity, prepareVideo: @escaping (TianyingTS150CProtocol.Media) throws -> Void,
         log: @escaping (String) -> Void) {
        self.localIP = localIP
        self.targetIP = targetIP
        self.phone = phone
        self.appDisplay = appDisplay
        self.ports = ports
        self.identity = identity
        self.prepareVideo = prepareVideo
        self.log = log
    }

    func start(timeout: TimeInterval = TianyingTS150CProtocol.handshakeTimeout,
               probeBudget: TimeInterval? = nil) throws -> TianyingTS150CProtocol.Media {
        let listeners = try [ports.control, ports.media, ports.video].map { port in
            let socket = try track(TailingSocket.create())
            try socket.listen(localIP: localIP, port: port)
            return (port, socket)
        }
        for (port, socket) in listeners {
            DispatchQueue.global(qos: .userInitiated).async { [self] in accept(socket, port: port) }
        }
        log("监听 TCP \(ports.control)/\(ports.media)/\(ports.video)，探测 \(targetIP):\(ports.probe)")
        do { try probe(budget: probeBudget) }
        catch { throw ProbeFailure(cause: error) }
        return try condition.withLock {
            let deadline = Date().addingTimeInterval(timeout)
            while true {
                try checkLocked()
                if let media, peer != nil, reverseReady, started, video != nil { return media }
                guard condition.wait(until: deadline) else {
                    throw TailingError.timeout("天鹰仪表协商：身份=\(peer != nil)，P2C=\(reverseReady)，状态应答=\(appStatusReply ?? "无")，时间应答=\(timeReplied)，媒体配置=\(media != nil)，开流=\(started)，视频=\(video != nil)")
                }
            }
        }
    }

    private func probe(budget: TimeInterval?) throws {
        let deadline = budget.map { ProcessInfo.processInfo.systemUptime + $0 }
        func remaining(_ standard: TimeInterval) throws -> TimeInterval {
            guard let deadline else { return standard }
            let left = deadline - ProcessInfo.processInfo.systemUptime
            guard left > 0 else { throw TailingError.timeout("天鹰直连探测") }
            return min(left, standard)
        }
        let socket = try track(TailingSocket.create())
        defer { release(socket) }
        try socket.connect(localIP: localIP, remoteIP: targetIP, port: ports.probe, timeout: remaining(3))
        let request = try TailingProtocol.json(["phoneType": "Android", "packageName": phone.package])
        try socket.write(TailingProtocol.control(Wire.Control.probe, payload: request), timeout: remaining(5))
        let reply = try TailingProtocol.readControl { try socket.readExactly($0, timeout: remaining(3)) }
        guard try Wire.probeAccepted(reply) else { throw TailingError.protocolFailure("仪表拒绝投屏探测") }
        log("仪表确认探测 0x70000011，等待回连")
    }

    private func accept(_ listener: TailingSocket, port: UInt16) {
        do {
            while true {
                let socket = try track(listener.accept(remoteIP: targetIP))
                DispatchQueue.global(qos: .userInitiated).async { [self] in serve(socket, port: port) }
            }
        } catch { close(error) }
    }

    private func serve(_ socket: TailingSocket, port: UInt16) {
        defer { release(socket) }
        do {
            if port == ports.control { try serveControl(socket) }
            else if port == ports.media { try serveMedia(socket) }
            else { try serveVideo(socket) }
        } catch {
            let essential = condition.withLock {
                identitySocket === socket || reverse === socket || mediaSocket === socket || video === socket
            }
            if essential || error is Wire.Unsupported {
                close(TailingError.channel("天鹰 TCP\(port)", error))
            } else if !condition.withLock({ closed }) {
                log("TCP\(port) 通道在就绪前结束：\(error.localizedDescription)")
            }
        }
    }

    private func serveControl(_ socket: TailingSocket) throws {
        let first = try readControl(socket)
        switch first.command {
        case Wire.Control.c2p:
            try socket.write(Wire.controlReply(to: first))
            log("C2P 通道已应答 0x00010001")
        case Wire.Control.p2c:
            guard reserve(socket, in: \.reverse) else { return }
            // The Android reverse worker snapshots the identity before the P2C selection reply.
            let configured = condition.withLock { peer?.wifiReplyTimeout }
            let timeout = configured ?? Wire.receiveTimeout
            try socket.write(Wire.controlReply(to: first))
            condition.withLock {
                reverseReady = true
                if mirrorRequested { pendingMirrorEntry = (projectionConnected, peer?.channel) }
                condition.broadcast()
            }
            log("P2C 通道已应答 0x00020001，读超时 \(Int(timeout)) 秒（\(configured == nil ? "默认" : "仪表指定")）")
            try runReverseChannel(socket, timeout: timeout)
            return
        default:
            log(String(format: "丢弃首个控制命令为 0x%08x 的 TCP 连接", first.command))
            return
        }
        while true {
            let request = try readControl(socket, allowIdle: true)
            switch request.command {
            case Wire.Control.clientInfo:
                let incoming = try Wire.Peer(request.payload)
                let payload = try TailingProtocol.json([
                    "pxcVersion": "1.0.2", "phoneUUID": identity.phoneID, "phoneBrand": "Apple",
                    "phoneModel": phone.model, "phoneOsVersion": phone.systemVersion, "phoneOs": "iOS",
                    "package": phone.package, "versionCode": phone.versionCode, "token": 0,
                    "pubkey": try identity.publicKey().base64EncodedString(),
                    "encryptedHUID": try identity.sign(incoming.huid).base64EncodedString(),
                    "bluetoothName": "CarWithin", "supportH264IFrame": true,
                    "supportFunction": incoming.wifiQRCapability, "appVersionFingerPrint": "carwithin"
                ])
                try condition.withLock {
                    try checkLocked()
                    guard peer == nil || peer?.huid == incoming.huid else {
                        throw Wire.Unsupported.mode("会话内仪表身份发生变化")
                    }
                    try socket.write(Wire.controlReply(to: request, payload: payload), timeout: 1)
                    peer = incoming
                    identitySocket = socket
                    condition.broadcast()
                }
                log("已发出本机 PXC 身份，等待仪表媒体身份回显")
            case Wire.Control.queryTime:
                let current = condition.withLock { peer }
                let body = try Wire.timePayload(peer: current)
                try socket.write(Wire.controlReply(to: request, payload: body))
                condition.withLock { timeReplied = true }
                log("时间查询 0x00010450 → 0x00010451")
            case Wire.Control.heartbeat:
                try socket.write(Wire.controlReply(to: request))
            case Wire.Control.carInfo, Wire.Control.carCommands:
                if !request.payload.isEmpty { _ = try TailingProtocol.object(request.payload) }
                try socket.write(Wire.controlReply(to: request))
            case Wire.Control.checkSerial:
                throw Wire.Unsupported.mode("仪表请求 SN 激活，需原厂成功会话确认")
            case Wire.Control.enableEncryption:
                throw Wire.Unsupported.mode("仪表要求建立加密 PXC 通道")
            default:
                if request.command == Wire.Control.unsupported { continue }
                try socket.write(TailingProtocol.control(Wire.Control.unsupported))
                log(String(format: "待核实控制命令 0x%08x（%d 字节）", request.command, request.payload.count))
            }
        }
    }

    func updateAppDisplay(_ display: TianyingTS150CProtocol.AppDisplay) {
        condition.withLock {
            guard appDisplay != display else { return }
            appDisplay = display
            condition.broadcast()
        }
    }

    /// A confirmed CarPlay source supplies the image for the requested mirror. Preserve the
    /// projection state at entry, even if an earlier P2C command is still waiting for its reply.
    func requestMirrorProjection() {
        condition.withLock {
            guard !closed, !mirrorRequested else { return }
            mirrorRequested = true
            if reverseReady { pendingMirrorEntry = (projectionConnected, peer?.channel) }
            condition.broadcast()
        }
    }

    func endMirrorProjection() {
        condition.withLock {
            mirrorRequested = false
            pendingMirrorEntry = nil
        }
    }

    private enum ReverseAction {
        case display(Wire.AppDisplay)
        case enterMirror(alreadyProjecting: Bool, channel: String?)
        case idle
    }

    private func runReverseChannel(_ socket: TailingSocket, timeout: TimeInterval) throws {
        var sentDisplay: Wire.AppDisplay?
        var idleCount = 0
        while true {
            let deadline = Date().addingTimeInterval(Wire.heartbeatInterval)
            let action = try condition.withLock { () throws -> ReverseAction in
                while true {
                    try checkLocked()
                    if appDisplay != sentDisplay { return .display(appDisplay) }
                    if let entry = pendingMirrorEntry {
                        pendingMirrorEntry = nil
                        return .enterMirror(alreadyProjecting: entry.alreadyProjecting, channel: entry.channel)
                    }
                    if Date() >= deadline { return .idle }
                    _ = condition.wait(until: deadline)
                }
            }
            // All notifications and idle traffic share the same request/reply stream.
            switch action {
            case .display(let display):
                let reply = try notify(display.command, packet: display.packet(), label: "投屏状态",
                    detail: "，mode=2，手机 \(display.width)×\(display.height)", on: socket, timeout: timeout)
                condition.withLock { appStatusReply = reply }
                sentDisplay = display
                idleCount = 0
                continue
            case .enterMirror(let alreadyProjecting, let channel):
                try announceMirrorEntry(alreadyProjecting: alreadyProjecting, channel: channel, on: socket, timeout: timeout)
                idleCount = 0
                continue
            case .idle: break
            }
            if idleCount == 0 {
                try socket.write(TailingProtocol.control(Wire.Control.idleProbe))
                try receiveIdleProbeReply(socket, timeout: timeout)
            } else {
                try socket.write(TailingProtocol.control(Wire.Control.heartbeat))
                var response = try readControl(socket, timeout: timeout)
                if response.command == Wire.Control.unsupported { response = try readControl(socket, timeout: timeout) }
                guard response.command == Wire.Control.heartbeat + 1 else {
                    throw TailingError.protocolFailure("P2C 心跳未收到 0x70000001")
                }
            }
            idleCount = (idleCount + 1) % 7
        }
    }

    private func announceMirrorEntry(alreadyProjecting: Bool, channel: String?, on socket: TailingSocket, timeout: TimeInterval) throws {
        // EcManager.requestMirrorProjection enqueues the page notification in both success paths.
        let payload = try TailingProtocol.json(["page": 101, "status": 1, "type": 2048])
        let status = Wire.Control.pageStatus
        try notify(status, packet: TailingProtocol.control(status, payload: payload), label: "镜像页面状态",
                   detail: "，page=101，status=1，type=2048", on: socket, timeout: timeout)
        if alreadyProjecting {
            log("P2C 跳过切到镜像前台 0x201d0，进入镜像时视频已在传输")
        } else if let channel, ["5414", "5417", "5418"].contains(channel) {
            log("P2C 跳过切到镜像前台 0x201d0，仪表频道 \(channel)")
        } else {
            let command = Wire.Control.switchFront
            try notify(command, packet: TailingProtocol.control(command), label: "切到镜像前台", on: socket, timeout: timeout)
        }
    }

    @discardableResult
    private func notify(_ code: UInt32, packet: Data, label: String, detail: String = "",
                        on socket: TailingSocket, timeout: TimeInterval) throws -> String {
        let command = String(format: "0x%05x", code)
        try socket.write(packet)
        log("P2C 已发送\(label) \(command)\(detail)")
        let response: TailingProtocol.Control
        do { response = try readControl(socket, timeout: timeout) }
        catch TailingError.timeout { throw TailingError.timeout("等待天鹰 P2C \(label) \(command) 应答") }
        let reply = String(format: "0x%05x", response.command)
        let result: String
        switch response.command {
        case code + 1: result = ""
        case Wire.Control.unsupported: result = "（仪表不支持该命令）"
        case Wire.Control.responseError: result = "（仪表返回命令错误）"
        default: throw TailingError.protocolFailure("P2C \(label) \(command) 收到非预期应答 \(reply)")
        }
        log("P2C \(label) \(command) 收到 \(reply)\(result)")
        return reply
    }

    private func receiveIdleProbeReply(_ socket: TailingSocket, timeout: TimeInterval) throws {
        var first: Data?
        do { first = try socket.readExactly(1, timeout: timeout) }
        catch TailingError.timeout {
            log("P2C 可选探测未应答，继续心跳")
            return
        }
        // Once a reply starts, a timeout leaves the TCP byte stream out of sync.
        _ = try TailingProtocol.readControl { count in
            guard let prefix = first else { return try socket.readExactly(count, timeout: timeout) }
            first = nil
            return prefix + (try socket.readExactly(count - prefix.count, timeout: timeout))
        }
    }

    private func readControl(_ socket: TailingSocket, allowIdle: Bool = false,
                             timeout: TimeInterval = Wire.receiveTimeout) throws -> TailingProtocol.Control {
        var waitForHeader = allowIdle
        return try TailingProtocol.readControl { count in
            defer { waitForHeader = false }
            return try socket.readExactly(count, timeout: timeout, waitForFirstByte: waitForHeader)
        }
    }

    private func serveMedia(_ socket: TailingSocket) throws {
        var request = try readAuxiliary(socket)
        guard request.command == Wire.Auxiliary.configure || request.command == Wire.Auxiliary.version else {
            log("忽略首个媒体控制命令 \(request.command) 的连接")
            return
        }
        while true {
            let body: Data
            let replyLog: String?
            switch request.command {
            case Wire.Auxiliary.configure:
                let requestedSize = request.payload.count >= 4
                    ? "\(request.payload.uint16LE(0))×\(request.payload.uint16LE(2))" : "缺失"
                log("TCP\(ports.media) 收到媒体配置 16，仪表请求尺寸 \(requestedSize)，载荷 \(request.payload.count) 字节")
                // The APK associates a media control socket with the display only after CONFIG_CAPTURE.
                guard condition.withLock({ mediaSocket === socket }) || reserve(socket, in: \.mediaSocket) else { return }
                let (current, previous) = condition.withLock { (peer, media) }
                guard let current else { throw TailingError.protocolFailure("媒体配置先于 C2P 身份交换") }
                let configuration = try Wire.Media(request.payload)
                do { try identity.verify(configuration.signature, huid: current.huid) }
                catch {
                    try socket.write(TailingProtocol.auxiliary(Wire.Auxiliary.unauthorized, payload: Data("VerifyFail".utf8)))
                    log("TCP\(ports.media) 媒体身份回显校验失败，已应答 0x7f03")
                    throw error
                }
                guard previous == nil || previous == configuration else {
                    throw TailingError.protocolFailure("会话内媒体配置改变，需重新协商")
                }
                // Keep state publication and the reply ordered across the three sockets.
                try condition.withLock {
                    try checkLocked()
                    try socket.write(TailingProtocol.auxiliary(Wire.Auxiliary.configure + 1, payload: configuration.reply), timeout: 1)
                    media = configuration
                    condition.broadcast()
                }
                let rate = configuration.codec == .h264 ? "，码率 \(configuration.bitrate) bit/s"
                    : "，JPEG 目标 \(configuration.jpegByteTarget) 字节，supportCodec=\(request.payload.uint32LE(12))，minQuality=\(request.payload.uint16LE(16))"
                log("TCP\(ports.media) 已回应媒体配置 17，\(configuration.width)×\(configuration.height)，\(configuration.codec.name)，仪表帧率字段 \(configuration.requestedFPS)，编码 \(configuration.codec.rawValue)\(rate)")
                request = try readAuxiliary(socket, allowIdle: true)
                continue
            case Wire.Auxiliary.version:
                log("TCP\(ports.media) 收到媒体版本查询 48")
                var version = Data()
                version.appendLE(UInt32(5002))
                version.appendLE(UInt32(1))
                body = version
                replyLog = "已回应媒体版本 49，5002/1"
            case Wire.Auxiliary.heartbeat:
                body = Data()
                replyLog = nil
            case Wire.Auxiliary.extend:
                log("TCP\(ports.media) 收到媒体扩展协商 96，载荷 \(request.payload.count) 字节")
                body = try Wire.extendedMediaReply(request.payload, log: log)
                replyLog = "已回应媒体扩展协商 97，\(String(decoding: body, as: UTF8.self))"
            case Wire.Auxiliary.start:
                guard let configuration = condition.withLock({ mediaSocket === socket ? media : nil }) else {
                    throw TailingError.protocolFailure("媒体配置前收到开流")
                }
                do { try prepareVideo(configuration) }
                catch {
                    try socket.write(TailingProtocol.auxiliary(Wire.Auxiliary.error))
                    throw error
                }
                try socket.write(TailingProtocol.auxiliary(Wire.Auxiliary.start + 1))
                condition.withLock { started = true; condition.broadcast() }
                log("媒体开流已应答 113")
                request = try readAuxiliary(socket, allowIdle: true)
                continue
            default:
                try socket.write(TailingProtocol.auxiliary(Wire.Auxiliary.unsupported))
                log("待核实媒体控制命令 \(request.command)")
                request = try readAuxiliary(socket, allowIdle: condition.withLock { mediaSocket === socket })
                continue
            }
            try socket.write(TailingProtocol.auxiliary(request.command + 1, payload: body))
            if let replyLog { log("TCP\(ports.media) \(replyLog)") }
            request = try readAuxiliary(socket, allowIdle: condition.withLock { mediaSocket === socket })
        }
    }

    private func serveVideo(_ socket: TailingSocket) throws {
        let readyAt = ProcessInfo.processInfo.systemUptime
        let configuration = try condition.withLock {
            try checkLocked()
            guard let media, video == nil else { throw TailingError.protocolFailure("视频通道早于媒体配置或重复回连") }
            video = socket
            condition.broadcast()
            return media
        }
        log("视频通道就绪 · \(configuration.pullsFrames ? "逐帧拉取" : "按帧率发送")")
        if !configuration.pullsFrames {
            _ = try socket.readExactly(1, waitForFirstByte: true)
            throw Wire.Unsupported.mode("推流视频通道收到了仪表数据")
        }
        var firstPull = true
        while true {
            let request = try readAuxiliary(socket, allowIdle: true)
            try Wire.validatePull(request, first: firstPull)
            if firstPull {
                let elapsed = Wire.milliseconds(since: readyAt, until: ProcessInfo.processInfo.systemUptime)
                log("TCP\(ports.video) 收到仪表首次拉帧 114，视频通道就绪后 \(elapsed) ms")
            }
            firstPull = false
            try condition.withLock {
                try checkLocked()
                guard pulls < 16 else { throw TailingError.protocolFailure("待回复视频请求过多") }
                pulls += 1
                condition.broadcast()
            }
        }
    }

    private func readAuxiliary(_ socket: TailingSocket, allowIdle: Bool = false) throws -> TailingProtocol.Auxiliary {
        var waitForHeader = allowIdle
        return try TailingProtocol.readAuxiliary { count in
            defer { waitForHeader = false }
            return try socket.readExactly(count, timeout: Wire.receiveTimeout, waitForFirstByte: waitForHeader)
        }
    }

    func waitForPull(timeout: TimeInterval? = TianyingTS150CProtocol.receiveTimeout) throws {
        try condition.withLock {
            let deadline = timeout.map { Date().addingTimeInterval($0) }
            while pulls == 0 && !closed {
                if let deadline {
                    guard condition.wait(until: deadline) else { throw TailingError.timeout("等待仪表拉帧") }
                } else {
                    condition.wait()
                }
            }
            try checkLocked()
            pulls -= 1
        }
    }

    func sendVideo(_ frame: Data?) throws {
        let (socket, firstRecord, codec) = try condition.withLock {
            try checkLocked()
            guard let video, started, let media else { throw TailingError.closed }
            return (video, !projectionConnected, media.codec)
        }
        let packet = try frame.map { data in
            switch codec {
            case .jpeg: return try TailingProtocol.jpeg(data)
            case .h264: return try TailingProtocol.h264(data, includePrefix: false)
            }
        } ?? Data(repeating: 0, count: 4)
        try socket.write(packet)
        // The APK marks projection connected after the first handled video record, including an empty one.
        if firstRecord { condition.withLock { projectionConnected = true } }
    }

    func checkHealth() throws { try condition.withLock { try checkLocked() } }

    private func checkLocked() throws {
        if let failure { throw failure }
        if closed { throw TailingError.closed }
    }

    private func reserve(_ socket: TailingSocket, in slot: ReferenceWritableKeyPath<TianyingTS150CConnection, TailingSocket?>) -> Bool {
        condition.withLock {
            guard !closed, self[keyPath: slot] == nil else { return false }
            self[keyPath: slot] = socket
            condition.broadcast()
            return true
        }
    }

    private func track(_ socket: TailingSocket) throws -> TailingSocket {
        try condition.withLock { try checkLocked(); sockets.append(socket) }
        return socket
    }

    private func release(_ socket: TailingSocket) {
        socket.close()
        condition.withLock { sockets.removeAll { $0 === socket } }
    }

    func close(_ error: Error? = nil) {
        condition.withLock {
            guard !closed else { return }
            closed = true
            failure = error
            // Complete shutdown before another attempt can bind the same ports.
            sockets.forEach { $0.close() }
            sockets.removeAll()
            condition.broadcast()
        }
    }
}
