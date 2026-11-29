import Foundation

/// Messages between the broadcast extension and iPhone Mirror on the PC.
///
/// Every message is a type byte, a big-endian 32-bit payload length and the
/// payload. The PC reaches the extension through Apple Devices (usbmux) on
/// `port`, so the video travels over the USB cable.
enum Wire {
    static let port: UInt16 = 47390

    // iPhone → PC
    /// JSON: protocol version, model and iOS version.
    static let hello: UInt8 = 0x01
    /// Codec byte (1 = H.264 `avcC`, 2 = HEVC `hvcC`) and the configuration record.
    static let config: UInt8 = 0x02
    /// Flags byte (bit 0: random access), presentation time in microseconds
    /// (big-endian 64-bit) and an access unit with 4-byte NAL lengths.
    static let frame: UInt8 = 0x03
    /// Interface orientation as SpringBoard numbers it: 1 portrait,
    /// 2 upside down, 3 home edge on the right, 4 home edge on the left.
    static let orientation: UInt8 = 0x04
    /// JSON counters for the PC log.
    static let stats: UInt8 = 0x05
    /// UTF-8 text about a failure on the phone.
    static let notice: UInt8 = 0x06

    // PC → iPhone
    /// JSON: `bitrate`, `codec`, `fps`, `keyframe_seconds`.
    static let settings: UInt8 = 0x10
    /// Requests a random-access picture.
    static let keyframe: UInt8 = 0x11

    static func packet(_ type: UInt8, _ parts: Data...) -> Data {
        let length = parts.reduce(0) { $0 + $1.count }
        var data = Data(capacity: length + 5)
        data.append(type)
        let size = UInt32(length)
        data.append(UInt8((size >> 24) & 0xff))
        data.append(UInt8((size >> 16) & 0xff))
        data.append(UInt8((size >> 8) & 0xff))
        data.append(UInt8(size & 0xff))
        for part in parts {
            data.append(part)
        }
        return data
    }

    static func bigEndian(_ value: UInt64) -> Data {
        Data((0..<8).map { UInt8((value >> UInt64(56 - $0 * 8)) & 0xff) })
    }
}

/// Encoder settings chosen on the PC.
struct StreamSettings: Equatable {
    var bitrate = 120_000_000
    var hevc = false
    var maxFPS = 120
    var keyframeSeconds = 4.0

    init() {}

    init(json: Data) {
        guard let object = try? JSONSerialization.jsonObject(with: json) as? [String: Any] else {
            return
        }
        if let value = object["bitrate"] as? NSNumber {
            bitrate = min(max(value.intValue, 2_000_000), 400_000_000)
        }
        if let value = object["codec"] as? String {
            hevc = value.lowercased() == "hevc"
        }
        if let value = object["fps"] as? NSNumber {
            maxFPS = min(max(value.intValue, 10), 240)
        }
        if let value = object["keyframe_seconds"] as? NSNumber {
            keyframeSeconds = min(max(value.doubleValue, 0.5), 60)
        }
    }
}
