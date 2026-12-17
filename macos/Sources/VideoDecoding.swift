import Accelerate
import CoreGraphics
import CoreImage
import CoreMedia
import Foundation
import IOSurface
import ImageIO
import QuartzCore
import VideoToolbox

// MARK: - VideoDecoder (MJPEG + YUY2)

class MJPEGDecoder {
    var onDecodedFrame: ((CGImage, Int, Int) -> Void)?
    /// Preferred delivery path: IOSurface-backed CVPixelBuffer straight from the VT
    /// decoder. When set, the MJPEG VT path skips the CGImage bounce entirely and the
    /// consumer can assign the IOSurface directly to a CALayer (zero CPU re-render).
    /// The ImageIO fallback path still delivers via onDecodedFrame.
    var onDecodedPixelBuffer: ((CVPixelBuffer, Int, Int) -> Void)?
    private let lock = NSLock()
    private var tornDown = false
    private var decodeCount = 0

    // Latest-wins decode mailbox (mailboxLock-confined — deliberately NOT
    // the decode `lock`: decodeMJPEG holds that lock across the whole VT
    // decode, and producers must never convoy behind it). Producers (the
    // dext poll thread, XPC thread) enqueue and return immediately; the
    // decode queue drains only the newest frame. Decoding synchronously
    // on the poll thread made every frame's VT wait block polling and
    // burned the poll thread's whole budget at 4K60.
    private let decodeQueue = DispatchQueue(label: "com.nanokvm.decode", qos: .userInteractive)
    private let mailboxLock = NSLock()
    /// Mailbox payload: owned Data (helper transport / shared fallback)
    /// or a zero-copy pointer into a dext shared slot (valid until the
    /// dext toggles back to that slot two assemblies later).
    private enum PendingFrame {
        case data(Data)
        case shared(base: UnsafeMutableRawPointer, bytes: Int, enqueuedAt: TimeInterval)
    }
    private var pendingFrame: PendingFrame?
    private var decodeScheduled = false
    // Format mirror for producer threads (mailboxLock-confined): lets
    // decodeFrame branch YUY2/MJPEG without taking the decode `lock`
    // that decodeMJPEG holds across the whole VT decode.
    private var mailboxUncompressed = false

    private static let srgb = CGColorSpace(name: CGColorSpace.sRGB)!

    // stableFrame/previousFrameData are only used by the YUY2 (uncompressed)
    // dedup path; the MJPEG path relies on daemon-side CRC dedup instead.
    private var stableFrame: CGImage?
    private var rejectedFrameCount = 0
    private var acceptedFrameCount = 0
    private var previousFrameData: Data?

    // Format config (set by IPC config message)
    var isUncompressedFormat = false
    var frameWidth: UInt16 = 0
    var frameHeight: UInt16 = 0

    // VideoToolbox hardware JPEG decode (Apple Silicon hardware block).
    // Lazily initialized on first MJPEG frame.
    // Failure policy: STRUCTURAL failures (format/session creation) disable VT for the
    // session — they would fail identically on every frame. PER-FRAME failures
    // (corrupt/truncated frame, SOF parse miss, transient decode error) fall back to
    // ImageIO for that frame only; VT is only disabled after vtMaxConsecutiveFailures
    // in a row. (Previously any single bad frame permanently disabled VT, dropping the
    // whole session into the ~4x more expensive ImageIO + CGContext path.)
    private var useVTDecode = true
    private var vtSession: VTDecompressionSession?
    private var vtFormatDescription: CMVideoFormatDescription?
    private var vtFormatWidth: Int = 0
    private var vtFormatHeight: Int = 0
    private var vtConsecutiveFailures = 0
    private let vtMaxConsecutiveFailures = 30
    // IOSurfaces (from the VT pixel buffer pool) already tagged with a colorspace.
    private var taggedSurfaceIDs = Set<UInt32>()

    // CIContext for YUY2→CGImage (reused across frames for performance)
    private lazy var ciContext: CIContext = {
        CIContext(options: [.useSoftwareRenderer: false, .workingColorSpace: CGColorSpace(name: CGColorSpace.sRGB)!])
    }()

    private static var diagnosticFrameCount = 0
    private static let diagnosticMaxFrames = 50
    // Per-user temp dir (never a predictable world-writable /tmp path).
    private static let diagnosticDir = FileManager.default.temporaryDirectory
        .appendingPathComponent("nanokvm_diag").path
    // First-50-frames dump is opt-in: at 4K it writes 50-100MB to /tmp on every
    // launch. Set NANOKVM_DIAG=1 to re-enable.
    private static let diagnosticsEnabled = ProcessInfo.processInfo.environment["NANOKVM_DIAG"] != nil

    /// Format config entry point (called from the app's config callbacks).
    /// All config state is lock-confined; a change re-enables VT (a prior
    /// permanent disable must not stick across modes) and drops stale
    /// dedup state from the old format.
    func applyFormatConfig(isUncompressed: Bool, width: UInt16, height: UInt16) {
        lock.lock()
        defer { lock.unlock() }
        let changed = isUncompressedFormat != isUncompressed
            || frameWidth != width || frameHeight != height
        isUncompressedFormat = isUncompressed
        // Mirror under mailboxLock (lock order: lock → mailboxLock;
        // decodeFrame takes mailboxLock alone) so producers never
        // convoy behind a VT decode holding `lock`.
        mailboxLock.lock()
        mailboxUncompressed = isUncompressed
        mailboxLock.unlock()
        frameWidth = width
        frameHeight = height
        if changed {
            useVTDecode = true
            vtConsecutiveFailures = 0
            stableFrame = nil
            previousFrameData = nil
        }
    }

    func decodeFrame(_ rawData: Data) {
        // Snapshot the format mirror under mailboxLock (never the decode
        // `lock` — decodeMJPEG holds it across the VT decode, and
        // producers must not stall behind it; measured mutex-wait on
        // the poll thread). The decode bodies re-read full config
        // under `lock`, so a config change cannot tear format mid-frame.
        mailboxLock.lock()
        let uncompressed = mailboxUncompressed
        mailboxLock.unlock()
        if uncompressed {
            decodeYUY2(rawData)
            return
        }
        enqueuePending(.data(rawData))
    }

    /// Zero-copy entry point (dext transport): the bytes live in a
    /// mapped dext slot that stays valid until the dext toggles back
    /// to it (~2 assemblies later). The drain loop age-checks before
    /// decoding and falls back to a copy on any doubt.
    func decodeSharedFrame(base: UnsafeMutableRawPointer, bytes: Int) {
        mailboxLock.lock()
        let uncompressed = mailboxUncompressed
        mailboxLock.unlock()
        guard !uncompressed else { return }
        enqueuePending(.shared(base: base, bytes: bytes, enqueuedAt: CACurrentMediaTime()))
    }

    /// Latest-wins mailbox hand-off. The scheduled flag flips under
    /// mailboxLock, the same lock the drain loop clears it under, so a
    /// frame enqueued during drain-exit can never be stranded.
    private func enqueuePending(_ frame: PendingFrame) {
        mailboxLock.lock()
        pendingFrame = frame
        let needsDispatch = !decodeScheduled
        if needsDispatch { decodeScheduled = true }
        mailboxLock.unlock()
        guard needsDispatch else { return }
        decodeQueue.async { [weak self] in
            guard let self else { return }
            while true {
                self.mailboxLock.lock()
                guard let pending = self.pendingFrame else {
                    self.decodeScheduled = false
                    self.mailboxLock.unlock()
                    break
                }
                self.pendingFrame = nil
                self.mailboxLock.unlock()
                switch pending {
                case .data(let data):
                    self.decodeMJPEG(data)
                case .shared(let base, let bytes, let enqueuedAt):
                    self.decodeMJPEGShared(base: base, bytes: bytes, enqueuedAt: enqueuedAt)
                }
            }
        }
    }

    /// Deliver a VT-decoded buffer to the consumer. Caller holds `lock`.
    /// Returns false when neither consumer path accepted the buffer
    /// (caller may fall through to ImageIO / copy fallback).
    private func deliverVT(pixelBuffer: CVPixelBuffer, frameNum: Int) -> Bool {
        let w = CVPixelBufferGetWidth(pixelBuffer)
        let h = CVPixelBufferGetHeight(pixelBuffer)
        if let deliverPB = onDecodedPixelBuffer {
            tagIOSurfaceColorSpace(pixelBuffer)
            acceptedFrameCount += 1
            logFrameStats(frameNum, w, h)
            deliverPB(pixelBuffer, w, h)
            return true
        }
        var cgOut: CGImage?
        if VTCreateCGImageFromCVPixelBuffer(pixelBuffer, options: nil, imageOut: &cgOut) == noErr,
           let vtImage = cgOut {
            acceptedFrameCount += 1
            logFrameStats(frameNum, vtImage.width, vtImage.height)
            onDecodedFrame?(vtImage, vtImage.width, vtImage.height)
            return true
        }
        return false
    }

    /// Zero-copy decode straight from a dext shared slot. The slot is
    /// recycled two assemblies later (~32ms at 60fps): a pending frame
    /// older than the safety margin is dropped (the next completion
    /// supersedes it). On any VT failure — torn slot included — fall
    /// back to copying the slot's current bytes through the Data path;
    /// a torn copy fails validation there and drops cleanly.
    private func decodeMJPEGShared(base: UnsafeMutableRawPointer, bytes: Int, enqueuedAt: TimeInterval) {
        // Slot starts being overwritten ~16.7ms after completion (the
        // assembly after next); margin below that. Older: drop.
        guard CACurrentMediaTime() - enqueuedAt < 0.012 else { return }
        lock.lock()
        guard !tornDown else { lock.unlock(); return }
        decodeCount += 1
        let frameNum = decodeCount
        var delivered = false
        if bytes >= 4 {
            let u8 = base.assumingMemoryBound(to: UInt8.self)
            var hasEOI = u8[bytes - 2] == 0xFF && u8[bytes - 1] == 0xD9
            if !hasEOI {
                var end = bytes
                var scanned = 0
                while end > 2 && scanned < 4096 {
                    end -= 1
                    scanned += 1
                    if u8[end - 1] == 0xFF && u8[end] == 0xD9 { hasEOI = true; break }
                }
            }
            if u8[0] == 0xFF && u8[1] == 0xD8 && hasEOI && useVTDecode,
               let pixelBuffer = decodeMJPEGViaVT(base: base, count: bytes, frameNum: frameNum) {
                delivered = deliverVT(pixelBuffer: pixelBuffer, frameNum: frameNum)
            }
        }
        lock.unlock()
        if !delivered {
            decodeMJPEG(Data(bytes: base, count: bytes))
        }
    }

    // MARK: - MJPEG decode path

    private func decodeMJPEG(_ rawData: Data) {
        // Hold the lock for the whole body: teardown() takes the same lock,
        // so a session invalidation can never race in-flight decode work.
        lock.lock()
        defer { lock.unlock() }
        guard !tornDown else { return }
        decodeCount += 1
        let frameNum = decodeCount

        guard rawData.count >= 4 else { return }
        let hasSOI = rawData[rawData.startIndex] == 0xFF && rawData[rawData.startIndex + 1] == 0xD8
        // EOI may be followed by zero padding from some UVC devices:
        // scan back over a small padding window for the FFD9 pair.
        var hasEOI = rawData[rawData.endIndex - 2] == 0xFF && rawData[rawData.endIndex - 1] == 0xD9
        if !hasEOI {
            var end = rawData.endIndex
            var scanned = 0
            while end > rawData.startIndex + 2 && scanned < 4096 {
                end -= 1
                scanned += 1
                if rawData[end - 1] == 0xFF && rawData[end] == 0xD9 { hasEOI = true; break }
            }
        }
        guard hasSOI && hasEOI else {
            if frameNum <= 10 || frameNum % 100 == 0 {
                print("Decode: frame \(frameNum) invalid JPEG (SOI=\(hasSOI) EOI=\(hasEOI), \(rawData.count) bytes)")
            }
            return
        }

        saveDiagnosticFrame(rawData, ext: "jpg")

        // NO client-side dedup here: the daemon already CRC-dedups every MJPEG
        // frame before shipping ("Identical to previous frame: never ship it",
        // state reset on client reconnect), so frames that arrive are known-
        // different. The old memcmp + previousFrameData retention kept up to two
        // ~735KB XPC messages alive and compared every frame for zero hits.

        // Hardware path: VideoToolbox JPEG decode (Apple Silicon hw block).
        // Per-frame failures fall through to ImageIO for this frame only.
        if useVTDecode {
            var pixelBuffer: CVPixelBuffer?
            rawData.withUnsafeBytes { src in
                if let base = src.baseAddress {
                    pixelBuffer = decodeMJPEGViaVT(base: UnsafeRawPointer(base), count: rawData.count, frameNum: frameNum)
                }
            }
            if let pb = pixelBuffer, deliverVT(pixelBuffer: pb, frameNum: frameNum) {
                return
            }
            // CGImage conversion failed — fall through to ImageIO for this frame.
        }

        guard let source = CGImageSourceCreateWithData(rawData as CFData, nil),
              let cgImage = CGImageSourceCreateImageAtIndex(source, 0,
                  [kCGImageSourceShouldCacheImmediately: true] as CFDictionary) else { return }

        guard let finalImage = Self.forceOpaqueSRGB(cgImage) else { return }

        acceptedFrameCount += 1
        logFrameStats(frameNum, finalImage.width, finalImage.height)
        onDecodedFrame?(finalImage, finalImage.width, finalImage.height)
    }

    // MARK: - VideoToolbox hardware JPEG decode

    /// Attempts to decode a JPEG frame via VTDecompressionSession (Apple Silicon hw JPEG block).
    /// Returns the decoded IOSurface-backed CVPixelBuffer, or nil on failure.
    /// Structural failures disable VT for the session; per-frame failures only
    /// disable it after vtMaxConsecutiveFailures in a row.
    private func decodeMJPEGViaVT(base: UnsafeRawPointer, count: Int, frameNum: Int) -> CVPixelBuffer? {
        // The JPEG SOF is authoritative when present: stale config dims
        // (source changed resolution under us) would build a mismatched
        // format description and fail every frame. Config is the fallback.
        var w = Int(frameWidth)
        var h = Int(frameHeight)
        if let dims = Self.parseJPEGDimensions(base: base, count: count) {
            w = dims.width
            h = dims.height
        } else if w == 0 || h == 0 {
            // Likely a garbled frame — the next one may parse fine (and the
            // config message may still arrive). Per-frame failure, not structural.
            return vtFrameFailure(reason: "JPEG SOF parse failed", frameNum: frameNum)
        }
        guard w > 0, h > 0 else {
            return vtFrameFailure(reason: "invalid dimensions \(w)x\(h)", frameNum: frameNum)
        }

        // (Re)build format description + session if dimensions changed or first use.
        if vtSession == nil || vtFormatWidth != w || vtFormatHeight != h {
            invalidateVTSession()

            var fmt: CMVideoFormatDescription?
            let fmtStatus = CMVideoFormatDescriptionCreate(
                allocator: kCFAllocatorDefault,
                codecType: kCMVideoCodecType_JPEG,
                width: Int32(w),
                height: Int32(h),
                extensions: nil,
                formatDescriptionOut: &fmt
            )
            guard fmtStatus == noErr, let formatDesc = fmt else {
                return disableVT(reason: "CMVideoFormatDescriptionCreate failed (\(fmtStatus))", frameNum: frameNum)
            }

            // Output format: native 420 full-range first. JPEG is full-range
            // BT.601 YCbCr; asking VT for 32BGRA forced a YUV→BGRA conversion
            // of every 4K frame inside VideoToolbox (~15% CPU at 60fps).
            // The display path consumes 420 directly (Metal NV12 shader).
            // Fall back to BGRA if VT rejects the 420 output format.
            var session: VTDecompressionSession?
            var sessStatus: OSStatus = noErr
            // Opus-44 experiment: NANOKVM_VTFMT422=1 requests the JPEG
            // engine's native packed-422 output first, skipping any
            // in-service 422->420 conversion. A/B via VTDecoderXPCService
            // CPU; CA display of packed 422 must be owner-verified.
            var outFormats: [OSType] = [kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
                                        kCVPixelFormatType_32BGRA]
            if ProcessInfo.processInfo.environment["NANOKVM_VTFMT422"] != nil {
                outFormats.insert(kCVPixelFormatType_422YpCbCr8, at: 0)
            }
            for outFormat in outFormats {
                let pixelBufferAttrs: [CFString: Any] = [
                    kCVPixelBufferPixelFormatTypeKey: outFormat,
                    kCVPixelBufferWidthKey: w,
                    kCVPixelBufferHeightKey: h,
                    kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
                ]
                sessStatus = VTDecompressionSessionCreate(
                    allocator: kCFAllocatorDefault,
                    formatDescription: formatDesc,
                    decoderSpecification: nil,
                    imageBufferAttributes: pixelBufferAttrs as CFDictionary,
                    outputCallback: nil,
                    decompressionSessionOut: &session
                )
                if sessStatus == noErr, session != nil { break }
                session = nil
            }
            guard sessStatus == noErr, let s = session else {
                return disableVT(reason: "VTDecompressionSessionCreate failed (\(sessStatus))", frameNum: frameNum)
            }
            // Opus-41/42: realtime prioritization (env NANOKVM_NOREALTIME
            // disables for A/B cost-shift verification) + HW-accel verify
            // logged unconditionally once per session creation.
            if ProcessInfo.processInfo.environment["NANOKVM_NOREALTIME"] == nil {
                VTSessionSetProperty(s, key: kVTDecompressionPropertyKey_RealTime, value: kCFBooleanTrue)
            }
            if frameNum <= 3 {
                var hw: CFTypeRef?
                let hwStatus = VTSessionCopyProperty(s, key: kVTDecompressionPropertyKey_UsingHardwareAcceleratedVideoDecoder,
                                                     allocator: kCFAllocatorDefault, valueOut: &hw)
                print("Decode: VT HW check status=\(hwStatus) value=\(String(describing: hw))")
            }

            vtSession = s
            vtFormatDescription = formatDesc
            vtFormatWidth = w
            vtFormatHeight = h

            if frameNum <= 3 {
                print("Decode: VT JPEG session created (\(w)x\(h))")
            }
        }

        guard let session = vtSession, let formatDesc = vtFormatDescription else {
            return disableVT(reason: "missing VT session/format", frameNum: frameNum)
        }

        // Zero-copy: wrap the frame bytes directly in a CMBlockBuffer
        // (blockAllocator: kCFAllocatorNull = no copy, no free). Safe
        // because the decode below is fully synchronous: callers keep
        // `base` valid for the call (Data storage, or a dext slot
        // inside its two-assembly safety window).
        var decodedBuffer: CVImageBuffer?
        do {
            var blockBuffer: CMBlockBuffer?
            let allocStatus = CMBlockBufferCreateWithMemoryBlock(
                allocator: kCFAllocatorDefault,
                memoryBlock: UnsafeMutableRawPointer(mutating: base),
                blockLength: count,
                blockAllocator: kCFAllocatorNull,
                customBlockSource: nil,
                offsetToData: 0,
                dataLength: count,
                flags: 0,
                blockBufferOut: &blockBuffer
            )
            guard allocStatus == noErr, let bb = blockBuffer else {
                return vtFrameFailure(reason: "CMBlockBufferCreateWithMemoryBlock failed (\(allocStatus))", frameNum: frameNum)
            }

            var sampleBuffer: CMSampleBuffer?
            var sampleSizes: [Int] = [count]
            let sampleStatus = CMSampleBufferCreateReady(
                allocator: kCFAllocatorDefault,
                dataBuffer: bb,
                formatDescription: formatDesc,
                sampleCount: 1,
                sampleTimingEntryCount: 0,
                sampleTimingArray: nil,
                sampleSizeEntryCount: 1,
                sampleSizeArray: &sampleSizes,
                sampleBufferOut: &sampleBuffer
            )
            guard sampleStatus == noErr, let sb = sampleBuffer else {
                return vtFrameFailure(reason: "CMSampleBuffer create failed (\(sampleStatus))", frameNum: frameNum)
            }

            // Synchronous decode. Per-call output handler captures the resulting CVImageBuffer.
            var decodeStatus: OSStatus = noErr
            var infoFlagsOut = VTDecodeInfoFlags(rawValue: 0)
            let dispatchStatus = VTDecompressionSessionDecodeFrame(
                session,
                sampleBuffer: sb,
                flags: VTDecodeFrameFlags(rawValue: 0),  // synchronous
                infoFlagsOut: &infoFlagsOut,
                outputHandler: { status, _, imageBuffer, _, _ in
                    decodeStatus = status
                    decodedBuffer = imageBuffer
                }
            )
            if dispatchStatus != noErr {
                return vtFrameFailure(reason: "VTDecompressionSessionDecodeFrame dispatch failed (\(dispatchStatus))", frameNum: frameNum)
            } else if decodeStatus != noErr || decodedBuffer == nil {
                return vtFrameFailure(reason: "VT decode callback status \(decodeStatus)", frameNum: frameNum)
            }
            // Sync decode fires the output handler before returning
            // (Opus-37): only wait for async frames if it somehow hasn't.
            if decodedBuffer == nil {
                VTDecompressionSessionWaitForAsynchronousFrames(session)
            }
        }
        guard let pixelBuffer = decodedBuffer else {
            return vtFrameFailure(reason: "no decoded buffer", frameNum: frameNum)
        }
        vtConsecutiveFailures = 0
        if frameNum <= 3 {
            print("Decode: VT output format 0x\(String(CVPixelBufferGetPixelFormatType(pixelBuffer), radix: 16)) (\(w)x\(h))")
        }
        return pixelBuffer
    }

    /// Record a per-frame VT failure. Falls back to ImageIO for this frame only;
    /// disables VT for the session after vtMaxConsecutiveFailures in a row.
    private func vtFrameFailure(reason: String, frameNum: Int) -> CVPixelBuffer? {
        vtConsecutiveFailures += 1
        if vtConsecutiveFailures <= 3 || vtConsecutiveFailures % 10 == 0 {
            print("Decode: VT JPEG frame \(frameNum) failed (\(vtConsecutiveFailures) consecutive): \(reason)")
        }
        if vtConsecutiveFailures >= vtMaxConsecutiveFailures {
            return disableVT(reason: "\(vtConsecutiveFailures) consecutive frame failures (last: \(reason))", frameNum: frameNum)
        }
        return nil
    }

    /// Disable VT for the remainder of this session and tear down state. Always returns nil
    /// so callers can `return disableVT(...)`.
    @discardableResult
    private func disableVT(reason: String, frameNum: Int) -> CVPixelBuffer? {
        if useVTDecode {
            print("Decode: disabling VT JPEG path on frame \(frameNum): \(reason)")
        }
        useVTDecode = false
        invalidateVTSession()
        return nil
    }

    private func invalidateVTSession() {
        if let s = vtSession {
            VTDecompressionSessionInvalidate(s)
        }
        vtSession = nil
        vtFormatDescription = nil
        vtFormatWidth = 0
        vtFormatHeight = 0
        taggedSurfaceIDs.removeAll()
    }

    /// Strip VT's serialized color space from the output IOSurface.
    ///
    /// VT attaches `IOSurfaceColorSpace` (a 616-byte serialized CGColorSpace
    /// with ICC data) to every output surface. CA's per-frame commit loads
    /// surface attachments and rebuilds that color space via
    /// CGColorSpaceCreateWithPropertyList -> CreateWithICCData ->
    /// ColorSync profile validation — on EVERY frame (~110 samples/12s,
    /// measured in `sample` main-thread stacks, the largest single
    /// main-thread cost). Removing the key once per surface (identity
    /// cache; VT pool surfaces recycle) makes CA use its default space;
    /// the IOSurfaceYCbCrMatrix=601 attachment that drives YUV->RGB
    /// conversion is untouched. (The previous tagIOSurfaceColorSpace
    /// sRGB tagging was a no-op: copyPropertyList() returns nil for
    /// name/device spaces on this OS, so it never set anything, and the
    /// per-frame ICC cost was VT's own attachment all along.)
    // Retained stripped surfaces (lock-confined): identity cache so the
    // IOSurfaceSetValue trap is paid once per surface. Retaining
    // prevents ID recycling while an entry is cached; FIFO cap bounds
    // pinned pool memory, and evicted entries simply re-strip.
    private var taggedSurfaces: [IOSurface] = []
    // Pool-thrash check (Opus-37): distinct IOSurface IDs per 300 frames.
    // Healthy = small cycling set (~3-8); thrash = new ID most frames.
    private var poolIDs: Set<IOSurfaceID> = []
    private var poolFrames = 0

    private func tagIOSurfaceColorSpace(_ pb: CVPixelBuffer) {
        guard let surface = CVPixelBufferGetIOSurface(pb)?.takeUnretainedValue() else { return }
        poolIDs.insert(IOSurfaceGetID(surface))
        poolFrames += 1
        if poolFrames % 300 == 0 {
            print("Decode: pool distinct IOSurfaces=\(poolIDs.count) per 300 frames")
            poolIDs.removeAll()
        }
        if taggedSurfaces.contains(where: { $0 === surface }) { return }
        IOSurfaceRemoveValue(surface, kIOSurfaceColorSpace)
        taggedSurfaces.append(surface)
        if taggedSurfaces.count > 16 {
            taggedSurfaces.removeFirst(taggedSurfaces.count - 16)
        }
    }

    /// Scans a JPEG byte stream for the first Start-of-Frame (SOF0..SOF3, SOF5..SOF7,
    /// SOF9..SOF11, SOF13..SOF15) marker and returns (width, height). Skips SOI, restart
    /// markers, and length-prefixed segments.
    private static func parseJPEGDimensions(base rawPointer: UnsafeRawPointer, count: Int) -> (width: Int, height: Int)? {
        // Walk the bytes in place: [UInt8](data) copied the whole frame
        // (~700KB at 4K) every frame just to read a few header bytes.
        let base = rawPointer.assumingMemoryBound(to: UInt8.self)
        let n = count
        do {
            // Require SOI
            guard n >= 4, base[0] == 0xFF, base[1] == 0xD8 else { return nil }
            var i = 2
            while i < n - 8 {
                // Skip fill bytes
                while i < n && base[i] == 0xFF { i += 1 }
                guard i < n else { return nil }
                let marker = base[i]
                i += 1
                // Standalone markers (no length): SOI, EOI, RSTn, TEM
                if marker == 0xD8 || marker == 0xD9 || marker == 0x01 || (marker >= 0xD0 && marker <= 0xD7) {
                    continue
                }
                // SOF markers (baseline + progressive + lossless variants), excluding DHT (0xC4), JPG (0xC8), DAC (0xCC)
                let isSOF = (marker >= 0xC0 && marker <= 0xCF) && marker != 0xC4 && marker != 0xC8 && marker != 0xCC
                // Length-prefixed segment
                guard i + 2 <= n else { return nil }
                let segLen = (Int(base[i]) << 8) | Int(base[i + 1])
                if isSOF {
                    // SOF payload: [length:2][precision:1][height:2][width:2]...
                    guard i + 7 <= n else { return nil }
                    let h = (Int(base[i + 3]) << 8) | Int(base[i + 4])
                    let w = (Int(base[i + 5]) << 8) | Int(base[i + 6])
                    return (w, h)
                }
                // Skip segment
                if segLen < 2 { return nil }
                i += segLen
            }
            return nil
        }
    }

    // MARK: - YUY2 (Uncompressed) decode path
    //
    // Each frame gets its OWN ARGB allocation, owned by the CGDataProvider
    // release callback. The previous rotating pool freed buffers that
    // still-live CGImages (stableFrame, layer contents) referenced —
    // a use-after-free on resize/teardown, and tearing when rotation
    // overwrote a buffer a displayed image still pointed at.

    private var yuy2ConversionInfo: vImage_YpCbCrToARGB?

    private func decodeYUY2(_ rawData: Data) {
        lock.lock()
        defer { lock.unlock() }
        guard !tornDown else { return }
        decodeCount += 1
        let frameNum = decodeCount

        let w = Int(frameWidth)
        let h = Int(frameHeight)
        let expected = w * h * 2
        guard rawData.count == expected, w > 0, h > 0 else {
            if frameNum <= 10 || frameNum % 100 == 0 {
                print("Decode: YUY2 frame \(frameNum) size mismatch: \(rawData.count) vs expected \(expected)")
            }
            return
        }

        // Frame deduplication
        if let prevData = previousFrameData, let stable = stableFrame {
            if rawData.count == prevData.count && rawData == prevData {
                rejectedFrameCount += 1
                onDecodedFrame?(stable, stable.width, stable.height)
                return
            }
        }

        // YUY2 → ARGB via Accelerate vImage (fast, correct BT.601 color matrix)
        let argbBytesPerRow = w * 4
        let neededSize = argbBytesPerRow * h

        // Per-frame allocation; ownership transfers to the CGDataProvider
        // below (its release callback deallocates).
        let destPtr = UnsafeMutableRawPointer.allocate(byteCount: neededSize, alignment: 16)

        // Initialize conversion info once
        if yuy2ConversionInfo == nil {
            var info = vImage_YpCbCrToARGB()
            var pixelRange = vImage_YpCbCrPixelRange(
                Yp_bias: 0, CbCr_bias: 128, YpRangeMax: 255, CbCrRangeMax: 255,
                YpMax: 255, YpMin: 0, CbCrMax: 255, CbCrMin: 0
            )
            let err = vImageConvert_YpCbCrToARGB_GenerateConversion(
                kvImage_YpCbCrToARGBMatrix_ITU_R_601_4,
                &pixelRange,
                &info,
                kvImage422YpCbYpCr8,  // YUYV byte order
                kvImageARGB8888,
                vImage_Flags(kvImageNoFlags)
            )
            guard err == kvImageNoError else {
                if frameNum <= 3 { print("Decode: vImage conversion init failed (\(err))") }
                destPtr.deallocate()
                return
            }
            yuy2ConversionInfo = info
        }

        guard var info = yuy2ConversionInfo else { destPtr.deallocate(); return }

        let yuy2BytesPerRow = w * 2

        var convertFailed = false
        rawData.withUnsafeBytes { srcBuf in
            guard let srcBase = srcBuf.baseAddress else { return }

            var srcBuffer = vImage_Buffer(
                data: UnsafeMutableRawPointer(mutating: srcBase),
                height: vImagePixelCount(h),
                width: vImagePixelCount(w),
                rowBytes: yuy2BytesPerRow
            )
            var destBuffer = vImage_Buffer(
                data: destPtr,
                height: vImagePixelCount(h),
                width: vImagePixelCount(w),
                rowBytes: argbBytesPerRow
            )

            let err = vImageConvert_422YpCbYpCr8ToARGB8888(
                &srcBuffer, &destBuffer, &info,
                nil,  // permuteMap — nil = ARGB output
                255,  // alpha fill value
                vImage_Flags(kvImageNoFlags)
            )
            convertFailed = err != kvImageNoError
            if convertFailed && frameNum <= 3 {
                print("Decode: vImage convert failed (\(err))")
            }
        }
        if convertFailed {
            // Never build/deliver an image from stale pool memory.
            destPtr.deallocate()
            return
        }

        // Create CGImage directly from ARGB buffer (no CIImage, no forceOpaqueSRGB).
        // The provider owns destPtr now; its release callback deallocates.
        guard let provider = CGDataProvider(dataInfo: destPtr,
                                             data: destPtr,
                                             size: neededSize,
                                             releaseData: { info, _, _ in
                                                 info?.deallocate()
                                             }) else {
            destPtr.deallocate()
            return
        }

        guard let cgImage = CGImage(
            width: w, height: h,
            bitsPerComponent: 8, bitsPerPixel: 32,
            bytesPerRow: argbBytesPerRow,
            space: Self.srgb,
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Big.rawValue),
            provider: provider,
            decode: nil, shouldInterpolate: false,
            intent: .defaultIntent
        ) else { return }

        acceptedFrameCount += 1
        stableFrame = cgImage
        previousFrameData = rawData
        logFrameStats(frameNum, w, h)
        onDecodedFrame?(cgImage, w, h)
    }

    private func logFrameStats(_ frameNum: Int, _ width: Int, _ height: Int) {
        if frameNum <= 3 {
            let fmt = isUncompressedFormat ? "YUY2" : "MJPEG"
            print("Decode: \(fmt) frame \(frameNum) (\(width)x\(height)) — accepted")
        } else if frameNum % 300 == 0 {
            let total = acceptedFrameCount + rejectedFrameCount
            let pct = total > 0 ? rejectedFrameCount * 100 / total : 0
            print("Decode: frame \(frameNum) — \(acceptedFrameCount) accepted, \(rejectedFrameCount) reused (\(pct)% filtered)")
        }
    }

    private func saveDiagnosticFrame(_ data: Data, ext: String) {
        guard Self.diagnosticsEnabled,
              Self.diagnosticFrameCount < Self.diagnosticMaxFrames else { return }

        let dir = URL(fileURLWithPath: Self.diagnosticDir)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        let path = dir.appendingPathComponent(
            String(format: "frame_%06d.\(ext)", Self.diagnosticFrameCount)
        )
        try? data.write(to: path)

        print("DIAG frame \(Self.diagnosticFrameCount): size=\(data.count)")

        Self.diagnosticFrameCount += 1
    }

    private static func forceOpaqueSRGB(_ image: CGImage) -> CGImage? {
        guard let ctx = CGContext(
            data: nil,
            width: image.width,
            height: image.height,
            bitsPerComponent: 8,
            bytesPerRow: image.width * 4,
            space: srgb,
            bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue |
                        CGBitmapInfo.byteOrder32Little.rawValue
        ) else { return nil }
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        return ctx.makeImage()
    }

    func teardown() {
        // Same lock the decode bodies hold: no decode can be in flight
        // (or start) while the session and buffers are torn down.
        lock.lock()
        defer { lock.unlock() }
        tornDown = true
        stableFrame = nil
        previousFrameData = nil
        invalidateVTSession()
    }
}

func calcRenderRect(vw: Int, vh: Int, ww: CGFloat, wh: CGFloat) -> NSRect {
    guard vw > 0, vh > 0, ww > 0, wh > 0 else { return NSMakeRect(0,0,ww,wh) }
    let vr = CGFloat(vw)/CGFloat(vh), wr = ww/wh
    if vr > wr { let rh = ww/vr; return NSMakeRect(0, (wh-rh)/2, ww, rh) }
    else { let rw = wh*vr; return NSMakeRect((ww-rw)/2, 0, rw, wh) }
}

func pixelToNorm(_ px: CGFloat, _ py: CGFloat, _ r: NSRect, _ invW: CGFloat, _ invH: CGFloat) -> (Double,Double)? {
    let lx = px - r.origin.x, ly = py - r.origin.y
    guard lx >= 0, ly >= 0, lx < r.width, ly < r.height else { return nil }
    return (lx * invW, ly * invH)
}
