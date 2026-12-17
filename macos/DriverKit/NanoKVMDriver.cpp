#include <os/log.h>

#include <DriverKit/IOLib.h>
#include <DriverKit/IOUserServer.h>
#include <DriverKit/OSCollections.h>
#include <DriverKit/OSDictionary.h>
#include <DriverKit/OSString.h>
#include <DriverKit/OSNumber.h>
#include <DriverKit/IOBufferMemoryDescriptor.h>
#include <DriverKit/IOMemoryDescriptor.h>
#include <USBDriverKit/IOUSBHostInterface.h>
#include <USBDriverKit/IOUSBHostDevice.h>
#include <USBDriverKit/IOUSBHostPipe.h>
#include <USBDriverKit/AppleUSBDefinitions.h>

#include "NanoKVMDriver.h"
#include "NanoKVMUserClient.h"
#include "UVCProtocol.h"

static constexpr uint32_t kReadBufferSize = 1048576;  // 1MB — E2 (Opus-41) measured 4MB worse (dext idle 2.0% vs 1.35%); device short-terminates reads ~410KB regardless
static constexpr uint32_t kRingSize    = 16;  // AsyncIOBundled descriptor ring (Opus-43)
static constexpr uint32_t kBundleTarget = 8;  // transfers kept outstanding
static constexpr uint32_t kControlBufferSize = 48; // UVC 1.5 probe size
static constexpr uint32_t kMaxFrameDescs = 32;

struct NanoKVMDriver_IVars {
    IOUSBHostInterface*       interface;
    // v15 device mode (Opus-38 design G): provider is the IOUSBHostDevice;
    // configuration selected with matchInterfaces=false so interface nubs
    // are never published and UVCAssistant can never claim them. Fallback
    // interface mode leaves these zero.
    IOUSBHostDevice*          usbDevice;
    bool                      deviceMode;
    bool                      deviceOpen;
    uint8_t                   deviceCfgValue;
    IOUSBHostPipe*            bulkInPipe;
    OSAction*                 readCompleteAction;
    IOBufferMemoryDescriptor* readBuffer;
    IOBufferMemoryDescriptor* controlBuffer;

    uint64_t readBufferAddr;     // mapped virtual address
    uint64_t controlBufferAddr;

    // AsyncIOBundled ring (Opus-43): per-pipe descriptor ring; the
    // single-read path above stays as fallback when ring setup fails.
    IOBufferMemoryDescriptor* readRing[kRingSize];
    uint64_t readRingAddr[kRingSize];
    IOUSBHostPipe* ringPipe;     // pipe the ring was created on (not retained)
    OSAction* bundledAction;
    bool     useBundled;
    uint32_t bundleNextIndex;    // stateLock: next ring slot to submit
    uint32_t bundleOutstanding;  // stateLock: submitted-not-completed count
    bool     abortPending;       // stateLock: Abort issued, drain incomplete
    bool     stallRecovery;      // stateLock: ClearStall sent for this episode
    uint64_t bundleHist[5];      // completion batch sizes 1,2,3,4,5+
    uint64_t bundleOrderBug;     // completions not in FIFO ring order
    uint64_t bundleAcctBug;      // completions exceeded outstanding count
    uint64_t bundledLastCount;   // last ioCompletionCount seen
    uint64_t bundledLastArrayCounts;  // (actualCount<<32)|statusCount, diag
    uint32_t bundledStage;       // diag: 1=entered 2=parsed 3=tail 4=done
    uint32_t bundledLastActual0; // diag: first entry byte count
    uint32_t bundledLastActual1; // diag: second entry byte count
    uint64_t bundledDataHash;    // diag: FNV-1a of first 64B of last entry0
    uint64_t bundledFirstBytes;  // diag: first 8 bytes of last entry0 buffer

    uint8_t  bulkInAddress;
    uint8_t  bulkInAltSetting;
    uint8_t  streamingInterfaceNumber;
    uint8_t  vcInterfaceNumber;
    uint8_t  processingUnitID;

    uint16_t negotiatedWidth;
    uint16_t negotiatedHeight;
    uint32_t negotiatedInterval;
    uint32_t maxPayloadSize;
    bool     isUncompressed;
    uint32_t streaming;  // atomic 0/1: touched from driver + user-client queues
    bool     interfaceOpen;

    UVCFrameDesc frameDescs[kMaxFrameDescs];
    uint8_t      frameDescCount;

    uint64_t readCount;

    // Phase 3: frame assembly — double-buffered completed frames with CRC32
    // dedup, assembled from UVC payloads by processReadBuffer below.
    IOBufferMemoryDescriptor* frameBuffers[2];
    uint64_t frameBufferAddrs[2];
    uint32_t frameBufferCap;
    uint32_t negotiatedMaxFrameSize;
    uint8_t  activeFrameBuffer;
    uint8_t  completedFrameBuffer;
    uint8_t  lastFID;
    bool     haveFID;
    bool     frameOverflow;
    uint32_t frameBytes;
    uint32_t lastFrameCRC[3];   // legacy status mirror (zeroed; not in hot path)
    bool     lastFrameCRValid;  // legacy status mirror (zeroed; not in hot path)
    // Lazy exact dedup (Opus-36): dedupRef/dedupRefBytes mirror the last
    // published buffer (completedFrameBuffer/lastCompletedBytes). When the
    // previous frame was a dup, appends compare-from-source against the
    // ref buffer and write nothing until the first differing byte.
    uint8_t  dedupRef;
    uint32_t dedupRefBytes;
    bool     dedupRefValid;
    bool     dedupPrevDup;
    bool     dedupLazy;
    uint32_t dedupAliasFaults;
    uint32_t dedupLazyDrops;
    uint32_t dedupMemcmpDrops;
    // Perf counters (Opus-37): separate transfer-machinery floor F from
    // dedup compare cost C. Reset each 1s log window (ReadComplete).
    uint64_t perfReads, perfReadBytes, perfPayloads, perfSplitTails;
    uint64_t perfFrames, perfDups, perfPTSChanges;
    uint64_t perfT0Mach;
    uint32_t perfLastPTS;
    bool     perfHavePTS;
    bool     drainOnly;  // selector 6: drain USB, skip dedup+publish (measure F)
    uint32_t lastCompletedBytes;
    uint32_t frameSeq;
    uint32_t framesAssembled;
    uint32_t framesDeduped;
    uint32_t framesDropped;
    uint8_t  tailBuffer[16384];
    uint32_t tailLength;

    // Phase 4: lazy claim lifecycle + user-client shared state.
    // The interface is opened/negotiated/streamed only while an app user
    // client is connected (claim on connect, release on disconnect).
    // IOKit matching still assigns the interface to this dext while it is
    // loaded; releaseInterface only frees the USB-level open.
    IOService*                   interfaceProvider;
    uint32_t                     claimed;       // atomic 0/1
    uint32_t                     readInFlight;  // atomic 0/1
    uint32_t                     releaseDeferred; // atomic 0/1: close pending on read completion
    uint32_t                     pendingMode;     // atomic 0/1: mode change deferred to read drain
    uint32_t                     abortCount;      // instrument: aborts issued this session
    uint32_t                     closeDeferredInflight; // instrument: closes refused while in flight
    uint32_t                     sessionGen;      // instrument: streaming session generation
    uint32_t                     consecutiveReadErrors;
    const IOUSBConfigurationDescriptor* cachedConfigDesc; // leak-once cache: no free API in SDK lib
    uint16_t                     probeSize;       // UVC probe/commit length: 26 / 34 / 48 by bcdUVC
    uint64_t                     lastPublishMach;

    struct IOLock*               stateLock;
    uint8_t                      desiredFormatIndex;
    uint8_t                      desiredFrameIndex;
    uint32_t                     desiredInterval;
    uint32_t                     desiredFPS;      // app targetFPS (StartCapture input[3]); 0 = unset
    uint8_t                      negotiatedFormatIndex;
    uint8_t                      negotiatedFrameIndex;
    IOBufferMemoryDescriptor*    modesBuffer;
    uint32_t                     modesLength;
    NanoKVMUserClient*           userClient;
    OSAction*                    frameReadyAction;
    uint32_t                     ucReserved;      // atomic 0/1: single-client slot
    uint32_t                     claimPath;       // 0=full claim, 1=early-success
    kern_return_t                openRet;
    uint32_t                     asyncIOIssued;
    kern_return_t                lastAsyncIORet;
    uint32_t                     completions;
    kern_return_t                lastCompletionStatus;
    uint32_t                     lastCompletionBytes;
};

// ---------------------------------------------------------------------------
// Helper: walk configuration descriptor to find Bulk IN endpoint + UVC formats
// ---------------------------------------------------------------------------

static bool parseDescriptors(
    const IOUSBConfigurationDescriptor* configDesc,
    NanoKVMDriver_IVars* iv)
{
    const uint8_t* ptr = reinterpret_cast<const uint8_t*>(configDesc) + configDesc->bLength;
    const uint8_t* end = reinterpret_cast<const uint8_t*>(configDesc) + configDesc->wTotalLength;

    bool foundVS = false;
    bool inVSInterface = false;
    uint8_t currentAlt = 0;
    uint8_t currentFormatIndex = 0;
    bool currentFormatIsMJPEG = false;

    while (end - ptr >= 2) {
        uint8_t descLen  = ptr[0];
        uint8_t descType = ptr[1];
        if (descLen == 0 || ptr + descLen > end) break;

        // --- Interface descriptor ---
        if (descType == UVC::DESC_INTERFACE && descLen >= 9) {
            uint8_t ifNum      = ptr[2];
            uint8_t altSetting = ptr[3];
            uint8_t ifClass    = ptr[5];
            uint8_t ifSubClass = ptr[6];

            if (ifClass == UVC::CC_VIDEO && ifSubClass == UVC::SC_VIDEOCONTROL) {
                iv->vcInterfaceNumber = ifNum;
            }

            if (ifClass == UVC::CC_VIDEO && ifSubClass == UVC::SC_VIDEOSTREAMING) {
                if (!foundVS) {
                    iv->streamingInterfaceNumber = ifNum;
                    foundVS = true;
                }
                if (ifNum == iv->streamingInterfaceNumber) {
                    currentAlt = altSetting;
                    inVSInterface = true;
                }
            } else {
                if (inVSInterface) inVSInterface = false;
            }
        }

        // --- VC header: bcdUVC decides probe/commit length (26/34/48) ---
        if (!foundVS && descType == UVC::DESC_CS_INTERFACE && descLen >= 5) {
            if (ptr[2] == UVC::VC_HEADER) {
                uint16_t bcdUVC = (uint16_t)ptr[3] | ((uint16_t)ptr[4] << 8);
                iv->probeSize = bcdUVC >= 0x0150 ? 48 : (bcdUVC >= 0x0110 ? 34 : 26);
                os_log(OS_LOG_DEFAULT, "NanoKVM: bcdUVC 0x%04x probeSize %u",
                       bcdUVC, iv->probeSize);
            }
        }

        // --- Processing Unit in VC CS_INTERFACE ---
        if (!foundVS && descType == UVC::DESC_CS_INTERFACE && descLen >= 8) {
            uint8_t subtype = ptr[2];
            if (subtype == UVC::VC_PROCESSING_UNIT) {
                iv->processingUnitID = ptr[3];
                os_log(OS_LOG_DEFAULT, "NanoKVM: Found Processing Unit ID=%d", iv->processingUnitID);
            }
        }

        // --- Endpoint descriptor within VS interface ---
        if (inVSInterface && descType == UVC::DESC_ENDPOINT && descLen >= 7) {
            uint8_t epAddr = ptr[2];
            uint8_t epAttr = ptr[3];
            bool isBulk = (epAttr & UVC::EP_TRANSFER_TYPE_MASK) == UVC::EP_TRANSFER_TYPE_BULK;
            bool isIN   = (epAddr & UVC::EP_DIRECTION_IN) != 0;
            if (isBulk && isIN && iv->bulkInAddress == 0) {
                iv->bulkInAddress    = epAddr;
                iv->bulkInAltSetting = currentAlt;
                os_log(OS_LOG_DEFAULT, "NanoKVM: Found Bulk IN ep 0x%02x alt %d", epAddr, currentAlt);
            }
        }

        // --- CS_INTERFACE in VS interface: format/frame descriptors ---
        if (inVSInterface && descType == UVC::DESC_CS_INTERFACE && descLen >= 3) {
            uint8_t subtype = ptr[2];

            // Format descriptors
            if ((subtype == UVC::VS_FORMAT_MJPEG || subtype == UVC::VS_FORMAT_UNCOMPRESSED)
                && descLen >= 4) {
                currentFormatIndex   = ptr[3];
                currentFormatIsMJPEG = (subtype == UVC::VS_FORMAT_MJPEG);
            }

            // Frame descriptors
            if ((subtype == UVC::VS_FRAME_MJPEG || subtype == UVC::VS_FRAME_UNCOMPRESSED)
                && descLen >= 26
                && iv->frameDescCount < kMaxFrameDescs) {
                UVCFrameDesc& fd = iv->frameDescs[iv->frameDescCount];
                fd.formatIndex = currentFormatIndex;
                fd.frameIndex  = ptr[3];
                memcpy(&fd.width,           ptr + 5,  2);
                memcpy(&fd.height,          ptr + 7,  2);
                memcpy(&fd.maxFrameSize,    ptr + 17, 4);
                memcpy(&fd.defaultInterval, ptr + 21, 4);
                fd.isMJPEG = currentFormatIsMJPEG;
                fd.intervalCount = 0;
                if (descLen >= 26) {
                    uint8_t itype = ptr[25];
                    if (itype > 0) {
                        // Discrete: itype IS the count; entries at ptr+26+k*4.
                        uint32_t avail = (descLen > 26) ? (descLen - 26) / 4 : 0;
                        uint32_t n = itype;
                        if (n > avail) n = avail;
                        if (n > 32) n = 32;
                        for (uint32_t k = 0; k < n; k++) {
                            uint32_t v;
                            memcpy(&v, ptr + 26 + k * 4, 4);
                            if (v != 0) fd.intervals[fd.intervalCount++] = v;
                        }
                    } else if (itype == 0 && descLen >= 38) {
                        uint32_t mn, mx, step;
                        memcpy(&mn, ptr + 26, 4);
                        memcpy(&mx, ptr + 30, 4);
                        memcpy(&step, ptr + 34, 4);
                        if (step > 0 && mn <= mx) {
                            for (uint32_t v = mn;;) {
                                fd.intervals[fd.intervalCount++] = v;
                                if (fd.intervalCount >= 32 || v == mx || step > mx - v) break;
                                v += step;
                            }
                        }
                    }
                }

                // Clean interval list: drop zeros, dedup, ensure the
                // descriptor default is present (bounded append), sort
                // ascending, dedup again. Little-endian memcpy is correct
                // on arm64/x86_64 hosts.
                {
                    uint32_t cleaned[32];
                    uint32_t cn = 0;
                    for (uint32_t i = 0; i < fd.intervalCount; i++) {
                        uint32_t v = fd.intervals[i];
                        if (v == 0) continue;
                        bool dup = false;
                        for (uint32_t j = 0; j < cn; j++) if (cleaned[j] == v) { dup = true; break; }
                        if (!dup && cn < 32) cleaned[cn++] = v;
                    }
                    if (fd.defaultInterval != 0) {
                        bool haveDefault = false;
                        for (uint32_t i = 0; i < cn; i++) if (cleaned[i] == fd.defaultInterval) haveDefault = true;
                        if (!haveDefault) {
                            if (cn < 32) cleaned[cn++] = fd.defaultInterval;
                            else cleaned[31] = fd.defaultInterval;
                        }
                    }
                    for (uint32_t i = 0; i < cn; i++) {
                        for (uint32_t j = i + 1; j < cn; j++) {
                            if (cleaned[j] < cleaned[i]) { uint32_t t = cleaned[i]; cleaned[i] = cleaned[j]; cleaned[j] = t; }
                        }
                    }
                    uint32_t out = 0;
                    for (uint32_t i = 0; i < cn; i++) {
                        if (i == 0 || cleaned[i] != cleaned[i - 1]) cleaned[out++] = cleaned[i];
                    }
                    cn = out;
                    for (uint32_t i = 0; i < cn; i++) fd.intervals[i] = cleaned[i];
                    fd.intervalCount = cn;
                }

                os_log(OS_LOG_DEFAULT, "NanoKVM: Frame %d: %dx%d %s (max=%u)",
                       fd.frameIndex, fd.width, fd.height,
                       fd.isMJPEG ? "MJPEG" : "YUY2", fd.maxFrameSize);
                iv->frameDescCount++;
            }
        }

        ptr += descLen;
    }

    return foundVS && iv->bulkInAddress != 0;
}

// ---------------------------------------------------------------------------
// Helper: select best frame descriptor (prefer uncompressed 1920x1080)
// ---------------------------------------------------------------------------

static const UVCFrameDesc* selectBestFrame(const NanoKVMDriver_IVars* iv)
{
    // Explicit mode requested via ChangeMode/StartCapture wins when it exists.
    if (iv->desiredFormatIndex != 0) {
        for (uint8_t i = 0; i < iv->frameDescCount; i++) {
            const auto& f = iv->frameDescs[i];
            if (f.formatIndex == iv->desiredFormatIndex &&
                (iv->desiredFrameIndex == 0 || f.frameIndex == iv->desiredFrameIndex)) {
                return &f;
            }
        }
    }
    const UVCFrameDesc* best = nullptr;

    // Default preference: MJPEG first (device family is MJPEG-native;
    // uncompressed-first could land on a low-fps raw mode if present).
    // 1) MJPEG 1920x1080
    for (uint8_t i = 0; i < iv->frameDescCount; i++) {
        const auto& f = iv->frameDescs[i];
        if (f.isMJPEG && f.width == 1920 && f.height == 1080) return &f;
    }
    // 2) Largest MJPEG
    for (uint8_t i = 0; i < iv->frameDescCount; i++) {
        const auto& f = iv->frameDescs[i];
        if (f.isMJPEG) {
            if (!best || (uint32_t)f.width * f.height > (uint32_t)best->width * best->height)
                best = &f;
        }
    }
    if (best) return best;
    // 3) Uncompressed 1920x1080
    for (uint8_t i = 0; i < iv->frameDescCount; i++) {
        const auto& f = iv->frameDescs[i];
        if (!f.isMJPEG && f.width == 1920 && f.height == 1080) return &f;
    }
    // 4) Largest uncompressed
    for (uint8_t i = 0; i < iv->frameDescCount; i++) {
        const auto& f = iv->frameDescs[i];
        if (!best || (uint32_t)f.width * f.height > (uint32_t)best->width * best->height)
            best = &f;
    }
    return best;
}

// ---------------------------------------------------------------------------
// Helper: UVC Probe/Commit negotiation via DeviceRequest
// ---------------------------------------------------------------------------

static kern_return_t negotiateUVC(NanoKVMDriver_IVars* iv)
{
    kern_return_t ret;
    if (!iv->interface || !iv->controlBufferAddr) return kIOReturnNotReady;
    uint16_t plen = iv->probeSize >= 26 ? iv->probeSize : 26;
    uint8_t* ctrl = reinterpret_cast<uint8_t*>(iv->controlBufferAddr);
    uint16_t transferred = 0;
    uint16_t wIndex = static_cast<uint16_t>(iv->streamingInterfaceNumber);
    uint16_t probeValue  = static_cast<uint16_t>(UVC::VS_PROBE_CONTROL)  << 8;
    uint16_t commitValue = static_cast<uint16_t>(UVC::VS_COMMIT_CONTROL) << 8;

    const UVCFrameDesc* best = selectBestFrame(iv);
    if (!best) {
        os_log(OS_LOG_DEFAULT, "NanoKVM: No frame descriptors found");
        return kIOReturnNotFound;
    }

    iv->isUncompressed   = !best->isMJPEG;
    iv->negotiatedWidth  = best->width;
    iv->negotiatedHeight = best->height;
    iv->negotiatedFormatIndex = best->formatIndex;
    iv->negotiatedFrameIndex  = best->frameIndex;

    os_log(OS_LOG_DEFAULT, "NanoKVM: Selected %s %dx%d fmt=%d frm=%d",
           best->isMJPEG ? "MJPEG" : "YUY2",
           best->width, best->height,
           best->formatIndex, best->frameIndex);

    // GET_DEF PROBE — get device defaults
    memset(ctrl, 0, kControlBufferSize);
    ret = iv->interface->DeviceRequest(
        UVC::REQ_TYPE_GET, UVC::GET_DEF,
        probeValue, wIndex, plen,
        iv->controlBuffer, &transferred, 5000);
    if (ret != kIOReturnSuccess) {
        os_log(OS_LOG_DEFAULT, "NanoKVM: GET_DEF PROBE failed: 0x%x (using zeros)", ret);
        memset(ctrl, 0, plen);
    }

    // Fill in our preferences
    UVCProbeCommit* probe = reinterpret_cast<UVCProbeCommit*>(ctrl);
    probe->bmHint       = 1;
    probe->bFormatIndex = best->formatIndex;
    probe->bFrameIndex  = best->frameIndex;
    if (iv->desiredInterval > 0) {
        probe->dwFrameInterval = iv->desiredInterval;
    } else {
        // Rate cap: never negotiate faster than the app asked (input[3]
        // targetFPS), defaulting to 60fps when unset. Without this the
        // device default wins (240fps at 1080p measured) and the dext
        // burns CPU assembling+CRC-ing frames nobody displays.
        uint32_t wantInterval = (iv->desiredFPS > 0)
            ? (10000000u / iv->desiredFPS)
            : 166666u;  // 60fps default cap
        if (best->intervalCount > 0) {
            uint32_t chosen = best->intervals[best->intervalCount - 1];
            for (uint32_t i = 0; i < best->intervalCount; i++) {
                if (best->intervals[i] >= wantInterval) { chosen = best->intervals[i]; break; }
            }
            probe->dwFrameInterval = chosen;
        } else if (best->defaultInterval > 0) {
            probe->dwFrameInterval = best->defaultInterval;
        }
    }
    probe->dwMaxVideoFrameSize = best->maxFrameSize;

    // SET_CUR PROBE — tell device what we want
    ret = iv->interface->DeviceRequest(
        UVC::REQ_TYPE_SET, UVC::SET_CUR,
        probeValue, wIndex, plen,
        iv->controlBuffer, &transferred, 5000);
    if (ret != kIOReturnSuccess) {
        os_log(OS_LOG_DEFAULT, "NanoKVM: SET_CUR PROBE failed: 0x%x", ret);
        return ret;
    }

    // GET_CUR PROBE — read back device-adjusted values. Save the desired
    // values first: on GET failure the memset zeros must not be committed.
    uint8_t savedProbe[kControlBufferSize];
    memcpy(savedProbe, ctrl, plen);
    memset(ctrl, 0, kControlBufferSize);
    ret = iv->interface->DeviceRequest(
        UVC::REQ_TYPE_GET, UVC::GET_CUR,
        probeValue, wIndex, plen,
        iv->controlBuffer, &transferred, 5000);
    if (ret != kIOReturnSuccess) {
        os_log(OS_LOG_DEFAULT, "NanoKVM: GET_CUR PROBE failed: 0x%x (committing original)", ret);
        memcpy(ctrl, savedProbe, plen);
    } else {
        probe = reinterpret_cast<UVCProbeCommit*>(ctrl);
        os_log(OS_LOG_DEFAULT,
               "NanoKVM: GET_CUR: fmt=%d frm=%d interval=%u maxPayload=%u maxFrame=%u",
               probe->bFormatIndex, probe->bFrameIndex,
               probe->dwFrameInterval, probe->dwMaxPayloadTransferSize,
               probe->dwMaxVideoFrameSize);
    }

    // SET_CUR COMMIT — lock in the negotiated parameters
    ret = iv->interface->DeviceRequest(
        UVC::REQ_TYPE_SET, UVC::SET_CUR,
        commitValue, wIndex, plen,
        iv->controlBuffer, &transferred, 5000);
    if (ret != kIOReturnSuccess) {
        os_log(OS_LOG_DEFAULT, "NanoKVM: SET_CUR COMMIT failed: 0x%x", ret);
        return ret;
    }

    // Snapshot negotiated fields BEFORE the GET_MAX probe: `probe`
    // aliases controlBuffer, which GET_MAX overwrites — reading
    // probe->dwMaxPayloadTransferSize afterwards (v20-v23) poisoned
    // maxPayloadSize and silently broke frame assembly.
    const uint32_t savedMaxPayload = probe->dwMaxPayloadTransferSize;
    const uint32_t savedInterval = probe->dwFrameInterval;
    const uint32_t savedMaxFrame = probe->dwMaxVideoFrameSize;
    const uint8_t savedFmtIdx = probe->bFormatIndex;
    const uint8_t savedFrmIdx = probe->bFrameIndex;

    // GET_MAX PROBE (log-only, after COMMIT so controlBuffer is free;
    // never clobbers the commit payload). 0x83 = GET_MAX.
    {
        memset(ctrl, 0, kControlBufferSize);
        kern_return_t gr = iv->interface->DeviceRequest(
            UVC::REQ_TYPE_GET, 0x83,
            probeValue, wIndex, plen,
            iv->controlBuffer, &transferred, 5000);
        if (gr == kIOReturnSuccess) {
            UVCProbeCommit* gp = reinterpret_cast<UVCProbeCommit*>(ctrl);
            os_log(OS_LOG_DEFAULT,
                   "NanoKVM: GET_MAX: maxPayload=%u maxFrame=%u interval=%u",
                   gp->dwMaxPayloadTransferSize, gp->dwMaxVideoFrameSize,
                   gp->dwFrameInterval);
        } else {
            os_log(OS_LOG_DEFAULT, "NanoKVM: GET_MAX PROBE failed: 0x%x (non-fatal)", gr);
        }
    }

    iv->maxPayloadSize    = savedMaxPayload;
    iv->negotiatedInterval = savedInterval;
    iv->negotiatedMaxFrameSize = savedMaxFrame;
    // Report the device-adjusted mode, not the requested one.
    for (uint8_t i = 0; i < iv->frameDescCount; i++) {
        const auto& f = iv->frameDescs[i];
        if (f.formatIndex == savedFmtIdx && f.frameIndex == savedFrmIdx) {
            iv->negotiatedWidth = f.width;
            iv->negotiatedHeight = f.height;
            iv->isUncompressed = !f.isMJPEG;
            break;
        }
    }

    uint32_t fps = probe->dwFrameInterval > 0 ? 10000000 / probe->dwFrameInterval : 0;
    os_log(OS_LOG_DEFAULT,
           "NanoKVM: Negotiated %dx%d @ %ufps maxPayload=%u",
           iv->negotiatedWidth, iv->negotiatedHeight, fps, iv->maxPayloadSize);

    return kIOReturnSuccess;
}

// ===========================================================================
// NanoKVMDriver implementation
// ===========================================================================

bool NanoKVMDriver::init()
{
    if (!super::init()) return false;

    ivars = IONewZero(NanoKVMDriver_IVars, 1);
    if (!ivars) return false;

    ivars->stateLock = IOLockAlloc();
    if (!ivars->stateLock) return false;

    os_log(OS_LOG_DEFAULT, "NanoKVM: init()");
    return true;
}

static void nanoFingerprintSelfTest();
static void nanoDedupSelfTest();

// v15 device-mode claim (Opus-38 G): open the device, select its
// configuration with matchInterfaces=false, then open the VS interface
// (class 14, subclass 2) via CopyInterface. Interfaces are created but
// never registered for matching, so UVCAssistant never sees them and
// there is no enumeration race to lose. On any failure after the
// unpublished configuration was selected, republish (matchInterfaces=true)
// and close so IOKit can fall back to the composite/UVC drivers.
static void nanoDeviceModeCleanup(NanoKVMDriver* self, NanoKVMDriver_IVars* iv,
                                  bool configuredUnpublished)
{
    if (iv->usbDevice && iv->deviceOpen) {
        if (configuredUnpublished) {
            kern_return_t sr = iv->usbDevice->SetConfiguration(iv->deviceCfgValue, true);
            os_log(OS_LOG_DEFAULT, "NanoKVM v15: claim failed, republish SetConfiguration(true) -> 0x%x", sr);
        }
        iv->usbDevice->Close(self, 0);
        iv->deviceOpen = false;
    }
    if (iv->usbDevice) {
        iv->usbDevice->release();
        iv->usbDevice = nullptr;
    }
}

static kern_return_t nanoClaimDeviceMode(NanoKVMDriver* self, NanoKVMDriver_IVars* iv,
                                         IOUSBHostDevice* dev)
{
    kern_return_t ret = dev->Open(self, 0, 0);
    if (ret != kIOReturnSuccess) {
        os_log(OS_LOG_DEFAULT, "NanoKVM v15: device Open failed: 0x%x", ret);
        return ret;
    }
    iv->deviceOpen = true;

    const IOUSBConfigurationDescriptor* cfg = dev->CopyConfigurationDescriptor(static_cast<uint8_t>(0));
    if (!cfg) {
        os_log(OS_LOG_DEFAULT, "NanoKVM v15: no configuration descriptor 0");
        nanoDeviceModeCleanup(self, iv, false);
        return kIOReturnNotFound;
    }
    iv->deviceCfgValue = cfg->bConfigurationValue;

    ret = dev->SetConfiguration(iv->deviceCfgValue, false);
    if (ret != kIOReturnSuccess) {
        os_log(OS_LOG_DEFAULT, "NanoKVM v15: SetConfiguration(%u,false) failed: 0x%x",
               iv->deviceCfgValue, ret);
        nanoDeviceModeCleanup(self, iv, false);
        return ret;
    }

    uintptr_t it = 0;
    ret = dev->CreateInterfaceIterator(&it);
    if (ret != kIOReturnSuccess) {
        os_log(OS_LOG_DEFAULT, "NanoKVM v15: CreateInterfaceIterator failed: 0x%x", ret);
        nanoDeviceModeCleanup(self, iv, true);
        return ret;
    }
    IOUSBHostInterface* vs = nullptr;
    for (;;) {
        IOUSBHostInterface* intf = nullptr;
        if (dev->CopyInterface(it, &intf) != kIOReturnSuccess || !intf) break;
        const IOUSBInterfaceDescriptor* d = intf->GetInterfaceDescriptor(cfg);
        if (d && d->bInterfaceClass == 14 && d->bInterfaceSubClass == 2 && !vs) {
            vs = intf; // retained ref from CopyInterface
            continue;
        }
        intf->release();
    }
    dev->DestroyInterfaceIterator(it);
    if (!vs) {
        os_log(OS_LOG_DEFAULT, "NanoKVM v15: no VS interface (class14/sub2) in configuration");
        nanoDeviceModeCleanup(self, iv, true);
        return kIOReturnNotFound;
    }
    ret = vs->Open(self, 0, nullptr);
    if (ret != kIOReturnSuccess) {
        os_log(OS_LOG_DEFAULT, "NanoKVM v15: VS interface Open failed: 0x%x", ret);
        vs->release();
        nanoDeviceModeCleanup(self, iv, true);
        return ret;
    }
    // One retained ref serves as iv->interface; interfaceProvider holds a
    // second (released in Stop), mirroring the interface-mode setup.
    iv->interface = vs;
    iv->interfaceProvider = vs;
    vs->retain();
    iv->interfaceOpen = true;
    iv->deviceMode = true;
    os_log(OS_LOG_DEFAULT, "NanoKVM v15: device-mode OWNED at Start (cfg %u, interfaces unpublished)",
           iv->deviceCfgValue);
    return kIOReturnSuccess;
}

kern_return_t IMPL(NanoKVMDriver, Start)
{
    kern_return_t ret;

    ret = Start(provider, SUPERDISPATCH);
    if (ret != kIOReturnSuccess) {
        os_log(OS_LOG_DEFAULT, "NanoKVM: super::Start() failed: 0x%x", ret);
        return ret;
    }
    nanoFingerprintSelfTest();
    nanoDedupSelfTest();

    // v15 (Opus-38): device-mode personality matches IOUSBHostDevice and
    // claims at Start with interfaces unpublished — deterministic win over
    // UVCAssistant on every enumeration, no race. Interface-mode fallback
    // (composite won the device): eager Open attempt at Start; failure no
    // longer kills the service — UC Start retries the claim and the app
    // retries StartCapture on kIOReturnNotReady without wedge recovery.
    // Negotiation/streaming stay lazy and app-driven in both modes.
    // RegisterService is required now: without it the service stays
    // "!registered, !matched" and app-side matching/IOServiceOpen fail.
    if (IOUSBHostDevice* dev = OSDynamicCast(IOUSBHostDevice, provider)) {
        ivars->usbDevice = dev;
        dev->retain();
        ret = nanoClaimDeviceMode(this, ivars, dev);
        if (ret != kIOReturnSuccess) {
            // Deliberate: failing Start lets IOKit try the next candidate
            // (composite/UVC) instead of stranding the device.
            os_log(OS_LOG_DEFAULT, "NanoKVM v15: device-mode claim FAILED 0x%x -> failing Start", ret);
            return ret;
        }
        kern_return_t regRet = RegisterService();
        os_log(OS_LOG_DEFAULT, "NanoKVM: RegisterService returned 0x%x", regRet);
        if (regRet != kIOReturnSuccess) {
            nanoDeviceModeCleanup(this, ivars, true);
            return regRet;
        }
        os_log(OS_LOG_DEFAULT, "NanoKVM: Loaded + registered (device mode) — idle until app connects");
        return kIOReturnSuccess;
    }
    ivars->interfaceProvider = provider;
    provider->retain();
    ivars->interface = OSDynamicCast(IOUSBHostInterface, provider);
    if (!ivars->interface) {
        os_log(OS_LOG_DEFAULT, "NanoKVM: provider is neither IOUSBHostDevice nor IOUSBHostInterface");
        return kIOReturnNoDevice;
    }
    ivars->interface->retain();
    kern_return_t regRet = RegisterService();
    os_log(OS_LOG_DEFAULT, "NanoKVM: RegisterService returned 0x%x", regRet);
    if (regRet != kIOReturnSuccess) {
        return regRet;
    }
    kern_return_t eager = ivars->interface->Open(this, 0, nullptr);
    if (eager == kIOReturnSuccess) {
        ivars->interfaceOpen = true;
        os_log(OS_LOG_DEFAULT, "NanoKVM v15: interface-mode eager claim WON at Start");
    } else {
        os_log(OS_LOG_DEFAULT, "NanoKVM v15: eager claim deferred 0x%x (service stays registered; UC Start will retry)", eager);
    }
    os_log(OS_LOG_DEFAULT, "NanoKVM: Loaded + registered — idle until app connects");
    return kIOReturnSuccess;


}

// ---------------------------------------------------------------------------
// Phase 3: UVC payload parsing + frame assembly (port of the Swift
// USBVideoStream.processPacketMJPEG / parseUVCPayloads logic).
//
// Bulk reads arrive as transfers of maxPayloadSize payloads; a payload may
// split across reads (tail save/reassembly below). Payload header byte 1:
// FID=0x01, EOF=0x02, PTS=0x04, SCR=0x08, ERR=0x40. Completed frames land in
// a double buffer, deduped by CRC32 (identical consecutive frames dropped).
// ---------------------------------------------------------------------------

// Running CRC update (init state 0xFFFFFFFF, finalize with ^0xFFFFFFFF).
// Used only by the deferred dedup fingerprint at frame completion
// (nanoFrameFingerprint) — assembly copies no longer update CRC inline.
// Dedup only needs self-consistency, so the polynomial may differ
// per arch: hardware CRC32C (Castagnoli) on ARM, IEEE table elsewhere.
#if defined(__arm64__) || defined(__aarch64__)
#include <arm_acle.h>
__attribute__((target("crc")))
static uint32_t nanoCRCUpdateHW(uint32_t crc, const uint8_t* data, uint32_t len)
{
    uint32_t i = 0;
    for (; i + 8 <= len; i += 8) {
        uint64_t v;
        memcpy(&v, data + i, 8);
        crc = __crc32cd(crc, v);
    }
    for (; i < len; i++) {
        crc = __crc32cb(crc, data[i]);
    }
    return crc;
}
#endif

static uint32_t nanoCRC32Update(uint32_t crc, const uint8_t* data, uint32_t len)
{
#if defined(__arm64__) || defined(__aarch64__)
    return nanoCRCUpdateHW(crc, data, len);
#else
    static uint32_t table[256];
    static bool ready = false;
    if (!ready) {
        for (uint32_t i = 0; i < 256; i++) {
            uint32_t c = i;
            for (int k = 0; k < 8; k++) {
                c = (c & 1) ? (0xEDB88320u ^ (c >> 1)) : (c >> 1);
            }
            table[i] = c;
        }
        ready = true;
    }
    for (uint32_t i = 0; i < len; i++) {
        crc = table[(crc ^ data[i]) & 0xFFu] ^ (crc >> 8);
    }
    return crc;
#endif
}

// 3-lane CRC32C fingerprint over a contiguous assembled frame. Lanes are
// independent (equality of the tuple is the dedup test; no combine step).
// On ARM the three chains are stepped together (interleaved) so their
// latencies overlap: same lane boundaries, seeds, and final XOR as the
// sequential form, hence bit-identical output at ~3x the throughput
// (Opus-35; idle frames pay this fingerprint 60x/s, motion frames skip it
// via the length gate).
#if defined(__arm64__) || defined(__aarch64__)
__attribute__((target("crc")))
static void nanoFrameFingerprint(const uint8_t* data, uint32_t len, uint32_t out[3])
{
    const uint32_t t = len / 3;
    const uint8_t* a = data;
    const uint8_t* b = data + t;
    const uint8_t* c = data + 2 * t;
    const uint32_t lenC = len - 2 * t;  // lane 2 takes the remainder (<= t+2)
    uint32_t ca = 0xFFFFFFFFu, cb = 0xFFFFFFFFu, cc = 0xFFFFFFFFu;
    const uint32_t words = t / 8;       // common 8-byte prefix of lanes 0/1
    for (uint32_t i = 0; i < words; i++) {
        uint64_t wa, wb, wc;
        memcpy(&wa, a + 8 * i, 8);
        memcpy(&wb, b + 8 * i, 8);
        memcpy(&wc, c + 8 * i, 8);
        ca = __crc32cd(ca, wa);
        cb = __crc32cd(cb, wb);
        cc = __crc32cd(cc, wc);
    }
    for (uint32_t i = words * 8; i < t; i++) {
        ca = __crc32cb(ca, a[i]);
        cb = __crc32cb(cb, b[i]);
    }
    for (uint32_t i = words * 8; i < lenC; i++) {
        cc = __crc32cb(cc, c[i]);
    }
    out[0] = ca ^ 0xFFFFFFFFu;
    out[1] = cb ^ 0xFFFFFFFFu;
    out[2] = cc ^ 0xFFFFFFFFu;
}
#else
static void nanoFrameFingerprint(const uint8_t* data, uint32_t len, uint32_t out[3])
{
    uint32_t t = len / 3;
    uint32_t bounds[4] = {0, t, 2 * t, len};
    for (int i = 0; i < 3; i++) {
        uint32_t c = nanoCRC32Update(0xFFFFFFFFu, data + bounds[i], bounds[i + 1] - bounds[i]);
        out[i] = c ^ 0xFFFFFFFFu;
    }
}
#endif

// Sequential reference (pre-interleave form), kept for the one-time
// equivalence self-test at Start; not used in the frame path.
static void nanoFrameFingerprintRef(const uint8_t* data, uint32_t len, uint32_t out[3])
{
    uint32_t t = len / 3;
    uint32_t bounds[4] = {0, t, 2 * t, len};
    for (int i = 0; i < 3; i++) {
        uint32_t c = nanoCRC32Update(0xFFFFFFFFu, data + bounds[i], bounds[i + 1] - bounds[i]);
        out[i] = c ^ 0xFFFFFFFFu;
    }
}

// One-time check that the interleaved fingerprint is bit-identical to the
// sequential reference across boundary lengths. Logs only on mismatch,
// plus one ok line. Called from Start (forward-declared there).
static void nanoFingerprintSelfTest()
{
    static uint8_t buf[1024 * 1024 + 2];
    uint32_t x = 0x12345678u;
    for (uint32_t i = 0; i < sizeof(buf); i++) {
        x = x * 1664525u + 1013904223u;
        buf[i] = (uint8_t)(x >> 24);
    }
    static const uint32_t lens[] = {0, 1, 2, 7, 8, 23, 300000, 1024 * 1024 + 1, 1024 * 1024 + 2};
    for (uint32_t n = 0; n < sizeof(lens) / sizeof(lens[0]); n++) {
        uint32_t got[3], want[3];
        nanoFrameFingerprint(buf, lens[n], got);
        nanoFrameFingerprintRef(buf, lens[n], want);
        if (got[0] != want[0] || got[1] != want[1] || got[2] != want[2]) {
            os_log(OS_LOG_DEFAULT, "NanoKVM: fingerprint SELFTEST MISMATCH len=%u got=%08x,%08x,%08x want=%08x,%08x,%08x",
                   lens[n], got[0], got[1], got[2], want[0], want[1], want[2]);
            return;
        }
    }
    os_log(OS_LOG_DEFAULT, "NanoKVM: fingerprint selftest ok");
}

// --- Lazy exact dedup helpers (Opus-36) ---------------------------------
// Invariant: dedupLazy => src[0,frameBytes) == buf[dedupRef][0,frameBytes)
// and buf[activeFrameBuffer] has NOT been written this frame. The dext is
// the sole writer of the active buffer; the ref (last published) buffer is
// only read here (app mapping is read-only, CopyClientMemoryForType).
static inline uint8_t* nanoBufPtr(NanoKVMDriver_IVars* iv, uint32_t idx)
{
    return reinterpret_cast<uint8_t*>(static_cast<uintptr_t>(iv->frameBufferAddrs[idx]));
}

static void nanoDedupBeginFrame(NanoKVMDriver_IVars* iv)
{
    iv->dedupLazy = iv->dedupRefValid && iv->dedupPrevDup;
    if (iv->dedupLazy && iv->activeFrameBuffer == iv->dedupRef) {
        iv->dedupLazy = false;
        iv->dedupAliasFaults++;
    }
}

static void nanoDedupInvalidate(NanoKVMDriver_IVars* iv)
{
    iv->dedupRefValid = false;
    iv->dedupRefBytes = 0;
    iv->dedupPrevDup = false;
    iv->dedupLazy = false;
    iv->lastFrameCRC[0] = iv->lastFrameCRC[1] = iv->lastFrameCRC[2] = 0;
    iv->lastFrameCRValid = false;
}

static void nanoDedupMaterialize(NanoKVMDriver_IVars* iv)
{
    if (iv->frameBytes > 0) {
        memcpy(nanoBufPtr(iv, iv->activeFrameBuffer),
               nanoBufPtr(iv, iv->dedupRef), iv->frameBytes);
    }
    iv->dedupLazy = false;
}

// Exact dup decision at frame completion. Lazy: every appended byte was
// already compared equal during append. Copy mode: early-exit memcmp.
static bool nanoDedupIsDup(NanoKVMDriver_IVars* iv)
{
    const uint32_t len = iv->frameBytes;
    if (!iv->dedupRefValid || len == 0 || len != iv->dedupRefBytes) return false;
    if (iv->dedupLazy) return true;
    return memcmp(nanoBufPtr(iv, iv->activeFrameBuffer),
                  nanoBufPtr(iv, iv->dedupRef), len) == 0;
}

static void appendToActiveFrame(NanoKVMDriver_IVars* iv, const uint8_t* src, uint32_t len)
{
    if (iv->frameOverflow || len == 0) return;
    if (len > iv->frameBufferCap - iv->frameBytes) {
        iv->frameOverflow = true;
        iv->framesDropped++;
        return;
    }
    uint8_t* dstBase = nanoBufPtr(iv, iv->activeFrameBuffer);
    if (iv->dedupLazy) {
        const uint32_t off = iv->frameBytes;
        if (off + len <= iv->dedupRefBytes &&
            memcmp(src, nanoBufPtr(iv, iv->dedupRef) + off, len) == 0) {
            iv->frameBytes = off + len;  // proven equal to ref; write nothing
            return;
        }
        nanoDedupMaterialize(iv);  // active[0,off) := ref[0,off) (== src prefix)
    }
    memcpy(dstBase + iv->frameBytes, src, len);
    iv->frameBytes += len;
}

// One-time equivalence/correctness check for the lazy dedup state machine
// on scratch buffers (Opus-36 test matrix, abbreviated). settle() mirrors
// finalizeAssembledFrame's bookkeeping without locks/completion.
static void nanoDedupSelfTest()
{
    static uint8_t scratch0[8192], scratch1[8192];
    static uint8_t src[8192], srcB[8192];
    NanoKVMDriver_IVars* t = IONewZero(NanoKVMDriver_IVars, 1);
    if (!t) {
        os_log(OS_LOG_DEFAULT, "NanoKVM: dedup selftest alloc failed");
        return;
    }
    t->frameBufferAddrs[0] = (uint64_t)(uintptr_t)scratch0;
    t->frameBufferAddrs[1] = (uint64_t)(uintptr_t)scratch1;
    t->frameBufferCap = (uint32_t)sizeof(scratch0);
    uint32_t x = 0x9E3779B9u;
    for (uint32_t i = 0; i < sizeof(src); i++) {
        x = x * 1664525u + 1013904223u;
        src[i] = (uint8_t)(x >> 24);
    }
    memcpy(srcB, src, sizeof(src));
    srcB[7000] ^= 0xFFu;

    auto feed = [&](const uint8_t* data, uint32_t len) {
        for (uint32_t off = 0; off < len; ) {
            uint32_t n = len - off;
            if (n > 512) n = 512;
            appendToActiveFrame(t, data + off, n);
            off += n;
        }
    };
    auto settle = [&]() -> bool {
        bool dup = nanoDedupIsDup(t);
        if (dup) {
            t->dedupPrevDup = true;
        } else {
            if (t->dedupLazy) nanoDedupMaterialize(t);
            t->completedFrameBuffer = t->activeFrameBuffer;
            t->dedupRef = t->activeFrameBuffer;
            t->dedupRefBytes = t->frameBytes;
            t->dedupRefValid = true;
            t->dedupPrevDup = false;
            t->activeFrameBuffer ^= 1;
        }
        t->frameBytes = 0;
        nanoDedupBeginFrame(t);
        return dup;
    };
    auto fail = [&](const char* what) {
        os_log(OS_LOG_DEFAULT, "NanoKVM: dedup SELFTEST FAIL %s", what);
        IODelete(t, NanoKVMDriver_IVars, 1);
    };

    // 1. First frame publishes, bytes exact.
    feed(src, 8000);
    if (settle()) { fail("1 first frame dup"); return; }
    if (memcmp(nanoBufPtr(t, t->completedFrameBuffer), src, 8000) != 0) { fail("1 publish bytes"); return; }
    // 2. Identical frame: copy-mode memcmp dup.
    feed(src, 8000);
    if (!settle()) { fail("2 memcmp dup missed"); return; }
    // 3. Identical again: lazy mode, active buffer untouched (sentinel).
    memset(nanoBufPtr(t, t->activeFrameBuffer), 0xEE, sizeof(scratch0));
    feed(src, 8000);
    if (!t->dedupLazy) { fail("3 lazy not armed"); return; }
    if (!settle()) { fail("3 lazy dup missed"); return; }
    {
        const uint8_t* act = nanoBufPtr(t, t->activeFrameBuffer);
        bool untouched = true;
        for (uint32_t i = 0; i < sizeof(scratch0); i++) if (act[i] != 0xEE) { untouched = false; break; }
        if (!untouched) { fail("3 lazy wrote active buffer"); return; }
    }
    // 4. Differing byte at 7000: lazy diverges, publishes exact bytes.
    feed(srcB, 8000);
    if (settle()) { fail("4 divergent frame dup"); return; }
    if (memcmp(nanoBufPtr(t, t->completedFrameBuffer), srcB, 8000) != 0) { fail("4 publish bytes"); return; }
    // 5. Shorter equal-prefix frame publishes at exact length.
    feed(srcB, 4096);
    if (settle()) { fail("5 shorter frame dup"); return; }
    if (t->dedupRefBytes != 4096 ||
        memcmp(nanoBufPtr(t, t->completedFrameBuffer), srcB, 4096) != 0) { fail("5 publish bytes"); return; }
    // 6. After invalidate, identical frame publishes (no ref).
    nanoDedupInvalidate(t);
    feed(srcB, 4096);
    if (settle()) { fail("6 post-invalidate dup"); return; }

    os_log(OS_LOG_DEFAULT, "NanoKVM: dedup selftest ok (aliasFaults=%u)", t->dedupAliasFaults);
    IODelete(t, NanoKVMDriver_IVars, 1);
}

static void finalizeAssembledFrame(NanoKVMDriver_IVars* iv)
{
    if (iv->frameBytes == 0 || iv->frameOverflow) {
        iv->frameBytes = 0;
        iv->frameOverflow = false;
        nanoDedupBeginFrame(iv);
        return;
    }
    __sync_synchronize();
    // Lazy exact dedup (Opus-36): in the idle regime (previous frame was a
    // dup) appends already compared every byte against the ref buffer and
    // wrote nothing; dup is then free. Otherwise a same-length candidate
    // is exact-memcmped against the ref (early-exit on first difference).
    // A length-changing frame publishes without any comparison.
    const uint32_t len = iv->frameBytes;
    const bool dup = nanoDedupIsDup(iv);
    if (dup) {
        if (iv->dedupLazy) iv->dedupLazyDrops++; else iv->dedupMemcmpDrops++;
        iv->framesDeduped++;
        iv->perfDups++;
        iv->dedupPrevDup = true;
    } else {
        if (iv->dedupLazy) nanoDedupMaterialize(iv);
        iv->completedFrameBuffer = iv->activeFrameBuffer;
        iv->dedupRef = iv->activeFrameBuffer;
        iv->dedupRefBytes = len;
        iv->dedupRefValid = true;
        iv->dedupPrevDup = false;
        iv->lastCompletedBytes = len;
        iv->frameSeq++;
        iv->framesAssembled++;
        iv->activeFrameBuffer ^= 1;
        if (iv->framesAssembled <= 5 || iv->framesAssembled % 1000 == 0) {
            os_log(OS_LOG_DEFAULT, "NanoKVM: Frame #%u %u bytes buf=%u",
                   iv->framesAssembled, iv->lastCompletedBytes, iv->completedFrameBuffer);
        }
        // Snapshot + retain under lock: the UC queue releases/replaces
        // both fields concurrently (selector 4/5, UC Stop).
        {
            NanoKVMUserClient* uc = nullptr;
            OSAction* act = nullptr;
            IOLockLock(iv->stateLock);
            uc = iv->userClient;
            act = iv->frameReadyAction;
            if (uc) uc->retain();
            if (act) act->retain();
            IOLockUnlock(iv->stateLock);
            if (uc && act) {
                IOUserClientAsyncArgumentsArray data = {
                    iv->frameSeq, iv->completedFrameBuffer, iv->lastCompletedBytes };
                uc->AsyncCompletion(act, kIOReturnSuccess, data, 3);
            }
            if (act) act->release();
            if (uc) uc->release();
        }
    }
    iv->frameBytes = 0;
    iv->frameOverflow = false;
    nanoDedupBeginFrame(iv);
}

static void processPayload(NanoKVMDriver_IVars* iv, const uint8_t* payload, uint32_t len)
{
    if (len < 2) return;
    iv->perfPayloads++;
    uint32_t headerLen = payload[0];
    uint8_t bfh = payload[1];
    if ((bfh & 0x04) && len >= 6) {
        uint32_t pts;
        memcpy(&pts, payload + 2, 4);
        if (iv->perfHavePTS && pts != iv->perfLastPTS) iv->perfPTSChanges++;
        iv->perfLastPTS = pts;
        iv->perfHavePTS = true;
    }
    uint32_t expected = 2 + ((bfh & 0x04) ? 4 : 0) + ((bfh & 0x08) ? 6 : 0);
    if (headerLen < 2 || headerLen > 12 || headerLen != expected) {
        appendToActiveFrame(iv, payload, len);
        return;
    }
    uint8_t fid = bfh & 0x01;
    bool eof = (bfh & 0x02) != 0;
    bool err = (bfh & 0x40) != 0;
    if (err) {
        iv->frameBytes = 0;
        iv->frameOverflow = false;
        nanoDedupBeginFrame(iv);
        iv->lastFID = fid;
        iv->haveFID = true;
        return;
    }
    if (iv->drainOnly) {
        // Perf floor measurement (Opus-37): drain USB, count only.
        if (eof) iv->perfFrames++;
        return;
    }
    if (iv->haveFID && fid != iv->lastFID && iv->frameBytes > 0) {
        iv->frameBytes = 0;
        iv->frameOverflow = false;
        nanoDedupBeginFrame(iv);
        iv->framesDropped++;
    }
    iv->haveFID = true;
    iv->lastFID = fid;
    if (headerLen < len) {
        appendToActiveFrame(iv, payload + headerLen, len - headerLen);
    }
    if (eof) {
        iv->perfFrames++;
        finalizeAssembledFrame(iv);
    }
}

static void processReadBuffer(NanoKVMDriver_IVars* iv, const uint8_t* data, uint32_t length)
{
    uint32_t maxPay = iv->maxPayloadSize;
    uint32_t pos = 0;
    if (iv->tailLength > 0) {
        if (maxPay == 0 || iv->tailLength >= maxPay) {
            iv->tailLength = 0;
        } else {
            uint32_t need = maxPay - iv->tailLength;
            uint32_t take = need < length ? need : length;
            if (take > sizeof(iv->tailBuffer) - iv->tailLength) {
                // Device-reported payload larger than the tail buffer:
                // drop the fragment (frame loss, resync at next header)
                // instead of overflowing tailBuffer.
                iv->framesDropped++;
                iv->tailLength = 0;
            } else {
                memcpy(iv->tailBuffer + iv->tailLength, data, take);
                uint32_t combined = iv->tailLength + take;
                iv->tailLength = 0;
                processPayload(iv, iv->tailBuffer, combined);
            }
            pos = take;
            if (pos >= length) return;
        }
    }
    while (pos < length) {
        uint32_t remaining = length - pos;
        if (remaining < 2) {
            iv->perfSplitTails++;
            memcpy(iv->tailBuffer, data + pos, remaining);
            iv->tailLength = remaining;
            return;
        }
        if (maxPay > 0 && remaining > maxPay) {
            processPayload(iv, data + pos, maxPay);
            pos += maxPay;
            continue;
        }
        // Full transfer ending mid-payload: save the fragment as tail
        // (unless it parses as a complete EOF payload) instead of
        // processing a truncated payload as complete.
        if (length >= kReadBufferSize && maxPay > 0 && remaining < maxPay) {
            uint8_t hl = data[pos];
            uint8_t bfh = remaining >= 2 ? data[pos + 1] : 0;
            uint32_t expected = 2 + ((bfh & 0x04) ? 4 : 0) + ((bfh & 0x08) ? 6 : 0);
            bool completeEof = hl >= 2 && hl <= 12 && hl == expected &&
                               hl <= remaining && (bfh & 0x02) != 0;
            if (!completeEof && remaining <= sizeof(iv->tailBuffer)) {
                iv->perfSplitTails++;
                memcpy(iv->tailBuffer, data + pos, remaining);
                iv->tailLength = remaining;
                return;
            }
        }
        processPayload(iv, data + pos, remaining);
        return;
    }
}

// ---------------------------------------------------------------------------
// Phase 4: lazy claim lifecycle + streaming control.
//
// The interface is claimed (opened, negotiated, streamed) only while an app
// user client is connected; disconnect releases the USB-level open. IOKit
// matching still assigns the interface to this dext while it is loaded
// (probe score beats UVCAssistant) — releaseInterface frees the open, not
// the match. State transitions are serialized with stateLock; streaming /
// readInFlight / claimed are atomic flags read on the read hot path.
// ---------------------------------------------------------------------------

// Bundled issue (Opus-43): fills outstanding transfers up to
// kBundleTarget from the ring cursor. Caller holds stateLock.
// Split at the ring boundary so no submission wraps 16->0 (wrap support
// unverified). readInFlight mirrors bundleOutstanding>0.
static kern_return_t nanoIssueBundledLocked(NanoKVMDriver_IVars* iv)
{
    if (!iv->bulkInPipe || __atomic_load_n(&iv->claimed, __ATOMIC_SEQ_CST) == 0) {
        return kIOReturnNotOpen;
    }
    if (iv->abortPending ||
        __atomic_load_n(&iv->pendingMode, __ATOMIC_SEQ_CST) != 0) {
        __atomic_store_n(&iv->readInFlight, iv->bundleOutstanding ? 1u : 0u,
                         __ATOMIC_SEQ_CST);
        return kIOReturnSuccess;
    }
    uint32_t need = iv->bundleOutstanding < kBundleTarget
        ? kBundleTarget - iv->bundleOutstanding : 0;
    kern_return_t ret = kIOReturnSuccess;
    uint32_t lengths[kIOUSBHostPipeBundlingMax];
    for (uint32_t i = 0; i < kIOUSBHostPipeBundlingMax; i++) {
        lengths[i] = kReadBufferSize;
    }
    while (need > 0) {
        uint32_t n = need;
        uint32_t room = kRingSize - iv->bundleNextIndex;
        if (n > room) n = room;
        if (n > kIOUSBHostPipeBundlingMax) n = kIOUSBHostPipeBundlingMax;
        uint32_t accepted = 0;
        ret = iv->bulkInPipe->AsyncIOBundled(iv->bundleNextIndex, n,
                &accepted, lengths, n, iv->bundledAction, 0);
        iv->asyncIOIssued++;
        iv->lastAsyncIORet = ret;
        if (accepted == 0) break;
        iv->bundleOutstanding += accepted;
        iv->bundleNextIndex = (iv->bundleNextIndex + accepted) % kRingSize;
        need -= accepted;
        if (ret != kIOReturnSuccess) break;
    }
    __atomic_store_n(&iv->readInFlight, iv->bundleOutstanding ? 1u : 0u,
                     __ATOMIC_SEQ_CST);
    if (iv->bundleOutstanding == 0) {
        // Dead chain: surface the failure instead of hanging silently
        // until the app-side stall watchdog restarts the dext.
        return ret != kIOReturnSuccess ? ret : kIOReturnNoResources;
    }
    return kIOReturnSuccess;
}

static kern_return_t nanoIssueReadLocked(NanoKVMDriver_IVars* iv)
{
    // Caller holds stateLock. Exchange guards against double-issue.
    if (iv->useBundled) {
        return nanoIssueBundledLocked(iv);
    }
    if (!iv->bulkInPipe || __atomic_load_n(&iv->claimed, __ATOMIC_SEQ_CST) == 0) {
        return kIOReturnNotOpen;
    }
    if (__atomic_exchange_n(&iv->readInFlight, 1u, __ATOMIC_SEQ_CST) != 0) {
        return kIOReturnSuccess;
    }
    kern_return_t ret = iv->bulkInPipe->AsyncIO(
        iv->readBuffer, kReadBufferSize, iv->readCompleteAction, 0);
    iv->asyncIOIssued++;
    iv->lastAsyncIORet = ret;
    if (ret != kIOReturnSuccess) {
        __atomic_store_n(&iv->readInFlight, 0u, __ATOMIC_SEQ_CST);
    }
    return ret;
}

static kern_return_t nanoStartStreaming(NanoKVMDriver_IVars* iv)
{
    // A new streaming session cancels any pending deferred release.
    __atomic_exchange_n(&iv->releaseDeferred, 0u, __ATOMIC_SEQ_CST);
    IOLockLock(iv->stateLock);
    __atomic_store_n(&iv->streaming, 1u, __ATOMIC_SEQ_CST);
    if (__atomic_load_n(&iv->claimed, __ATOMIC_SEQ_CST) == 0) {
        __atomic_store_n(&iv->streaming, 0u, __ATOMIC_SEQ_CST);
        IOLockUnlock(iv->stateLock);
        return kIOReturnNotOpen;
    }
    iv->sessionGen++;
    iv->abortCount = 0;
    if (__atomic_load_n(&iv->readInFlight, __ATOMIC_SEQ_CST) != 0) {
        // Prior session's aborted read still draining: session intent is
        // recorded (streaming==1) and its completion re-issues the read,
        // so report success with a deferred start. Never stack a second
        // AsyncIO on an undrained read.
        IOLockUnlock(iv->stateLock);
        return kIOReturnSuccess;
    }
    kern_return_t ret = nanoIssueReadLocked(iv);
    IOLockUnlock(iv->stateLock);
    return ret;
}

static void nanoStopStreaming(NanoKVMDriver_IVars* iv, bool waitForDrain)
{
    (void)waitForDrain; // drain is event-driven (ReadComplete); never poll
    // Single-abort gate: only the caller that flips streaming 1->0 aborts.
    // A second Abort racing an undelivered first completion, followed by
    // Close, is the fast-relaunch NotOpen wedge (Opus round 12).
    if (__atomic_exchange_n(&iv->streaming, 0u, __ATOMIC_SEQ_CST) != 1) {
        return;
    }
    // Snapshot + retain the pipe under lock: the release path may null
    // and release it concurrently on another queue.
    IOUSBHostPipe* pipe = nullptr;
    IOLockLock(iv->stateLock);
    pipe = iv->bulkInPipe;
    if (pipe) pipe->retain();
    bool inFlight = __atomic_load_n(&iv->readInFlight, __ATOMIC_SEQ_CST) != 0;
    if (pipe && inFlight) {
        iv->abortCount++;
        iv->abortPending = true;  // bundled refill stays suppressed until drain
    }
    IOLockUnlock(iv->stateLock);
    if (pipe && inFlight) {
        pipe->Abort(0, kIOReturnAborted, nullptr);
    }
    if (pipe) pipe->release();
}

// Publish diagnostic counters as registry properties (best-effort observer;
// dext os_log lines are not captured by `log show` on this OS).
static void nanoPublishCounters(NanoKVMDriver* self, NanoKVMDriver_IVars* iv)
{
    OSDictionary* dict = OSDictionary::withCapacity(9);
    if (!dict) return;
    auto put = [&](const char* key, uint64_t value) {
        OSString* k = OSString::withCString(key);
        OSNumber* n = OSNumber::withNumber(value, 64);
        if (k && n) dict->setObject(k, n);
        if (k) k->release();
        if (n) n->release();
    };
    put("NanoClaimPath", iv->claimPath);
    put("NanoOpenRet", (uint64_t)(uint32_t)iv->openRet);
    put("NanoAsyncIOIssued", iv->asyncIOIssued);
    put("NanoLastAsyncIORet", (uint64_t)(uint32_t)iv->lastAsyncIORet);
    put("NanoCompletions", iv->completions);
    put("NanoLastCompletionStatus", (uint64_t)(uint32_t)iv->lastCompletionStatus);
    put("NanoLastCompletionBytes", iv->lastCompletionBytes);
    put("NanoClaimed", __atomic_load_n(&iv->claimed, __ATOMIC_SEQ_CST));
    put("NanoReadInFlight", __atomic_load_n(&iv->readInFlight, __ATOMIC_SEQ_CST));
    put("NanoUseBundled", iv->useBundled ? 1 : 0);
    put("NanoBundleOutstanding", iv->bundleOutstanding);
    put("NanoBundleNextIndex", iv->bundleNextIndex);
    put("NanoBundledLastCount", iv->bundledLastCount);
    put("NanoBundledLastArrayCounts", iv->bundledLastArrayCounts);
    put("NanoBundleOrderBug", iv->bundleOrderBug);
    put("NanoBundleAcctBug", iv->bundleAcctBug);
    put("NanoBundledStage", iv->bundledStage);
    put("NanoBundledLastActual0", iv->bundledLastActual0);
    put("NanoBundledLastActual1", iv->bundledLastActual1);
    put("NanoMaxPayloadSize", iv->maxPayloadSize);
    put("NanoFramesAssembled", iv->framesAssembled);
    put("NanoFrameBytesNow", iv->frameBytes);
    put("NanoBundledDataHash", iv->bundledDataHash);
    put("NanoBundledFirstBytes", iv->bundledFirstBytes);
    put("NanoAbortCount", iv->abortCount);
    put("NanoCloseDeferred", iv->closeDeferredInflight);
    put("NanoSessionGen", iv->sessionGen);
    put("NanoPendingMode", __atomic_load_n(&iv->pendingMode, __ATOMIC_SEQ_CST));
    self->SetProperties(dict);
    dict->release();
}

static kern_return_t nanoBuildModesBlob(NanoKVMDriver_IVars* iv)
{
    if (iv->modesBuffer) return kIOReturnSuccess;
    uint32_t total = 0;
    for (uint8_t i = 0; i < iv->frameDescCount; i++) {
        const UVCFrameDesc& f = iv->frameDescs[i];
        uint32_t n = f.intervalCount ? f.intervalCount : 1;
        total += 12 + n * 4;
    }
    if (total == 0) total = 12;
    kern_return_t ret = iv->interface->CreateIOBuffer(
        kIOMemoryDirectionOutIn, total, &iv->modesBuffer);
    if (ret != kIOReturnSuccess) return ret;
    uint64_t addr = 0, len = 0;
    ret = iv->modesBuffer->Map(0, 0, 0, 0, &addr, &len);
    if (ret != kIOReturnSuccess) {
        iv->modesBuffer->release();
        iv->modesBuffer = nullptr;
        return ret;
    }
    uint8_t* out = reinterpret_cast<uint8_t*>(static_cast<uintptr_t>(addr));
    uint32_t off = 0;
    auto put16 = [&](uint16_t v) {
        out[off++] = (v >> 8) & 0xFF;
        out[off++] = v & 0xFF;
    };
    auto put32 = [&](uint32_t v) {
        out[off++] = (v >> 24) & 0xFF;
        out[off++] = (v >> 16) & 0xFF;
        out[off++] = (v >> 8) & 0xFF;
        out[off++] = v & 0xFF;
    };
    for (uint8_t i = 0; i < iv->frameDescCount; i++) {
        const UVCFrameDesc& f = iv->frameDescs[i];
        uint32_t n = f.intervalCount ? f.intervalCount : 1;
        out[off++] = f.formatIndex;
        out[off++] = f.frameIndex;
        put16(f.width);
        put16(f.height);
        put32(f.defaultInterval);
        out[off++] = f.isMJPEG ? 1 : 0;
        out[off++] = (uint8_t)(n > 255 ? 255 : n);
        for (uint32_t k = 0; k < n && k < 255; k++) {
            put32(f.intervalCount ? f.intervals[k] : f.defaultInterval);
        }
    }
    iv->modesLength = off;
    os_log(OS_LOG_DEFAULT, "NanoKVM: Modes blob %u bytes (%d descs)", iv->modesLength, iv->frameDescCount);
    return kIOReturnSuccess;
}

static void nanoReleaseInterface(NanoKVMDriver* self, NanoKVMDriver_IVars* iv, bool waitForDrain);

static kern_return_t nanoClaimInterface(NanoKVMDriver* self, NanoKVMDriver_IVars* iv)
{
    // New claim cancels any pending deferred release from a prior session.
    __atomic_exchange_n(&iv->releaseDeferred, 0u, __ATOMIC_SEQ_CST);
    if (__atomic_load_n(&iv->claimed, __ATOMIC_SEQ_CST) != 0) {
        if (iv->bulkInPipe && iv->interfaceOpen) {
            iv->claimPath = 1;
            return kIOReturnSuccess;
        }
        return kIOReturnBusy;
    }
    iv->claimPath = 0;
    if (!iv->interfaceProvider) return kIOReturnError;

    if (!iv->interface) {
        iv->interface = OSDynamicCast(IOUSBHostInterface, iv->interfaceProvider);
        if (!iv->interface) return kIOReturnError;
        iv->interface->retain();
    }

    kern_return_t ret = kIOReturnSuccess;
    if (!iv->interfaceOpen) {
        ret = iv->interface->Open(self, 0, nullptr);
        iv->openRet = ret;
        // Bounded retry (round 12): a just-closed interface can lag in the
        // kernel; ~1 s of retries covers the fast-relaunch window.
        for (int attempt = 1;
             (ret == kIOReturnNotOpen || ret == kIOReturnExclusiveAccess) && attempt < 5;
             attempt++) {
            os_log(OS_LOG_DEFAULT, "NanoKVM: Open() 0x%x, retry %d/5", ret, attempt);
            IOSleep(200);
            ret = iv->interface->Open(self, 0, nullptr);
            iv->openRet = ret;
        }
        if (ret != kIOReturnSuccess) {
            os_log(OS_LOG_DEFAULT, "NanoKVM: Open() failed: 0x%x", ret);
            // v15: contention (UVCAssistant holds the interface in fallback
            // mode) is NOT a wedge — report NotReady so the app retries
            // StartCapture without selector-5 recovery (which terminated
            // this service permanently). Device mode keeps its retained
            // VS ref for the next attempt; interface mode re-derives.
            if (!iv->deviceMode) {
                iv->interface->release();
                iv->interface = nullptr;
            }
            if (ret == kIOReturnNotOpen || ret == kIOReturnExclusiveAccess) {
                return kIOReturnNotReady;
            }
            return ret;
        }
        iv->interfaceOpen = true;
    }
    iv->frameDescCount = 0;
    iv->bulkInAddress = 0;

    // Cache the descriptor for the process lifetime: this SDK's lib
    // exports no free for CopyConfigurationDescriptor results, and
    // re-copying per claim leaked. Descriptors are immutable per
    // device; a replug restarts the dext process.
    if (!iv->cachedConfigDesc) {
        iv->cachedConfigDesc = iv->interface->CopyConfigurationDescriptor();
    }
    bool parsed = iv->cachedConfigDesc && parseDescriptors(iv->cachedConfigDesc, iv);
    if (!parsed) {
        os_log(OS_LOG_DEFAULT, "NanoKVM: No VS interface or Bulk IN endpoint found");
        nanoReleaseInterface(self, iv, false);
        return kIOReturnNotFound;
    }
    os_log(OS_LOG_DEFAULT, "NanoKVM: %d frame descs, bulk IN 0x%02x alt %d",
           iv->frameDescCount, iv->bulkInAddress, iv->bulkInAltSetting);

    if (iv->bulkInAltSetting != 0) {
        ret = iv->interface->SelectAlternateSetting(iv->bulkInAltSetting);
        if (ret != kIOReturnSuccess) {
            os_log(OS_LOG_DEFAULT, "NanoKVM: SelectAlternateSetting(%d) failed: 0x%x (continuing)",
                   iv->bulkInAltSetting, ret);
        }
    }

    ret = iv->interface->CopyPipe(iv->bulkInAddress, &iv->bulkInPipe);
    if (ret != kIOReturnSuccess) {
        os_log(OS_LOG_DEFAULT, "NanoKVM: CopyPipe(0x%02x) failed: 0x%x", iv->bulkInAddress, ret);
        nanoReleaseInterface(self, iv, false);
        return ret;
    }
    ret = iv->bulkInPipe->ClearStall(true);
    if (ret != kIOReturnSuccess) {
        os_log(OS_LOG_DEFAULT, "NanoKVM: ClearStall failed: 0x%x (continuing)", ret);
    }

    if (!iv->controlBuffer) {
        ret = IOBufferMemoryDescriptor::Create(
            kIOMemoryDirectionOutIn, kControlBufferSize, 0, &iv->controlBuffer);
        if (ret == kIOReturnSuccess) {
            uint64_t addr = 0, len = 0;
            ret = iv->controlBuffer->Map(0, 0, 0, 0, &addr, &len);
            if (ret == kIOReturnSuccess) iv->controlBufferAddr = addr;
        }
        if (ret != kIOReturnSuccess) {
            os_log(OS_LOG_DEFAULT, "NanoKVM: Control buffer failed: 0x%x", ret);
            nanoReleaseInterface(self, iv, false);
            return ret;
        }
    }

    ret = negotiateUVC(iv);
    if (ret != kIOReturnSuccess) {
        os_log(OS_LOG_DEFAULT, "NanoKVM: UVC negotiation failed: 0x%x", ret);
        nanoReleaseInterface(self, iv, false);
        return ret;
    }

    // Fresh claim: reset payload/frame assembly and error state so a
    // previous session's partial frame cannot prepend the next session.
    IOLockLock(iv->stateLock);
    iv->tailLength = 0;
    iv->frameBytes = 0;
    iv->haveFID = false;
    iv->frameOverflow = false;
    nanoDedupInvalidate(iv);
    iv->consecutiveReadErrors = 0;
    iv->bundleNextIndex = 0;
    iv->bundleOutstanding = 0;
    iv->abortPending = false;
    iv->stallRecovery = false;
    IOLockUnlock(iv->stateLock);

    if (!iv->readBuffer) {
        ret = iv->interface->CreateIOBuffer(kIOMemoryDirectionIn, kReadBufferSize, &iv->readBuffer);
        if (ret == kIOReturnSuccess) {
            uint64_t addr = 0, len = 0;
            ret = iv->readBuffer->Map(0, 0, 0, 0, &addr, &len);
            if (ret == kIOReturnSuccess) iv->readBufferAddr = addr;
        }
        if (ret != kIOReturnSuccess) {
            os_log(OS_LOG_DEFAULT, "NanoKVM: Read buffer failed: 0x%x", ret);
            nanoReleaseInterface(self, iv, false);
            return ret;
        }
    }

    // AsyncIOBundled ring (Opus-43). Descriptors are created once; the
    // ring itself is bound to the pipe object, so it is (re)created
    // whenever the pipe identity changed since the last claim. Any
    // failure leaves useBundled=false and the single-read path runs.
    if (!iv->readRing[0]) {
        kern_return_t rret = kIOReturnSuccess;
        for (uint32_t i = 0; i < kRingSize && rret == kIOReturnSuccess; i++) {
            rret = iv->interface->CreateIOBuffer(kIOMemoryDirectionIn,
                    kReadBufferSize, &iv->readRing[i]);
            if (rret == kIOReturnSuccess) {
                uint64_t a = 0, l = 0;
                rret = iv->readRing[i]->Map(0, 0, 0, 0, &a, &l);
                if (rret == kIOReturnSuccess) iv->readRingAddr[i] = a;
            }
        }
        if (rret != kIOReturnSuccess) {
            os_log(OS_LOG_DEFAULT, "NanoKVM: Bundled ring buffers failed: 0x%x (single-read fallback)", rret);
        }
    }
    if (iv->readRing[0] && iv->bulkInPipe &&
        (iv->ringPipe != iv->bulkInPipe || !iv->useBundled)) {
        kern_return_t rret = iv->bulkInPipe->CreateMemoryDescriptorRing(kRingSize);
        if (rret == kIOReturnSuccess) {
            for (uint32_t i = 0; i < kRingSize; i++) {
                rret = iv->bulkInPipe->SetMemoryDescriptor(iv->readRing[i], i);
                if (rret != kIOReturnSuccess) break;
            }
        }
        if (rret == kIOReturnSuccess) {
            // No retain: the pipe is released at claim teardown as
            // before; a reallocated pipe at the same address would
            // fail AsyncIOBundled loudly (dead-chain error), never
            // silently corrupt — and the claim path re-runs this
            // setup whenever the pointer differs.
            iv->ringPipe = iv->bulkInPipe;
            iv->useBundled = true;
            os_log(OS_LOG_DEFAULT, "NanoKVM: Bundled ring ready (16x1MB, target 8)");
        } else {
            os_log(OS_LOG_DEFAULT, "NanoKVM: Bundled ring setup failed: 0x%x (single-read fallback)", rret);
            iv->useBundled = false;
        }
    }

    if (!iv->frameBuffers[0]) {
        uint64_t want = 0;
        for (uint8_t i = 0; i < iv->frameDescCount; i++) {
            const UVCFrameDesc& f = iv->frameDescs[i];
            uint64_t need = f.isMJPEG ? f.maxFrameSize
                : (uint64_t)f.width * f.height * 2;
            if (need > want) want = need;
        }
        if (want < 1024 * 1024) want = 1024 * 1024;
        if (want > 16ull * 1024 * 1024) want = 16ull * 1024 * 1024;
        iv->frameBufferCap = (uint32_t)want;
        for (int i = 0; i < 2; i++) {
            ret = iv->interface->CreateIOBuffer(
                kIOMemoryDirectionOutIn, iv->frameBufferCap, &iv->frameBuffers[i]);
            if (ret == kIOReturnSuccess) {
                uint64_t faddr = 0, flen = 0;
                ret = iv->frameBuffers[i]->Map(0, 0, 0, 0, &faddr, &flen);
                if (ret == kIOReturnSuccess) iv->frameBufferAddrs[i] = faddr;
            }
            if (ret != kIOReturnSuccess) {
                os_log(OS_LOG_DEFAULT, "NanoKVM: Frame buffer %d failed: 0x%x", i, ret);
                nanoReleaseInterface(self, iv, false);
                return ret;
            }
        }
        nanoDedupInvalidate(iv);
        os_log(OS_LOG_DEFAULT, "NanoKVM: Frame buffers ready cap=%u (2x)", iv->frameBufferCap);
    }

    ret = nanoBuildModesBlob(iv);
    if (ret != kIOReturnSuccess) {
        os_log(OS_LOG_DEFAULT, "NanoKVM: Modes blob failed: 0x%x (continuing)", ret);
    }

    if (!iv->readCompleteAction) {
        ret = self->CreateActionReadComplete(0, &iv->readCompleteAction);
        if (ret != kIOReturnSuccess) {
            os_log(OS_LOG_DEFAULT, "NanoKVM: CreateActionReadComplete failed: 0x%x", ret);
            nanoReleaseInterface(self, iv, false);
            return ret;
        }
    }

    if (iv->useBundled && !iv->bundledAction) {
        ret = self->CreateActionBundledReadComplete(0, &iv->bundledAction);
        if (ret != kIOReturnSuccess) {
            os_log(OS_LOG_DEFAULT, "NanoKVM: CreateActionBundledReadComplete failed: 0x%x (single-read fallback)", ret);
            iv->useBundled = false;
        }
    }

    __atomic_store_n(&iv->claimed, 1u, __ATOMIC_SEQ_CST);
    iv->readCount = 0;
    ret = nanoStartStreaming(iv);
    if (ret != kIOReturnSuccess) {
        os_log(OS_LOG_DEFAULT, "NanoKVM: First AsyncIO failed: 0x%x", ret);
        __atomic_store_n(&iv->claimed, 0u, __ATOMIC_SEQ_CST);
        nanoReleaseInterface(self, iv, false);
        nanoPublishCounters(self, iv);
        return ret;
    }
    nanoPublishCounters(self, iv);
    os_log(OS_LOG_DEFAULT, "NanoKVM: Claimed — %dx%d %s, streaming",
           iv->negotiatedWidth, iv->negotiatedHeight,
           iv->isUncompressed ? "YUY2" : "MJPEG");
    return kIOReturnSuccess;
}

static void nanoReleaseInterfaceNow(NanoKVMDriver* self, NanoKVMDriver_IVars* iv, bool force)
{
    // Serialize the close against claim/open: ExternalMethod and completion
    // queues may differ, and a CAS-winning close must not race a new claim.
    IOLockLock(iv->stateLock);
    if (__atomic_load_n(&iv->claimed, __ATOMIC_SEQ_CST) == 0 &&
        !iv->interfaceOpen && !iv->bulkInPipe && !iv->interface) {
        IOLockUnlock(iv->stateLock);
        return; // idempotent: already released (cleanup paths with
                // claimed==0 but an open interface still close below)
    }
    if (!force && __atomic_load_n(&iv->readInFlight, __ATOMIC_SEQ_CST) != 0) {
        // Hard rule (round 12): never Close/release the pipe while a read
        // completion is outstanding — that wedges re-Open (NotOpen) until
        // Terminate. The CAS decides who closes, never whether it is safe.
        // Re-arm the deferred flag; the completion performs the close.
        iv->closeDeferredInflight++;
        __atomic_store_n(&iv->releaseDeferred, 1u, __ATOMIC_SEQ_CST);
        os_log(OS_LOG_DEFAULT, "NanoKVM: close deferred, read in flight (%u)",
               iv->closeDeferredInflight);
        IOLockUnlock(iv->stateLock);
        return;
    }
    if (iv->interfaceOpen && iv->interface) {
        iv->interface->Close(self, 0);
    }
    iv->interfaceOpen = false;
    if (iv->bulkInPipe) {
        iv->bulkInPipe->release();
        iv->bulkInPipe = nullptr;
    }
    if (iv->interface && !iv->deviceMode) {
        // Device mode: keep the retained VS nub (already Closed above) so
        // the next claim re-Opens it; the device stays configured and its
        // interfaces stay unpublished for this service's lifetime.
        iv->interface->release();
        iv->interface = nullptr;
    }
    __atomic_store_n(&iv->claimed, 0u, __ATOMIC_SEQ_CST);
    __atomic_store_n(&iv->releaseDeferred, 0u, __ATOMIC_SEQ_CST);
    __atomic_store_n(&iv->pendingMode, 0u, __ATOMIC_SEQ_CST);
    iv->tailLength = 0;
    IOLockUnlock(iv->stateLock);
    nanoPublishCounters(self, iv);
}

static void nanoReleaseInterface(NanoKVMDriver* self, NanoKVMDriver_IVars* iv, bool waitForDrain)
{
    // Never blocking-poll for drain here: this path can run on the same
    // queue that delivers ReadComplete, so the completion would never land
    // and the interface stayed claimed forever (observed: helper exclusive
    // failures for minutes after app death). Abort now; the close completes
    // event-driven from ReadComplete via nanoRetryDeferredRelease.
    (void)waitForDrain;
    nanoStopStreaming(iv, false);
    // Publish intent BEFORE rechecking drain (lost-wakeup guard): a
    // completion landing between the check and the store must still see
    // the flag. Single winner closes via CAS 1->0.
    __atomic_store_n(&iv->releaseDeferred, 1u, __ATOMIC_SEQ_CST);
    if (__atomic_load_n(&iv->readInFlight, __ATOMIC_SEQ_CST) == 0) {
        uint32_t expected = 1;
        if (__atomic_compare_exchange_n(&iv->releaseDeferred, &expected, 0u, false,
                                        __ATOMIC_SEQ_CST, __ATOMIC_SEQ_CST)) {
            nanoReleaseInterfaceNow(self, iv, false);
        }
    }
}

static void nanoRetryDeferredRelease(NanoKVMDriver* self, NanoKVMDriver_IVars* iv)
{
    // readInFlight is cleared at every ReadComplete exit before retry.
    if (__atomic_load_n(&iv->streaming, __ATOMIC_SEQ_CST) != 0) return;
    if (__atomic_load_n(&iv->readInFlight, __ATOMIC_SEQ_CST) != 0) return;
    uint32_t expected = 1;
    if (__atomic_compare_exchange_n(&iv->releaseDeferred, &expected, 0u, false,
                                    __ATOMIC_SEQ_CST, __ATOMIC_SEQ_CST)) {
        nanoReleaseInterfaceNow(self, iv, false);
    }
}

static kern_return_t nanoApplyMode(NanoKVMDriver_IVars* iv)
{
    kern_return_t ret = negotiateUVC(iv);
    if (ret != kIOReturnSuccess) {
        iv->desiredFormatIndex = 0;
        iv->desiredFrameIndex = 0;
        iv->desiredInterval = 0;
        ret = negotiateUVC(iv);
        if (ret != kIOReturnSuccess) return ret;
    }
    return nanoStartStreaming(iv);
}

static kern_return_t nanoChangeMode(NanoKVMDriver* self, NanoKVMDriver_IVars* iv,
                                    uint8_t fmt, uint8_t frm, uint32_t interval)
{
    (void)self;
    nanoStopStreaming(iv, false);
    nanoDedupInvalidate(iv);
    iv->desiredFormatIndex = fmt;
    iv->desiredFrameIndex = frm;
    iv->desiredInterval = interval;
    // Store-then-check (mirror of the release protocol): the abort
    // completion may run between check and store and miss a flag set
    // afterwards. Storing first guarantees exactly one applier — this
    // call when nothing is in flight, else the completion.
    __atomic_store_n(&iv->pendingMode, 1u, __ATOMIC_SEQ_CST);
    if (__atomic_load_n(&iv->readInFlight, __ATOMIC_SEQ_CST) == 0 &&
        __atomic_exchange_n(&iv->pendingMode, 0u, __ATOMIC_SEQ_CST) == 1) {
        return nanoApplyMode(iv);
    }
    return kIOReturnSuccess;
}

static kern_return_t nanoStartCapture(NanoKVMDriver* self, NanoKVMDriver_IVars* iv,
                                      uint8_t fmt, uint8_t frm, uint32_t interval)
{
    if (__atomic_load_n(&iv->claimed, __ATOMIC_SEQ_CST) == 0) {
        // v15 mode-drift fix: preset the requested mode BEFORE first claim
        // so nanoClaimInterface's negotiation uses it directly. Previously
        // first claim negotiated the 1080p default, then ChangeMode for
        // the requested mode deferred behind the just-issued read — which
        // never completes when the device isn't sending at the default
        // mode, wedging the stream at seq=0 until dext restart.
        if (fmt != 0) {
            iv->desiredFormatIndex = fmt;
            iv->desiredFrameIndex = frm;
            iv->desiredInterval = interval;
        }
        kern_return_t ret = nanoClaimInterface(self, iv);
        if (ret != kIOReturnSuccess) return ret;
    }
    bool streaming = __atomic_load_n(&iv->streaming, __ATOMIC_SEQ_CST) != 0;
    if (fmt == 0) {
        return streaming ? kIOReturnSuccess : nanoStartStreaming(iv);
    }
    if (fmt == iv->negotiatedFormatIndex &&
        (frm == 0 || frm == iv->negotiatedFrameIndex)) {
        return streaming ? kIOReturnSuccess : nanoStartStreaming(iv);
    }
    return nanoChangeMode(self, iv, fmt, frm, interval);
}

// ---------------------------------------------------------------------------
// ReadComplete — async bulk read callback, chains next read
// ---------------------------------------------------------------------------

void IMPL(NanoKVMDriver, ReadComplete)
{
    // readInFlight stays 1 until the buffer is consumed (success path
    // clears it under lock at chain time) so a concurrent start/mode
    // change cannot issue AsyncIO into the buffer mid-parse.
    ivars->completions++;
    ivars->lastCompletionStatus = status;
    ivars->lastCompletionBytes = actualByteCount;
    ivars->perfReads++;
    ivars->perfReadBytes += actualByteCount;
    {
        // 1 Hz perf log (Opus-37 counters; rates are per >=1s window).
        static uint64_t sPerfIntervalMach = 0;
        if (sPerfIntervalMach == 0) {
            mach_timebase_info_data_t tb{};
            mach_timebase_info(&tb);
            sPerfIntervalMach = (1000000000ull * tb.denom) / tb.numer;
        }
        uint64_t nowM = mach_absolute_time();
        if (ivars->perfT0Mach == 0) {
            ivars->perfT0Mach = nowM;
        } else if (nowM - ivars->perfT0Mach >= sPerfIntervalMach) {
            os_log(OS_LOG_DEFAULT, "perf r/s=%llu B/read=%llu pl/s=%llu split/s=%llu fr/s=%llu dup/s=%llu ptsChg/s=%llu drain=%d",
                   ivars->perfReads,
                   ivars->perfReads ? ivars->perfReadBytes / ivars->perfReads : 0,
                   ivars->perfPayloads, ivars->perfSplitTails, ivars->perfFrames,
                   ivars->perfDups, ivars->perfPTSChanges,
                   ivars->drainOnly ? 1 : 0);
            ivars->perfReads = ivars->perfReadBytes = ivars->perfPayloads = 0;
            ivars->perfSplitTails = ivars->perfFrames = ivars->perfDups = ivars->perfPTSChanges = 0;
            ivars->perfT0Mach = nowM;
        }
    }
    {
        // Time-throttled counter publish (<=4 Hz): per-completion dict allocs
        // + SetProperties RPCs are pure overhead at streaming rates.
        static uint64_t sPublishIntervalMach = 0;
        if (sPublishIntervalMach == 0) {
            mach_timebase_info_data_t tb{};
            mach_timebase_info(&tb);
            sPublishIntervalMach = (250000000ull * tb.numer) / tb.denom;
        }
        uint64_t nowMach = mach_absolute_time();
        if (nowMach - ivars->lastPublishMach >= sPublishIntervalMach) {
            ivars->lastPublishMach = nowMach;
            nanoPublishCounters(this, ivars);
        }
    }
    if (status != kIOReturnSuccess) {
        if (status == kIOReturnAborted) {
            __atomic_store_n(&ivars->readInFlight, 0u, __ATOMIC_SEQ_CST);
            os_log(OS_LOG_DEFAULT, "NanoKVM: Read aborted (gen %u, aborts %u)",
                   ivars->sessionGen, ivars->abortCount);
            // readInFlight was cleared at entry: this completion is the
            // drain point for whatever was deferred behind the abort.
            if (__atomic_exchange_n(&ivars->pendingMode, 0u, __ATOMIC_SEQ_CST) == 1 &&
                __atomic_load_n(&ivars->claimed, __ATOMIC_SEQ_CST) != 0) {
                kern_return_t mr = nanoApplyMode(ivars);
                if (mr != kIOReturnSuccess) {
                    os_log(OS_LOG_DEFAULT, "NanoKVM: deferred mode apply failed: 0x%x", mr);
                }
            } else if (__atomic_load_n(&ivars->streaming, __ATOMIC_SEQ_CST) != 0) {
                // H3 (round 12): abort landed in a newer session whose
                // start was deferred behind this read. Re-issue instead
                // of leaving a dead read chain.
                IOLockLock(ivars->stateLock);
                nanoIssueReadLocked(ivars);
                IOLockUnlock(ivars->stateLock);
            }
            nanoRetryDeferredRelease(this, ivars);
            nanoPublishCounters(this, ivars); // terminal publish: bypass throttle
            return;
        }
        os_log(OS_LOG_DEFAULT, "NanoKVM: Read error: 0x%x", status);
        __atomic_store_n(&ivars->readInFlight, 0u, __ATOMIC_SEQ_CST);
        nanoRetryDeferredRelease(this, ivars);
        if (status == kIOReturnNoDevice || status == kIOReturnNotAttached ||
            status == kIOReturnOffline) {
            // Device gone: stop instead of spinning completions.
            __atomic_store_n(&ivars->streaming, 0u, __ATOMIC_SEQ_CST);
            return;
        }
        if (ivars->bulkInPipe) {
            ivars->bulkInPipe->ClearStall(true);
        }
        if (++ivars->consecutiveReadErrors > 8) {
            os_log(OS_LOG_DEFAULT, "NanoKVM: %u consecutive read errors — stopping",
                   ivars->consecutiveReadErrors);
            __atomic_store_n(&ivars->streaming, 0u, __ATOMIC_SEQ_CST);
            return;
        }
        // Retry on transient errors
        IOLockLock(ivars->stateLock);
        if (__atomic_load_n(&ivars->streaming, __ATOMIC_SEQ_CST) != 0) {
            nanoIssueReadLocked(ivars);
        }
        IOLockUnlock(ivars->stateLock);
        return;
    }

    if (__atomic_load_n(&ivars->streaming, __ATOMIC_SEQ_CST) == 0) {
        __atomic_store_n(&ivars->readInFlight, 0u, __ATOMIC_SEQ_CST);
        nanoRetryDeferredRelease(this, ivars);
        return;
    }

    ivars->readCount++;

    // Periodic logging (first 5, then every 1000)
    if (ivars->readCount <= 5 || ivars->readCount % 1000 == 0) {
        const uint8_t* data = reinterpret_cast<const uint8_t*>(ivars->readBufferAddr);
        uint8_t hdrLen = (actualByteCount >= 1) ? data[0] : 0;
        uint8_t bfh    = (actualByteCount >= 2) ? data[1] : 0;
        os_log(OS_LOG_DEFAULT,
               "NanoKVM: Read #%llu: %u bytes hdr=[%u 0x%02x]",
               ivars->readCount, actualByteCount, hdrLen, bfh);
    }

    // Phase 3: assemble frames from UVC payloads into double buffers
    if (ivars->frameBufferAddrs[0] != 0) {
        processReadBuffer(ivars,
            reinterpret_cast<const uint8_t*>(static_cast<uintptr_t>(ivars->readBufferAddr)),
            actualByteCount);
    }

    // Chain next read (buffer consumed above: safe to clear + reissue
    // atomically under the lock)
    IOLockLock(ivars->stateLock);
    __atomic_store_n(&ivars->readInFlight, 0u, __ATOMIC_SEQ_CST);
    ivars->consecutiveReadErrors = 0;
    if (__atomic_load_n(&ivars->streaming, __ATOMIC_SEQ_CST) != 0) {
        kern_return_t ret = nanoIssueReadLocked(ivars);
        if (ret != kIOReturnSuccess) {
            os_log(OS_LOG_DEFAULT, "NanoKVM: Chain AsyncIO failed: 0x%x", ret);
        }
    }
    IOLockUnlock(ivars->stateLock);
    nanoRetryDeferredRelease(this, ivars);
}

// ---------------------------------------------------------------------------
// BundledReadComplete — AsyncIOBundled completion (Opus-43). Parses each
// completed transfer in ring order, then refills under stateLock.
// Terminal abort handling fires only once the ring fully drains
// (bundleOutstanding==0); refill is suppressed while an abort is
// pending so a mode change cannot livelock behind its own abort.
// ---------------------------------------------------------------------------

void IMPL(NanoKVMDriver, BundledReadComplete)
{
    ivars->bundledStage = 1;
    ivars->completions++;
    // Trust ioCompletionCount (kernel contract). The array-count params
    // are NOT clamped against: v20 did so and wedged at one zero-byte
    // completion with issued=1 — the counts evidently do not mean
    // "valid entries in this callback".
    uint32_t count = ioCompletionCount;
    if (count > kIOUSBHostPipeBundlingMax) count = kIOUSBHostPipeBundlingMax;
    ivars->bundledLastCount = count;
    ivars->bundledLastArrayCounts = ((uint64_t)(uint32_t)actualByteCountArrayCount << 32) |
                                    (uint32_t)statusArrayCount;
    ivars->bundleHist[count >= 5 ? 4 : (count > 0 ? count - 1 : 4)]++;

    {
        // 1 Hz perf log (same counters as ReadComplete + bundle stats).
        static uint64_t sPerfIntervalMach = 0;
        if (sPerfIntervalMach == 0) {
            mach_timebase_info_data_t tb{};
            mach_timebase_info(&tb);
            sPerfIntervalMach = (1000000000ull * tb.denom) / tb.numer;
        }
        uint64_t nowM = mach_absolute_time();
        if (ivars->perfT0Mach == 0) {
            ivars->perfT0Mach = nowM;
        } else if (nowM - ivars->perfT0Mach >= sPerfIntervalMach) {
            os_log(OS_LOG_DEFAULT, "perf r/s=%llu B/read=%llu pl/s=%llu split/s=%llu fr/s=%llu dup/s=%llu ptsChg/s=%llu drain=%d hist=%llu/%llu/%llu/%llu/%llu ob=%llu ab=%llu out=%u",
                   ivars->perfReads,
                   ivars->perfReads ? ivars->perfReadBytes / ivars->perfReads : 0,
                   ivars->perfPayloads, ivars->perfSplitTails, ivars->perfFrames,
                   ivars->perfDups, ivars->perfPTSChanges,
                   ivars->drainOnly ? 1 : 0,
                   ivars->bundleHist[0], ivars->bundleHist[1], ivars->bundleHist[2],
                   ivars->bundleHist[3], ivars->bundleHist[4],
                   ivars->bundleOrderBug, ivars->bundleAcctBug,
                   ivars->bundleOutstanding);
            ivars->perfReads = ivars->perfReadBytes = ivars->perfPayloads = 0;
            ivars->perfSplitTails = ivars->perfFrames = ivars->perfDups = ivars->perfPTSChanges = 0;
            ivars->bundleHist[0] = ivars->bundleHist[1] = ivars->bundleHist[2] = 0;
            ivars->bundleHist[3] = ivars->bundleHist[4] = 0;
            ivars->perfT0Mach = nowM;
        }
    }
    {
        // Time-throttled counter publish (<=4 Hz), as in ReadComplete.
        static uint64_t sPublishIntervalMach = 0;
        if (sPublishIntervalMach == 0) {
            mach_timebase_info_data_t tb{};
            mach_timebase_info(&tb);
            sPublishIntervalMach = (250000000ull * tb.numer) / tb.denom;
        }
        uint64_t nowMach = mach_absolute_time();
        if (nowMach - ivars->lastPublishMach >= sPublishIntervalMach) {
            ivars->lastPublishMach = nowMach;
            nanoPublishCounters(this, ivars);
        }
    }

    bool anySuccess = false, anyAbort = false, anyGone = false, anyErr = false;
    if (count >= 1) ivars->bundledLastActual0 = actualByteCountArray[0];
    if (count >= 2) ivars->bundledLastActual1 = actualByteCountArray[1];
    if (count >= 1 && statusArray[0] == kIOReturnSuccess &&
        actualByteCountArray[0] > 0) {
        const uint8_t* d0 = reinterpret_cast<const uint8_t*>(
            static_cast<uintptr_t>(ivars->readRingAddr[ioCompletionIndex % kRingSize]));
        uint64_t h = 1469598103934665603ull;
        uint32_t hn = actualByteCountArray[0] < 64 ? actualByteCountArray[0] : 64;
        for (uint32_t i = 0; i < hn; i++) { h ^= d0[i]; h *= 1099511628211ull; }
        ivars->bundledDataHash = h;
        uint64_t fb = 0;
        uint32_t fn = actualByteCountArray[0] < 8 ? actualByteCountArray[0] : 8;
        for (uint32_t i = 0; i < fn; i++) fb |= (uint64_t)d0[i] << (8 * i);
        ivars->bundledFirstBytes = fb;
    }
    for (uint32_t i = 0; i < count; i++) {
        uint32_t idx = (ioCompletionIndex + i) % kRingSize;
        kern_return_t st = statusArray[i];
        ivars->perfReads++;
        if (st == kIOReturnSuccess) {
            anySuccess = true;
            uint32_t nbytes = actualByteCountArray[i];
            if (nbytes > kReadBufferSize) nbytes = kReadBufferSize;
            ivars->perfReadBytes += nbytes;
            ivars->lastCompletionStatus = st;
            ivars->lastCompletionBytes = nbytes;
            if (__atomic_load_n(&ivars->streaming, __ATOMIC_SEQ_CST) != 0) {
                ivars->readCount++;
                if (ivars->readCount <= 5 || ivars->readCount % 1000 == 0) {
                    const uint8_t* data = reinterpret_cast<const uint8_t*>(
                        static_cast<uintptr_t>(ivars->readRingAddr[idx]));
                    uint8_t hdrLen = (nbytes >= 1) ? data[0] : 0;
                    uint8_t bfh = (nbytes >= 2) ? data[1] : 0;
                    os_log(OS_LOG_DEFAULT,
                           "NanoKVM: Read #%llu: %u bytes hdr=[%u 0x%02x] (bundled)",
                           ivars->readCount, nbytes, hdrLen, bfh);
                }
                if (ivars->frameBufferAddrs[0] != 0) {
                    processReadBuffer(ivars,
                        reinterpret_cast<const uint8_t*>(
                            static_cast<uintptr_t>(ivars->readRingAddr[idx])),
                        nbytes);
                }
            }
        } else if (st == kIOReturnAborted) {
            anyAbort = true;
        } else if (st == kIOReturnNoDevice || st == kIOReturnNotAttached ||
                   st == kIOReturnOffline) {
            anyGone = true;
            os_log(OS_LOG_DEFAULT, "NanoKVM: Bundled read device gone: 0x%x", st);
        } else {
            anyErr = true;
            os_log(OS_LOG_DEFAULT, "NanoKVM: Bundled read error: 0x%x", st);
        }
    }
    ivars->bundledStage = 2;
    if (anyAbort) {
        os_log(OS_LOG_DEFAULT, "NanoKVM: Bundled read aborted (gen %u, aborts %u) count=%u",
               ivars->sessionGen, ivars->abortCount, count);
    }

    bool doModeApply = false, doDeferred = false;
    IOLockLock(ivars->stateLock);
    if (ivars->bundleOutstanding > 0 &&
        ioCompletionIndex != (ivars->bundleNextIndex + kRingSize -
                              ivars->bundleOutstanding) % kRingSize) {
        ivars->bundleOrderBug++;
    }
    if (count > ivars->bundleOutstanding) {
        ivars->bundleAcctBug++;
        ivars->bundleOutstanding = 0;
    } else {
        ivars->bundleOutstanding -= count;
    }
    if (anySuccess) {
        ivars->consecutiveReadErrors = 0;
        ivars->stallRecovery = false;
    }
    bool streamingNow = __atomic_load_n(&ivars->streaming, __ATOMIC_SEQ_CST) != 0;
    if (anyGone) {
        __atomic_store_n(&ivars->streaming, 0u, __ATOMIC_SEQ_CST);
        streamingNow = false;
    } else if (anyErr && !anySuccess) {
        // One ClearStall per stall episode; every error batch counts
        // toward the give-up limit so a persistent stall cannot spin.
        if (!ivars->stallRecovery) {
            ivars->stallRecovery = true;
            if (streamingNow && ivars->bulkInPipe) {
                ivars->bulkInPipe->ClearStall(true);
            }
        }
        if (++ivars->consecutiveReadErrors > 8) {
            os_log(OS_LOG_DEFAULT, "%u consecutive bundled read errors — stopping",
                   ivars->consecutiveReadErrors);
            __atomic_store_n(&ivars->streaming, 0u, __ATOMIC_SEQ_CST);
            streamingNow = false;
        }
    }
    if (ivars->bundleOutstanding == 0 &&
        (anyAbort || ivars->abortPending || !streamingNow)) {
        ivars->abortPending = false;
        __atomic_store_n(&ivars->readInFlight, 0u, __ATOMIC_SEQ_CST);
        if (__atomic_exchange_n(&ivars->pendingMode, 0u, __ATOMIC_SEQ_CST) == 1 &&
            __atomic_load_n(&ivars->claimed, __ATOMIC_SEQ_CST) != 0) {
            doModeApply = true;
        } else if (streamingNow) {
            nanoIssueBundledLocked(ivars);
        }
        doDeferred = true;
    } else if (streamingNow && !anyAbort && !ivars->abortPending &&
               __atomic_load_n(&ivars->pendingMode, __ATOMIC_SEQ_CST) == 0) {
        nanoIssueBundledLocked(ivars);
    }
    __atomic_store_n(&ivars->readInFlight,
                     ivars->bundleOutstanding ? 1u : 0u, __ATOMIC_SEQ_CST);
    IOLockUnlock(ivars->stateLock);
    ivars->bundledStage = 3;

    if (doModeApply) {
        kern_return_t mr = nanoApplyMode(ivars);
        if (mr != kIOReturnSuccess) {
            os_log(OS_LOG_DEFAULT, "NanoKVM: deferred mode apply failed: 0x%x", mr);
        }
    }
    if (doDeferred) {
        nanoRetryDeferredRelease(this, ivars);
        nanoPublishCounters(this, ivars);
    }
    ivars->bundledStage = 4;
}

// ---------------------------------------------------------------------------
// Stop
// ---------------------------------------------------------------------------

kern_return_t IMPL(NanoKVMDriver, Stop)
{
    os_log(OS_LOG_DEFAULT, "NanoKVM: Stop()");

    // Driver-queue teardown: flag + abort only, never wait synchronously
    // for a completion queued behind this Stop (would stall).
    nanoReleaseInterface(this, ivars, false);
    // Teardown must not leave the interface claimed behind a lost
    // completion (surprise removal mid-abort): close unconditionally.
    if (__atomic_load_n(&ivars->claimed, __ATOMIC_SEQ_CST) != 0 ||
        __atomic_load_n(&ivars->releaseDeferred, __ATOMIC_SEQ_CST) != 0) {
        nanoReleaseInterfaceNow(this, ivars, true); // force: terminating
    }

    if (ivars->interfaceProvider) {
        ivars->interfaceProvider->release();
        ivars->interfaceProvider = nullptr;
    }

    if (ivars->deviceMode && ivars->usbDevice) {
        // Hand the device back publishable so composite/UVC can match it
        // after app-initiated release (selector 5 -> Terminate). Best
        // effort: if republish fails the device idles until re-enumeration.
        if (ivars->interface) {
            ivars->interface->release();
            ivars->interface = nullptr;
        }
        nanoDeviceModeCleanup(this, ivars, true);
        ivars->deviceMode = false;
    }

    return Stop(provider, SUPERDISPATCH);
}

// ---------------------------------------------------------------------------
// free
// ---------------------------------------------------------------------------

void NanoKVMDriver::free()
{
    os_log(OS_LOG_DEFAULT, "NanoKVM: free()");

    if (ivars) {
        // Close interface if Start failed partway (Stop wasn't called)
        if (ivars->interfaceOpen && ivars->interface) {
            ivars->interface->Close(this, 0);
        }
        if (ivars->usbDevice) {
            if (ivars->deviceMode && ivars->interface) {
                ivars->interface->release();
                ivars->interface = nullptr;
            }
            nanoDeviceModeCleanup(this, ivars, ivars->deviceMode);
            ivars->deviceMode = false;
        }

        if (ivars->readCompleteAction) {
            ivars->readCompleteAction->release();
        }
        for (int i = 0; i < 2; i++) {
            if (ivars->frameBuffers[i]) {
                ivars->frameBuffers[i]->release();
            }
        }
        if (ivars->modesBuffer) {
            ivars->modesBuffer->release();
        }
        if (ivars->frameReadyAction) {
            ivars->frameReadyAction->release();
        }
        if (ivars->readBuffer) {
            ivars->readBuffer->release();
        }
        if (ivars->bundledAction) {
            ivars->bundledAction->release();
        }
        for (uint32_t i = 0; i < kRingSize; i++) {
            if (ivars->readRing[i]) {
                ivars->readRing[i]->release();
            }
        }
        if (ivars->controlBuffer) {
            ivars->controlBuffer->release();
        }
        if (ivars->bulkInPipe) {
            ivars->bulkInPipe->release();
        }
        if (ivars->interface) {
            ivars->interface->release();
        }
        if (ivars->interfaceProvider) {
            ivars->interfaceProvider->release();
        }

        if (ivars->stateLock) {
            IOLockFree(ivars->stateLock);
        }
        IOSafeDeleteNULL(ivars, NanoKVMDriver_IVars, 1);
    }

    super::free();
}

// ---------------------------------------------------------------------------
// Phase 4: NanoKVMUserClient — app <-> dext control + shared memory.
//
// Selectors (shared with IOKitClient.swift):
//   0 StartCapture   in[fmt,frm,interval,fps]  out[success,isUncomp,w,h,interval]
//   1 StopCapture    (stops reads, keeps claim; disconnect releases claim)
//   2 ChangeMode     in[fmt,frm,interval]      out same as StartCapture
//   3 GetStatus      out[streaming,connected,isUncomp,w,h,interval,seq,
//                        completedIdx,lastBytes,lastCRC,assembled,deduped,modesLen]
//   4 RegisterFrameCallback (async completion stored; app polls in v1)
//   5 ReleaseDevice  (release USB open + Terminate(0): dext instance resets
//                     and re-registers idle — NOT a sysext unload)
// Memory types for IOConnectMapMemory64: 0/1 frame buffers, 2 modes blob.
// ---------------------------------------------------------------------------

struct NanoKVMUserClient_IVars {
    NanoKVMDriver* driver;
    uint32_t       closing;    // atomic 0/1: set first in Stop
    uint32_t       ucType;     // IOServiceOpen type: 0=owner, 1=monitor (status-only)
};

bool NanoKVMUserClient::init()
{
    if (!super::init()) return false;
    ivars = IONewZero(NanoKVMUserClient_IVars, 1);
    return ivars != nullptr;
}

kern_return_t IMPL(NanoKVMUserClient, Start)
{
    kern_return_t ret = Start(provider, SUPERDISPATCH);
    if (ret != kIOReturnSuccess) return ret;

    NanoKVMDriver* drv = OSDynamicCast(NanoKVMDriver, provider);
    if (!drv) return kIOReturnError;
    drv->retain();
    ivars->driver = drv;
    if (ivars->ucType == 0) {
        // Owner peer validation HERE, not in NewUserClient: at creation
        // time CopyClientEntitlements fails kIOReturnNotReady (owning
        // task not yet attached — v7 log entRet=0xe00002d8). By Start
        // the task exists. Retry briefly for the attach to settle.
        bool peerOk = false;
        const char* identStr = "?";
        const char* teamStr = "?";
        kern_return_t entRet = kIOReturnNotReady;
        for (int attempt = 0; attempt < 20 && !peerOk; attempt++) {
            OSDictionary* ent = nullptr;
            entRet = CopyClientEntitlements(&ent);
            if (entRet == kIOReturnSuccess && ent) {
                const char* identKeys[] = {
                    "application-identifier",
                    "com.apple.application-identifier",
                    "application_identifier",
                };
                for (const char* key : identKeys) {
                    OSString* ident = OSDynamicCast(OSString, ent->getObject(key));
                    if (ident && ident->getCStringNoCopy()) {
                        identStr = ident->getCStringNoCopy();
                        if (strstr(identStr, "com.nanokvm.native") != nullptr) peerOk = true;
                    }
                }
                const char* teamKeys[] = {
                    "com.apple.developer.team-identifier",
                    "team-identifier",
                };
                for (const char* key : teamKeys) {
                    OSString* team = OSDynamicCast(OSString, ent->getObject(key));
                    if (team && team->getCStringNoCopy()) {
                        teamStr = team->getCStringNoCopy();
                        if (strcmp(teamStr, "U2BLPMMTCS") == 0) peerOk = true;
                    }
                }
                ent->release();
                if (entRet == kIOReturnSuccess) break;
            }
        }
        os_log(OS_LOG_DEFAULT, "NanoKVM: owner peer entRet=0x%x ident=%{public}s team=%{public}s ok=%d",
               entRet, identStr, teamStr, peerOk ? 1 : 0);
        if (!peerOk) {
            __atomic_store_n(&drv->ivars->ucReserved, 0u, __ATOMIC_SEQ_CST);
            drv->release();
            ivars->driver = nullptr;
            return kIOReturnNotPermitted;
        }
    }
    if (ivars->ucType == 0) {
        // Retain + publish the owner slot here (balanced in Stop/free);
        // NewUserClient only reserved it. finalize() retains again when
        // using the published pointer.
        retain();
        IOLockLock(drv->ivars->stateLock);
        drv->ivars->userClient = this;
        IOLockUnlock(drv->ivars->stateLock);
    }
    // No claim here: opening a user client must not fail on USB state.
    // StartCapture (selector 0) claims lazily and reports openRet.
    (void)ret;
    os_log(OS_LOG_DEFAULT, "NanoKVMUserClient: Started");
    return kIOReturnSuccess;
}

kern_return_t IMPL(NanoKVMUserClient, Stop)
{
    __atomic_store_n(&ivars->closing, 1u, __ATOMIC_SEQ_CST);
    NanoKVMDriver* drv = ivars->driver;
    if (drv) {
        if (ivars->ucType == 0) {
            // Release the claim BEFORE freeing the slot: clearing
            // ucReserved first let a new owner claim mid-release and
            // race the close.
            nanoReleaseInterface(drv, drv->ivars, true);
            OSAction* act = nullptr;
            bool wasOwner = false;
            IOLockLock(drv->ivars->stateLock);
            if (drv->ivars->userClient == this) {
                drv->ivars->userClient = nullptr;
                wasOwner = true;
            }
            act = drv->ivars->frameReadyAction;
            drv->ivars->frameReadyAction = nullptr;
            IOLockUnlock(drv->ivars->stateLock);
            if (act) act->release();
            if (wasOwner) {
                __atomic_store_n(&drv->ivars->ucReserved, 0u, __ATOMIC_SEQ_CST);
                release(); // balances the retain in Start
            }
        }
        drv->release();
        ivars->driver = nullptr;
    }
    return Stop(provider, SUPERDISPATCH);
}

void NanoKVMUserClient::free()
{
    if (ivars && ivars->driver) {
        NanoKVMDriver* drv = ivars->driver;
        // Start may have failed after slot assignment (Stop never runs
        // then): clear the slot so the device is not wedged exclusive
        // forever. No claim was made (lazy claim via selector 0).
        OSAction* act = nullptr;
        bool wasOwner = false;
        IOLockLock(drv->ivars->stateLock);
        if (drv->ivars->userClient == this) {
            drv->ivars->userClient = nullptr;
            wasOwner = true;
        }
        act = drv->ivars->frameReadyAction;
        drv->ivars->frameReadyAction = nullptr;
        IOLockUnlock(drv->ivars->stateLock);
        if (act) act->release();
        if (wasOwner) {
            __atomic_store_n(&drv->ivars->ucReserved, 0u, __ATOMIC_SEQ_CST);
            release(); // balances the retain in Start
        }
        drv->release();
        ivars->driver = nullptr;
    }
    super::free();
}

kern_return_t IMPL(NanoKVMDriver, NewUserClient)
{
    // type 1 = monitor client: status-only, never claims, never owns the slot.
    const bool monitor = (type == 1);
    IOService* obj = nullptr;
    kern_return_t ret = Create(this, "UserClientProperties", &obj);
    if (ret != kIOReturnSuccess || !obj) {
        os_log(OS_LOG_DEFAULT, "NanoKVM: Create user client failed: 0x%x", ret);
        return ret != kIOReturnSuccess ? ret : kIOReturnNotFound;
    }
    NanoKVMUserClient* uc = OSDynamicCast(NanoKVMUserClient, obj);
    if (!uc) {
        obj->release();
        return kIOReturnError;
    }
    uc->ivars->ucType = type;
    if (!monitor) {
        // Reserve the owner slot now; peer validation runs in UC Start
        // (CopyClientEntitlements returns NotReady at creation time).
        // allow-any-userclient-access would otherwise let any local
        // process claim/stream/reset the device.
        uint32_t expected = 0;
        if (!__atomic_compare_exchange_n(&ivars->ucReserved, &expected, 1u, false,
                                         __ATOMIC_SEQ_CST, __ATOMIC_SEQ_CST)) {
            os_log(OS_LOG_DEFAULT, "NanoKVM: NewUserClient rejected — client already connected");
            obj->release();
            return kIOReturnExclusiveAccess;
        }
    }
    // userClient slot assignment happens in UC Start (retained there);
    // *userClient carries the framework's +1 reference to the caller.
    *userClient = uc;
    return kIOReturnSuccess;
}

// ExternalMethod is a plain virtual in the generated glue (no _Args type),
// so it is defined directly instead of via the IMPL macro.
kern_return_t NanoKVMUserClient::ExternalMethod(uint64_t selector,
    IOUserClientMethodArguments* arguments,
    const IOUserClientMethodDispatch* dispatch,
    OSObject* target,
    void* reference)
{
    if (__atomic_load_n(&ivars->closing, __ATOMIC_SEQ_CST) != 0) {
        return kIOReturnNotReady;
    }
    // Monitor clients (type 1) are status-only: GetStatus (3) is their sole
    // selector. Everything mutating is owner-only — with allow-any-userclient
    // -access, any local process could otherwise reset/claim the device.
    if (ivars->ucType == 1 && selector != 3) {
        return kIOReturnNotPermitted;
    }
    NanoKVMDriver* drv = ivars->driver;
    if (!drv || !arguments) return kIOReturnError;
    NanoKVMDriver_IVars* iv = drv->ivars;

    auto fillConfigOutputs = [&](kern_return_t r) {
        arguments->scalarOutput[0] = (r == kIOReturnSuccess) ? 1 : 0;
        arguments->scalarOutput[1] = iv->isUncompressed ? 1 : 0;
        arguments->scalarOutput[2] = iv->negotiatedWidth;
        arguments->scalarOutput[3] = iv->negotiatedHeight;
        arguments->scalarOutput[4] = iv->negotiatedInterval;
        arguments->scalarOutputCount = 5;
    };

    switch (selector) {
    case 0: {
        if (arguments->scalarInputCount < 4 || !arguments->scalarOutput ||
            arguments->scalarOutputCount < 5) {
            return kIOReturnBadArgument;
        }
        // scalarInput[3] = targetFPS (app has always sent it; dext used
        // to ignore it and negotiate the device default rate — 240fps
        // at 1080p measured, pure CPU waste).
        uint32_t fpsIn = (uint32_t)arguments->scalarInput[3];
        iv->desiredFPS = (fpsIn >= 1 && fpsIn <= 1000) ? fpsIn : 0;
        kern_return_t r = nanoStartCapture(drv, iv,
            (uint8_t)arguments->scalarInput[0],
            (uint8_t)arguments->scalarInput[1],
            (uint32_t)arguments->scalarInput[2]);
        fillConfigOutputs(r);
        return r;
    }
    case 1:
        nanoStopStreaming(iv, true);
        nanoPublishCounters(drv, iv); // terminal publish: bypass throttle
        arguments->scalarOutputCount = 0;
        return kIOReturnSuccess;
    case 2: {
        if (arguments->scalarInputCount < 3 || !arguments->scalarOutput ||
            arguments->scalarOutputCount < 5) {
            return kIOReturnBadArgument;
        }
        kern_return_t r = (__atomic_load_n(&iv->claimed, __ATOMIC_SEQ_CST) == 0)
            ? kIOReturnNotOpen
            : nanoChangeMode(drv, iv,
            (uint8_t)arguments->scalarInput[0],
            (uint8_t)arguments->scalarInput[1],
            (uint32_t)arguments->scalarInput[2]);
        fillConfigOutputs(r);
        return r;
    }
    case 3: {
        if (!arguments->scalarOutput || arguments->scalarOutputCount < 16) {
            return kIOReturnBadArgument;
        }
        arguments->scalarOutput[0] = __atomic_load_n(&iv->streaming, __ATOMIC_SEQ_CST);
        arguments->scalarOutput[1] = ((uint64_t)iv->claimPath << 32) | (uint32_t)iv->openRet;
        arguments->scalarOutput[2] = iv->isUncompressed ? 1 : 0;
        arguments->scalarOutput[3] = iv->negotiatedWidth;
        arguments->scalarOutput[4] = iv->negotiatedHeight;
        arguments->scalarOutput[5] = iv->negotiatedInterval;
        arguments->scalarOutput[6] = iv->frameSeq;
        arguments->scalarOutput[7] = iv->completedFrameBuffer;
        arguments->scalarOutput[8] = iv->lastCompletedBytes;
        arguments->scalarOutput[9] = iv->lastFrameCRC[0];
        arguments->scalarOutput[10] = iv->framesAssembled;
        arguments->scalarOutput[11] = iv->framesDeduped;
        arguments->scalarOutput[12] = iv->modesLength;
        arguments->scalarOutput[13] = iv->asyncIOIssued;
        arguments->scalarOutput[14] = (uint64_t)(uint32_t)iv->lastAsyncIORet;
        arguments->scalarOutput[15] = iv->completions;
        arguments->scalarOutputCount = 16;
        return kIOReturnSuccess;
    }
    case 4: {
        if (!arguments->completion) return kIOReturnBadArgument;
        IOLockLock(iv->stateLock);
        OSAction* oldAction = iv->frameReadyAction;
        iv->frameReadyAction = arguments->completion;
        arguments->completion->retain();
        uint32_t seq = iv->frameSeq;
        uint32_t buf = iv->completedFrameBuffer;
        uint32_t bytes = iv->lastCompletedBytes;
        NanoKVMUserClient* uc = iv->userClient;
        if (uc) uc->retain();
        IOLockUnlock(iv->stateLock);
        if (oldAction) oldAction->release();
        // Catch-up (v16): a frame published before this registration
        // would never complete; on a static screen the client would
        // wait forever. Replay the latest published frame once.
        if (seq != 0 && bytes != 0 && uc) {
            IOUserClientAsyncArgumentsArray data = { seq, buf, bytes };
            uc->AsyncCompletion(arguments->completion, kIOReturnSuccess, data, 3);
        }
        if (uc) uc->release();
        return kIOReturnSuccess;
    }
    case 5: {
        // Full release: free the USB open, then terminate this service so
        // IOKit matching unloads the dext and UVCAssistant can rebind.
        // Terminate is async (Stop follows on the driver queue); the app
        // also submits a system-extension deactivation as belt-and-braces.
        // Reuse requires re-activation (Xcode bundle launch).
        nanoReleaseInterface(drv, iv, true);
        IOLockLock(iv->stateLock);
        OSAction* oldAction5 = iv->frameReadyAction;
        iv->frameReadyAction = nullptr;
        IOLockUnlock(iv->stateLock);
        if (oldAction5) oldAction5->release();
        kern_return_t tr = drv->Terminate(0);
        os_log(OS_LOG_DEFAULT, "NanoKVMUserClient: Terminate(0) -> 0x%x", tr);
        arguments->scalarOutputCount = 0;
        return kIOReturnSuccess;
    }
    case 6: {
        // Perf experiment (Opus-37): drain-only toggle. Monitor clients
        // are already restricted to selector 3 by the ucType gate above.
        iv->drainOnly = arguments->scalarInputCount > 0 && arguments->scalarInput[0] != 0;
        nanoDedupInvalidate(iv);
        os_log(OS_LOG_DEFAULT, "NanoKVMUserClient: drainOnly=%d", iv->drainOnly ? 1 : 0);
        arguments->scalarOutputCount = 0;
        return kIOReturnSuccess;
    }
    default:
        return kIOReturnBadArgument;
    }
}

kern_return_t IMPL(NanoKVMUserClient, CopyClientMemoryForType)
{
    NanoKVMDriver* drv = ivars->driver;
    if (!drv) return kIOReturnError;
    // Monitor clients are status-only (ExternalMethod gating): never
    // let them map the shared frame buffers (screen contents).
    if (ivars->ucType == 1) return kIOReturnNotPermitted;
    IOBufferMemoryDescriptor* buf = nullptr;
    if (type == 0 || type == 1) {
        buf = drv->ivars->frameBuffers[type];
    } else if (type == 2) {
        buf = drv->ivars->modesBuffer;
    } else {
        return kIOReturnBadArgument;
    }
    if (!buf) return kIOReturnNoMemory;
    buf->retain();
    *memory = buf;
    *options = kIOUserClientMemoryReadOnly;
    return kIOReturnSuccess;
}

// No AsyncCompletion override: the base IOUserClient implementation
// delivers async completions to the client's registered port. The
// previous empty override silently swallowed every frame-ready
// delivery (app polls in v1, so this was latent).
