import Foundation

@main
enum TianyingTS150CInstrumentSmoke {
    private static let loopback = "127.0.0.1"
    private static let fakeHUID = "fixture-instrument"
    private static let frame = Data([0, 0, 0, 1, 0x65, 5])

    static func main() throws {
        let probe = try TailingSocket.listening(localIP: loopback, port: 0)
        defer { probe.close() }
        let reserved = try (0..<3).map { _ in try TailingSocket.listening(localIP: loopback, port: 0) }
        let ports = try TianyingTS150CConnection.Ports(control: reserved[0].localPort,
            media: reserved[1].localPort, video: reserved[2].localPort, probe: probe.localPort)
        reserved.forEach { $0.close() }
        let identity = try TailingIdentity(key: TianyingTS150CIdentity.generateKey(), phoneID: UUID().uuidString)
        for scenario in [Scenario.timeout, .badSignature, .pull, .push] {
            FileHandle.standardError.write(Data("Tianying TS150C TCP scenario: \(scenario)\n".utf8))
            try simulate(scenario, probe: probe, ports: ports, identity: identity)
        }
        print("Tianying TS150C: timeout, invalid identity, pull, heartbeat, disconnection and push reconnect passed")
    }

    private enum Scenario { case timeout, badSignature, pull, push }

    private final class Completion: @unchecked Sendable {
        private let signal = DispatchSemaphore(value: 0)
        private let lock = NSLock()
        private var result: Result<TianyingTS150CProtocol.Media, Error>?

        func finish(_ result: Result<TianyingTS150CProtocol.Media, Error>) {
            lock.withLock { self.result = result }
            signal.signal()
        }

        func wait() throws -> TianyingTS150CProtocol.Media {
            guard signal.wait(timeout: .now() + 6) == .success else { throw TailingError.timeout("fixture did not finish") }
            return try lock.withLock { try result!.get() }
        }
    }

    private static func simulate(_ scenario: Scenario, probe: TailingSocket, ports: TianyingTS150CConnection.Ports,
                                 identity: TailingIdentity) throws {
        let phone = TianyingTS150CProtocol.Phone(package: "CarWithin.fixture", versionCode: 1, model: "Fixture", systemVersion: "0")
        let phoneSession = TianyingTS150CConnection(localIP: loopback, targetIP: loopback, phone: phone,
            ports: ports, identity: identity, log: { _ in })
        defer { phoneSession.close() }
        let completion = Completion()
        DispatchQueue.global().async {
            completion.finish(Result { try phoneSession.start(timeout: scenario == .timeout ? 0.15 : 4) })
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
        try announcement.write(TailingProtocol.control(0x70000011, payload: Data(#"{"status":true}"#.utf8)))
        announcement.close()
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
        try selectChannel(reverse, command: 0x00020000)
        try selectChannel(timeChannel, command: 0x00010000)

        let hu = try TailingProtocol.json(["HUID": fakeHUID, "channel": "21343", "supportSyncCorrectTime": true])
        try control.write(TailingProtocol.control(0x00010010, payload: hu))
        let client = try readControl(control)
        precondition(client.command == 0x00010011)
        let identityFields = try TailingProtocol.object(client.payload)
        precondition(identityFields["phoneUUID"] as? String == identity.phoneID)
        let signature = Data(base64Encoded: identityFields["encryptedHUID"] as! String)!
        precondition(signature.count == 128)
        try identity.verify(signature, huid: fakeHUID)

        try timeChannel.write(TailingProtocol.control(0x00010450))
        let clock = try readControl(timeChannel)
        precondition(clock.command == 0x00010451)
        let clockFields = try TailingProtocol.object(clock.payload)
        precondition(clockFields["dateTime"] is String && clockFields["currentTimeZone"] is String)
        timeChannel.close()

        let medium = try peer(port: ports.media)
        defer { medium.close() }
        try medium.write(TailingProtocol.auxiliary(48))
        let version = try readAuxiliary(medium)
        precondition(version.command == 49 && version.payload.uint32LE(0) == 5002)
        try medium.write(TailingProtocol.auxiliary(64))
        let mediaHeartbeat = try readAuxiliary(medium)
        precondition(mediaHeartbeat.command == 65 && mediaHeartbeat.payload.isEmpty)

        var config = Data([0x20, 0x03, 0xe0, 0x01])
        config.appendLE(UInt32(scenario == .push ? 24 : 0))
        config.appendLE(UInt32(2))
        config.append(Data(repeating: 0, count: 20))
        let echo = scenario == .badSignature ? Data(repeating: 1, count: signature.count) : signature
        config.append(echo.base64EncodedData())
        try medium.write(TailingProtocol.auxiliary(16, payload: config))
        if scenario == .badSignature {
            do { _ = try completion.wait(); preconditionFailure("expected identity verification failure") }
            catch TailingError.channel(let name, _) { precondition(name.contains("TCP\(ports.media)")) }
            return
        }
        let configuration = try readAuxiliary(medium)
        precondition(configuration.command == 17 && configuration.token == 0 && configuration.payload.count == 8)
        try medium.write(TailingProtocol.auxiliary(112))
        let started = try readAuxiliary(medium)
        precondition(started.command == 113)
        let video = try peer(port: ports.video)
        defer { video.close() }
        let negotiated = try completion.wait()
        precondition(negotiated.width == 800 && negotiated.height == 480 && negotiated.pullsFrames == (scenario == .pull))

        if scenario == .pull {
            do { try phoneSession.waitForPull(timeout: 0.05); preconditionFailure("expected video request timeout") }
            catch TailingError.timeout { }
            try video.write(TailingProtocol.auxiliary(114))
            try phoneSession.waitForPull(timeout: 1)
        }
        try phoneSession.sendVideo(frame)
        let length = try video.readExactly(4, timeout: 1)
        let payload = try video.readExactly(Int(length.uint32LE(0)), timeout: 1)
        precondition(payload == frame)

        try control.write(TailingProtocol.control(0x70000000))
        let c2pHeartbeat = try readControl(control)
        precondition(c2pHeartbeat.command == 0x70000001)
        let p2cHeartbeat = try readControl(reverse)
        precondition(p2cHeartbeat.command == 0x70000000)
        try reverse.write(TailingProtocol.control(0x70000001))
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
