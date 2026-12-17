#pragma once
#include <cstdint>
#include <cstring>

// UVC Protocol Constants
namespace UVC {
    // Request types
    constexpr uint8_t SET_CUR = 0x01;
    constexpr uint8_t GET_CUR = 0x81;
    constexpr uint8_t GET_DEF = 0x87;
    constexpr uint8_t GET_MIN = 0x82;
    constexpr uint8_t GET_MAX = 0x83;

    // Video Streaming control selectors
    constexpr uint8_t VS_PROBE_CONTROL  = 0x01;
    constexpr uint8_t VS_COMMIT_CONTROL = 0x02;

    // Interface class/subclass
    constexpr uint8_t CC_VIDEO          = 0x0E;
    constexpr uint8_t SC_VIDEOCONTROL   = 0x01;
    constexpr uint8_t SC_VIDEOSTREAMING = 0x02;

    // CS_INTERFACE descriptor subtypes (Video Streaming)
    constexpr uint8_t VS_FORMAT_UNCOMPRESSED = 0x04;
    constexpr uint8_t VS_FRAME_UNCOMPRESSED  = 0x05;
    constexpr uint8_t VS_FORMAT_MJPEG        = 0x06;
    constexpr uint8_t VS_FRAME_MJPEG         = 0x07;

    // Video Control subtypes
    constexpr uint8_t VC_HEADER          = 0x01;
    constexpr uint8_t VC_PROCESSING_UNIT = 0x05;

    // PU control selectors
    constexpr uint16_t PU_COMPRESSION_QUALITY = 0x0C00;

    // Standard descriptor types
    constexpr uint8_t DESC_INTERFACE    = 4;
    constexpr uint8_t DESC_ENDPOINT     = 5;
    constexpr uint8_t DESC_CS_INTERFACE = 0x24;

    // Endpoint attributes
    constexpr uint8_t EP_TRANSFER_TYPE_MASK = 0x03;
    constexpr uint8_t EP_TRANSFER_TYPE_BULK = 0x02;
    constexpr uint8_t EP_DIRECTION_IN       = 0x80;

    // bmRequestType for class-specific interface requests
    constexpr uint8_t REQ_TYPE_SET = 0x21;  // Host→Device, Class, Interface
    constexpr uint8_t REQ_TYPE_GET = 0xA1;  // Device→Host, Class, Interface
}

// UVC Probe/Commit control struct (UVC 1.0, Table 4-47)
struct UVCProbeCommit {
    uint16_t bmHint;
    uint8_t  bFormatIndex;
    uint8_t  bFrameIndex;
    uint32_t dwFrameInterval;
    uint16_t wKeyFrameRate;
    uint16_t wPFrameRate;
    uint16_t wCompQuality;
    uint16_t wCompWindowSize;
    uint16_t wDelay;
    uint32_t dwMaxVideoFrameSize;
    uint32_t dwMaxPayloadTransferSize;
} __attribute__((packed));

static_assert(sizeof(UVCProbeCommit) == 26, "UVCProbeCommit must be 26 bytes");

// Parsed frame descriptor info
struct UVCFrameDesc {
    uint8_t  formatIndex;
    uint8_t  frameIndex;
    uint16_t width;
    uint16_t height;
    uint32_t defaultInterval;  // 100ns units
    uint32_t maxFrameSize;
    bool     isMJPEG;
    uint32_t intervals[32];    // discrete frame intervals (100ns units), capped
    uint8_t  intervalCount;
};
