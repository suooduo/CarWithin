import Foundation

private typealias Wire = TianyingTS150CProtocol

@main
enum TianyingTS150CProtocolSmoke {
    static func main() throws {
        try clock()
        try control()
        try appStatus()
        try media()
        reconnect()
        print("Tianying TS150C: clock, control, app status, media and retry fixtures passed")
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
        try Wire.validatePull(.init(command: 114, token: 2015, payload: Data([0, 3])), first: true)
        mustFail { try Wire.validatePull(.init(command: 114, token: 2015, payload: Data([1, 3])), first: true) }
        try Wire.validatePull(.init(command: 114, token: 0, payload: Data([1, 3])), first: false)
        let video = try TailingProtocol.h264(Data([0, 0, 0, 1, 0x65]), includePrefix: false)
        precondition(video == Data([5, 0, 0, 0, 0, 0, 0, 1, 0x65]))
    }

    private static func mustFail(_ action: () throws -> Void) {
        do { try action(); preconditionFailure("expected rejection") } catch {}
    }

    private static func reconnect() {
        var backoff = Wire.Reconnect()
        precondition(backoff.nextDelay() == 1.5)
        precondition(backoff.nextDelay() == 3)
        precondition(backoff.nextDelay() == 5)
        precondition(backoff.nextDelay() == nil && backoff.attempts == 3)
        backoff.sentFirstFrame()
        precondition(backoff.attempts == 0 && backoff.nextDelay() == 1.5)
    }
}
