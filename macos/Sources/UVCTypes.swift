import Foundation

// MARK: - UVC Protocol Constants

struct UVC {
    static let SET_CUR: UInt8 = 0x01
    static let GET_CUR: UInt8 = 0x81
    static let GET_DEF: UInt8 = 0x87
    static let VS_PROBE_CONTROL: UInt8 = 0x01
    static let VS_COMMIT_CONTROL: UInt8 = 0x02
    static let CC_VIDEO: UInt8 = 0x0E
    static let SC_VIDEOSTREAMING: UInt8 = 0x02
    static let SC_VIDEOCONTROL: UInt8 = 0x01
    static let VID: Int = 0x345F
    // Known MacroSilicon capture-chip PIDs:
    //   0x2131 — MS2131  (original NanoKVM-USB, USB 2.0, up to 1080p60)
    //   0x2133 — MS2133  (4K NanoKVM-USB, USB 3.0)
    static let PIDs: [Int] = [0x2131, 0x2133]

    // CS_INTERFACE descriptor subtypes (Video Streaming)
    static let VS_FORMAT_MJPEG: UInt8 = 0x06
    static let VS_FRAME_MJPEG: UInt8 = 0x07
    static let VS_FORMAT_UNCOMPRESSED: UInt8 = 0x04
    static let VS_FRAME_UNCOMPRESSED: UInt8 = 0x05

    // Video Control descriptor subtypes
    static let VC_PROCESSING_UNIT: UInt8 = 0x05
    static let GET_MIN: UInt8 = 0x82
    static let GET_MAX: UInt8 = 0x83
    static let GET_RES: UInt8 = 0x84

    // Processing Unit control selectors
    static let PU_COMPRESSION_QUALITY: UInt16 = 0x0C00  // wValue for compression quality
}

struct UVCFrameDesc {
    var formatIndex: UInt8
    var frameIndex: UInt8
    var width: UInt16
    var height: UInt16
    var defaultInterval: UInt32  // 100ns units
    var maxFrameSize: UInt32
    var isMJPEG: Bool
    var intervals: [UInt32] = []  // discrete frame intervals from descriptor (100ns units)
}

// 26-byte UVC Probe/Commit control struct (UVC 1.0 spec Table 4-47)
struct UVCProbeCommit {
    var bmHint: UInt16 = 0
    var bFormatIndex: UInt8 = 0
    var bFrameIndex: UInt8 = 0
    var dwFrameInterval: UInt32 = 0
    var wKeyFrameRate: UInt16 = 0
    var wPFrameRate: UInt16 = 0
    var wCompQuality: UInt16 = 0
    var wCompWindowSize: UInt16 = 0
    var wDelay: UInt16 = 0
    var dwMaxVideoFrameSize: UInt32 = 0
    var dwMaxPayloadTransferSize: UInt32 = 0

    static let wireSize = 26

    /// Probe/commit transfer size for a UVC version: 1.0 → 26 bytes,
    /// 1.1 → 34, 1.5 → 48. A short transfer can STALL on newer devices.
    static func wireSize(forBcdUVC bcdUVC: UInt16) -> Int {
        if bcdUVC >= 0x0150 { return 48 }
        if bcdUVC >= 0x0110 { return 34 }
        return 26
    }

    var data: Data { paddedData(to: Self.wireSize) }

    /// 26-byte struct zero-padded to the device's probe length.
    func paddedData(to size: Int) -> Data {
        var d = Data(count: max(size, Self.wireSize))
        d.withUnsafeMutableBytes { buf in
            buf.storeBytes(of: bmHint.littleEndian, toByteOffset: 0, as: UInt16.self)
            buf[2] = bFormatIndex
            buf[3] = bFrameIndex
            buf.storeBytes(of: dwFrameInterval.littleEndian, toByteOffset: 4, as: UInt32.self)
            buf.storeBytes(of: wKeyFrameRate.littleEndian, toByteOffset: 8, as: UInt16.self)
            buf.storeBytes(of: wPFrameRate.littleEndian, toByteOffset: 10, as: UInt16.self)
            buf.storeBytes(of: wCompQuality.littleEndian, toByteOffset: 12, as: UInt16.self)
            buf.storeBytes(of: wCompWindowSize.littleEndian, toByteOffset: 14, as: UInt16.self)
            buf.storeBytes(of: wDelay.littleEndian, toByteOffset: 16, as: UInt16.self)
            withUnsafeBytes(of: dwMaxVideoFrameSize.littleEndian) { src in
                buf.baseAddress!.advanced(by: 18).copyMemory(from: src.baseAddress!, byteCount: 4)
            }
            withUnsafeBytes(of: dwMaxPayloadTransferSize.littleEndian) { src in
                buf.baseAddress!.advanced(by: 22).copyMemory(from: src.baseAddress!, byteCount: 4)
            }
        }
        return d
    }

    static func from(_ data: Data) -> UVCProbeCommit {
        var p = UVCProbeCommit()
        guard data.count >= 26 else { return p }
        data.withUnsafeBytes { buf in
            p.bmHint = UInt16(littleEndian: buf.loadUnaligned(fromByteOffset: 0, as: UInt16.self))
            p.bFormatIndex = buf[2]
            p.bFrameIndex = buf[3]
            p.dwFrameInterval = UInt32(littleEndian: buf.loadUnaligned(fromByteOffset: 4, as: UInt32.self))
            p.wKeyFrameRate = UInt16(littleEndian: buf.loadUnaligned(fromByteOffset: 8, as: UInt16.self))
            p.wPFrameRate = UInt16(littleEndian: buf.loadUnaligned(fromByteOffset: 10, as: UInt16.self))
            p.wCompQuality = UInt16(littleEndian: buf.loadUnaligned(fromByteOffset: 12, as: UInt16.self))
            p.wCompWindowSize = UInt16(littleEndian: buf.loadUnaligned(fromByteOffset: 14, as: UInt16.self))
            p.wDelay = UInt16(littleEndian: buf.loadUnaligned(fromByteOffset: 16, as: UInt16.self))
            p.dwMaxVideoFrameSize = UInt32(littleEndian: buf.loadUnaligned(fromByteOffset: 18, as: UInt32.self))
            p.dwMaxPayloadTransferSize = UInt32(littleEndian: buf.loadUnaligned(fromByteOffset: 22, as: UInt32.self))
        }
        return p
    }
}
