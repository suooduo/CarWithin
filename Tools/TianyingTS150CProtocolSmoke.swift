import Foundation

private typealias Wire = TianyingTS150CProtocol

@main
enum TianyingTS150CProtocolSmoke {
    static func main() throws {
        try clock()
        try control()
        try wifiTimeout()
        try appStatus()
        try media()
        displaySettings()
        reconnect()
        print("Tianying TS150C: clock, control, Wi-Fi timeout, app status, media and bounded retry fixtures passed")
    }

    private static func displaySettings() {
        let suite = "carwithin-ts150c-display." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(250, forKey: "widthPhysicalMM")
        let native = TianyingTS150CDisplay.load(from: defaults)
        precondition(native.scale == 1 && native.iconWidthMM == 125 && !native.sharpenJPEG)
        let detail = TianyingTS150CDisplay(iconWidthMM: 200, doubleSource: true, sharpenJPEG: true)
        detail.save(to: defaults)
        precondition(TianyingTS150CDisplay.load(from: defaults) == detail)
        precondition(defaults.integer(forKey: "widthPhysicalMM") == 250)
        for area in [DisplayViewArea.full, .init(left: 22, right: 18, top: 6, bottom: 10),
                     .init(left: 511, right: 2, top: 13, bottom: 430)] {
            precondition(native.sourceArea(area, width: 640, height: 480) == area)
            let original = area.rect(width: 640, height: 480)
            let scaled = detail.sourceArea(area, width: 640, height: 480).rect(width: 1280, height: 960)
            precondition(scaled.x == original.x * 2 && scaled.y == original.y * 2)
            precondition(scaled.width == original.width * 2 && scaled.height == original.height * 2)
        }
        print("Tianying TS150C: independent layout and 2x source margins passed")
    }

    private static func clock() throws {
        let now = Date(timeIntervalSince1970: 1_767_225_600.125)
        let zone = TimeZone(identifier: "Asia/Shanghai")!
        let noPeer = try TailingProtocol.object(Wire.timePayload(peer: nil, now: now, zone: zone))
        precondition((noPeer["time"] as? Int64) == 1_767_225_600_125)
        precondition((noPeer["currentTime"] as? Int64) == 1_767_254_400_125)
        precondition((noPeer["currentTimeZone"] as? String) == "Asia/Shanghai")
        precondition(noPeer["dateTime"] == nil)

        for (channel, expected) in [(21343, "01.01.2026 08:00:00:125"),
                                    (21312, "01:01:2026 08:00:00:125"), (21313, "01:01:2026 08:00:00:125")] {
            let identity = try Wire.Peer(TailingProtocol.json(["HUID": "test", "channel": channel, "supportSyncCorrectTime": true]))
            let payload = try TailingProtocol.object(Wire.timePayload(peer: identity, now: now, zone: zone))
            precondition((payload["dateTime"] as? String) == expected)
        }
        let summer = Date(timeIntervalSince1970: 1_782_864_000)
        let dstZone = TimeZone(identifier: "America/New_York")!
        let dst = try TailingProtocol.object(Wire.timePayload(peer: nil, now: summer, zone: dstZone))
        precondition((dst["currentTime"] as? Int64) == 1_782_849_600_000)
    }

    private static func control() throws {
        let packet = try Wire.controlReply(to: .init(command: 0x00020000, identifier: 0x12345678, payload: Data([1, 2])))
        precondition(packet == Data([1, 0, 2, 0, 18, 0, 0, 0, 19, 0, 2, 0, 0x78, 0x56, 0x34, 0x12, 1, 2]))
        let time = try Wire.controlReply(to: .init(command: 0x00010450, identifier: 9, payload: Data()))
        precondition(time.uint32LE(0) == 0x00010451 && time.uint32LE(12) == 0)
        let positive = try Wire.probeAccepted(.init(command: 0x70000011, identifier: 0, payload: Data(#"{"status":"true"}"#.utf8)))
        let negative = try Wire.probeAccepted(.init(command: 0x70000011, identifier: 0, payload: Data(#"{"status":false}"#.utf8)))
        precondition(positive && !negative)
        let peer = try Wire.Peer(Data(#"{"HUID":"fixture","channel":"21343","supportFunction":1073741952}"#.utf8))
        precondition(peer.wifiQRCapability == 128)
    }

    private static func appStatus() throws {
        let commands: [(Bool, UInt32)] = [(true, 0x20020), (false, 0x20030)]
        for (isForeground, command) in commands {
            let display = Wire.AppDisplay(width: 2556, height: 1179, isForeground: isForeground)
            let packet = try display.packet()
            precondition(packet.uint32LE(0) == command && packet.uint32LE(12) == 0)
            precondition(packet.uint32LE(4) == UInt32(packet.count))
            precondition(packet.uint32LE(8) == command ^ UInt32(packet.count))
            let payload = try TailingProtocol.object(Data(packet.dropFirst(16)))
            precondition(payload.count == 6)
            precondition(payload["displayRotation"] as? Int == 0 && payload["mode"] as? Int == 2)
            precondition(payload["width"] as? Int == 1179 && payload["height"] as? Int == 2556)
            precondition(payload["enableAccessibility"] as? Bool == false && payload["enableAOAHid"] as? Bool == false)
        }
    }

    private static func media() throws {
        var request = Data([0x21, 0x03, 0xe3, 0x01])  // 801 × 483
        request.appendLE(UInt32(0))
        request.appendLE(UInt32(2))
        request.appendLE(UInt32(2))
        request.append(Data(repeating: 0, count: 16))
        request.append(Data([1, 2, 3]).base64EncodedData())
        let pull = try Wire.Media(request)
        precondition(pull.pullsFrames && pull.encodingFPS == 25 && pull.bitrate == 3_000_000)
        precondition(pull.reply == Data([2, 0, 0, 0, 0x20, 0x03, 0xe0, 0x01]))
        precondition(pull.signature == Data([1, 2, 3]))

        var jpegRequest = request
        jpegRequest[8] = 0
        let fallback = try Wire.Media(jpegRequest)
        precondition(fallback.codec == .jpeg && fallback.reply.uint32LE(0) == 1 && fallback.jpegByteTarget == 25_000)
        jpegRequest[8] = 1
        jpegRequest[16] = 42 // minQuality is not the target.
        jpegRequest[18] = 0x20
        jpegRequest[19] = 0x4e
        jpegRequest[29] = 1
        let jpeg = try Wire.Media(jpegRequest)
        precondition(jpeg.jpegByteTarget == 20_000 && jpeg.reply == fallback.reply + Data([1]))
        for start in 1...100 {
            var attempts = 0
            let result = jpeg.fitJPEG(startingQuality: start) { quality in
                attempts += 1
                return Data(count: Int((quality * 40_000).rounded()))
            }
            precondition((19_600...20_000).contains(result?.data.count ?? 0) && attempts <= 9)
        }
        var tried = [Int]()
        let steady = jpeg.fitJPEG(startingQuality: 50) { quality in
            let q = Int((quality * 100).rounded())
            tried.append(q)
            return Data(count: q <= 50 ? 19_200 : 21_000)
        }
        precondition(steady?.quality == 50 && tried == [50, 51])
        let over = jpeg.fitJPEG(startingQuality: 80) { _ in Data(count: 21_000) }
        precondition(over == nil)
        precondition(jpeg.fitJPEG(startingQuality: 1) { _ in Data(count: 2_000) }?.quality == 99)
        precondition(jpeg.fitJPEG(startingQuality: 40) { _ in nil } == nil)
        // An APP segment can contain marker-like bytes. Only accept a real
        // baseline header at the negotiated size (800 x 480 in this fixture).
        let header = Data([0xff, 0xd8, 0xff, 0xe1, 0, 4, 0xff, 0xc2,
                           0xff, 0xc0, 0, 17, 8, 1, 224, 3, 32, 3,
                           1, 0x22, 0, 2, 0x11, 1, 3, 0x11, 1, 0xff, 0xd9])
        precondition(jpeg.baselineSampling(header) == [0x22, 0x11, 0x11])
        let prefix = Data([0xff, 0xd8, 0xff, 0xe0, 0, 4, 0xaa, 0xbb])
        var metadata = Data([0xff, 0xe1, 0, 8])
        metadata.append(Data("Exif\0\0".utf8))
        metadata.append(contentsOf: [0xff, 0xe2, 0, 14])
        metadata.append(Data("ICC_PROFILE\0".utf8))
        let clean = prefix + header.dropFirst(2)
        let withMetadata = prefix + metadata + header.dropFirst(2)
        precondition(Wire.Media.compactSRGBJPEG(withMetadata) == clean)
        precondition(Wire.Media.compactSRGBJPEG((Data([7]) + withMetadata).dropFirst()) == clean)
        precondition(Wire.Media.compactSRGBJPEG(clean) == clean)
        var malformed = withMetadata
        malformed[prefix.count + 10 + 2] = 0xff
        precondition(Wire.Media.compactSRGBJPEG(malformed) == malformed)
        let corruptions: [(Int, UInt8)] = [(9, 0xc2), (11, 0xff), (12, 12), (16, 33),
                                           (19, 0), (22, 0x51), (25, 0x10), (28, 0)]
        for (index, value) in corruptions {
            var invalid = header
            invalid[index] = value
            precondition(jpeg.baselineSampling(invalid) == nil)
        }
        for n in 0..<header.count { precondition(jpeg.baselineSampling(header.prefix(n)) == nil) }

        request[4] = 24
        request[29] = 1
        let push = try Wire.Media(request)
        precondition(!push.pullsFrames && push.encodingFPS == 24 && push.reply == pull.reply + Data([1]))

        // Remainder 8 rounds down and remainder 9 rounds up in the original APK.
        let sizes: [(UInt16, UInt16, UInt16, UInt16)] = [
            (800, 480, 800, 480), (808, 489, 800, 496), (810, 490, 816, 496),
        ]
        for (width, height, alignedWidth, alignedHeight) in sizes {
            var dimensions = Data()
            dimensions.appendLE(width)
            dimensions.appendLE(height)
            request.replaceSubrange(0..<4, with: dimensions)
            let media = try Wire.Media(request)
            precondition(media.width == Int(alignedWidth) && media.height == Int(alignedHeight))
            precondition(media.reply.uint16LE(4) == alignedWidth && media.reply.uint16LE(6) == alignedHeight)
        }

        mustFail { _ = try Wire.Media(request.prefix(32)) }
        request[8] = 4
        mustFail { _ = try Wire.Media(request) }
        mustFail { _ = try Wire.Media(Data(repeating: 0, count: 23)) }
        mustFail { _ = try Wire.extendedMediaReply(Data(#"{"supportFunction":1}"#.utf8)) }
        let extensionReply = try Wire.extendedMediaReply(Data(#"{"supportFunction":0}"#.utf8))
        precondition(extensionReply == Data(#"{"supportFunction":0}"#.utf8))
        let viewAreaReply = try Wire.extendedMediaReply(Data(#"{"supportFunction":2,"viewAreaConfig":{"viewCount":1}}"#.utf8))
        precondition(viewAreaReply == Data(#"{"supportFunction":2,"viewAreaConfig":{"state":0}}"#.utf8))
        let geometry = Data(#"{"supportFunction":0,"viewAreaConfig":{"viewAreas":[{"width":640,"height":480,"safeArea":{"originY":12,"width":640,"height":456},"other":"private"}]}}"#.utf8)
        var diagnostics = [String]()
        let geometryReply = try Wire.extendedMediaReply(geometry) { diagnostics.append($0) }
        precondition(geometryReply == Data(#"{"supportFunction":0,"viewAreaConfig":{"state":0}}"#.utf8))
        precondition(diagnostics == ["仪表视区 1 个，首区 640×480 @ (0,0)，安全区 640×456 @ (0,12)"])
        try Wire.validatePull(.init(command: 114, token: 2015, payload: Data([0, 3])), first: true)
        mustFail { try Wire.validatePull(.init(command: 114, token: 2015, payload: Data([1, 3])), first: true) }
        try Wire.validatePull(.init(command: 114, token: 0, payload: Data([1, 3])), first: false)
        let video = try TailingProtocol.h264(Data([0, 0, 0, 1, 0x65]), includePrefix: false)
        precondition(video == Data([5, 0, 0, 0, 0, 0, 0, 1, 0x65]))
    }

    private static func mustFail(_ action: () throws -> Void) {
        do { try action(); preconditionFailure("expected rejection") } catch {}
    }

    private static func wifiTimeout() throws {
        func timeout(_ raw: Any) throws -> TimeInterval? {
            let payload = try TailingProtocol.json(["HUID": "fixture", "socketTimeoutPeriodWifi": raw])
            return try Wire.Peer(payload).wifiReplyTimeout
        }
        let cases: [(Any, TimeInterval?)] = [(1, 1), (" 15 ", 15), (180, 180), (0, nil), (-1, nil),
            ("invalid", nil), (NSNull(), nil), (true, nil), (1.5, nil), (181, nil), (Int.max, nil)]
        for (raw, expected) in cases {
            let result = try timeout(raw)
            precondition(result == expected)
        }
        let absent = try Wire.Peer(TailingProtocol.json(["HUID": "fixture"]))
        precondition(absent.wifiReplyTimeout == nil && Wire.receiveTimeout == 9)
    }

    private static func reconnect() {
        var oneShot = Wire.Reconnect()
        oneShot.sentFirstFrame(awaitingNextPull: true)
        precondition(oneShot.hasSentVideo && oneShot.nextDelay(transportInterrupted: true, now: 12) == 1.5)
        oneShot.sentFirstFrame(awaitingNextPull: true)
        precondition(oneShot.attempts == 1 && !oneShot.canRetry(at: 192))
        oneShot.sentFirstFrame()
        precondition(oneShot.attempts == 0 && oneShot.canRetry(at: 192))
        var backoff = Wire.Reconnect()
        precondition(backoff.nextDelay(transportInterrupted: true, now: 10) == 1.5)
        precondition(backoff.nextDelay(transportInterrupted: true, now: 10) == 3)
        precondition(backoff.nextDelay(transportInterrupted: true, now: 10) == 5)
        precondition(backoff.nextDelay(transportInterrupted: true, now: 10) == nil && backoff.attempts == 3)
        backoff.sentFirstFrame()
        precondition(backoff.attempts == 0 && backoff.nextDelay(transportInterrupted: true, now: 10) == 1.5)
        precondition(backoff.nextDelay(transportInterrupted: true, now: 12) == 3)
        precondition(backoff.nextDelay(transportInterrupted: true, now: 15) == 5)
        precondition(backoff.nextDelay(transportInterrupted: true, now: 30) == 5)
        precondition(backoff.nextDelay(transportInterrupted: true, now: 185) == nil)
        precondition(!backoff.canRetry(at: 190))
        backoff.sentFirstFrame()
        precondition(backoff.canRetry(at: 220))
        for delay in [1.5, 3, 5] {
            precondition(backoff.nextDelay(transportInterrupted: false, now: 220) == delay)
        }
        precondition(backoff.nextDelay(transportInterrupted: false, now: 221) == nil)
    }
}
