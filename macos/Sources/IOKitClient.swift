// IOKitClient.swift — Phase 4 dext transport, API-compatible with XPCClient.
//
// Subclasses XPCClient so AppDelegate callbacks and command sites are
// unchanged. Frames arrive via shared memory mapped from the dext
// (CopyClientMemoryForType types 0/1); control via scalar selectors:
//   0 StartCapture  1 StopCapture  2 ChangeMode  3 GetStatus  4 RegisterFrameCallback
// YUY2 frames are memcpy'd into local IOSurfaces (seed bumped via
// Lock/Unlock, mirroring the daemon) so the existing seed-poll display path
// works unchanged. MJPEG frames are copied from mapped memory to Data.
// Frame delivery is callback-driven (selector 4: the dext completes an
// async registration per assembled frame); the 4ms poll timer remains
// only as a fallback when registration fails. Default transport remains
// XPC unless the owner opts in
// (NANOKVM_DEXT env or useDextTransport defaults) AND the dext service is
// present — see AppDelegate.setupCapture.

import CoreVideo
import Foundation
import IOSurface
import IOKit
import QuartzCore
import SystemExtensions

final class IOKitClient: XPCClient {
    private static let selStartCapture: UInt32 = 0
    private static let selStopCapture: UInt32 = 1
    private static let selChangeMode: UInt32 = 2
    private static let selGetStatus: UInt32 = 3
    private static let selRegisterFrameCallback: UInt32 = 4
    private static let selReleaseDevice: UInt32 = 5
    private static let selSetDrainOnly: UInt32 = 6  // perf experiment (Opus-37)

    // v15 (Opus-38): claim contention is not a wedge. The dext returns
    // kIOReturnNotReady (0xe00002d8) when UVCAssistant holds the interface
    // in fallback mode; the app retries StartCapture and must never run
    // selector-5 wedge recovery for these codes (it terminated the dext
    // service permanently on 2026-12-16).
    private static let krNotReadyBits: UInt32 = 0xe00002d8
    private static let krExclusiveAccessBits: UInt32 = 0xe00002c5
    private static let krNotOpenBits: UInt32 = 0xe00002cd
    // Opus-40 dead-connection classification (IOReturn.h values).
    private static let krBadArgumentBits: UInt32 = 0xe00002c2
    private static let krNoDeviceBits: UInt32 = 0xe00002c0
    private static let krNotAttachedBits: UInt32 = 0xe00002d9
    private static let krAbortedBits: UInt32 = 0xe00002eb
    private static let krNotFoundBits: UInt32 = 0xe00002f0
    private static let krNotRespondingBits: UInt32 = 0xe00002ed
    private static let krMachSendInvalidDestBits: UInt32 = 0x10000003

    private var dextConn: io_connect_t = IO_OBJECT_NULL
    private var mappedFrames: [UnsafeMutableRawPointer?] = [nil, nil]
    private var mappedModes: UnsafeMutableRawPointer?
    private var surfaces: [IOSurface?] = [nil, nil]
    private var surfaceW: UInt16 = 0
    private var surfaceH: UInt16 = 0
    private var curW: UInt16 = 0
    private var curH: UInt16 = 0
    private var curUncompressed = false
    private var connectedFlag = false
    private var lastSeq: UInt32 = 0
    private var lastWedgeRecovery = Date.distantPast
    private var captureWanted = false  // pollQueue-confined (v15): startCapture requested before connect succeeded
    // Opus-40 reconnect: consecutive GetStatus trap failures on a dead
    // UC (dext replug/restart). Hard-dead codes reconnect at once;
    // ambiguous codes (incl. BadArgument 0xe00002c2, observed live)
    // after 3 consecutive failures. Never selector 5 here.
    private var statusFailStreak = 0
    private var transportDead = false
    private var startRetryItem: DispatchWorkItem?  // pollQueue-confined (v15)
    private var connectRetryItem: DispatchWorkItem?  // pollQueue-confined (v15)
    private var pollTimer: DispatchSourceTimer?
    // Frame-callback state (pollQueue-confined): a mach receive port +
    // dispatch source; one async selector-4 registration outstanding at
    // a time, re-armed on every completion.
    private var frameCallbackPort: mach_port_t = mach_port_t(MACH_PORT_NULL)
    private var frameCallbackSource: DispatchSourceMachReceive?
    private var callbackRegistered = false
    private var callbackMode = false
    private static let pollQueueKey = DispatchSpecificKey<UInt8>()
    private let pollQueue: DispatchQueue = {
        let q = DispatchQueue(label: "com.nanokvm.dext.poll")
        q.setSpecific(key: IOKitClient.pollQueueKey, value: 1)
        return q
    }()
    private var onPollQueue: Bool { DispatchQueue.getSpecific(key: Self.pollQueueKey) != nil }

    /// Run block on pollQueue — the single owner of dextConn, mappings,
    /// surfaces, and cur* state. Inline when already there.
    private func onPollQueueSync(_ block: () -> Void) {
        if onPollQueue { block() } else { pollQueue.sync(execute: block) }
    }

    // Mapped sizes from IOConnectMapMemory64 — frame copies are bounded
    // by these, never by the dext-supplied byte count alone.
    private var mappedSizes: [Int] = [0, 0]
    private var mappedModesSize: Int = 0
    // YUY2 staging: seqlock validation happens before the blit so a torn
    // frame is never published to a surface with a bumped seed.
    private var stagingData = Data()
    // Prefaulted MJPEG copy pool. Data(bytes:) per frame mmap-faults a
    // fresh ~700KB allocation and vm_copy's it — measured ~4% CPU at
    // 4K60 in the profile. Slots are prefaulted once, handed out via
    // Data(bytesNoCopy:) whose deallocator returns the slot (runs on
    // whichever thread drops the Data — decoder/mailbox — hence the
    // lock). Falls back to a fresh copy when all slots are in flight.
    private struct FrameSlot {
        let storage: UnsafeMutableRawPointer
        let capacity: Int
        var inUse = false
    }
    private var framePool: [FrameSlot] = []
    private let framePoolLock = NSLock()
    private static let framePoolMaxSlots = 3

    private func pooledFrameData(from base: UnsafeMutableRawPointer, bytes: Int) -> Data {
        framePoolLock.lock()
        if let i = framePool.firstIndex(where: { !$0.inUse && $0.capacity >= bytes }) {
            framePool[i].inUse = true
            let storage = framePool[i].storage
            framePoolLock.unlock()
            memcpy(storage, base, bytes)
            return Data(bytesNoCopy: storage, count: bytes, deallocator: .custom({ [weak self] ptr, _ in
                guard let self else { return }
                self.framePoolLock.lock()
                if let j = self.framePool.firstIndex(where: { $0.storage == ptr }) {
                    self.framePool[j].inUse = false
                }
                self.framePoolLock.unlock()
            }))
        }
        if framePool.count < Self.framePoolMaxSlots {
            // Round up to 64KB; prefault every page once.
            let capacity = ((bytes + 0xFFFF) / 0x10000) * 0x10000
            let storage = UnsafeMutableRawPointer.allocate(byteCount: capacity, alignment: 16)
            memset(storage, 0, capacity)
            framePool.append(FrameSlot(storage: storage, capacity: capacity, inUse: true))
            framePoolLock.unlock()
            memcpy(storage, base, bytes)
            return Data(bytesNoCopy: storage, count: bytes, deallocator: .custom({ [weak self] ptr, _ in
                guard let self else { return }
                self.framePoolLock.lock()
                if let j = self.framePool.firstIndex(where: { $0.storage == ptr }) {
                    self.framePool[j].inUse = false
                }
                self.framePoolLock.unlock()
            }))
        }
        framePoolLock.unlock()
        return Data(bytes: base, count: bytes)
    }
    // Bumped by external stop/release/disconnect so a pending wedge
    // recovery reconnect cannot fire against newer user intent.
    private var recoveryGeneration: UInt64 = 0
    private var lastStartFormat: UInt8 = 0
    private var lastStartFrame: UInt8 = 0
    private var lastStartInterval: UInt32 = 0
    private var lastStartFPS: Int = 30
    // Poll backoff: after ~500ms without a new frame, drop 250Hz→50Hz.
    private var pollMissCount = 0
    private var pollThrottled = false

    override var isConnected: Bool { connectedFlag }

    /// MJPEG frames arrive via selector-4 completions — no display
    /// polling to wake. YUY2 frames are seed-polled, so it stays live.
    override var wakePollingNeeded: Bool { curUncompressed }

    // MARK: - Service discovery

    private static func findService() -> io_service_t {
        // Apple dext samples match the user service by name.
        if let dict = IOServiceNameMatching("NanoKVMDriver") {
            let svc = IOServiceGetMatchingService(kIOMainPortDefault, dict)
            if svc != IO_OBJECT_NULL { return svc }
        }
        if let dict = IOServiceMatching("IOUserService") {
            let m = NSMutableDictionary(dictionary: dict)
            m["IOUserClass"] = "NanoKVMDriver"
            let svc = IOServiceGetMatchingService(kIOMainPortDefault, m as CFDictionary)
            if svc != IO_OBJECT_NULL { return svc }
        }
        return IO_OBJECT_NULL
    }

    static func dextServiceAvailable() -> Bool {
        let svc = findService()
        guard svc != IO_OBJECT_NULL else { return false }
        IOObjectRelease(svc)
        return true
    }

    // MARK: - XPCClient overrides

    override func registerDaemon() -> Bool {
        let ok = Self.dextServiceAvailable()
        print(ok ? "Dext: service present" : "Dext: service not found (install/approve the dext, plug in device)")
        return ok
    }

    override func resetHelper() {
        print("Dext: resetHelper no-op (IOKit lifecycle)")
    }

    override func connect() {
        onPollQueueSync { connectLocked() }
    }

    private func connectLocked() {
        guard dextConn == IO_OBJECT_NULL else { return }
        let service = Self.findService()
        guard service != IO_OBJECT_NULL else {
            print("Dext: service not found")
            DispatchQueue.main.async { [weak self] in self?.onError?("Dext service not found") }
            scheduleConnectRetryLocked()
            return
        }
        defer { IOObjectRelease(service) }
        var conn: io_connect_t = IO_OBJECT_NULL
        let kr = IOServiceOpen(service, mach_task_self_, 0, &conn)
        guard kr == kIOReturnSuccess else {
            print("Dext: IOServiceOpen failed: 0x\(String(kr, radix: 16))")
            DispatchQueue.main.async { [weak self] in self?.onError?("Dext open failed") }
            scheduleConnectRetryLocked()
            return
        }
        connectRetryItem?.cancel()
        connectRetryItem = nil
        dextConn = conn
        connectedFlag = true
        transportDead = false
        statusFailStreak = 0
        print("Dext: Connected to com.nanokvm.native.driver")
        if captureWanted {
            startCaptureLocked(formatIndex: lastStartFormat,
                               frameIndex: lastStartFrame,
                               interval: lastStartInterval,
                               targetFPS: lastStartFPS)
        }
        DispatchQueue.main.async { [weak self] in self?.onConnected?() }
    }

    override func disconnect() {
        onPollQueueSync { disconnectLocked() }
    }

    private func disconnectLocked(invalidateRecovery: Bool = true) {
        stallWatchdogTimer?.cancel()
        stallWatchdogTimer = nil
        startRetryItem?.cancel()
        startRetryItem = nil
        connectRetryItem?.cancel()
        connectRetryItem = nil
        if invalidateRecovery { recoveryGeneration += 1 }
        // Tear down the frame callback first: an outstanding async
        // completion must never re-arm against the closing connection.
        frameCallbackSource?.cancel()
        frameCallbackSource = nil
        if frameCallbackPort != mach_port_t(MACH_PORT_NULL) {
            mach_port_deallocate(mach_task_self_, frameCallbackPort)
            frameCallbackPort = mach_port_t(MACH_PORT_NULL)
        }
        callbackRegistered = false
        callbackMode = false
        pollTimer?.cancel()
        pollTimer = nil
        pollThrottled = false
        pollMissCount = 0
        unmapAll()
        if dextConn != IO_OBJECT_NULL {
            IOServiceClose(dextConn)
            dextConn = IO_OBJECT_NULL
        }
        let was = connectedFlag
        connectedFlag = false
        surfaces = [nil, nil]
        surfaceW = 0
        surfaceH = 0
        if was {
            DispatchQueue.main.async { [weak self] in self?.onDisconnected?() }
        }
    }

    override func startCapture(formatIndex: UInt8 = 0, frameIndex: UInt8 = 0,
                               interval: UInt32 = 0, targetFPS: Int = 30) {
        onPollQueueSync {
            startCaptureLocked(formatIndex: formatIndex, frameIndex: frameIndex,
                               interval: interval, targetFPS: targetFPS)
        }
    }

    private func startCaptureLocked(formatIndex: UInt8, frameIndex: UInt8,
                                    interval: UInt32, targetFPS: Int) {
        // Record intent before the guard: if connect has not landed yet
        // (v15 connect-retry path), connectLocked fires this on success.
        captureWanted = true
        lastStartFormat = formatIndex
        lastStartFrame = frameIndex
        lastStartInterval = interval
        lastStartFPS = targetFPS
        guard connectedFlag else { return }
        let (kr, outOpt) = callScalarFull(Self.selStartCapture,
                                   [UInt64(formatIndex), UInt64(frameIndex), UInt64(interval), UInt64(targetFPS)],
                                   outCount: 5)
        guard kr == kIOReturnSuccess, let out = outOpt,
              out.count >= 5, out[0] != 0 else {
            let bits = UInt32(bitPattern: kr)
            if bits == Self.krNotReadyBits || bits == Self.krExclusiveAccessBits || bits == Self.krNotOpenBits {
                // v15: device not yet claimed (fallback race lost / dext
                // still claiming). Retry forever; never wedge-recover —
                // selector 5 would terminate the dext service outright.
                print("Dext: startCapture 0x\(String(bits, radix: 16)) — not claimed yet, retry in 2s")
                scheduleStartRetryLocked()
                return
            }
            if !attemptWedgeRecoveryLocked() {
                DispatchQueue.main.async { [weak self] in self?.onError?("Dext startCapture failed") }
            }
            return
        }
        startRetryItem?.cancel()
        startRetryItem = nil
        applyConfig(isUncompressed: out[1] != 0, width: UInt16(out[2]), height: UInt16(out[3]),
                    interval: UInt32(out[4]))
        // Perf measurement only (Opus-37): env-gated drain-only in dext.
        if ProcessInfo.processInfo.environment["NANOKVM_DRAINONLY"] != nil {
            print("Dext: drain-only ON (perf floor measurement)")
            _ = callScalar(Self.selSetDrainOnly, [1], outCount: 1)
        }
        startPolling()
    }

    /// v15: retry StartCapture after 2 s while the dext is unclaimed.
    /// PollQueue-confined; cancelled by disconnect/stopCapture/success.
    private func scheduleStartRetryLocked() {
        startRetryItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.onPollQueueSync {
                guard self.connectedFlag else { return }
                self.startCaptureLocked(formatIndex: self.lastStartFormat,
                                        frameIndex: self.lastStartFrame,
                                        interval: self.lastStartInterval,
                                        targetFPS: self.lastStartFPS)
            }
        }
        startRetryItem = item
        pollQueue.asyncAfter(deadline: .now() + 2.0, execute: item)
    }

    /// v15: retry connect after 2 s (dext service may appear later —
    /// e.g. sysext respawn after upgrade). PollQueue-confined.
    private func scheduleConnectRetryLocked() {
        connectRetryItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.onPollQueueSync { self.connectLocked() }
        }
        connectRetryItem = item
        pollQueue.asyncAfter(deadline: .now() + 2.0, execute: item)
    }

    /// Wedge recovery (Opus round 12, app-driven F4): the dext's own Open
    /// retries are exhausted, so ask it to Terminate+rematch (selector 5,
    /// no sysext deactivation) and reconnect. Rate-limited to 1/60 s; any
    /// activation during the retest matrix means the primary fix failed.
    @discardableResult
    private func attemptWedgeRecoveryLocked() -> Bool {
        // Opus-40: transport-dead reconnect owns dead connections; wedge
        // recovery (selector 5) must never fire for them.
        guard !transportDead else { return false }
        let now = Date()
        guard now.timeIntervalSince(lastWedgeRecovery) >= 60 else { return false }
        lastWedgeRecovery = now
        print("Dext: startCapture failed — wedge recovery (selector 5 + reconnect)")
        _ = callScalar(Self.selReleaseDevice, [], outCount: 1)
        let gen = recoveryGeneration
        disconnectLocked(invalidateRecovery: false)
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
            guard let self else { return }
            self.onPollQueueSync {
                // Superseded by a user freeze/release/quit meanwhile?
                guard gen == self.recoveryGeneration else { return }
                self.connectLocked()
                guard self.connectedFlag else { return }
                // A fresh dext process needs capture re-issued.
                self.startCaptureLocked(formatIndex: self.lastStartFormat,
                                        frameIndex: self.lastStartFrame,
                                        interval: self.lastStartInterval,
                                        targetFPS: self.lastStartFPS)
            }
        }
        return true
    }

    override func changeMode(formatIndex: UInt8, frameIndex: UInt8, interval: UInt32) {
        onPollQueueSync {
            guard connectedFlag else { return }
            guard let out = callScalar(Self.selChangeMode,
                                       [UInt64(formatIndex), UInt64(frameIndex), UInt64(interval)],
                                       outCount: 5),
                  out.count >= 5, out[0] != 0 else {
                DispatchQueue.main.async { [weak self] in self?.onError?("Dext changeMode failed") }
                return
            }
            recoveryGeneration += 1
            lastSeq = 0
            applyConfig(isUncompressed: out[1] != 0, width: UInt16(out[2]), height: UInt16(out[3]),
                        interval: UInt32(out[4]))
        }
    }

    override func stopCapture() {
        onPollQueueSync {
            self.captureWanted = false
            self.startRetryItem?.cancel()
            self.startRetryItem = nil
            recoveryGeneration += 1
            guard connectedFlag else { return }
            _ = callScalar(Self.selStopCapture, [], outCount: 1)
        }
    }

    /// Selector 5 only (free the USB open + dext terminate) without the
    /// system-extension deactivation — for the in-app device release,
    /// where the dext should stay activatable for the next connect.
    func releaseDeviceOnly() {
        onPollQueueSync {
            recoveryGeneration += 1
            guard connectedFlag else { return }
            _ = callScalar(Self.selReleaseDevice, [], outCount: 1)
        }
    }

    /// Quit-path release with completion. Connects first if needed (the
    /// quit-while-frozen path disconnects before terminate): selector 5
    /// frees the USB open and the dext terminates itself. The extension
    /// is NEVER deactivated (Opus-47): deactivation bricks the next
    /// launch (black window until the driver is re-enabled in System
    /// Settings), while selector 5 alone is the proven-sufficient
    /// release — identical to releaseDeviceOnly, which has always
    /// worked. Residual risk, accepted: the dext's device match can
    /// exclude other drivers/software from the MS2133 even while idle.
    /// Completion fires exactly once on main on every path; a
    /// selector-5 IPC error (dext terminating mid-call) counts as success.
    func releaseDext(completion: (() -> Void)? = nil) {
        onPollQueueSync {
            recoveryGeneration += 1
            if dextConn == IO_OBJECT_NULL {
                connectLocked()
            }
            if dextConn != IO_OBJECT_NULL {
                _ = callScalarFull(Self.selReleaseDevice, [], outCount: 1)
            }
            disconnectLocked(invalidateRecovery: false)
            if let completion {
                DispatchQueue.main.async(execute: completion)
            }
        }
    }

    override func wake() {
        pollQueue.async { [weak self] in self?.pollOnce() }
    }

    override func setFocus(_ focused: Bool) {
        // Dext has no idle gating in v1; focus only affects poll rate later.
    }

    // MARK: - Scalar calls

    private func callScalar(_ selector: UInt32, _ inputs: [UInt64], outCount: Int) -> [UInt64]? {
        let (_, out) = callScalarFull(selector, inputs, outCount: outCount)
        return out
    }

    /// Like callScalar but preserves the kern_return_t so callers can
    /// distinguish claim contention (NotReady/ExclusiveAccess/NotOpen)
    /// from real wedges (v15).
    private func callScalarFull(_ selector: UInt32, _ inputs: [UInt64], outCount: Int) -> (kern_return_t, [UInt64]?) {
        guard dextConn != IO_OBJECT_NULL else { return (kIOReturnNoDevice, nil) }
        var out = [UInt64](repeating: 0, count: max(outCount, 1))
        var outLen = UInt32(outCount)
        let kr = IOConnectCallScalarMethod(dextConn, selector, inputs, UInt32(inputs.count), &out, &outLen)
        guard kr == kIOReturnSuccess else {
            print("Dext: selector \(selector) failed: 0x\(String(kr, radix: 16))")
            return (kr, nil)
        }
        // Honor the actual returned scalar count — a short reply must
        // not masquerade as zeros at indices the caller then trusts.
        return (kr, Array(out.prefix(Int(min(outLen, UInt32(out.count))))))
    }

    private func status() -> [UInt64]? {
        callScalar(Self.selGetStatus, [], outCount: 16)
    }

    /// GetStatus with kern_return preserved (Opus-40 reconnect trigger).
    private func statusTrap() -> (kern_return_t, [UInt64]?) {
        callScalarFull(Self.selGetStatus, [], outCount: 16)
    }

    /// Opus-40: a dead UC (dext replug/restart) must tear down and
    /// reconnect — never wedge-recover (selector 5). PollQueue-confined.
    private func noteStatusFailureLocked(kr: kern_return_t) {
        let bits = UInt32(bitPattern: kr)
        let hardDead = bits == Self.krMachSendInvalidDestBits
            || bits == Self.krNoDeviceBits
            || bits == Self.krNotAttachedBits
        let softDead = bits == Self.krBadArgumentBits
            || bits == Self.krAbortedBits
            || bits == Self.krNotFoundBits
            || bits == Self.krNotRespondingBits
        guard hardDead || softDead else {
            statusFailStreak = 0
            return
        }
        statusFailStreak += 1
        guard hardDead || statusFailStreak >= 3 else { return }
        print("Dext: status failed 0x\(String(bits, radix: 16)) x\(statusFailStreak) — connection dead, reconnecting (no selector 5)")
        transportDead = true
        statusFailStreak = 0
        disconnectLocked()
        scheduleConnectRetryLocked()
    }

    // MARK: - Shared memory mapping

    private func mapMemory(type: UInt32) -> (ptr: UnsafeMutableRawPointer, size: Int)? {
        guard dextConn != IO_OBJECT_NULL else { return nil }
        var addr: mach_vm_address_t = 0
        var size: mach_vm_size_t = 0
        let kr = IOConnectMapMemory64(dextConn, type, mach_task_self_, &addr, &size, UInt32(kIOMapAnywhere))
        guard kr == kIOReturnSuccess, addr != 0 else {
            print("Dext: map type \(type) failed: 0x\(String(kr, radix: 16))")
            return nil
        }
        return (UnsafeMutableRawPointer(bitPattern: UInt(addr))!, Int(size))
    }

    private func unmapMemory(type: UInt32, ptr: UnsafeMutableRawPointer?) {
        guard dextConn != IO_OBJECT_NULL, let ptr else { return }
        IOConnectUnmapMemory64(dextConn, type, mach_task_self_, mach_vm_address_t(UInt(bitPattern: ptr)))
    }

    private func unmapAll() {
        for i in 0..<2 {
            unmapMemory(type: UInt32(i), ptr: mappedFrames[i])
            mappedFrames[i] = nil
            mappedSizes[i] = 0
        }
        unmapMemory(type: 2, ptr: mappedModes)
        mappedModes = nil
        mappedModesSize = 0
    }

    // MARK: - Configuration

    private func applyConfig(isUncompressed: Bool, width: UInt16, height: UInt16, interval: UInt32) {
        let dimsChanged = width != curW || height != curH
        curUncompressed = isUncompressed
        curW = width
        curH = height

        // The dext may reallocate its frame buffers on a mode change;
        // never keep mappings (or their sizes) across a dimension change.
        if dimsChanged {
            unmapAll()
        }

        for i in 0..<2 where mappedFrames[i] == nil {
            if let mapped = mapMemory(type: UInt32(i)) {
                mappedFrames[i] = mapped.ptr
                mappedSizes[i] = mapped.size
            }
        }

        if mappedModes == nil {
            if let mapped = mapMemory(type: 2) {
                mappedModes = mapped.ptr
                mappedModesSize = mapped.size
            }
        }
        if let st = status(), st.count >= 13, let modesPtr = mappedModes {
            let modesLen = min(Int(truncatingIfNeeded: st[12]), mappedModesSize)
            if modesLen > 0 {
                let data = Data(bytes: modesPtr, count: modesLen)
                let modes = UVCFrameDesc.deserializeArray(from: data)
                if !modes.isEmpty {
                    DispatchQueue.main.async { [weak self] in self?.onModeList?(modes, interval) }
                }
            }
        }

        if isUncompressed {
            if surfaceW != width || surfaceH != height {
                let props: [IOSurfacePropertyKey: Any] = [
                    .width: Int(width),
                    .height: Int(height),
                    .bytesPerRow: Int(width) * 2,
                    .bytesPerElement: 2,
                    .pixelFormat: kCVPixelFormatType_422YpCbCr8_yuvs,
                ]
                surfaces = [IOSurface(properties: props), IOSurface(properties: props)]
                surfaceW = width
                surfaceH = height
            }
            if let s0 = surfaces[0], let s1 = surfaces[1] {
                print("Dext: YUY2 IOSurfaces \(width)x\(height)")
                DispatchQueue.main.async { [weak self] in
                    self?.onSurfacesReady?(true, width, height, s0, s1)
                }
            }
        } else {
            print("Dext: MJPEG mode — \(width)x\(height)")
            DispatchQueue.main.async { [weak self] in
                self?.onMJPEGConfig?(false, width, height)
            }
        }
    }

    // MARK: - Frame polling

    private func startPolling() {
        pollMissCount = 0
        pollThrottled = false
        if registerFrameCallback() {
            callbackMode = true
            print("Dext: frame callback mode (no polling)")
            // Catch-up: frames published before registration never fire a
            // completion, and on a static screen no distinct frame follows
            // — without this the window stays black until content changes.
            _ = pollOnce()
            armStallWatchdogLocked()
            return
        }
        callbackMode = false
        print("Dext: frame callback registration failed — polling fallback")
        reschedulePoll(intervalMs: 4)
    }

    /// Create the receive port + dispatch source (once; reused across
    /// reconnects until disconnectLocked deallocates it) and arm the
    /// first selector-4 registration.
    @discardableResult
    private func registerFrameCallback() -> Bool {
        guard dextConn != IO_OBJECT_NULL else { return false }
        if frameCallbackSource == nil {
            var port: mach_port_t = mach_port_t(MACH_PORT_NULL)
            guard mach_port_allocate(mach_task_self_, MACH_PORT_RIGHT_RECEIVE, &port) == KERN_SUCCESS else {
                print("Dext: mach_port_allocate failed")
                return false
            }
            guard mach_port_insert_right(mach_task_self_, port, port,
                                         mach_msg_type_name_t(MACH_MSG_TYPE_MAKE_SEND)) == KERN_SUCCESS else {
                print("Dext: mach_port_insert_right failed")
                mach_port_deallocate(mach_task_self_, port)
                return false
            }
            let src = DispatchSource.makeMachReceiveSource(port: port, queue: pollQueue)
            frameCallbackPort = port
            frameCallbackSource = src
            src.setEventHandler { [weak self] in self?.onFrameCallback() }
            src.resume()
        }
        return armFrameCallback()
    }

    /// Register the async frame-ready completion with the dext. The
    /// dext stores this one action and completes it (seq, buffer,
    /// bytes) on every assembled frame — registration is persistent,
    /// no per-frame re-arm (see onFrameCallback).
    @discardableResult
    private func armFrameCallback() -> Bool {
        guard connectedFlag, dextConn != IO_OBJECT_NULL, !callbackRegistered,
              frameCallbackPort != mach_port_t(MACH_PORT_NULL) else {
            return callbackRegistered
        }
        var reference: UInt64 = 0
        var out = [UInt64](repeating: 0, count: 3)
        var outLen: UInt32 = 3
        var structLen: Int = 0
        let kr = IOConnectCallAsyncMethod(dextConn, Self.selRegisterFrameCallback,
                                          frameCallbackPort, &reference, UInt32(1),
                                          nil, UInt32(0), nil, 0, &out, &outLen, nil, &structLen)
        guard kr == kIOReturnSuccess else {
            print("Dext: selector 4 register failed: 0x\(String(kr, radix: 16))")
            return false
        }
        callbackRegistered = true
        return true
    }

    /// Runs on pollQueue (the mach source's queue) per frame completion.
    ///
    /// Registration is persistent (see the stored-action note at
    /// cbGeneration): this handler never re-registers in the hot path.
    /// Replacing the dext-stored action used to post an abort
    /// completion back to our port, looping handler → register →
    /// abort at trap rate (measured ~60% CPU at idle).
    /// Consume all pending completion messages. A mach-receive dispatch
    /// source is level-triggered: it re-fires as long as messages remain
    /// queued, and the handler is responsible for receiving them. Not
    /// consuming looped the handler at trap rate (measured ~60% CPU at
    /// idle with zero frames delivered).
    // Completion payload (pollQueue-confined): the dext's AsyncCompletion
    // scalars (seq, bufferIndex, bytes) ride in the reply message body.
    // Wire layout verified on hardware (7/7 messages): UInt32 seq at byte
    // offset 100, bufferIndex at 108, bytes at 116 (each the high half of
    // its 8-byte slot). Last drained message wins (coalescing).
    private struct CbPayload { let seq: UInt32; let idx: Int; let bytes: Int }
    private var pendingPayload: CbPayload?
    // Persistent registration: the dext stores ONE OSAction at selector 4
    // and calls AsyncCompletion on that same retained action for every
    // assembled frame (NanoKVMDriver.cpp frame-complete path). Verified
    // live: completions keep arriving at 60fps with zero re-arms.
    // Re-arming per frame was pure churn — replacing the stored action
    // posts an abort completion, which looped the handler (measured).
    // A coalesced watchdog re-arms only if completions stall >200ms.
    private var cbGeneration = 0
    private var cbWatchdogPending = false
    // Opus-40 follow-up (found in test): in callback mode a dead UC
    // produces no callbacks, so the status-trap reconnect trigger never
    // runs. This 1s pollQueue timer probes pollOnce whenever callbacks
    // stall >1.5s (static screen: 1 trap/s, streak resets on success).
    private var stallWatchdogTimer: DispatchSourceTimer?
    private var lastCallbackTime: Double = 0
    private func armStallWatchdogLocked() {
        guard stallWatchdogTimer == nil else { return }
        lastCallbackTime = CACurrentMediaTime()
        let t = DispatchSource.makeTimerSource(queue: pollQueue)
        t.schedule(deadline: .now() + 1, repeating: 1)
        t.setEventHandler { [weak self] in
            guard let self else { return }
            guard self.connectedFlag,
                  CACurrentMediaTime() - self.lastCallbackTime > 1.5 else { return }
            _ = self.pollOnce()
        }
        t.resume()
        stallWatchdogTimer = t
    }

    private func drainFrameCallbackPort() {
        guard frameCallbackPort != mach_port_t(MACH_PORT_NULL) else { return }
        var buffer = [UInt8](repeating: 0, count: 8192)
        let capacity = mach_msg_size_t(buffer.count)
        buffer.withUnsafeMutableBufferPointer { buf in
            guard let base = buf.baseAddress else { return }
            let header = UnsafeMutablePointer<mach_msg_header_t>(OpaquePointer(base))
            let raw = UnsafeRawPointer(base)
            // The source fired, so at least one message is queued:
            // receive it (blocking is safe), then drain without waiting.
            var kr = mach_msg(header, mach_msg_option_t(MACH_RCV_MSG | MACH_RCV_LARGE),
                              0, capacity, frameCallbackPort, 0,
                              mach_port_t(MACH_PORT_NULL))
            while kr == KERN_SUCCESS {
                if header.pointee.msgh_size >= 120 {
                    pendingPayload = CbPayload(
                        seq: raw.loadUnaligned(fromByteOffset: 100, as: UInt32.self),
                        idx: Int(raw.loadUnaligned(fromByteOffset: 108, as: UInt32.self)),
                        bytes: Int(raw.loadUnaligned(fromByteOffset: 116, as: UInt32.self)))
                }
                kr = mach_msg(header, mach_msg_option_t(MACH_RCV_MSG | MACH_RCV_LARGE | MACH_RCV_TIMEOUT),
                              0, capacity, frameCallbackPort, 0,
                              mach_port_t(MACH_PORT_NULL))
            }
        }
    }

    private func onFrameCallback() {
        lastCallbackTime = CACurrentMediaTime()
        drainFrameCallbackPort()
        cbGeneration += 1
        _ = pollOnce()
        // Never re-arms in the hot path (see registration note above).
        // One coalesced watchdog at a time: if the generation has not
        // moved in 200ms the action died — re-register once, else fall
        // back to polling rather than freezing silently.
        guard !cbWatchdogPending else { return }
        cbWatchdogPending = true
        let gen = cbGeneration
        pollQueue.asyncAfter(deadline: .now() + .milliseconds(200)) { [weak self] in
            guard let self else { return }
            self.cbWatchdogPending = false
            guard self.connectedFlag, self.callbackMode,
                  self.cbGeneration == gen else { return }
            _ = self.pollOnce()
            self.callbackRegistered = false
            if !self.armFrameCallback() {
                self.callbackMode = false
                print("Dext: frame callback watchdog re-arm failed — polling fallback")
                self.reschedulePoll(intervalMs: 4)
            }
        }
    }

    /// Recreate the poll timer at a new interval. Runs on pollQueue
    /// (including from inside pollOnce — cancelling a source from its
    /// own handler is safe; the new source takes over next tick).
    private func reschedulePoll(intervalMs: Int) {
        pollTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: pollQueue)
        timer.schedule(deadline: .now() + .milliseconds(intervalMs), repeating: .milliseconds(intervalMs), leeway: .milliseconds(1))
        timer.setEventHandler { [weak self] in self?.pollOnce() }
        timer.resume()
        pollTimer = timer
    }

    private func notePollMiss() {
        pollMissCount += 1
        // Callback mode has no timer to throttle — never create one here.
        if pollMissCount == 125, !pollThrottled, !callbackMode {
            pollThrottled = true
            reschedulePoll(intervalMs: 20)
        }
    }

    private func notePollHit() {
        statusFailStreak = 0
        pollMissCount = 0
        if pollThrottled {
            pollThrottled = false
            if !callbackMode { reschedulePoll(intervalMs: 4) }
        }
    }

    /// Returns true when a new frame was delivered to the consumer.
    @discardableResult
    private func pollOnce() -> Bool {
        guard connectedFlag else { return false }
        // Payload first: the completion message already carries
        // (seq, idx, bytes) — verified on hardware. Falls back to the
        // status trap when no payload is pending (timer mode) or the
        // payload fails bounds validation. Drops one Status trap/frame.
        let seq: UInt32
        let idx: Int
        let bytes: Int
        if let p = pendingPayload, p.idx >= 0, p.idx < mappedFrames.count,
           p.bytes > 0, p.bytes <= mappedSizes[p.idx] {
            seq = p.seq; idx = p.idx; bytes = p.bytes
        } else {
            let (skr, stOpt) = statusTrap()
            guard skr == kIOReturnSuccess, let st = stOpt, st.count >= 13 else {
                if skr != kIOReturnSuccess { noteStatusFailureLocked(kr: skr) }
                return false
            }
            statusFailStreak = 0
            seq = UInt32(truncatingIfNeeded: st[6])
            idx = Int(st[7])
            bytes = Int(st[8])
        }
        pendingPayload = nil
        guard seq != 0, seq != lastSeq else { notePollMiss(); return false }
        guard (idx == 0 || idx == 1), bytes > 0, let base = mappedFrames[idx] else { return false }
        // The dext-supplied byte count is never trusted against the
        // mapping: a stale status after a mode change must not read
        // past the mapped region.
        guard bytes <= mappedSizes[idx] else {
            print("Dext: status bytes \(bytes) exceed mapping \(mappedSizes[idx]) — dropping frame")
            return false
        }
        notePollHit()

        if curUncompressed {
            guard let surf = surfaces[idx] else { return false }
            let cap = min(bytes, surf.bytesPerRow * surf.height)
            // Stage first, validate the seqlock, then blit: a torn copy
            // must never reach the surface (unlock would publish its seed).
            if stagingData.count < cap { stagingData = Data(count: cap) }
            stagingData.withUnsafeMutableBytes { dst in
                if let dstBase = dst.baseAddress { memcpy(dstBase, base, cap) }
            }
            guard let st2 = status(), st2.count >= 13,
                  UInt32(truncatingIfNeeded: st2[6]) == seq, Int(st2[7]) == idx else { return false }
            lastSeq = seq
            IOSurfaceLock(surf, [], nil)
            stagingData.withUnsafeBytes { src in
                if let srcBase = src.baseAddress { memcpy(surf.baseAddress, srcBase, cap) }
            }
            IOSurfaceUnlock(surf, [], nil)
        } else {
            // No seqlock re-read on the MJPEG path: payload seq is the
            // dext's completion-time truth, the slot cannot recycle for
            // ~16ms, and the copy below takes ~1ms. A torn read fails
            // SOI/EOI/VT validation in the decoder and drops cleanly.
            lastSeq = seq
            if let shared = onMJPEGSharedFrame {
                // Zero-copy: pointer into the mapped slot. The decoder
                // age-checks before use and copies on any doubt.
                shared(base, bytes)
            } else {
                onMJPEGFrame?(pooledFrameData(from: base, bytes: bytes))
            }
        }
        return true
    }
}
