// XPCProtocol.swift — Shared XPC constants and helpers for daemon↔app communication
// Uses the C XPC API (not NSXPCConnection) because IOSurface transfer requires
// IOSurfaceCreateXPCObject/IOSurfaceLookupFromXPCObject which only work with C XPC.

import Foundation
import IOSurface

// MARK: - Service Identity

let kHelperMachService = "com.nanokvm.helper"

// MARK: - Message Types

let kXPCType              = "type"
let kXPCTypeStartCapture  = "start_capture"
let kXPCTypeStopCapture   = "stop_capture"
let kXPCTypeChangeMode    = "change_mode"
let kXPCTypeGetStatus     = "get_status"
let kXPCTypeWake          = "wake"          // client→daemon: wake from idle for user input
let kXPCTypeFrame         = "frame"         // daemon→app push (MJPEG only)
let kXPCTypeError         = "error"         // daemon→app push
let kXPCTypeReset         = "reset"         // client→daemon: exit immediately so launchd respawns with fresh IORegistry handles
let kXPCTypeSetFocus      = "set_focus"     // client→daemon: window focus state changed (gates idle entry)

// MARK: - Dictionary Keys

let kXPCSuccess           = "success"
let kXPCIsUncompressed    = "is_uncompressed"
let kXPCWidth             = "width"
let kXPCHeight            = "height"
let kXPCBytesPerRow       = "bytes_per_row"
let kXPCInterval          = "interval"
let kXPCSurface0          = "surface0"
let kXPCSurface1          = "surface1"
let kXPCModesData         = "modes_data"
let kXPCFormatIndex       = "format_index"
let kXPCFrameIndex        = "frame_index"
let kXPCTargetFPS         = "target_fps"
let kXPCFrameData         = "frame_data"
let kXPCIsStreaming        = "is_streaming"
let kXPCDeviceConnected    = "device_connected"
let kXPCErrorMessage       = "error_message"
let kXPCFocused            = "focused"

// MARK: - UVCFrameDesc Serialization

// Variable-length per mode:
//   Header (12 bytes): [fmtIdx:1][frmIdx:1][w:2BE][h:2BE][defaultInterval:4BE][isMJPEG:1][numIntervals:1]
//   Followed by numIntervals × 4-byte BE intervals
let kModeHeaderSize = 12

extension UVCFrameDesc {
    func serialize() -> Data {
        let numIntervals = UInt8(min(intervals.count, 255))
        var d = Data(count: kModeHeaderSize + Int(numIntervals) * 4)
        d[0] = formatIndex
        d[1] = frameIndex
        d[2] = UInt8(width >> 8)
        d[3] = UInt8(width & 0xFF)
        d[4] = UInt8(height >> 8)
        d[5] = UInt8(height & 0xFF)
        let iBE = defaultInterval.bigEndian
        d[6] = UInt8((iBE >> 0) & 0xFF)
        d[7] = UInt8((iBE >> 8) & 0xFF)
        d[8] = UInt8((iBE >> 16) & 0xFF)
        d[9] = UInt8((iBE >> 24) & 0xFF)
        d[10] = isMJPEG ? 1 : 0
        d[11] = numIntervals
        for i in 0..<Int(numIntervals) {
            let v = intervals[i].bigEndian
            let off = kModeHeaderSize + i * 4
            d[off]     = UInt8((v >> 0) & 0xFF)
            d[off + 1] = UInt8((v >> 8) & 0xFF)
            d[off + 2] = UInt8((v >> 16) & 0xFF)
            d[off + 3] = UInt8((v >> 24) & 0xFF)
        }
        return d
    }

    static func deserializeArray(from data: Data) -> [UVCFrameDesc] {
        var modes: [UVCFrameDesc] = []
        var offset = 0
        while offset + kModeHeaderSize <= data.count {
            let fmtIdx = data[offset]
            let frmIdx = data[offset + 1]
            let w = UInt16(data[offset + 2]) << 8 | UInt16(data[offset + 3])
            let h = UInt16(data[offset + 4]) << 8 | UInt16(data[offset + 5])
            let defInterval = UInt32(data[offset + 6]) << 24 | UInt32(data[offset + 7]) << 16 |
                              UInt32(data[offset + 8]) << 8  | UInt32(data[offset + 9])
            let mjpeg = data[offset + 10] != 0
            let numIntervals = Int(data[offset + 11])
            var intervals: [UInt32] = []
            let intervalsStart = offset + kModeHeaderSize
            for i in 0..<numIntervals {
                let iOff = intervalsStart + i * 4
                if iOff + 4 <= data.count {
                    intervals.append(
                        UInt32(data[iOff]) << 24 | UInt32(data[iOff + 1]) << 16 |
                        UInt32(data[iOff + 2]) << 8 | UInt32(data[iOff + 3])
                    )
                }
            }
            modes.append(UVCFrameDesc(formatIndex: fmtIdx, frameIndex: frmIdx,
                                      width: w, height: h, defaultInterval: defInterval,
                                      maxFrameSize: 0, isMJPEG: mjpeg, intervals: intervals))
            offset = intervalsStart + numIntervals * 4
        }
        return modes
    }

    static func serializeArray(_ modes: [UVCFrameDesc]) -> Data {
        var data = Data()
        for mode in modes {
            data.append(mode.serialize())
        }
        return data
    }
}
