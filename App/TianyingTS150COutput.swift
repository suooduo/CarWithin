import CoreImage
import CoreMedia
import CoreVideo
import Foundation
import ImageIO
import VideoToolbox

/// Experimental TS150C video output. NativeReceiver owns it on its receiver queue.
final class TianyingTS150COutput {
    struct Network {
        let local: String
        let gateway: String
        var ports = TianyingTS150CConnection.Ports()
        let discover: () throws -> (address: String, port: UInt16)?

        // Discovery can block for four seconds. Only call it after the preferred
        // endpoint fails, or on a different subnet where that endpoint isn't local.
        func connect(target: String, active: () -> Bool, log: (String) -> Void,
                     attempt: (String, TianyingTS150CConnection.Ports, Bool) throws -> Void) throws {
            guard active() else { return }
            let preferGateway = gateway == "192.168.4.1" && gateway != local
            if !target.isEmpty && !(preferGateway && target == gateway) {
                return try attempt(target, ports, false)
            }
            var failure: TianyingTS150CConnection.ProbeFailure?
            if preferGateway {
                log("优先直连 \(gateway):\(ports.probe)")
                do { return try attempt(gateway, ports, true) }
                catch let error as TianyingTS150CConnection.ProbeFailure {
                    guard active() else { return }
                    failure = error
                    log("直连失败，开始 EasyConn mDNS 自动发现 · \(error.localizedDescription)")
                }
            }
            let service = try discover()
            guard active() else { return }
            if let service, service.address != local {
                let sameGateway = service.address == gateway && service.port == ports.probe
                if sameGateway, let failure { throw failure }
                var advertised = ports
                advertised.probe = service.port
                log("EasyConn mDNS 找到 \(service.address):\(service.port)")
                do { return try attempt(service.address, advertised, false) }
                catch let error as TianyingTS150CConnection.ProbeFailure {
                    guard failure == nil, !sameGateway, gateway != local else { throw error }
                    log("mDNS 地址探测失败，改用 \(gateway):\(ports.probe) · \(error.localizedDescription)")
                }
            }
            if let failure { throw failure }
            guard gateway != local else { throw TailingError.protocolFailure("请填写天鹰仪表实际 IP") }
            if active() { try attempt(gateway, ports, false) }
        }
    }

    typealias LocateInstrument = (_ configuredLocal: String, _ configuredTarget: String) throws -> Network?

    private let locateInstrument: LocateInstrument
    private let loadIdentity: () throws -> TailingIdentity
    private var session: Session?

    init(locateInstrument: @escaping LocateInstrument,
         loadIdentity: @escaping () throws -> TailingIdentity = TianyingTS150CIdentity.load) {
        self.locateInstrument = locateInstrument
        self.loadIdentity = loadIdentity
    }

    func start(localAddress: String, targetAddress: String, phone: TianyingTS150CProtocol.Phone,
               appDisplay: TianyingTS150CProtocol.AppDisplay, sharpenJPEG: Bool = false,
               onState: @escaping (String) -> Void, onLog: @escaping (String) -> Void,
               requestKeyframe: @escaping () -> Void, onReconnected: @escaping (String) -> Void = { _ in }) {
        stop()
        let next = Session(localAddress: localAddress, targetAddress: targetAddress, phone: phone,
                           appDisplay: appDisplay, sharpenJPEG: sharpenJPEG,
                           locateInstrument: locateInstrument, loadIdentity: loadIdentity,
                           onState: onState, onLog: onLog, requestKeyframe: requestKeyframe, onReconnected: onReconnected)
        session = next
        next.start()
    }

    func append(_ data: Data, codec: VideoCodec, keyframe: Bool) {
        if codec == .h264 { session?.append(data, keyframe: keyframe) }
    }

    func setAppForeground(_ isForeground: Bool) {
        session?.setAppForeground(isForeground)
    }

    func requestMirrorProjection() { session?.setMirrorSourceAvailable(true) }
    func endMirrorProjection() { session?.setMirrorSourceAvailable(false) }

    func stop() {
        session?.stop()
        session = nil
    }

    deinit { stop() }

    private final class Session: @unchecked Sendable {
        private typealias Wire = TianyingTS150CProtocol
        private let queue = DispatchQueue(label: "CarWithin.tianying-ts150c.video", qos: .userInitiated)
        private let lock = NSLock()
        private let firstPicture = DispatchSemaphore(value: 0)
        private let localAddress: String
        private let targetAddress: String
        private let phone: Wire.Phone
        private let sharpenJPEG: Bool
        private let locateInstrument: LocateInstrument
        private let loadIdentity: () throws -> TailingIdentity
        private let onState: (String) -> Void
        private let onLog: (String) -> Void
        private let requestKeyframe: () -> Void
        private let onReconnected: (String) -> Void
        private var stopped = false
        private var acceptingFrames = true
        private var connection: TianyingTS150CConnection?
        private var mirrorSourceAvailable = false
        private var appDisplay: Wire.AppDisplay
        private var queued = 0
        private var droppedPictures = false
        private var decodeResult: Result<CVPixelBuffer, Error>?
        private var encodeResult: Result<H264EncodedFrame, Error>?

        // Only accessed on the video queue.
        private struct DecodedFrame {
            let image: CVPixelBuffer
            let decodedAt: TimeInterval
        }

        private var parameters = VideoParameterSets(codec: .h264)
        private var decoder: TailingH264Decoder?
        private var encoder: H264Encoder?
        private var latest: DecodedFrame?
        private var reportedSourceStall = false
        private var waitingForResumedPicture = false
        private let canvas = InstrumentVideoCanvas()

        init(localAddress: String, targetAddress: String, phone: TianyingTS150CProtocol.Phone,
             appDisplay: TianyingTS150CProtocol.AppDisplay, sharpenJPEG: Bool,
             locateInstrument: @escaping LocateInstrument, loadIdentity: @escaping () throws -> TailingIdentity,
             onState: @escaping (String) -> Void, onLog: @escaping (String) -> Void,
             requestKeyframe: @escaping () -> Void, onReconnected: @escaping (String) -> Void) {
            self.localAddress = localAddress
            self.targetAddress = targetAddress
            self.phone = phone
            self.appDisplay = appDisplay
            self.sharpenJPEG = sharpenJPEG
            self.locateInstrument = locateInstrument
            self.loadIdentity = loadIdentity
            self.onState = onState
            self.onLog = onLog
            self.requestKeyframe = requestKeyframe
            self.onReconnected = onReconnected
        }

        private var active: Bool { lock.withLock { !stopped } }

        func start() {
            DispatchQueue.global(qos: .userInitiated).async { [self] in
                defer {
                    lock.withLock { acceptingFrames = false }
                    queue.async { [self] in releaseVideo() }
                }
                do {
                    let identity = try loadIdentity()
                    try run(identity: identity)
                } catch {
                    guard active else { return }
                    log("输出结束 · \(error.localizedDescription)")
                    report(error.localizedDescription)
                }
            }
        }

        private func run(identity: TailingIdentity) throws {
            // A fast probe can make the dashboard pull before CarPlay has even set up
            // its source. Start on the first decoded picture, with a bounded fallback.
            let start = ProcessInfo.processInfo.systemUptime
            let ready = firstPicture.wait(timeout: .now() + 1.25) == .success
            guard active else { return }
            let elapsed = Wire.milliseconds(since: start, until: ProcessInfo.processInfo.systemUptime)
            log("首帧预备 \(elapsed) ms，\(ready ? "已有画面" : "源画面稍后补入")，开始连接仪表")
            var reconnect = Wire.Reconnect()
            var waitingSince: TimeInterval?
            while active {
                let now = ProcessInfo.processInfo.systemUptime
                guard reconnect.canRetry(at: now) else {
                    throw TailingError.timeout("天鹰仪表重连窗口结束，请重新启动投屏")
                }
                // Losing an address is not a failed probe. Keep the original recovery
                // deadline and retry promptly when the instrument subnet returns.
                guard let network = try locateInstrument(localAddress, targetAddress) else {
                    if let waitingSince {
                        if now - waitingSince >= (reconnect.hasSentVideo ? 180 : 60) {
                            throw TailingError.timeout("等待天鹰仪表 Wi-Fi 地址恢复")
                        }
                    } else {
                        waitingSince = now
                        report("等待天鹰仪表 Wi-Fi 地址恢复，随后自动重连…")
                        log("等待仪表 Wi-Fi 恢复到原网段，暂停探测")
                    }
                    Thread.sleep(forTimeInterval: 0.5)
                    continue
                }
                if let start = waitingSince {
                    log("仪表 Wi-Fi 已恢复，等待 \(Wire.milliseconds(since: start, until: now)) ms")
                    waitingSince = nil
                }
                do {
                    report(reconnect.attempts == 0 ? "正在连接天鹰 TS150C 仪表…" : "正在重新连接天鹰 TS150C…")
                    let resuming = reconnect.hasSentVideo
                    try network.connect(target: targetAddress, active: { self.active }, log: log) { target, ports, preferred in
                        try connectAndStream(local: network.local, target: target, ports: ports, preferred: preferred,
                                             identity: identity, resuming: resuming) { reconnect.sentFirstFrame(awaitingNextPull: $0) }
                    }
                } catch {
                    guard active else { return }
                    if error is Wire.Unsupported { throw error }
                    if let channel = error as? TailingError, case .channel(_, let cause) = channel, cause is Wire.Unsupported {
                        throw error
                    }
                    let cause = (error as? TianyingTS150CConnection.ProbeFailure)?.cause ?? error
                    let transport = (cause as? TailingError)?.isTransportInterruption == true
                    guard let delay = reconnect.nextDelay(transportInterrupted: transport, now: ProcessInfo.processInfo.systemUptime) else {
                        throw error
                    }
                    if reconnect.attempts == 1 && reconnect.hasSentVideo && transport {
                        log("投屏后传输中断，最多等待 180 秒恢复仪表连接")
                    }
                    log("第 \(reconnect.attempts) 次重连前等待 \(delay) 秒 · \(error.localizedDescription)")
                    report("天鹰仪表断开，正在重连…")
                    let deadline = ProcessInfo.processInfo.systemUptime + delay
                    while active && ProcessInfo.processInfo.systemUptime < deadline { Thread.sleep(forTimeInterval: 0.05) }
                }
            }
        }

        private func connectAndStream(local: String, target: String, ports: TianyingTS150CConnection.Ports, preferred: Bool,
                                      identity: TailingIdentity, resuming: Bool, onStreaming: (Bool) -> Void) throws {
            let attempt = lock.withLock { () -> TianyingTS150CConnection? in
                guard !stopped else { return nil }
                let next = TianyingTS150CConnection(localIP: local, targetIP: target, phone: phone,
                    appDisplay: appDisplay, ports: ports, identity: identity, prepareVideo: { [weak self] media in
                        guard let self else { throw TailingError.closed }
                        try self.queue.sync { try self.prepareEncoder(media: media) }
                    }, log: { [weak self] in self?.log($0) })
                connection = next
                if mirrorSourceAvailable { next.requestMirrorProjection() }
                return next
            }
            guard let attempt else { return }
            defer {
                attempt.close()
                lock.withLock { if connection === attempt { connection = nil } }
                queue.sync { encoder?.invalidate(); encoder = nil }
            }
            let media: Wire.Media
            do { media = try attempt.start(probeBudget: preferred ? 1.5 : nil) }
            catch let error as TailingError where preferred && error.isTransportInterruption {
                // A probe can succeed even if the instrument never calls back.
                throw TianyingTS150CConnection.ProbeFailure(cause: error)
            }
            if resuming {
                // Keep the parameter sets, but require a fresh reference picture after a JPEG outage.
                queue.sync {
                    if media.codec == .jpeg {
                        decoder?.invalidate()
                        decoder = nil
                    }
                    latest = nil
                    waitingForResumedPicture = true
                    reportedSourceStall = false
                }
                log("重连媒体通道已就绪，等待新画面并请求关键帧")
                guard active else { return }
                onReconnected(local)
            }
            report("天鹰媒体通道已就绪，等待画面…")
            requestKeyframe()
            try stream(attempt, media: media, videoPort: ports.video, onStreaming: onStreaming)
        }

        private func stream(_ attempt: TianyingTS150CConnection, media: Wire.Media, videoPort: UInt16,
                            onStreaming: (Bool) -> Void) throws {
            let interval = media.codec == .jpeg && media.pullsFrames ? 0 : 1.0 / Double(media.encodingFPS)
            let mediaReadyAt = ProcessInfo.processInfo.systemUptime
            var nextFrame = mediaReadyAt
            let firstPullFrameDeadline = mediaReadyAt + Wire.receiveTimeout
            var first = true
            var sentEmptyPushFrame = false
            let jpeg = media.codec == .jpeg ? JPEGEncoder(sharpen: sharpenJPEG) : nil
            var delivered = 0
            var oversizedSince: TimeInterval?
            var nextBudgetWarning = mediaReadyAt
            var nextReport = mediaReadyAt + 3
            while active {
                try attempt.checkHealth()
                if media.pullsFrames {
                    // Do not sit on a live control socket forever if the JPEG reader
                    // never requests a second picture. Allow idle time once streaming.
                    let second = jpeg != nil && delivered == 1
                    do { try attempt.waitForPull(timeout: first || second ? Wire.receiveTimeout : nil) }
                    catch TailingError.timeout where second {
                        throw TailingError.timeout("首张 JPEG 后未收到第二次拉帧 114")
                    }
                }
                while active && ProcessInfo.processInfo.systemUptime < nextFrame {
                    Thread.sleep(forTimeInterval: min(interval, 0.02))
                }
                // replyJEPData holds the current request for a picture. Do not consume
                // another 114 or send H.264-style empty records while waiting.
                if first, media.codec == .jpeg, queue.sync(execute: { latest == nil }) {
                    let deadline = ProcessInfo.processInfo.systemUptime + Wire.jpegWait
                    log("等待 JPEG 源画面，最多 10 秒")
                    while active && ProcessInfo.processInfo.systemUptime < deadline {
                        try attempt.checkHealth()
                        Thread.sleep(forTimeInterval: 0.02)
                        if queue.sync(execute: { latest != nil }) { break }
                    }
                }
                guard active else { return }
                let encodeStartedAt = ProcessInfo.processInfo.systemUptime
                let encoded: (frame: Data, decodedAt: TimeInterval)?
                do {
                    if let jpeg {
                        // Retain one immutable pixel buffer. Never hold the decoder
                        // queue while rendering or searching for a JPEG quality.
                        let source = queue.sync { snapshot(first: first) }
                        let jpegFrame = try source.flatMap { try jpeg.encode($0, media: media) }
                        if jpegFrame != nil {
                            oversizedSince = nil
                        } else if source != nil {
                            let now = ProcessInfo.processInfo.systemUptime
                            if let oversizedSince, now - oversizedSince >= Wire.jpegWait {
                                throw TailingError.protocolFailure("天鹰 JPEG 持续超过 \(media.jpegByteTarget) 字节")
                            }
                            if oversizedSince == nil { oversizedSince = now }
                            if now >= nextBudgetWarning {
                                log("JPEG 超限，跳过本张，累计 \(jpeg.skipped) 张，请求新关键帧")
                                requestKeyframe()
                                nextBudgetWarning = now + 3
                            }
                        }
                        encoded = jpegFrame
                    } else {
                        encoded = try queue.sync { try encodeAVC(media: media, first: first) }
                    }
                }
                catch H264EncoderError.frameDropped { encoded = nil }
                nextFrame = (media.codec == .jpeg ? encodeStartedAt : ProcessInfo.processInfo.systemUptime) + interval
                if let (frame, decodedAt) = encoded {
                    let writeStartedAt = ProcessInfo.processInfo.systemUptime
                    try attempt.sendVideo(frame)
                    delivered += 1
                    // Repeated one-frame starts must not reset the retry window.
                    if first { onStreaming(jpeg != nil && media.pullsFrames) }
                    if let jpeg {
                        let now = ProcessInfo.processInfo.systemUptime
                        if delivered == 2, media.pullsFrames {
                            onStreaming(false)
                            log("首张 JPEG 写入后，已响应后续拉帧 114")
                        }
                        if first || now >= nextReport {
                            log("JPEG 已发送 \(delivered) 张，更新 \(jpeg.updated) 张，本帧 \(frame.count)/\(media.jpegByteTarget) 字节，质量 \(jpeg.quality)，\(jpeg.format)")
                            if !first { nextReport = now + 30 }
                        }
                    }
                    if first {
                        let sentAt = ProcessInfo.processInfo.systemUptime
                        let elapsed = Wire.milliseconds(since: mediaReadyAt, until: sentAt)
                        let sourceAge = Wire.milliseconds(since: decodedAt, until: sentAt)
                        let encoding = Wire.milliseconds(since: encodeStartedAt, until: writeStartedAt)
                        let writing = Wire.milliseconds(since: writeStartedAt, until: sentAt)
                        first = false
                        let label = media.codec == .jpeg ? "JPEG 帧" : "H.264 关键帧"
                        log("TCP\(videoPort) 已发送首个 \(label)，\(frame.count) 字节，媒体就绪后 \(elapsed) ms，距该画面解码 \(sourceAge) ms，缩放与编码 \(encoding) ms，TCP 写入 \(writing) ms")
                        report("正在发送到天鹰仪表 · \(media.width)×\(media.height) · \(media.codec.name)")
                    }
                } else if media.pullsFrames || first {
                    if media.codec == .h264, media.pullsFrames, first, ProcessInfo.processInfo.systemUptime >= firstPullFrameDeadline {
                        throw TailingError.timeout("等待 CarPlay H.264 关键帧")
                    }
                    try attempt.sendVideo(nil)
                    if !media.pullsFrames, !sentEmptyPushFrame {
                        sentEmptyPushFrame = true
                        log("TCP\(videoPort) 推帧等待 CarPlay 画面，已发送首个零长度帧")
                    }
                }
            }
        }

        func append(_ data: Data, keyframe: Bool) {
            var followsGap = false
            let accepted = lock.withLock {
                guard !stopped, acceptingFrames else { return false }
                guard queued < 6 else { droppedPictures = true; return false }
                // Mark the first submission AFTER the gap. An older queued frame
                // must never consume the reset before the missing reference.
                followsGap = droppedPictures
                droppedPictures = false
                queued += 1
                return true
            }
            guard accepted else { return }
            queue.async { [self, followsGap] in
                defer { lock.withLock { queued -= 1 } }
                guard active else { return }
                autoreleasepool { decode(data, keyframe: keyframe, followsGap: followsGap) }
            }
        }

        private func decode(_ data: Data, keyframe: Bool, followsGap: Bool) {
            let startedAt = ProcessInfo.processInfo.systemUptime
            do {
                var reset = followsGap
                var picture: [Data] = []
                for unit in try AnnexB.units(in: data) {
                    if VideoCodec.h264.parameterSet(unit) != nil {
                        if parameters.absorb(unit) { reset = true }
                    } else { picture.append(unit) }
                }
                if reset {
                    decoder?.invalidate()
                    decoder = nil
                    if followsGap { log("源画面队列丢帧，从关键帧重建解码") }
                }
                if reset && !keyframe { requestKeyframe() }
                if decoder == nil, parameters.isComplete, keyframe, !picture.isEmpty {
                    decoder = try TailingH264Decoder(configuration: parameters.decoderConfigurationRecord(),
                        output: { [weak self] image in self?.storeDecodeResult(.success(image)) },
                        failure: { [weak self] error in self?.storeDecodeResult(.failure(error)) })
                }
                guard let decoder, !picture.isEmpty else { return }
                try decoder.decode(AnnexB.lengthPrefixed(picture), presentationTimeMicroseconds:
                    Int64(ProcessInfo.processInfo.systemUptime * 1_000_000), isKeyframe: keyframe)
                decoder.waitForFrames()
                let result = lock.withLock { defer { decodeResult = nil }; return decodeResult }
                if let image = try result?.get() {
                    let decodedAt = ProcessInfo.processInfo.systemUptime
                    if let latest {
                        if reportedSourceStall {
                            let elapsed = Wire.milliseconds(since: latest.decodedAt, until: decodedAt)
                            log("CarPlay 源画面已恢复，停更 \(elapsed) ms")
                        }
                    } else {
                        let elapsed = Wire.milliseconds(since: startedAt, until: decodedAt)
                        let stage = waitingForResumedPicture ? "重连后首帧" : "CarPlay 首帧"
                        log("\(stage)解码完成，\(CVPixelBufferGetWidth(image))×\(CVPixelBufferGetHeight(image))，解码耗时 \(elapsed) ms")
                        waitingForResumedPicture = false
                    }
                    reportedSourceStall = false
                    let initial = latest == nil
                    latest = DecodedFrame(image: image, decodedAt: decodedAt)
                    if initial { firstPicture.signal() }
                }
            } catch {
                decoder?.invalidate()
                decoder = nil
                lock.withLock { decodeResult = nil }
                log("CarPlay 解码恢复 · \(error.localizedDescription)")
                requestKeyframe()
            }
        }

        private func storeDecodeResult(_ result: Result<CVPixelBuffer, Error>) {
            lock.withLock { decodeResult = result }
        }

        // Owned by one stream. No pictures or compression state survive a reconnect.
        private final class JPEGEncoder {
            private let canvas = InstrumentVideoCanvas()
            private let context = CIContext(options: [.useSoftwareRenderer: true, .cacheIntermediates: false])
            private let color = CGColorSpace(name: CGColorSpace.sRGB)
            private let sharpen: Bool
            private var cached: (frame: Data, decodedAt: TimeInterval)?
            private var skippedAt: TimeInterval?
            private var previousSampling: [UInt8]?
            private var samplingChanges = 0
            private(set) var skipped = 0
            private(set) var quality = 85
            private(set) var format = ""
            private(set) var updated = 0

            init(sharpen: Bool) { self.sharpen = sharpen }

            private func fitted(_ image: CVPixelBuffer, in bounds: CGRect) -> CIImage {
                let native = CIImage(cvPixelBuffer: image)
                if native.extent == bounds { return native }
                // The optional 2x canvas keeps the same layout. Downsample once,
                // extending edge pixels rather than filtering against a black border.
                if native.extent.size.width == bounds.width * 2, native.extent.size.height == bounds.height * 2 {
                    return native.clampedToExtent()
                        .applyingFilter("CILanczosScaleTransform", parameters: ["inputScale": 0.5, "inputAspectRatio": 1.0])
                        .cropped(to: bounds)
                }
                return canvas.fittedCanvas(image, in: bounds)
            }

            func encode(_ source: DecodedFrame, media: Wire.Media) throws -> (frame: Data, decodedAt: TimeInterval)? {
                if let cached, cached.decodedAt == source.decodedAt { return cached }
                if skippedAt == source.decodedAt { return nil }
                return try autoreleasepool { () throws -> (frame: Data, decodedAt: TimeInterval)? in
                    let bounds = CGRect(x: 0, y: 0, width: media.width, height: media.height)
                    let picture = fitted(source.image, in: bounds)
                    func pack(_ input: CIImage) throws -> (data: Data, quality: Int)? {
                        guard let color, let image = context.createCGImage(input, from: bounds, format: .RGBA8, colorSpace: color) else {
                            throw TailingError.protocolFailure("天鹰 JPEG 渲染失败")
                        }
                        return try media.fitJPEG(startingQuality: quality) { q in
                            guard let data = Self.compress(image, quality: q) else {
                                throw TailingError.protocolFailure("天鹰 JPEG 编码失败")
                            }
                            return Wire.Media.compactSRGBJPEG(data)
                        }
                    }
                    var candidate: (data: Data, quality: Int)?
                    if sharpen {
                        let filtered = picture.clampedToExtent()
                            .applyingFilter("CISharpenLuminance", parameters: ["inputSharpness": 0.15])
                            .cropped(to: bounds)
                        candidate = try pack(filtered)
                    }
                    if candidate == nil { candidate = try pack(picture) }
                    guard let jpeg = candidate else {
                        skippedAt = source.decodedAt
                        skipped += 1
                        return nil
                    }
                    guard let sampling = media.baselineSampling(jpeg.data) else {
                        throw TailingError.protocolFailure("天鹰 JPEG 格式或尺寸不符合协商结果")
                    }
                    skippedAt = nil
                    if let previousSampling, previousSampling != sampling { samplingChanges += 1 }
                    previousSampling = sampling
                    quality = jpeg.quality
                    let factors = sampling.map { "\($0 >> 4)×\($0 & 15)" }.joined(separator: "/")
                    format = "基线 JPEG，采样 \(factors)，采样变化 \(samplingChanges) 次，超限 \(skipped) 张"
                    updated += 1
                    cached = (jpeg.data, source.decodedAt)
                    return (jpeg.data, source.decodedAt)
                }
            }

            private static func compress(_ image: CGImage, quality: Double) -> Data? {
                autoreleasepool {
                    guard let buffer = CFDataCreateMutable(nil, 0),
                          let dest = CGImageDestinationCreateWithData(buffer, "public.jpeg" as CFString, 1, nil) else { return nil }
                    let options: [CFString: Any] = [
                        kCGImageDestinationLossyCompressionQuality: quality,
                        kCGImageDestinationEmbedThumbnail: false,
                        kCGImagePropertyJFIFDictionary: [kCGImagePropertyJFIFIsProgressive: false]
                    ]
                    CGImageDestinationAddImage(dest, image, options as CFDictionary)
                    guard CGImageDestinationFinalize(dest) else { return nil }
                    return buffer as Data
                }
            }
        }

        private func prepareEncoder(media: Wire.Media) throws {
            guard active else { throw TailingError.closed }
            encoder?.invalidate()
            encoder = nil
            lock.withLock { encodeResult = nil }
            guard media.codec == .h264 else { return }
            encoder = try H264Encoder(width: media.width, height: media.height, fps: media.encodingFPS,
                bitrate: media.bitrate, profileLevel: kVTProfileLevel_H264_Baseline_AutoLevel) { [weak self] result in
                guard let self else { return }
                self.lock.withLock { self.encodeResult = result }
            }
        }

        private func snapshot(first: Bool) -> DecodedFrame? {
            guard active, let latest else { return nil }
            let now = ProcessInfo.processInfo.systemUptime
            if !first, !reportedSourceStall, now - latest.decodedAt >= Wire.sourceStallInterval {
                reportedSourceStall = true
                let elapsed = Wire.milliseconds(since: latest.decodedAt, until: now)
                log("CarPlay 源画面停更 \(elapsed) ms，请求新关键帧")
                requestKeyframe()
            }
            return latest
        }

        private func encodeAVC(media: Wire.Media, first: Bool) throws -> (frame: Data, decodedAt: TimeInterval)? {
            guard let encoder, let latest = snapshot(first: first) else { return nil }
            return try autoreleasepool {
                let image = try canvas.fittedImage(latest.image, width: media.width, height: media.height)
                try encoder.encode(image, presentationTime: CMTime(seconds: ProcessInfo.processInfo.systemUptime,
                    preferredTimescale: 1_000_000), forceKeyframe: first)
                encoder.complete()
                let result = lock.withLock { defer { encodeResult = nil }; return encodeResult }
                guard let frame = try result?.get(), !first || frame.isKeyframe else { return nil }
                return (frame.data, latest.decodedAt)
            }
        }

        private func report(_ message: String) {
            DispatchQueue.main.async { [weak self] in
                guard let self, self.active else { return }
                self.onState(message)
            }
        }

        private func log(_ message: String) {
            if active { onLog("天鹰 TS150C \(message)") }
        }

        func setMirrorSourceAvailable(_ available: Bool) {
            lock.withLock {
                guard !stopped, mirrorSourceAvailable != available else { return }
                mirrorSourceAvailable = available
                if available { connection?.requestMirrorProjection() }
                else { connection?.endMirrorProjection() }
            }
        }

        func setAppForeground(_ isForeground: Bool) {
            lock.withLock {
                guard appDisplay.isForeground != isForeground else { return }
                appDisplay.isForeground = isForeground
                connection?.updateAppDisplay(appDisplay)
            }
        }

        func stop() {
            let current = lock.withLock {
                stopped = true
                let current = connection
                connection = nil
                return current
            }
            current?.close()
            firstPicture.signal()
        }

        private func releaseVideo() {
            decoder?.invalidate()
            decoder = nil
            encoder?.invalidate()
            encoder = nil
            latest = nil
        }
    }
}
