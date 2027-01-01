import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
import ImageIO

@main
enum TianyingTS150CInstrumentSmoke {
    private static let loopback = "127.0.0.1"
    private static let fakeHUID = "fixture-instrument"

    static func main() throws {
        try verifyConnectionOrder()
        let probe = try TailingSocket.listening(localIP: loopback, port: 0)
        defer { probe.close() }
        let reserved = try (0..<3).map { _ in try TailingSocket.listening(localIP: loopback, port: 0) }
        let ports = try TianyingTS150CConnection.Ports(control: reserved[0].localPort,
            media: reserved[1].localPort, video: reserved[2].localPort, probe: probe.localPort)
        reserved.forEach { $0.close() }
        let identity = try TailingIdentity(key: TianyingTS150CIdentity.generateKey(), phoneID: UUID().uuidString)
        for scenario in [Scenario.probeRejected, .silentProbe, .timeout, .badStatusReply, .statusTimeout, .peerTimeout, .badSignature, .encoderFailure, .pull, .push] {
            FileHandle.standardError.write(Data("Tianying TS150C TCP scenario: \(scenario)\n".utf8))
            try simulate(scenario, probe: probe, ports: ports, identity: identity)
        }
        print("Tianying TS150C: probe refusal, P2C status and conditional mirror entry, idle channels, clock, authentication, AVC push/pull and reconnect passed")
        try verifyOutputPipeline(probe: probe, ports: ports, identity: identity, requestedFPS: 0)
        print("Tianying TS150C: CarPlay AVC decode, resizing, TCP video, first-frame timings, stall recovery and fresh video after reconnect passed")
        try verifyOutputPipeline(probe: probe, ports: ports, identity: identity, requestedFPS: 24)
        print("Tianying TS150C: CarPlay source delayed past 9 seconds, empty push frames and first decodable TCP keyframe passed")
        for fps: UInt32 in [0, 20] {
            try verifyOutputPipeline(probe: probe, ports: ports, identity: identity, requestedFPS: fps, jpeg: true)
        }
        print("Tianying TS150C: codec 1, JPEG byte target, delayed source, TCP pull and push, decoded 640x480 JPEG and full-frame edges passed")
        try verifyOutputPipeline(probe: probe, ports: ports, identity: identity, requestedFPS: 0, jpeg: true, preload: true)
        print("Tianying TS150C: 1280x960 to 640x480, thin lines, second JPEG pull and fresh JPEG after reconnect passed")
    }

    private static func verifyConnectionOrder() throws {
        typealias Network = TianyingTS150COutput.Network
        let gateway = "192.168.4.1"
        let rejected = TianyingTS150CConnection.ProbeFailure(cause: TailingError.timeout("fixture"))
        var events = [String]()
        var service = ("192.168.4.8", UInt16(10931))
        let network = Network(local: "192.168.4.2", gateway: gateway) {
            events.append("discovery")
            return service
        }
        try network.connect(target: "", active: { true }, log: { _ in }) { host, ports, preferred in
            precondition(preferred && ports.probe == 10930)
            events.append(host)
        }
        precondition(events == [gateway], "discovery must not run when direct succeeds")
        for target in ["", gateway] {
            events.removeAll()
            try network.connect(target: target, active: { true }, log: { _ in }) { host, ports, preferred in
                events.append("\(host):\(ports.probe)")
                if preferred { throw rejected }
            }
            precondition(events == ["192.168.4.1:10930", "discovery", "192.168.4.8:10931"])
        }
        events.removeAll()
        service = (gateway, 10931)
        try network.connect(target: "", active: { true }, log: { _ in }) { host, ports, preferred in
            events.append("\(host):\(ports.probe)")
            if preferred { throw rejected }
        }
        precondition(events == ["192.168.4.1:10930", "discovery", "192.168.4.1:10931"])
        events.removeAll()
        service = (gateway, 10930)
        do {
            try network.connect(target: "", active: { true }, log: { _ in }) { host, _, _ in
                events.append(host)
                throw rejected
            }
            preconditionFailure("duplicate mDNS result must preserve the original failure")
        } catch is TianyingTS150CConnection.ProbeFailure {}
        precondition(events == [gateway, "discovery"])
        events.removeAll()
        var running = true
        try network.connect(target: "", active: { running }, log: { _ in }) { _, _, _ in
            running = false
            throw rejected
        }
        precondition(events.isEmpty)
        try network.connect(target: "192.168.4.5", active: { true }, log: { _ in }) { host, _, preferred in
            precondition(!preferred)
            events.append(host)
        }
        precondition(events == ["192.168.4.5"])
        events.removeAll()
        let other = Network(local: "192.168.7.2", gateway: "192.168.7.1") {
            events.append("discovery")
            return ("192.168.7.3", 10930)
        }
        try other.connect(target: "", active: { true }, log: { _ in }) { host, _, preferred in
            precondition(!preferred)
            events.append(host)
            if host == "192.168.7.3" { throw rejected }
        }
        precondition(events == ["discovery", "192.168.7.3", "192.168.7.1"])
        print("Tianying TS150C: direct first, lazy discovery, deduplication, cancellation and manual IP passed")
    }

    private enum Scenario { case probeRejected, silentProbe, timeout, badStatusReply, statusTimeout, peerTimeout, badSignature, encoderFailure, pull, push }

    private final class VideoFixture: @unchecked Sendable {
        private let lock = NSLock()
        private var encoder: H264Encoder?
        private var result: Result<H264EncodedFrame, Error>?

        func prepare(_ media: TianyingTS150CProtocol.Media) throws {
            try prepare(width: media.width, height: media.height, fps: media.encodingFPS, bitrate: media.bitrate)
        }

        func prepare(width: Int, height: Int, fps: Int = 25, bitrate: Int = 3_000_000) throws {
            let next = try H264Encoder(width: width, height: height, fps: fps, bitrate: bitrate) { [weak self] result in
                guard let self else { return }
                self.lock.withLock { self.result = result }
            }
            lock.withLock { encoder = next }
        }

        func firstFrame(_ media: TianyingTS150CProtocol.Media) throws -> Data {
            try keyframe(width: media.width, height: media.height)
        }

        func keyframe(width: Int, height: Int, seconds: Int64 = 0, shade: UInt8 = 0, lines: Bool = false) throws -> Data {
            let current = lock.withLock {
                result = nil
                return encoder
            }
            guard let current else { throw TailingError.closed }
            var image: CVPixelBuffer?
            let status = CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA,
                [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &image)
            guard status == kCVReturnSuccess, let image else {
                throw TailingError.protocolFailure("fixture pixel buffer creation failed")
            }
            CVPixelBufferLockBaseAddress(image, [])
            CVPixelBufferGetBaseAddress(image)?.initializeMemory(as: UInt8.self, repeating: shade,
                count: CVPixelBufferGetDataSize(image))
            if lines, let base = CVPixelBufferGetBaseAddress(image) {
                // Two-pixel strokes at native resolution, like small labels on a map.
                let scale = width / 640
                precondition(scale == 1 || scale == 2)
                for y in (80 * scale)..<(400 * scale) {
                    let row = base.advanced(by: y * CVPixelBufferGetBytesPerRow(image)).assumingMemoryBound(to: UInt32.self)
                    for x in stride(from: 80, to: 280, by: 8) {
                        for dx in 0..<(2 * scale) { row[x * scale + dx] = 0xff101010 }
                    }
                }
            }
            CVPixelBufferUnlockBaseAddress(image, [])
            try current.encode(image, presentationTime: CMTime(value: seconds, timescale: 1), forceKeyframe: true)
            current.complete()
            guard let encoded = try lock.withLock({ try result?.get() }), encoded.isKeyframe else {
                throw TailingError.protocolFailure("fixture did not produce an AVC keyframe")
            }
            return encoded.data
        }
    }

    private final class Completion: @unchecked Sendable {
        private let signal = DispatchSemaphore(value: 0)
        private let lock = NSLock()
        private var result: Result<TianyingTS150CProtocol.Media, Error>?

        func finish(_ result: Result<TianyingTS150CProtocol.Media, Error>) {
            lock.withLock { self.result = result }
            signal.signal()
        }

        func wait(timeout: TimeInterval = 6) throws -> TianyingTS150CProtocol.Media {
            guard signal.wait(timeout: .now() + timeout) == .success else { throw TailingError.timeout("fixture did not finish") }
            return try lock.withLock { try result!.get() }
        }
    }

    private final class LogFixture: @unchecked Sendable {
        private let lock = NSLock()
        private var lines: [String] = []

        func append(_ line: String) { lock.withLock { lines.append(line) } }

        var messages: [String] { lock.withLock { lines } }

        func waitFor(_ fragment: String) throws -> String {
            let deadline = ProcessInfo.processInfo.systemUptime + 4
            repeat {
                if let line = messages.first(where: { $0.contains(fragment) }) { return line }
                Thread.sleep(forTimeInterval: 0.01)
            } while ProcessInfo.processInfo.systemUptime < deadline
            throw TailingError.timeout("fixture waiting for \(fragment) · \(messages.joined(separator: " | "))")
        }
    }

    private static func simulate(_ scenario: Scenario, probe: TailingSocket, ports: TianyingTS150CConnection.Ports,
                                 identity: TailingIdentity) throws {
        let phone = TianyingTS150CProtocol.Phone(package: "CarWithin.fixture", versionCode: 1, model: "Fixture", systemVersion: "0")
        let foreground = TianyingTS150CProtocol.AppDisplay(width: 1179, height: 2556, isForeground: true)
        let background = TianyingTS150CProtocol.AppDisplay(width: 1179, height: 2556, isForeground: false)
        let avc = VideoFixture()
        let logs = LogFixture()
        let phoneSession = TianyingTS150CConnection(localIP: loopback, targetIP: loopback, phone: phone,
            appDisplay: scenario == .push ? background : foreground,
            ports: ports, identity: identity, prepareVideo: { configuration in
                if scenario == .encoderFailure { throw TailingError.protocolFailure("fixture could not open encoder") }
                try avc.prepare(configuration)
            }, log: { logs.append($0) })
        defer { phoneSession.close() }
        let completion = Completion()
        let handshakeTimeout: TimeInterval = scenario == .timeout ? 0.15 : (scenario == .statusTimeout ? 15 : 6)
        DispatchQueue.global().async {
            completion.finish(Result { try phoneSession.start(timeout: handshakeTimeout, probeBudget: scenario == .silentProbe ? 0.5 : nil) })
        }

        let cancelAccept = DispatchWorkItem { probe.close() }
        DispatchQueue.global().asyncAfter(deadline: .now() + 4, execute: cancelAccept)
        let announcement: TailingSocket
        do {
            announcement = try probe.accept(remoteIP: loopback)
            cancelAccept.cancel()
        } catch {
            cancelAccept.cancel()
            _ = try completion.wait()
            throw error
        }
        defer { announcement.close() }
        let query = try readControl(announcement)
        precondition(query.command == 0x70000010)
        let discovery = try TailingProtocol.object(query.payload)
        precondition(discovery["packageName"] as? String == phone.package)
        if scenario == .silentProbe {
            do { _ = try completion.wait(timeout: 2); preconditionFailure("expected fast probe timeout") }
            catch let error as TianyingTS150CConnection.ProbeFailure {
                guard let cause = error.cause as? TailingError, case .timeout = cause else { throw error }
            }
            return
        }
        let probeReply = try TailingProtocol.json(["status": scenario != .probeRejected])
        try announcement.write(TailingProtocol.control(0x70000011, payload: probeReply))
        announcement.close()
        if scenario == .probeRejected {
            do { _ = try completion.wait(); preconditionFailure("expected probe refusal") }
            catch let error as TianyingTS150CConnection.ProbeFailure {
                guard let cause = error.cause as? TailingError, case .protocolFailure = cause else { throw error }
            }
            return
        }
        if scenario == .timeout {
            do { _ = try completion.wait(); preconditionFailure("expected negotiation timeout") }
            catch TailingError.timeout(let detail) { precondition(detail.contains("媒体配置=false")) }
            return
        }

        let control = try peer(port: ports.control)
        let reverse = try peer(port: ports.control)
        let timeChannel = try peer(port: ports.control)
        defer { control.close(); reverse.close(); timeChannel.close() }
        try selectChannel(control, command: 0x00010000)
        if scenario == .peerTimeout {
            _ = try exchangeIdentity(control, identity: identity, wifiTimeout: 1)
        }
        try selectChannel(reverse, command: 0x00020000)
        try selectChannel(timeChannel, command: 0x00010000)

        // This instrument waits for a phone status before opening any media socket.
        let status = try readControl(reverse)
        precondition(status.command == (scenario == .push ? 0x20030 : 0x20020) && status.identifier == 0)
        let display = try TailingProtocol.object(status.payload)
        precondition(display["mode"] as? Int == 2 && display["displayRotation"] as? Int == 0)
        precondition(display["width"] as? Int == 1179 && display["height"] as? Int == 2556)
        if scenario == .badStatusReply {
            try reverse.write(TailingProtocol.control(0x20031))
            do { _ = try completion.wait(); preconditionFailure("expected invalid P2C status reply to close the attempt") }
            catch TailingError.channel(let name, let cause) {
                precondition(name.contains("TCP\(ports.control)") && cause.localizedDescription.contains("0x20031"))
            }
            return
        }
        if scenario == .statusTimeout || scenario == .peerTimeout {
            let timeoutLog = try logs.waitFor("P2C 通道已应答")
            precondition(timeoutLog.contains(scenario == .peerTimeout ? "读超时 1 秒（仪表指定）" : "读超时 9 秒（默认）"))
            do { _ = try completion.wait(timeout: scenario == .peerTimeout ? 4 : 12); preconditionFailure("expected P2C status reply timeout") }
            catch TailingError.channel(let name, let cause) {
                guard let error = cause as? TailingError, case .timeout(let detail) = error else { throw cause }
                precondition(name.contains("TCP\(ports.control)") && detail.contains("0x20020"))
            }
            return
        }
        if scenario == .pull {
            phoneSession.updateAppDisplay(background)
            do { _ = try reverse.readExactly(1, timeout: 0.05); preconditionFailure("overlapping P2C requests") }
            catch TailingError.timeout { }
        }
        try reverse.write(TailingProtocol.control(status.command + 1))
        if scenario == .pull {
            let backgroundStatus = try readControl(reverse)
            precondition(backgroundStatus.command == 0x20030 && backgroundStatus.payload == status.payload)
            try reverse.write(TailingProtocol.control(0x20031))
            phoneSession.updateAppDisplay(foreground)
            let foregroundStatus = try readControl(reverse)
            precondition(foregroundStatus.command == 0x20020)
            try reverse.write(TailingProtocol.control(0x80000010))
        } else if scenario == .push {
            phoneSession.updateAppDisplay(foreground)
            let foregroundStatus = try readControl(reverse)
            precondition(foregroundStatus.command == 0x20020)
            try reverse.write(TailingProtocol.control(0x80000020))
        }

        let channel: String
        switch scenario {
        case .push: channel = "5414"
        case .encoderFailure: channel = "5417"
        case .badSignature: channel = "5418"
        default: channel = "21343"
        }
        let signature: Data
        if scenario == .pull {
            // This simulated instrument waits for mirror entry before sending its C2P identity.
            phoneSession.requestMirrorProjection()
            try acknowledgeMirrorPage(reverse)
            try acknowledgeSwitchFront(reverse)
            signature = try exchangeIdentity(control, identity: identity, channel: channel)
        } else {
            // When the identity is already known, the original SDK skips the switch on these channels.
            signature = try exchangeIdentity(control, identity: identity, channel: channel)
            phoneSession.requestMirrorProjection()
            try acknowledgeMirrorPage(reverse, reply: scenario == .push ? 0x80000010 : 0x20401)
        }
        // A repeated readiness event must not enqueue either mirror command again.
        phoneSession.requestMirrorProjection()
        let nextIdle = try readControl(reverse)
        precondition(nextIdle.command == 0, "unexpected P2C command after mirror entry on channel \(channel)")
        let idleReply = try TailingProtocol.control(0x80000010)
        try reverse.write(idleReply.prefix(1))
        try reverse.write(Data(idleReply.dropFirst()))

        try timeChannel.write(TailingProtocol.control(0x00010450))
        let clock = try readControl(timeChannel)
        precondition(clock.command == 0x00010451)
        let clockFields = try TailingProtocol.object(clock.payload)
        precondition(clockFields["dateTime"] is String && clockFields["currentTimeZone"] is String)
        timeChannel.close()
        try control.write(TailingProtocol.control(0x00010470, identifier: 5, payload: Data("{}".utf8)))
        let commandsReply = try readControl(control)
        precondition(commandsReply.command == 0x00010471 && commandsReply.identifier == 0 && commandsReply.payload.isEmpty)
        try control.write(TailingProtocol.control(0x0001ff00))
        let unsupported = try readControl(control)
        precondition(unsupported.command == 0x80000010 && unsupported.payload.isEmpty)

        let versionProbe = try peer(port: ports.media)
        defer { versionProbe.close() }
        try versionProbe.write(TailingProtocol.auxiliary(48, token: 2015))
        let version = try readAuxiliary(versionProbe)
        precondition(version.command == 49 && version.token == 0 && version.payload.count == 8)
        precondition(version.payload.uint32LE(0) == 5002 && version.payload.uint32LE(4) == 1)
        // A second request on the same socket waits for the version reply log to be emitted.
        try versionProbe.write(TailingProtocol.auxiliary(64))
        let versionSocketHeartbeat = try readAuxiliary(versionProbe)
        precondition(versionSocketHeartbeat.command == 65)
        let medium = try peer(port: ports.media)
        defer { medium.close() }

        let requestedWidth: UInt16 = scenario == .pull ? 810 : 800
        let requestedHeight: UInt16 = scenario == .pull ? 490 : 480
        let alignedWidth: UInt16 = scenario == .pull ? 816 : 800
        let alignedHeight: UInt16 = scenario == .pull ? 496 : 480
        var config = Data()
        config.appendLE(requestedWidth)
        config.appendLE(requestedHeight)
        config.appendLE(UInt32(scenario == .push ? 24 : 0))
        config.appendLE(UInt32(2))
        config.append(Data(repeating: 0, count: 20))
        let echo = scenario == .badSignature ? Data(repeating: 1, count: signature.count) : signature
        config.append(echo.base64EncodedData())
        try medium.write(TailingProtocol.auxiliary(16, token: 2015, payload: config))
        if scenario == .badSignature {
            let rejection = try readAuxiliary(medium)
            precondition(rejection.command == 0x7f03 && rejection.payload == Data("VerifyFail".utf8))
            do { _ = try completion.wait(); preconditionFailure("expected identity verification failure") }
            catch TailingError.channel(let name, _) { precondition(name.contains("TCP\(ports.media)")) }
            return
        }
        let configuration = try readAuxiliary(medium)
        precondition(configuration.command == 17 && configuration.token == 0 && configuration.payload.count == 8)
        precondition(configuration.payload.uint16LE(4) == alignedWidth && configuration.payload.uint16LE(6) == alignedHeight)
        versionProbe.close()
        try medium.write(TailingProtocol.auxiliary(64, token: 2015))
        let mediaHeartbeat = try readAuxiliary(medium)
        precondition(mediaHeartbeat.command == 65 && mediaHeartbeat.token == 0 && mediaHeartbeat.payload.isEmpty)
        try medium.write(TailingProtocol.auxiliary(96, payload: Data(#"{"viewAreaConfig":{},"supportFunction":2}"#.utf8)))
        let extended = try readAuxiliary(medium)
        precondition(extended.command == 97 && extended.payload == Data(#"{"supportFunction":2,"viewAreaConfig":{"state":0}}"#.utf8))
        try medium.write(TailingProtocol.auxiliary(112, token: 2015))
        let started = try readAuxiliary(medium)
        if scenario == .encoderFailure {
            precondition(started.command == 0x7f01 && started.payload.isEmpty)
            do { _ = try completion.wait(); preconditionFailure("expected encoder preparation failure") }
            catch TailingError.channel(let name, _) { precondition(name.contains("TCP\(ports.media)")) }
            return
        }
        precondition(started.command == 113)
        let video = try peer(port: ports.video)
        defer { video.close() }
        let negotiated = try completion.wait()
        precondition(negotiated.width == Int(alignedWidth) && negotiated.height == Int(alignedHeight))
        precondition(negotiated.pullsFrames == (scenario == .pull))
        let mediaLogs = logs.messages
        let expectedLogs = [
            "收到媒体版本查询 48", "已回应媒体版本 49，5002/1",
            "收到媒体配置 16，仪表请求尺寸 \(requestedWidth)×\(requestedHeight)",
            "已回应媒体配置 17，\(alignedWidth)×\(alignedHeight)",
            "收到媒体扩展协商 96", #"已回应媒体扩展协商 97，{"supportFunction":2,"viewAreaConfig":{"state":0}}"#,
        ]
        for message in expectedLogs {
            precondition(mediaLogs.contains { $0.hasPrefix("TCP\(ports.media) \(message)") }, "missing media log: \(message)")
        }

        if scenario == .pull {
            do { try phoneSession.waitForPull(timeout: 0.05); preconditionFailure("expected video request timeout") }
            catch TailingError.timeout { }
            try video.write(TailingProtocol.auxiliary(114, token: 2015, payload: Data([0, 3])))
            try phoneSession.waitForPull(timeout: 1)
        }
        let frame = try avc.firstFrame(negotiated)
        try phoneSession.sendVideo(frame)
        let length = try video.readExactly(4, timeout: 1)
        let payload = try video.readExactly(Int(length.uint32LE(0)), timeout: 1)
        precondition(payload == frame)
        let requiredNALTypes: [UInt8] = [5, 7, 8]
        precondition(requiredNALTypes.allSatisfy { H264AnnexB.containsNAL(type: $0, in: payload) })

        let extraControl = try peer(port: ports.control)
        defer { extraControl.close() }
        try extraControl.write(TailingProtocol.control(0x0001ff00))
        do { _ = try extraControl.readExactly(1, timeout: 1); preconditionFailure("invalid new channel was not closed") }
        catch TailingError.closed { }
        try phoneSession.checkHealth()

        try control.write(TailingProtocol.control(0x70000000))
        let c2pHeartbeat = try readControl(control)
        precondition(c2pHeartbeat.command == 0x70000001)
        let p2cHeartbeat = try readControl(reverse)
        precondition(p2cHeartbeat.command == 0x70000000)
        try reverse.write(TailingProtocol.control(0x70000001))

        if scenario == .pull {
            // A queued foreground/background change starts a new seven-tick idle cycle.
            phoneSession.updateAppDisplay(background)
            let changed = try readControl(reverse)
            precondition(changed.command == 0x20030)
            try reverse.write(TailingProtocol.control(0x20031))
            let reset = try readControl(reverse)
            precondition(reset.command == 0, "expected probe after background notification")
            try reverse.write(TailingProtocol.control(0x80000010))
            // Keep P2C healthy while C2P, media control and video remain silent past 9 seconds.
            let deadline = ProcessInfo.processInfo.systemUptime + TianyingTS150CProtocol.receiveTimeout + 0.5
            while ProcessInfo.processInfo.systemUptime < deadline {
                let request = try readControl(reverse)
                precondition(request.command == 0 || request.command == 0x70000000)
                let reply: UInt32 = request.command == 0 ? 0x80000010 : 0x70000001
                try reverse.write(TailingProtocol.control(reply))
            }
            try control.write(TailingProtocol.control(0x00010450))
            let resumedClock = try readControl(control)
            precondition(resumedClock.command == 0x00010451)
            try medium.write(TailingProtocol.auxiliary(64))
            let resumedMedia = try readAuxiliary(medium)
            precondition(resumedMedia.command == 65)
            try video.write(TailingProtocol.auxiliary(114))
            try phoneSession.waitForPull(timeout: 1)
            try phoneSession.sendVideo(frame)
            let resumedLength = try video.readExactly(4, timeout: 1)
            let resumedPayload = try video.readExactly(Int(resumedLength.uint32LE(0)), timeout: 1)
            precondition(resumedPayload == frame)
        }
        video.close()
        do {
            let until = ProcessInfo.processInfo.systemUptime + 1
            while ProcessInfo.processInfo.systemUptime < until {
                try phoneSession.checkHealth()
                Thread.sleep(forTimeInterval: 0.01)
            }
            preconditionFailure("expected video disconnect")
        } catch TailingError.channel { }
    }

    private static func verifyOutputPipeline(probe: TailingSocket, ports: TianyingTS150CConnection.Ports,
                                             identity: TailingIdentity, requestedFPS: UInt32, jpeg: Bool = false,
                                             preload: Bool = false) throws {
        let source = VideoFixture()
        let nativeJPEG = jpeg && requestedFPS == 0
        let width = preload ? 1280 : (nativeJPEG ? 640 : 320)
        let height = preload ? 960 : (nativeJPEG ? 480 : 240)
        try source.prepare(width: width, height: height)
        let input = try source.keyframe(width: width, height: height, shade: jpeg ? 160 : 64, lines: nativeJPEG)
        let logs = LogFixture()
        let requestMarker = "fixture requested a source keyframe"
        var missingAddressSamples = preload ? 2 : 0
        let output = TianyingTS150COutput(locateInstrument: { _, _ in
            if missingAddressSamples > 0 {
                missingAddressSamples -= 1
                return nil
            }
            return .init(local: loopback, gateway: loopback, ports: ports) { preconditionFailure("unexpected mDNS lookup") }
        }, loadIdentity: { identity })
        output.start(localAddress: loopback, targetAddress: loopback,
            phone: .init(package: "CarWithin.fixture", versionCode: 1, model: "Fixture", systemVersion: "0"),
            appDisplay: .init(width: 1179, height: 2556, isForeground: true), sharpenJPEG: jpeg && requestedFPS > 0,
            onState: { _ in },
            onLog: { logs.append($0) }, requestKeyframe: { logs.append(requestMarker) })
        defer { output.stop() }
        // The iPhone can finish SETUP, or finish both SETUP and TEARDOWN, before P2C connects.
        output.requestMirrorProjection()
        if requestedFPS > 0 { output.endMirrorProjection() }
        if preload { output.append(input, codec: .h264, keyframe: true) }
        let (control, reverse, medium, video) = try openPipeline(probe: probe, ports: ports,
                                                                  identity: identity, requestedFPS: requestedFPS, jpeg: jpeg)
        defer { control.close(); reverse.close(); medium.close() }
        defer { video.close() }
        _ = try logs.waitFor(requestMarker)
        if preload {
            precondition(logs.messages.contains { $0.contains("已有画面") })
            precondition(logs.messages.filter { $0.contains("暂停探测") }.count == 1)
            precondition(logs.messages.contains { $0.contains("仪表 Wi-Fi 已恢复") })
            precondition(!logs.messages.contains { $0.contains("重连前等待") })
            print("Tianying TS150C: IPv4 recovery without consuming probe retries passed")
        }
        if requestedFPS > 0 && !jpeg {
            // Keep the original connections alive beyond the old nine-second first-frame timeout.
            // The peer never sends 114 on the push socket.
            let deadline = ProcessInfo.processInfo.systemUptime + TianyingTS150CProtocol.receiveTimeout + 0.5
            repeat {
                let empty = try video.readExactly(4, timeout: 2)
                precondition(empty == Data([0, 0, 0, 0]), "expected an LE32 empty record before the source was ready")
                try answerIdleOrHeartbeat(reverse)
            } while ProcessInfo.processInfo.systemUptime < deadline
            precondition(!logs.messages.contains { $0.contains("已发送首个 H.264 关键帧") })
            // Receiving even an empty video record puts the instrument in projection mode.
            output.requestMirrorProjection()
            try acknowledgeMirrorPage(reverse)
        }
        if jpeg {
            if requestedFPS == 0 {
                try video.write(TailingProtocol.auxiliary(114, payload: Data([0, 1])))
            }
            if !preload {
                _ = try logs.waitFor("等待 JPEG 源画面")
                Thread.sleep(forTimeInterval: 0.25)
            }
        }
        if !preload { output.append(input, codec: .h264, keyframe: true) }
        let sourceLog = try logs.waitFor("CarPlay 首帧解码完成")
        precondition(sourceLog.contains("\(width)×\(height)") && sourceLog.contains("解码耗时") && sourceLog.contains(" ms"))
        if jpeg {
            // The first 114 must get the late JPEG itself, not a zero followed by a second pull.
            let first = try readNonemptyFrame(video)
            let target = nativeJPEG ? 25_600 : 20_000
            _ = try logs.waitFor("JPEG 目标 \(target) 字节")
            _ = try logs.waitFor("已发送首个 JPEG 帧")
            _ = try logs.waitFor("基线 JPEG")
            precondition(first.count <= target)
            precondition(first == TianyingTS150CProtocol.Media.compactSRGBJPEG(first))
            precondition(first.starts(with: [0xff, 0xd8]) && first.suffix(2) == Data([0xff, 0xd9]))
            guard let jpegSource = CGImageSourceCreateWithData(first as CFData, nil),
                  let image = CGImageSourceCreateImageAtIndex(jpegSource, 0, nil) else {
                preconditionFailure("invalid JPEG")
            }
            precondition(image.width == 640 && image.height == 480)
            // A correctly sized JPEG can still contain a letterboxed 640×360 picture.
            guard let gray = CGContext(data: nil, width: 640, height: 480, bitsPerComponent: 8,
                                       bytesPerRow: 640, space: CGColorSpaceCreateDeviceGray(),
                                       bitmapInfo: CGImageAlphaInfo.none.rawValue),
                  let pixels = gray.data?.assumingMemoryBound(to: UInt8.self) else {
                preconditionFailure("grayscale fixture allocation failed")
            }
            gray.draw(image, in: CGRect(x: 0, y: 0, width: 640, height: 480))
            withExtendedLifetime(gray) {
                if nativeJPEG {
                    let row = 240 * gray.bytesPerRow
                    precondition(Int(pixels[row + 164]) - Int(pixels[row + 160]) > 60, "lost two-pixel stroke")
                }
                for y in [4, 240, 475] {
                    for x in [4, 320, 635] {
                        precondition(pixels[y * gray.bytesPerRow + x] > 32, "unexpected black border at \(x),\(y)")
                    }
                }
            }
            let repeated = requestedFPS == 0 ? try pullFrame(video) : try readNonemptyFrame(video)
            precondition(repeated == first)
            if nativeJPEG { _ = try logs.waitFor("已响应后续拉帧 114") }
            if preload {
                precondition(!logs.messages.contains { $0.contains("等待 JPEG 源画面") })
                video.close()
                _ = try logs.waitFor("投屏后传输中断")
                let (c2p, p2c, media, resumed) = try openPipeline(probe: probe, ports: ports, identity: identity,
                                                                   requestedFPS: 0, jpeg: true)
                defer { c2p.close(); p2c.close(); media.close(); resumed.close() }
                _ = try logs.waitFor("重连媒体通道已就绪")
                try resumed.write(TailingProtocol.auxiliary(114, payload: Data([0, 1])))
                _ = try logs.waitFor("等待 JPEG 源画面")
                let fresh = try source.keyframe(width: width, height: height, seconds: 1, shade: 80)
                output.append(fresh, codec: .h264, keyframe: true)
                _ = try logs.waitFor("重连后首帧解码完成")
                let recovered = try readNonemptyFrame(resumed)
                precondition(recovered != first && recovered.count <= target)
                let next = try pullFrame(resumed)
                precondition(next == recovered)
            }
            return
        }
        let first = requestedFPS == 0 ? try pullFrame(video) : try readFirstPushedFrame(video)
        let sendLog = try logs.waitFor("已发送首个 H.264 关键帧")
        precondition(sendLog.contains("媒体就绪后") && sendLog.contains("TCP 写入") && sendLog.contains(" ms"))
        try verifyFrame(first, width: 816, height: 496)
        if requestedFPS > 0 {
            try answerIdleOrHeartbeat(reverse) // An already-projecting instrument gets no switch-front command.
            precondition(!logs.messages.contains { $0.contains("收到仪表首次拉帧") })
            precondition(logs.messages.filter { $0.contains("已发送首个零长度帧") }.count == 1)
            return
        }

        let pullLog = try logs.waitFor("收到仪表首次拉帧 114")
        precondition(pullLog.contains("视频通道就绪后") && pullLog.contains(" ms"))
        Thread.sleep(forTimeInterval: TianyingTS150CProtocol.sourceStallInterval + 0.1)
        let idle = try readControl(reverse)
        precondition(idle.command == 0)
        try reverse.write(TailingProtocol.control(0x80000010))
        _ = try pullFrame(video)
        let stallLog = try logs.waitFor("CarPlay 源画面停更")
        precondition(stallLog.contains(" ms，请求新关键帧"))
        _ = try pullFrame(video)
        precondition(logs.messages.filter { $0.contains("CarPlay 源画面停更") }.count == 1)
        precondition(logs.messages.filter { $0 == requestMarker }.count == 2)
        let recovery = try source.keyframe(width: 320, height: 240, seconds: 1, shade: 192)
        output.append(recovery, codec: .h264, keyframe: true)
        _ = try logs.waitFor("CarPlay 源画面已恢复")
        _ = try pullFrame(video)
        precondition(logs.messages.filter { $0.contains("收到仪表首次拉帧") }.count == 1)
        // A new authenticated screen SETUP on the same instrument connection announces the
        // page again. With video already delivered, a second switch-front would be incorrect.
        try answerIdleOrHeartbeat(reverse)
        output.endMirrorProjection()
        output.requestMirrorProjection()
        try acknowledgeMirrorPage(reverse)
        let restartedIdle = try readControl(reverse)
        precondition(restartedIdle.command == 0, "expected a fresh idle cycle after mirror entry")
        try reverse.write(TailingProtocol.control(0x80000010))

        // Drop only the instrument side; leave the phone, decoder and source session running.
        video.close()
        _ = try logs.waitFor("投屏后传输中断")
        let (c2p, p2c, media, resumed) = try openPipeline(probe: probe, ports: ports, identity: identity, requestedFPS: 0)
        defer { c2p.close(); p2c.close(); media.close(); resumed.close() }
        _ = try logs.waitFor("重连媒体通道已就绪")
        try resumed.write(TailingProtocol.auxiliary(114, payload: Data([0, 1])))
        let empty = try resumed.readExactly(4, timeout: 2)
        precondition(empty == Data(repeating: 0, count: 4), "cached image leaked into new session")
        precondition(logs.messages.filter { $0 == requestMarker }.count == 3)
        let fresh = try source.keyframe(width: 320, height: 240, seconds: 2, shade: 96)
        output.append(fresh, codec: .h264, keyframe: true)
        let decoded = try logs.waitFor("重连后首帧解码完成")
        precondition(decoded.contains("320×240"))
        let recovered = try pullFrame(resumed)
        try verifyFrame(recovered, width: 816, height: 496)
    }

    private static func openPipeline(probe: TailingSocket, ports: TianyingTS150CConnection.Ports,
                                     identity: TailingIdentity, requestedFPS: UInt32, jpeg: Bool = false) throws
        -> (TailingSocket, TailingSocket, TailingSocket, TailingSocket) {
        let cancelAccept = DispatchWorkItem { probe.close() }
        DispatchQueue.global().asyncAfter(deadline: .now() + 4, execute: cancelAccept)
        defer { cancelAccept.cancel() }
        let announcement = try probe.accept(remoteIP: loopback)
        cancelAccept.cancel()
        defer { announcement.close() }
        let query = try readControl(announcement)
        precondition(query.command == 0x70000010)
        try announcement.write(TailingProtocol.control(0x70000011, payload: TailingProtocol.json(["status": true])))
        announcement.close()

        let control = try peer(port: ports.control)
        let reverse = try peer(port: ports.control)
        let medium = try peer(port: ports.media)
        try selectChannel(control, command: 0x10000)
        try selectChannel(reverse, command: 0x20000)
        let status = try readControl(reverse)
        precondition(status.command == 0x20020)
        try reverse.write(TailingProtocol.control(0x20021))
        if requestedFPS == 0 {
            try acknowledgeMirrorPage(reverse)
            try acknowledgeSwitchFront(reverse)
        }
        let signature = try exchangeIdentity(control, identity: identity)

        var configuration = Data()
        configuration.appendLE(UInt16(jpeg ? 640 : 810))
        configuration.appendLE(UInt16(jpeg ? 480 : 490))
        configuration.appendLE(requestedFPS)
        configuration.appendLE(UInt32(jpeg ? 1 : 2))
        configuration.append(Data(repeating: 0, count: 20))
        if jpeg {
            let target: UInt16 = requestedFPS == 0 ? 25_600 : 20_000
            configuration[18] = UInt8(truncatingIfNeeded: target)
            configuration[19] = UInt8(target >> 8)
        }
        configuration.append(signature.base64EncodedData())
        try medium.write(TailingProtocol.auxiliary(16, payload: configuration))
        let reply = try readAuxiliary(medium)
        precondition(reply.command == 17 && reply.payload.count == 8)
        precondition(reply.payload.uint32LE(0) == (jpeg ? 1 : 2))
        precondition(reply.payload.uint16LE(4) == (jpeg ? 640 : 816) && reply.payload.uint16LE(6) == (jpeg ? 480 : 496))
        try medium.write(TailingProtocol.auxiliary(112))
        let started = try readAuxiliary(medium)
        precondition(started.command == 113)

        let video = try peer(port: ports.video)
        return (control, reverse, medium, video)
    }

    private static func readFirstPushedFrame(_ video: TailingSocket) throws -> Data {
        let deadline = ProcessInfo.processInfo.systemUptime + 4
        while ProcessInfo.processInfo.systemUptime < deadline {
            let prefix = try video.readExactly(4, timeout: 2)
            let length = Int(prefix.uint32LE(0))
            if length > 0 {
                return try video.readExactly(length, timeout: 2)
            }
        }
        throw TailingError.timeout("fixture waiting for the first nonempty pushed frame")
    }

    private static func pullFrame(_ video: TailingSocket) throws -> Data {
        try video.write(TailingProtocol.auxiliary(114, payload: Data([0, 1])))
        return try readNonemptyFrame(video)
    }

    private static func readNonemptyFrame(_ video: TailingSocket) throws -> Data {
        let prefix = try video.readExactly(4, timeout: 4)
        let length = Int(prefix.uint32LE(0))
        precondition(length > 0)
        return try video.readExactly(length, timeout: 4)
    }

    private static func verifyFrame(_ frame: Data, width: Int, height: Int) throws {
        let requiredNALTypes: [UInt8] = [5, 7, 8]
        precondition(requiredNALTypes.allSatisfy { H264AnnexB.containsNAL(type: $0, in: frame) })
        let units = try AnnexB.units(in: frame)
        var parameters = VideoParameterSets(codec: .h264)
        let picture = units.filter { unit in
            guard VideoCodec.h264.parameterSet(unit) != nil else { return true }
            parameters.absorb(unit)
            return false
        }
        let lock = NSLock()
        var decoded: Result<CVPixelBuffer, Error>?
        let decoder = try TailingH264Decoder(configuration: parameters.decoderConfigurationRecord(),
            output: { image in lock.withLock { decoded = .success(image) } },
            failure: { error in lock.withLock { decoded = .failure(error) } })
        try decoder.decode(AnnexB.lengthPrefixed(picture), presentationTimeMicroseconds: 0, isKeyframe: true)
        decoder.waitForFrames()
        guard let image = try lock.withLock({ try decoded?.get() }) else {
            throw TailingError.protocolFailure("fixture did not decode the TCP frame")
        }
        precondition(CVPixelBufferGetWidth(image) == width && CVPixelBufferGetHeight(image) == height)
    }

    private static func acknowledgeMirrorPage(_ reverse: TailingSocket, reply: UInt32 = 0x20401) throws {
        let request = try readControl(reverse)
        precondition(request.command == 0x20400 && request.identifier == 0)
        let fields = try TailingProtocol.object(request.payload)
        precondition(fields.count == 3 && fields["page"] as? Int == 101
            && fields["status"] as? Int == 1 && fields["type"] as? Int == 2048)
        do { _ = try reverse.readExactly(1, timeout: 0.05); preconditionFailure("overlapping mirror P2C requests") }
        catch TailingError.timeout { }
        try reverse.write(TailingProtocol.control(reply))
    }

    private static func acknowledgeSwitchFront(_ reverse: TailingSocket) throws {
        let request = try readControl(reverse)
        precondition(request.command == 0x201d0 && request.identifier == 0 && request.payload.isEmpty)
        try reverse.write(TailingProtocol.control(0x201d1))
    }

    private static func answerIdleOrHeartbeat(_ reverse: TailingSocket) throws {
        let request = try readControl(reverse)
        precondition(request.command == 0 || request.command == 0x70000000,
            String(format: "unexpected P2C command 0x%08x", request.command))
        try reverse.write(TailingProtocol.control(request.command == 0 ? 0x80000010 : 0x70000001))
    }

    private static func exchangeIdentity(_ control: TailingSocket, identity: TailingIdentity,
                                         channel: String = "21343", wifiTimeout: Int? = nil) throws -> Data {
        var fieldsToSend: [String: Any] = ["HUID": fakeHUID, "channel": channel, "supportConnect": 768,
            "supportFunction": 128, "transportType": 2, "pxcVersion": "1.0.2", "supportSyncCorrectTime": true]
        if let wifiTimeout { fieldsToSend["socketTimeoutPeriodWifi"] = wifiTimeout }
        let hu = try TailingProtocol.json(fieldsToSend)
        try control.write(TailingProtocol.control(0x00010010, payload: hu))
        let client = try readControl(control)
        precondition(client.command == 0x00010011)
        let fields = try TailingProtocol.object(client.payload)
        precondition(fields["phoneUUID"] as? String == identity.phoneID && fields["supportFunction"] as? Int == 128)
        let signature = Data(base64Encoded: fields["encryptedHUID"] as! String)!
        precondition(signature.count == 128)
        try identity.verify(signature, huid: fakeHUID)
        return signature
    }

    private static func selectChannel(_ socket: TailingSocket, command: UInt32) throws {
        try socket.write(TailingProtocol.control(command, identifier: 7))
        let reply = try readControl(socket)
        precondition(reply.command == command + 1 && reply.identifier == 7)
    }

    private static func peer(port: UInt16) throws -> TailingSocket {
        let socket = try TailingSocket.create()
        try socket.connect(localIP: loopback, remoteIP: loopback, port: port, timeout: 1)
        return socket
    }

    private static func readControl(_ socket: TailingSocket) throws -> TailingProtocol.Control {
        try TailingProtocol.readControl { try socket.readExactly($0, timeout: 4) }
    }

    private static func readAuxiliary(_ socket: TailingSocket) throws -> TailingProtocol.Auxiliary {
        try TailingProtocol.readAuxiliary { try socket.readExactly($0, timeout: 4) }
    }
}
