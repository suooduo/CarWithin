import CoreMedia
import CoreVideo
import Foundation
import VideoToolbox

/// Experimental TS150C video output. NativeReceiver owns it on its receiver queue.
final class TianyingTS150COutput {
    private var session: Session?

    func start(localAddress: String, targetAddress: String, phone: TianyingTS150CProtocol.Phone,
               appDisplay: TianyingTS150CProtocol.AppDisplay,
               onState: @escaping (String) -> Void, onLog: @escaping (String) -> Void,
               requestKeyframe: @escaping () -> Void) {
        stop()
        let next = Session(localAddress: localAddress, targetAddress: targetAddress, phone: phone,
                           appDisplay: appDisplay, onState: onState, onLog: onLog, requestKeyframe: requestKeyframe)
        session = next
        next.start()
    }

    func append(_ data: Data, codec: VideoCodec, keyframe: Bool) {
        if codec == .h264 { session?.append(data, keyframe: keyframe) }
    }

    func setAppForeground(_ isForeground: Bool) {
        session?.setAppForeground(isForeground)
    }

    func stop() {
        session?.stop()
        session = nil
    }

    deinit { stop() }

    private final class Session: @unchecked Sendable {
        private typealias Wire = TianyingTS150CProtocol
        private let queue = DispatchQueue(label: "CarWithin.tianying-ts150c.video", qos: .userInitiated)
        private let lock = NSLock()
        private let localAddress: String
        private let targetAddress: String
        private let phone: Wire.Phone
        private let onState: (String) -> Void
        private let onLog: (String) -> Void
        private let requestKeyframe: () -> Void
        private var stopped = false
        private var acceptingFrames = true
        private var connection: TianyingTS150CConnection?
        private var appDisplay: Wire.AppDisplay
        private var queued = 0
        private var droppedPictures = false
        private var decodeResult: Result<CVPixelBuffer, Error>?
        private var encodeResult: Result<H264EncodedFrame, Error>?

        // Only accessed on the video queue.
        private var parameters = VideoParameterSets(codec: .h264)
        private var decoder: TailingH264Decoder?
        private var encoder: H264Encoder?
        private var latest: CVPixelBuffer?
        private let canvas = InstrumentVideoCanvas()

        init(localAddress: String, targetAddress: String, phone: TianyingTS150CProtocol.Phone,
             appDisplay: TianyingTS150CProtocol.AppDisplay,
             onState: @escaping (String) -> Void, onLog: @escaping (String) -> Void,
             requestKeyframe: @escaping () -> Void) {
            self.localAddress = localAddress
            self.targetAddress = targetAddress
            self.phone = phone
            self.appDisplay = appDisplay
            self.onState = onState
            self.onLog = onLog
            self.requestKeyframe = requestKeyframe
        }

        private var active: Bool { lock.withLock { !stopped } }

        func start() {
            DispatchQueue.global(qos: .userInitiated).async { [self] in
                defer {
                    lock.withLock { acceptingFrames = false }
                    queue.async { [self] in releaseVideo() }
                }
                do {
                    let identity = try TianyingTS150CIdentity.load()
                    try run(identity: identity)
                } catch {
                    guard active else { return }
                    log("输出结束 · \(error.localizedDescription)")
                    report(error.localizedDescription)
                }
            }
        }

        private func run(identity: TailingIdentity) throws {
            var reconnect = Wire.Reconnect()
            while active {
                do {
                    report(reconnect.attempts == 0 ? "正在连接天鹰 TS150C 仪表…" : "正在重新连接天鹰 TS150C…")
                    try connectAndStream(identity: identity) { reconnect.sentFirstFrame() }
                } catch {
                    guard active else { return }
                    if error is Wire.Unsupported { throw error }
                    if let channel = error as? TailingError, case .channel(_, let cause) = channel, cause is Wire.Unsupported {
                        throw error
                    }
                    guard let delay = reconnect.nextDelay() else { throw error }
                    log("第 \(reconnect.attempts) 次重连前等待 \(delay) 秒 · \(error.localizedDescription)")
                    report("天鹰仪表断开，正在重连…")
                    let deadline = ProcessInfo.processInfo.systemUptime + delay
                    while active && ProcessInfo.processInfo.systemUptime < deadline { Thread.sleep(forTimeInterval: 0.05) }
                }
            }
        }

        private func connectAndStream(identity: TailingIdentity, onFirstFrame: () -> Void) throws {
            guard let local = ReceiverConfiguration.wifiIPv4Address(),
                  PxcConnection.gateway(for: local) == PxcConnection.gateway(for: localAddress) else {
                throw TailingError.timeout("等待天鹰仪表 Wi-Fi")
            }
            let defaultPorts = TianyingTS150CConnection.Ports()
            let target = targetAddress.isEmpty ? (PxcConnection.gateway(for: local) ?? "") : targetAddress
            if targetAddress.isEmpty, let endpoint = EasyConnDiscovery.find(expected: nil), endpoint.address != local,
               PxcConnection.gateway(for: endpoint.address) == PxcConnection.gateway(for: local) {
                var discoveredPorts = defaultPorts
                discoveredPorts.probe = endpoint.port
                log("EasyConn mDNS 找到 \(endpoint.address):\(endpoint.port)")
                do {
                    try connectAndStream(local: local, target: endpoint.address, ports: discoveredPorts,
                                         identity: identity, onFirstFrame: onFirstFrame)
                    return
                } catch let error as TianyingTS150CConnection.ProbeFailure {
                    guard active else { return }
                    guard endpoint.address != target || endpoint.port != defaultPorts.probe else { throw error }
                    log("mDNS 地址探测失败，改用 \(target):\(defaultPorts.probe) · \(error.localizedDescription)")
                }
            }
            guard !target.isEmpty, target != local else { throw TailingError.protocolFailure("请填写天鹰仪表实际 IP") }
            try connectAndStream(local: local, target: target, ports: defaultPorts, identity: identity,
                                 onFirstFrame: onFirstFrame)
        }

        private func connectAndStream(local: String, target: String, ports: TianyingTS150CConnection.Ports,
                                      identity: TailingIdentity, onFirstFrame: () -> Void) throws {
            let attempt = lock.withLock { () -> TianyingTS150CConnection? in
                guard !stopped else { return nil }
                let next = TianyingTS150CConnection(localIP: local, targetIP: target, phone: phone,
                    appDisplay: appDisplay, ports: ports, identity: identity, prepareVideo: { [weak self] media in
                        guard let self else { throw TailingError.closed }
                        try self.queue.sync { try self.prepareEncoder(media: media) }
                    }, log: { [weak self] in self?.log($0) })
                connection = next
                return next
            }
            guard let attempt else { return }
            defer {
                attempt.close()
                lock.withLock { if connection === attempt { connection = nil } }
                queue.sync { encoder?.invalidate(); encoder = nil }
            }
            let media = try attempt.start()
            report("天鹰媒体通道已就绪，等待 CarPlay 画面…")
            requestKeyframe()
            try stream(attempt, media: media, onFirstFrame: onFirstFrame)
        }

        private func stream(_ attempt: TianyingTS150CConnection, media: Wire.Media, onFirstFrame: () -> Void) throws {
            let interval = 1.0 / Double(media.encodingFPS)
            var nextFrame = ProcessInfo.processInfo.systemUptime
            let firstFrameDeadline = nextFrame + Wire.receiveTimeout
            var first = true
            while active {
                try attempt.checkHealth()
                if media.pullsFrames { try attempt.waitForPull(timeout: first ? Wire.receiveTimeout : nil) }
                while active && ProcessInfo.processInfo.systemUptime < nextFrame {
                    Thread.sleep(forTimeInterval: min(interval, 0.02))
                }
                guard active else { return }
                let frame: H264EncodedFrame?
                do { frame = try queue.sync { try encode(media: media, first: first) } }
                catch H264EncoderError.frameDropped { frame = nil }
                nextFrame = ProcessInfo.processInfo.systemUptime + interval
                if let frame {
                    try attempt.sendVideo(frame.data)
                    if first {
                        first = false
                        onFirstFrame()
                        log("已发送首个 H.264 关键帧，\(frame.data.count) 字节")
                        report("正在发送到天鹰仪表 · \(media.width)×\(media.height) · H.264")
                    }
                } else {
                    if first, ProcessInfo.processInfo.systemUptime >= firstFrameDeadline {
                        throw TailingError.timeout("等待 CarPlay H.264 关键帧")
                    }
                    if media.pullsFrames { try attempt.sendVideo(nil) }
                }
            }
        }

        func append(_ data: Data, keyframe: Bool) {
            let accepted = lock.withLock {
                guard !stopped, acceptingFrames else { return false }
                guard queued < 6 else { droppedPictures = true; return false }
                queued += 1
                return true
            }
            guard accepted else { return }
            queue.async { [self] in
                defer { lock.withLock { queued -= 1 } }
                guard active else { return }
                autoreleasepool { decode(data, keyframe: keyframe) }
            }
        }

        private func decode(_ data: Data, keyframe: Bool) {
            do {
                let dropped = lock.withLock {
                    defer { droppedPictures = false }
                    return droppedPictures
                }
                var reset = dropped
                var picture: [Data] = []
                for unit in try AnnexB.units(in: data) {
                    if VideoCodec.h264.parameterSet(unit) != nil {
                        if parameters.absorb(unit) { reset = true }
                    } else { picture.append(unit) }
                }
                if reset { decoder?.invalidate(); decoder = nil }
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
                if let image = try result?.get() { latest = image }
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

        private func prepareEncoder(media: Wire.Media) throws {
            guard active else { throw TailingError.closed }
            encoder?.invalidate()
            encoder = nil
            lock.withLock { encodeResult = nil }
            encoder = try H264Encoder(width: media.width, height: media.height, fps: media.encodingFPS,
                bitrate: media.bitrate, profileLevel: kVTProfileLevel_H264_Baseline_AutoLevel) { [weak self] result in
                guard let self else { return }
                self.lock.withLock { self.encodeResult = result }
            }
        }

        private func encode(media: Wire.Media, first: Bool) throws -> H264EncodedFrame? {
            guard active, let latest, let encoder else { return nil }
            return try autoreleasepool {
                let image = try canvas.fittedImage(latest, width: media.width, height: media.height)
                try encoder.encode(image, presentationTime: CMTime(seconds: ProcessInfo.processInfo.systemUptime,
                    preferredTimescale: 1_000_000), forceKeyframe: first)
                encoder.complete()
                let result = lock.withLock { defer { encodeResult = nil }; return encodeResult }
                guard let frame = try result?.get(), !first || frame.isKeyframe else { return nil }
                return frame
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
