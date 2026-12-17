// XPCClient.swift — App-side XPC client for communicating with the helper daemon
// Uses C XPC API for IOSurface transfer via IOSurfaceLookupFromXPCObject.

import Foundation
import IOSurface
import ServiceManagement

class XPCClient {
    private var connection: xpc_connection_t?
    private static let queueKey = DispatchSpecificKey<UInt8>()
    private let queue: DispatchQueue = {
        let q = DispatchQueue(label: "com.nanokvm.xpc.client")
        q.setSpecific(key: XPCClient.queueKey, value: 1)
        return q
    }()
    private var onOwnQueue: Bool { DispatchQueue.getSpecific(key: Self.queueKey) != nil }

    /// Run block on the connection queue (inline if already there).
    /// connection/shouldReconnect are confined to this queue.
    private func withQueue(_ block: () -> Void) {
        if onOwnQueue { block() } else { queue.sync(execute: block) }
    }

    var isConnected: Bool {
        var connected = false
        withQueue { connected = connection != nil }
        return connected
    }

    /// Whether AppDelegate.wakeDisplayPolling() has work to do for this
    /// transport. The helper/XPC path and the dext YUY2 (seed-polled)
    /// path need it; the dext MJPEG callback path does not — frames
    /// arrive via mach completions, and every wake call otherwise just
    /// churns a queue hop + timer checks at mouse-report rate.
    var wakePollingNeeded: Bool { true }

    // IOSurfaces received from daemon
    private(set) var ioSurfaces: [IOSurface?] = [nil, nil]

    // Callbacks
    var onSurfacesReady: ((_ isUncompressed: Bool, _ width: UInt16, _ height: UInt16,
                           _ surface0: IOSurface, _ surface1: IOSurface) -> Void)?
    var onModeList: ((_ modes: [UVCFrameDesc], _ currentInterval: UInt32) -> Void)?
    var onMJPEGConfig: ((_ isUncompressed: Bool, _ width: UInt16, _ height: UInt16) -> Void)?
    var onMJPEGFrame: ((_ data: Data) -> Void)?
    /// Zero-copy MJPEG delivery (dext transport): pointer into the mapped
    /// frame slot + byte count. The slot stays valid until the dext
    /// toggles back to it two assemblies later; consumers must decode
    /// promptly (the decoder's mailbox age-checks and falls back to a
    /// copy when stale). Nil on the helper transport.
    var onMJPEGSharedFrame: ((_ base: UnsafeMutableRawPointer, _ bytes: Int) -> Void)?
    var onConnected: (() -> Void)?
    var onDisconnected: (() -> Void)?
    var onError: ((_ message: String) -> Void)?

    private var shouldReconnect = true

    // MARK: - Daemon Registration (SMAppService)

    @available(macOS 13.0, *)
    func registerDaemon() -> Bool {
        let service = SMAppService.daemon(plistName: "com.nanokvm.helper.plist")
        do {
            switch service.status {
            case .enabled:
                print("XPC: Daemon already registered and enabled")
                return true
            case .requiresApproval:
                print("XPC: Daemon requires user approval — opening System Settings")
                SMAppService.openSystemSettingsLoginItems()
                return false
            default:
                try service.register()
                print("XPC: Daemon registered successfully")
                return true
            }
        } catch {
            print("XPC: SMAppService registration failed: \(error)")
            print("XPC: (This is normal during development — use dev-install.sh to register manually)")
            return false
        }
    }

    // MARK: - Reset (kill helper for fresh state)

    /// Send a Reset message to the helper, telling it to exit so launchd respawns
    /// it with fresh IORegistry handles. Call on app launch — the helper's cached
    /// io_service_t handles go stale after the USB device is unplugged/replugged.
    /// Blocks briefly while the helper exits.
    func resetHelper() {
        let conn = xpc_connection_create_mach_service(
            kHelperMachService,
            queue,
            UInt64(XPC_CONNECTION_MACH_SERVICE_PRIVILEGED)
        )
        xpc_connection_set_event_handler(conn) { _ in }
        xpc_connection_resume(conn)

        let msg = xpc_dictionary_create(nil, nil, 0)
        xpc_dictionary_set_string(msg, kXPCType, kXPCTypeReset)
        xpc_connection_send_message(conn, msg)
        xpc_connection_send_barrier(conn) {}
        xpc_connection_cancel(conn)

        // Give launchd a moment to reap the helper so the next connect()
        // hits a freshly-spawned process.
        usleep(300_000)
        print("XPC: Helper reset (waited for launchd respawn)")
    }

    // MARK: - Connection

    func connect() {
        withQueue { connectLocked() }
    }

    private func connectLocked() {
        // Idempotent: freeze-exit, refresh timer, audio wake, and the
        // reconnect path all call connect(); never orphan a live
        // connection by overwriting it without cancelling.
        guard connection == nil else { return }
        shouldReconnect = true
        let conn = xpc_connection_create_mach_service(
            kHelperMachService,
            queue,
            UInt64(XPC_CONNECTION_MACH_SERVICE_PRIVILEGED)
        )

        xpc_connection_set_event_handler(conn) { [weak self] event in
            guard let self else { return }
            if xpc_get_type(event) == XPC_TYPE_ERROR {
                if event === XPC_ERROR_CONNECTION_INVALID {
                    // Connection-specific: a stale handler from a replaced
                    // connection must not nil out the newer live one.
                    guard self.connection === conn else { return }
                    print("XPC: Connection invalidated")
                    self.connection = nil
                    self.ioSurfaces = [nil, nil]
                    let shouldReconnect = self.shouldReconnect
                    if shouldReconnect {
                        DispatchQueue.main.async { self.onDisconnected?() }
                        self.queue.asyncAfter(deadline: .now() + 1) { [weak self] in
                            guard let self, self.shouldReconnect else { return }
                            self.connectLocked()
                        }
                    }
                    // Self-initiated disconnect (shouldReconnect == false):
                    // no spurious onDisconnected after our own teardown.
                } else if event === XPC_ERROR_CONNECTION_INTERRUPTED {
                    // The connection object stays valid and re-establishes
                    // lazily; creating a second one would leak the first.
                    // INVALID (above) drives the actual reconnect.
                    print("XPC: Connection interrupted (keeps existing connection)")
                }
                return
            }
            // Handle pushed messages from daemon (MJPEG frames, errors)
            if xpc_get_type(event) == XPC_TYPE_DICTIONARY {
                self.handlePushedMessage(event)
            }
        }

        xpc_connection_resume(conn)
        self.connection = conn
        print("XPC: Connected to \(kHelperMachService)")
        DispatchQueue.main.async { self.onConnected?() }
    }

    func disconnect() {
        withQueue {
            shouldReconnect = false
            ioSurfaces = [nil, nil]
            if let conn = connection {
                // Just cancel — daemon detects disconnect via XPC_ERROR_CONNECTION_INVALID
                // and idles the stream. No stop_capture needed.
                xpc_connection_cancel(conn)
            }
            connection = nil
        }
    }

    /// Capture the live connection under queue confinement.
    private func liveConnection() -> xpc_connection_t? {
        var conn: xpc_connection_t?
        withQueue { conn = connection }
        return conn
    }

    // MARK: - Commands

    func startCapture(formatIndex: UInt8 = 0, frameIndex: UInt8 = 0,
                      interval: UInt32 = 0, targetFPS: Int = 30) {
        guard let conn = liveConnection() else { return }

        let msg = xpc_dictionary_create(nil, nil, 0)
        xpc_dictionary_set_string(msg, kXPCType, kXPCTypeStartCapture)
        xpc_dictionary_set_int64(msg, kXPCFormatIndex, Int64(formatIndex))
        xpc_dictionary_set_int64(msg, kXPCFrameIndex, Int64(frameIndex))
        xpc_dictionary_set_int64(msg, kXPCInterval, Int64(interval))
        xpc_dictionary_set_int64(msg, kXPCTargetFPS, Int64(targetFPS))

        xpc_connection_send_message_with_reply(conn, msg, queue) { [weak self] reply in
            self?.handleCaptureReply(reply)
        }
    }

    func changeMode(formatIndex: UInt8, frameIndex: UInt8, interval: UInt32) {
        guard let conn = liveConnection() else { return }

        let msg = xpc_dictionary_create(nil, nil, 0)
        xpc_dictionary_set_string(msg, kXPCType, kXPCTypeChangeMode)
        xpc_dictionary_set_int64(msg, kXPCFormatIndex, Int64(formatIndex))
        xpc_dictionary_set_int64(msg, kXPCFrameIndex, Int64(frameIndex))
        xpc_dictionary_set_int64(msg, kXPCInterval, Int64(interval))

        xpc_connection_send_message_with_reply(conn, msg, queue) { [weak self] reply in
            self?.handleCaptureReply(reply)
        }
    }

    func stopCapture() {
        guard let conn = liveConnection() else { return }
        let msg = xpc_dictionary_create(nil, nil, 0)
        xpc_dictionary_set_string(msg, kXPCType, kXPCTypeStopCapture)
        xpc_connection_send_message_with_reply(conn, msg, nil) { _ in }
    }

    /// Fire-and-forget: tell daemon to wake from USB idle immediately.
    func wake() {
        guard let conn = liveConnection() else { return }
        let msg = xpc_dictionary_create(nil, nil, 0)
        xpc_dictionary_set_string(msg, kXPCType, kXPCTypeWake)
        xpc_connection_send_message(conn, msg)
    }

    /// Fire-and-forget: tell daemon whether the app's window is focused.
    /// Daemon uses this to gate aggressive USB idle entry — focused windows hold
    /// off idle until 60s past the last user input so slow screen updates remain
    /// visible without requiring mouse activity.
    func setFocus(_ focused: Bool) {
        guard let conn = liveConnection() else { return }
        let msg = xpc_dictionary_create(nil, nil, 0)
        xpc_dictionary_set_string(msg, kXPCType, kXPCTypeSetFocus)
        xpc_dictionary_set_bool(msg, kXPCFocused, focused)
        xpc_connection_send_message(conn, msg)
    }

    // MARK: - Reply Handling

    private func handleCaptureReply(_ reply: xpc_object_t) {
        guard xpc_get_type(reply) == XPC_TYPE_DICTIONARY else {
            if xpc_get_type(reply) == XPC_TYPE_ERROR {
                print("XPC: Capture request failed — daemon error")
                DispatchQueue.main.async { self.onError?("Daemon connection failed") }
            }
            return
        }

        guard xpc_dictionary_get_bool(reply, kXPCSuccess) else {
            print("XPC: Capture request returned failure")
            return
        }

        let isUncompressed = xpc_dictionary_get_bool(reply, kXPCIsUncompressed)
        // Clamp instead of trapping conversions on daemon-supplied values.
        let width = UInt16(clamping: xpc_dictionary_get_int64(reply, kXPCWidth))
        let height = UInt16(clamping: xpc_dictionary_get_int64(reply, kXPCHeight))
        let interval = UInt32(clamping: xpc_dictionary_get_int64(reply, kXPCInterval))

        // Parse available modes
        var modesLength = 0
        if let modesPtr = xpc_dictionary_get_data(reply, kXPCModesData, &modesLength), modesLength > 0 {
            let modesData = Data(bytes: modesPtr, count: modesLength)
            let modes = UVCFrameDesc.deserializeArray(from: modesData)
            if !modes.isEmpty {
                DispatchQueue.main.async { self.onModeList?(modes, interval) }
            }
        }

        // Extract IOSurfaces from XPC objects
        if let xpcS0 = xpc_dictionary_get_value(reply, kXPCSurface0),
           let xpcS1 = xpc_dictionary_get_value(reply, kXPCSurface1) {
            let s0 = IOSurfaceLookupFromXPCObject(xpcS0) as IOSurface?
            let s1 = IOSurfaceLookupFromXPCObject(xpcS1) as IOSurface?

            if let s0, let s1 {
                self.ioSurfaces = [s0, s1]
                print("XPC: Received IOSurfaces — \(s0.width)x\(s0.height)")
                DispatchQueue.main.async {
                    self.onSurfacesReady?(isUncompressed, width, height, s0, s1)
                }
                return
            } else {
                print("XPC: IOSurfaceLookupFromXPCObject failed")
            }
        }

        // No IOSurfaces — MJPEG mode
        if !isUncompressed {
            print("XPC: MJPEG mode — \(width)x\(height)")
            DispatchQueue.main.async {
                self.onMJPEGConfig?(isUncompressed, width, height)
            }
        }
    }

    // MARK: - Pushed Messages from Daemon

    private func handlePushedMessage(_ message: xpc_object_t) {
        guard let typePtr = xpc_dictionary_get_string(message, kXPCType) else { return }
        let type = String(cString: typePtr)

        switch type {
        case kXPCTypeFrame:
            // MJPEG frame pushed from daemon. Zero-copy: wrap the XPC message's
            // frame bytes directly instead of malloc+memcpy+free of ~0.5-2MB per
            // frame (was ~300ms/30s at 4K60). The deallocator closure retains the
            // xpc message, keeping the bytes valid until every holder of the Data
            // (including the decoder's previousFrameData) has released it.
            var length = 0
            guard let ptr = xpc_dictionary_get_data(message, kXPCFrameData, &length),
                  length > 0 else { return }
            let data = Data(bytesNoCopy: UnsafeMutableRawPointer(mutating: ptr),
                            count: length,
                            deallocator: .custom { _, _ in
                                withExtendedLifetime(message) {}
                            })
            onMJPEGFrame?(data)

        case kXPCTypeError:
            if let msgPtr = xpc_dictionary_get_string(message, kXPCErrorMessage) {
                let errorMsg = String(cString: msgPtr)
                print("XPC: Daemon error: \(errorMsg)")
                DispatchQueue.main.async { self.onError?(errorMsg) }
            }

        default:
            break
        }
    }
}
