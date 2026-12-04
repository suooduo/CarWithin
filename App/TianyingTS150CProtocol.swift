import Foundation

/// Plaintext Carman projection as found in Tianying 4.2.8. The instrument chooses the media settings.
enum TianyingTS150CProtocol {
    static let handshakeTimeout: TimeInterval = 20
    static let receiveTimeout: TimeInterval = 9
    static let heartbeatInterval: TimeInterval = 2

    struct Reconnect {
        private static let delays: [TimeInterval] = [1.5, 3, 5]
        private(set) var attempts = 0

        mutating func nextDelay() -> TimeInterval? {
            guard attempts < Self.delays.count else { return nil }
            let delay = Self.delays[attempts]
            attempts += 1
            return delay
        }

        mutating func sentFirstFrame() { attempts = 0 }
    }

    struct Phone {
        let package: String
        let versionCode: Int
        let model: String
        let systemVersion: String
    }

    enum Control {
        static let c2p: UInt32 = 0x00010000
        static let p2c: UInt32 = 0x00020000
        static let clientInfo: UInt32 = 0x00010010
        static let checkSerial: UInt32 = 0x000103e0
        static let queryTime: UInt32 = 0x00010450
        static let enableEncryption: UInt32 = 0x000107c0
        static let heartbeat: UInt32 = 0x70000000
        static let probe: UInt32 = 0x70000010
    }

    enum Auxiliary {
        static let configure: UInt16 = 16
        static let version: UInt16 = 48
        static let heartbeat: UInt16 = 64
        static let extend: UInt16 = 96
        static let start: UInt16 = 112
        static let next: UInt16 = 114
    }

    enum Unsupported: LocalizedError {
        case mode(String)
        var errorDescription: String? {
            switch self { case .mode(let detail): return "天鹰 TS150C 待验证：\(detail)" }
        }
    }

    struct Peer {
        let huid: String
        let channel: String?
        let syncCorrectTime: Bool

        init(_ payload: Data) throws {
            let object = try TailingProtocol.object(payload)
            guard let huid = object["HUID"] as? String, !huid.isEmpty, huid.utf8.count <= 117 else {
                throw TailingError.protocolFailure("天鹰仪表身份缺少有效 HUID")
            }
            self.huid = huid
            channel = object["channel"].map { String(describing: $0) }
            syncCorrectTime = (object["supportSyncCorrectTime"] as? Bool)
                ?? ((object["supportSyncCorrectTime"] as? String)?.lowercased() == "true")
        }
    }

    static func controlReply(to request: TailingProtocol.Control, payload: Data = Data()) throws -> Data {
        // PXCService reuses the request header for channel selection. Ordinary replies use a new header.
        let selectsChannel = request.command == Control.c2p || request.command == Control.p2c
        return try TailingProtocol.control(request.command &+ 1,
            identifier: selectsChannel ? request.identifier : 0, payload: selectsChannel ? request.payload : payload)
    }

    static func probeAccepted(_ reply: TailingProtocol.Control) throws -> Bool {
        guard reply.command == Control.probe + 1 else { return false }
        let status = try TailingProtocol.object(reply.payload)["status"]
        return (status as? Bool) ?? ((status as? String)?.lowercased() == "true")
    }

    static func timePayload(peer: Peer?, now: Date = Date(), zone: TimeZone = .current) throws -> Data {
        let utc = Int64(floor(now.timeIntervalSince1970 * 1_000))
        var fields: [String: Any] = ["time": utc, "currentTime": utc + Int64(zone.secondsFromGMT(for: now)) * 1_000,
                                     "currentTimeZone": zone.identifier]
        if peer?.syncCorrectTime == true {
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.timeZone = zone
            formatter.dateFormat = peer?.channel == "21312" || peer?.channel == "21313"
                ? "dd:MM:yyyy HH:mm:ss:SSS" : "dd.MM.yyyy HH:mm:ss:SSS"
            fields["dateTime"] = formatter.string(from: now)
        }
        return try TailingProtocol.json(fields)
    }

    struct Media: Equatable {
        let width: Int
        let height: Int
        let requestedFPS: Int
        let bitrate: Int
        let extensionFlag: UInt8
        let signature: Data

        // An iOS encoder default for pull mode. The Android SDK uses its local EcFps setting.
        var encodingFPS: Int { requestedFPS == 0 ? 25 : requestedFPS }
        var pullsFrames: Bool { requestedFPS == 0 }

        init(_ data: Data) throws {
            guard data.count >= 24 else { throw TailingError.protocolFailure("天鹰媒体配置不足 24 字节") }
            let width = Int(data.uint16LE(0)), height = Int(data.uint16LE(2))
            let fps = Int(data.uint32LE(4)), encoder = data.uint32LE(8), bitrate = Int(data.uint32LE(20))
            guard (240...1920).contains(width), (240...1920).contains(height), min(width, height) <= 1080,
                  (0...60).contains(fps), bitrate <= 16_000_000 else {
                throw Unsupported.mode("媒体尺寸、帧率或码率超出 CarWithin 支持范围")
            }
            guard encoder == 2 else { throw Unsupported.mode("仪表请求编码 \(encoder)，当前实验档支持 H.264（2）") }
            guard data.count == 24 || data.count >= 32 else {
                throw TailingError.protocolFailure("天鹰媒体扩展头长度不完整")
            }
            let index = data.startIndex
            guard data.count < 32 || (data[index + 27] == 0 && data[index + 26] <= 2) else {
                throw Unsupported.mode("多屏或特殊形状媒体配置")
            }
            self.width = width & ~15
            self.height = height & ~15
            requestedFPS = fps
            self.bitrate = bitrate == 0 ? 3_000_000 : bitrate
            extensionFlag = data.count >= 32 ? data[index + 29] : 0
            guard data.count > 32, let signature = Data(base64Encoded: Data(data.dropFirst(32))) else {
                throw Unsupported.mode("未收到明文 PXC 媒体身份回显")
            }
            self.signature = signature
        }

        var reply: Data {
            var data = Data()
            data.appendLE(UInt32(2))
            data.appendLE(UInt16(width))
            data.appendLE(UInt16(height))
            if extensionFlag != 0 { data.append(extensionFlag) }
            return data
        }
    }

    static func extendedMediaReply(_ payload: Data) throws -> Data {
        let request = try TailingProtocol.object(payload)
        let flags = (request["supportFunction"] as? NSNumber)?.intValue ?? 0
        // Movie mode changes the data path and adds a timestamp. Its TS150C selection is unverified.
        guard flags == 0, request["viewAreaConfig"] == nil else {
            throw Unsupported.mode("扩展媒体模式，supportFunction=\(flags)")
        }
        return try TailingProtocol.json(["supportFunction": 0])
    }
}
