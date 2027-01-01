import Foundation
import CoreFoundation

/// Plaintext Carman projection as found in Tianying 4.2.8. The instrument chooses the media settings.
enum TianyingTS150CProtocol {
    static let handshakeTimeout: TimeInterval = 20
    static let receiveTimeout: TimeInterval = 9
    static let heartbeatInterval: TimeInterval = 2
    static let sourceStallInterval: TimeInterval = 3
    static let jpegWait: TimeInterval = 10

    static func milliseconds(since start: TimeInterval, until end: TimeInterval) -> Int {
        Int(((end - start) * 1_000).rounded())
    }

    struct Reconnect {
        private static let delays: [TimeInterval] = [1.5, 3, 5]
        // Local recovery policy, matching the 3-minute window for other Wi-Fi outputs.
        private(set) var attempts = 0
        private(set) var hasSentVideo = false
        private var interruptedAt: TimeInterval?

        mutating func nextDelay(transportInterrupted: Bool, now: TimeInterval) -> TimeInterval? {
            let delay = Self.delays[min(attempts, Self.delays.count - 1)]
            if hasSentVideo && transportInterrupted {
                if interruptedAt == nil { interruptedAt = now }
            } else if attempts >= Self.delays.count {
                return nil
            }
            guard canRetry(at: now + delay) else { return nil }
            attempts += 1
            return delay
        }

        func canRetry(at now: TimeInterval) -> Bool {
            guard let interruptedAt else { return true }
            return now - interruptedAt < 180
        }

        mutating func sentFirstFrame(awaitingNextPull: Bool = false) {
            hasSentVideo = true
            // Require a fresh source after a single pull, but only reset the
            // backoff once the dashboard has continued requesting pictures.
            guard !awaitingNextPull else { return }
            attempts = 0
            interruptedAt = nil
        }
    }

    struct Phone {
        let package: String
        let versionCode: Int
        let model: String
        let systemVersion: String
    }

    struct AppDisplay: Equatable {
        let width: Int
        let height: Int
        var isForeground: Bool

        init(width: Int, height: Int, isForeground: Bool) {
            self.width = min(width, height)
            self.height = max(width, height)
            self.isForeground = isForeground
        }

        var command: UInt32 { isForeground ? Control.appForeground : Control.appBackground }

        func packet() throws -> Data {
            // ECP_P2C_APPSTATUS_BACKGROUND.setMode(2) reports the phone in portrait.
            let payload = try TailingProtocol.json([
                "displayRotation": 0, "width": width, "height": height,
                "enableAccessibility": false, "enableAOAHid": false, "mode": 2,
            ])
            return try TailingProtocol.control(command, payload: payload)
        }
    }

    enum Control {
        static let c2p: UInt32 = 0x00010000
        static let p2c: UInt32 = 0x00020000
        static let clientInfo: UInt32 = 0x00010010
        static let checkSerial: UInt32 = 0x000103e0
        static let queryTime: UInt32 = 0x00010450
        static let carInfo: UInt32 = 0x00010460
        static let carCommands: UInt32 = 0x00010470
        static let enableEncryption: UInt32 = 0x000107c0
        static let appForeground: UInt32 = 0x00020020
        static let appBackground: UInt32 = 0x00020030
        static let switchFront: UInt32 = 0x000201d0
        static let pageStatus: UInt32 = 0x00020400
        static let idleProbe: UInt32 = 0
        static let heartbeat: UInt32 = 0x70000000
        static let probe: UInt32 = 0x70000010
        static let unsupported: UInt32 = 0x80000010
        static let responseError: UInt32 = 0x80000020
    }

    enum Auxiliary {
        static let configure: UInt16 = 16
        static let version: UInt16 = 48
        static let heartbeat: UInt16 = 64
        static let extend: UInt16 = 96
        static let start: UInt16 = 112
        static let next: UInt16 = 114
        static let error: UInt16 = 0x7f01
        static let unsupported: UInt16 = 0x7f02
        static let unauthorized: UInt16 = 0x7f03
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
        let wifiQRCapability: UInt32
        let wifiReplyTimeout: TimeInterval?

        // ECP_C2P_CLIENT_INFO reads seconds. Do not accept a JSON boolean as 1 second.
        private static func wifiTimeout(_ raw: Any?) -> TimeInterval? {
            let seconds: Int?
            if let n = raw as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() {
                seconds = Int(exactly: n.doubleValue)
            } else if let text = raw as? String {
                seconds = Int(text.trimmingCharacters(in: .whitespacesAndNewlines))
            } else { return nil }
            // Bound untrusted waits to the local recovery window.
            guard let seconds, (1...180).contains(seconds) else { return nil }
            return TimeInterval(seconds)
        }

        init(_ payload: Data) throws {
            let object = try TailingProtocol.object(payload)
            guard let huid = object["HUID"] as? String, !huid.isEmpty, huid.utf8.count <= 117 else {
                throw TailingError.protocolFailure("天鹰仪表身份缺少有效 HUID")
            }
            self.huid = huid
            wifiReplyTimeout = Self.wifiTimeout(object["socketTimeoutPeriodWifi"])
            channel = object["channel"].map { String(describing: $0) }
            syncCorrectTime = (object["supportSyncCorrectTime"] as? Bool)
                ?? ((object["supportSyncCorrectTime"] as? String)?.lowercased() == "true")
            // ECP_SUPPORT_FUNCTION_WIFI_QR_CONNECT is the bit seen on TS150C. Echo the
            // transport capability for the Wi-Fi path already in use; other bits need evidence.
            wifiQRCapability = ((object["supportFunction"] as? NSNumber)?.uint32Value ?? 0) & 128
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
        enum Codec: UInt32 {
            case jpeg = 1, h264 = 2
            var name: String { self == .jpeg ? "JPEG" : "H.264" }
        }
        let codec: Codec
        let width: Int
        let height: Int
        let requestedFPS: Int
        let bitrate: Int
        let jpegByteTarget: Int
        let extensionFlag: UInt8
        let signature: Data

        // An iOS encoder default for pull mode. The Android SDK uses its local EcFps setting.
        var encodingFPS: Int { requestedFPS == 0 ? 25 : requestedFPS }
        var pullsFrames: Bool { requestedFPS == 0 }

        init(_ data: Data) throws {
            guard data.count >= 24 else { throw TailingError.protocolFailure("天鹰媒体配置不足 24 字节") }
            let width = Int(data.uint16LE(0)), height = Int(data.uint16LE(2))
            let fps = Int(data.uint32LE(4)), encoder = data.uint32LE(8), bitrate = Int(data.uint32LE(20))
            // ReqConfigCapture defaults an unspecified encoder to JPEG.
            guard let codec = Codec(rawValue: encoder == 0 ? 1 : encoder) else {
                throw Unsupported.mode("仪表请求编码 \(encoder)，当前实验档支持 JPEG（1）和 H.264（2）")
            }
            guard (16...1920).contains(width), (16...1920).contains(height), min(width, height) <= 1080,
                  (0...60).contains(fps), codec == .jpeg || bitrate <= 16_000_000 else {
                throw Unsupported.mode("媒体尺寸、帧率或码率超出 CarWithin 支持范围")
            }
            self.codec = codec
            // Despite its name, maxQuality is the JPEG byte budget, not a percentage.
            let maxQuality = Int(data.uint16LE(18))
            jpegByteTarget = maxQuality == 0 ? 25_000 : maxQuality
            guard data.count > 32 else { throw Unsupported.mode("未收到明文 PXC 媒体身份回显") }
            let index = data.startIndex
            guard data[index + 27] == 0 && data[index + 26] <= 2 else {
                throw Unsupported.mode("多屏或特殊形状媒体配置")
            }
            self.width = Self.alignedDimension(width)
            self.height = Self.alignedDimension(height)
            requestedFPS = fps
            self.bitrate = bitrate == 0 ? 3_000_000 : bitrate
            extensionFlag = data[index + 29]
            let encoded = String(decoding: data.dropFirst(32), as: UTF8.self).filter { !$0.isWhitespace }
            self.signature = Data(base64Encoded: encoded) ?? Data()
        }

        // Exclude the encoder's maximum-quality mode. Use more of the negotiated
        // budget than the Android 90% early exit, without sending oversized frames.
        func fitJPEG(startingQuality: Int, encode: (Double) throws -> Data?) rethrows -> (data: Data, quality: Int)? {
            var low = 1, high = 99
            var quality = min(high, max(low, startingQuality))
            var best: (data: Data, quality: Int)?
            var first = true
            while low <= high {
                guard let data = try encode(Double(quality) / 100), !data.isEmpty else { return nil }
                if data.count <= jpegByteTarget {
                    best = (data, quality)
                    if data.count * 100 >= jpegByteTarget * 98 { break }
                    low = quality + 1
                } else {
                    high = quality - 1
                }
                // Moving maps often keep the same best quality for several frames.
                // Try its neighbour before searching the full remaining interval.
                quality = first ? (best == nil ? high : low) : (low + high) / 2
                first = false
            }
            return best
        }

        // Only for upright sRGB images just rendered by this app. Do not pass
        // through an ICC profile or EXIF thumbnail on every dashboard frame.
        static func compactSRGBJPEG(_ data: Data) -> Data {
            guard data.starts(with: [0xff, 0xd8]), data.suffix(2) == Data([0xff, 0xd9]) else { return data }
            var i = data.startIndex + 2
            var keep = data.startIndex
            var result = Data()
            while i + 4 <= data.endIndex, data[i] == 0xff, (0xe0...0xef).contains(data[i + 1]) {
                let size = Int(data[i + 2]) << 8 | Int(data[i + 3])
                let end = i + 2 + size
                guard size >= 2, end <= data.endIndex - 2 else { return data }
                let payload = data[(i + 4)..<end]
                if (data[i + 1] == 0xe1 && payload.starts(with: "Exif\0\0".utf8)) ||
                   (data[i + 1] == 0xe2 && payload.starts(with: "ICC_PROFILE\0".utf8)) {
                    result.append(data[keep..<i])
                    keep = end
                }
                i = end
            }
            guard keep != data.startIndex else { return data }
            result.append(data[keep...])
            return result
        }

        // Only inspect locally encoded JPEG headers. Skip APP/quantization
        // segments by length rather than searching metadata for a marker.
        func baselineSampling(_ data: Data) -> [UInt8]? {
            guard data.count <= jpegByteTarget, data.starts(with: [0xff, 0xd8]),
                  data.suffix(2) == Data([0xff, 0xd9]) else { return nil }
            var i = data.startIndex + 2
            func word(_ p: Int) -> Int { Int(data[p]) << 8 | Int(data[p + 1]) }
            while i + 4 <= data.endIndex, data[i] == 0xff {
                let marker = data[i + 1]
                let size = word(i + 2)
                guard size >= 2, i + 2 + size <= data.endIndex - 2 else { return nil }
                if marker == 0xc0 {
                    guard size == 17, data[i + 4] == 8, word(i + 5) == height, word(i + 7) == width,
                          data[i + 9] == 3 else { return nil }
                    let components = [data[i + 11], data[i + 14], data[i + 17]]
                    guard components.allSatisfy({ (1...4).contains($0 >> 4) && (1...4).contains($0 & 15) }) else {
                        return nil
                    }
                    return components
                }
                if marker == 0xda || marker == 0xc2 { return nil }
                i += 2 + size
            }
            return nil
        }

        private static func alignedDimension(_ dimension: Int) -> Int {
            // ReqConfigCapture.getCarDisplay and useAreaCalculate with the default scale.
            let lower = dimension & ~15
            return dimension - lower > 8 ? lower + 16 : lower
        }

        var reply: Data {
            var data = Data()
            data.appendLE(codec.rawValue)
            data.appendLE(UInt16(width))
            data.appendLE(UInt16(height))
            if extensionFlag != 0 { data.append(extensionFlag) }
            return data
        }
    }

    static func extendedMediaReply(_ payload: Data, log: (String) -> Void = { _ in }) throws -> Data {
        let request = try TailingProtocol.object(payload)
        let flags = (request["supportFunction"] as? NSNumber)?.int32Value ?? 0
        // In the APK, only bit 0 changes this data channel to movie mode with timestamped frames.
        guard flags & 1 == 0 else {
            throw Unsupported.mode("媒体电影模式，supportFunction=\(flags)")
        }
        var reply: [String: Any] = ["supportFunction": flags]
        if let config = request["viewAreaConfig"] as? [String: Any] {
            reply["viewAreaConfig"] = ["state": 0]
            // As in ViewAreaConfig.initDisplayArea, inspect the first rectangle.
            // Only report numeric geometry, never the raw extension or device metadata.
            func rect(_ area: [String: Any]) -> String {
                guard let w = area["width"] as? Int, let h = area["height"] as? Int else { return "未提供尺寸" }
                let x = area["originX"] as? Int ?? 0, y = area["originY"] as? Int ?? 0
                return "\(w)×\(h) @ (\(x),\(y))"
            }
            if let areas = config["viewAreas"] as? [[String: Any]], let first = areas.first {
                let safe = (first["safeArea"] as? [String: Any]).map(rect) ?? "未提供"
                log("仪表视区 \(areas.count) 个，首区 \(rect(first))，安全区 \(safe)")
            }
        }
        return try TailingProtocol.json(reply)
    }

    static func validatePull(_ request: TailingProtocol.Auxiliary, first: Bool) throws {
        // The first 114 selects the display, if present. The next byte is used only
        // in movie mode. The normal-mode loop reads and discards later payloads.
        guard request.command == Auxiliary.next,
              !first || request.payload.isEmpty || (request.payload.count >= 2 && request.payload.first == 0) else {
            throw Unsupported.mode("视频拉帧命令或显示编号")
        }
    }
}
