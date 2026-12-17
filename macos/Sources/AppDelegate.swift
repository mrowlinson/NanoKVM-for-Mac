import Accelerate
import AppKit
import AudioToolbox
import AVFoundation
import CoreMedia
import Metal
import IOSurface
import ServiceManagement
import UniformTypeIdentifiers
import VideoToolbox
import os

/// FreeBlock for AVSBDL experiment block buffers (malloc-owned copies).
private func nanoKvmAvsbdlFreeBlock(_ refCon: UnsafeMutableRawPointer?, _ contents: UnsafeMutableRawPointer, _ size: Int) {
    free(contents)
}

/// Session event-tap gate (event-tap experiment, Opus-33 design): in
/// absolute mode the app polls cursor position at the 60Hz flush tick, so
/// mouseMoved events carry no information the app uses — but WindowServer
/// still delivers them (~2.3pt at 1000Hz: NSEventThread snarf/dispatch +
/// main turns). The tap consumes moved events only while armed (absolute
/// mode + key window) AND inside the video-view rect; boundary crossings
/// pass through so AppKit entered/exited still fire. The tap is enabled
/// only while armed (a live session tap wakes at 1000Hz for every app's
/// mouse moves even when consuming nothing). flushMouse derives
/// inside/outside from bounds each tick and uses the documented-live
/// mouseLocationOutsideOfEventStream, so a dead tap costs CPU, never
/// correctness. Opus-34: flush polls the callback stash (latest event
/// location, fresh by construction) instead of oos, inside is derived
/// from bounds each tick, consumption is inside-only, and the flush
/// timer never stops while armed (mouseEntered cannot be relied on).
private struct NanoKvmTapGate {
    var armed = false
    var rectCG = CGRect.null
    // Latest mouseMoved location (CG global coords) stashed by the tap
    // callback on EVERY event before the consume decision (Opus-34):
    // freshness by construction, independent of AppKit's event processing.
    // lastLocSeq == 0 means no valid stash (e.g. after tap timeout).
    var lastLocCG = CGPoint.zero
    var lastLocSeq: UInt64 = 0
    // Opus-36 Q3: our window's number (0 = field-91 check disabled) and
    // menu-tracking flag. Events whose window-under-pointer is another
    // window (popup menus, sheets, foreign windows over the viewport)
    // must pass through unconsumed or those UIs starve.
    var windowNumber = 0
    var menuTracking = false
}
private let nanoKvmTapGate = OSAllocatedUnfairLock(initialState: NanoKvmTapGate())
nonisolated(unsafe) private var nanoKvmTapPort: CFMachPort?

private func nanoKvmMouseMovedTapCallback(proxy: CGEventTapProxy, type: CGEventType, event: CGEvent, refcon: UnsafeMutableRawPointer?) -> Unmanaged<CGEvent>? {
    switch type {
    case .mouseMoved:
        let p = event.location
        // Stash every event (inside, boundary, outside) before deciding, so
        // exit/re-enter flush polls see fresh positions too (Opus-34).
        let consume = nanoKvmTapGate.withLock { g -> Bool in
            g.lastLocCG = p
            g.lastLocSeq &+= 1
            guard g.armed, !g.menuTracking,
                  g.rectCG.insetBy(dx: 2, dy: 2).contains(p) else { return false }
            // Opus-36 Q3: pass events over foreign windows (menus/popovers
            // over the viewport). Field 91 = window under mouse pointer;
            // 0 means unpopulated at this tap point — rect+menu flag only.
            if g.windowNumber != 0 {
                let w = event.getIntegerValueField(CGEventField(rawValue: 91)!)  // kCGMouseEventWindowUnderMousePointer (SDK header-verified)
                if w != 0 && w != Int64(g.windowNumber) { return false }
            }
            return true
        }
        return consume ? nil : Unmanaged.passUnretained(event)
    case .leftMouseDragged, .rightMouseDragged, .otherMouseDragged:
        // Opus-40: stash-only, NEVER consume. The view needs dragged/up
        // events for HID button tracking; consuming would break drags.
        let p = event.location
        nanoKvmTapGate.withLock { g in
            g.lastLocCG = p
            g.lastLocSeq &+= 1
        }
        return Unmanaged.passUnretained(event)
    case .tapDisabledByTimeout, .tapDisabledByUserInput:
        // Stash may have missed events while disabled: invalidate it; the
        // flush poll falls back to CGEvent(source:nil) until events resume.
        let rearm = nanoKvmTapGate.withLock { g -> Bool in
            g.lastLocSeq = 0
            return g.armed
        }
        if rearm, let port = nanoKvmTapPort {
            CGEvent.tapEnable(tap: port, enable: true)
        }
        return Unmanaged.passUnretained(event)
    default:
        return Unmanaged.passUnretained(event)
    }
}

// MARK: - AppDelegate

class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate,
                   NSToolbarDelegate, NSMenuDelegate {
    let serial = SerialPort()
    var window: NSWindow!
    var videoView: VideoView!
    let kb = KeyboardHID()
    let mouse = MouseHID()
    var lastPos = (0.5, 0.5)
    // Absolute-mode mouse: position is POLLED at the 30Hz flush tick rather than
    // accumulated from moved events (see VideoView.updateTrackingAreas).
    var mouseInsideVideoView = false
    var lastSentMousePos: (Double, Double)?
    var mousePollOutsideTicks = 0
    var pendingRelDx = 0, pendingRelDy = 0
    var scrollAccum: Double = 0
    var videoW = 1920, videoH = 1080
    var availableModes: [UVCFrameDesc] = []
    var currentInterval: UInt32 = 0
    var rRect = NSRect.zero
    var rRectInvW: CGFloat = 0
    var rRectInvH: CGFloat = 0

    // Video pipeline
    var xpcClient: XPCClient?
    var mjpegDecoder: MJPEGDecoder?
    var displayLayer: CALayer?
    // Metal presenter for the MJPEG/VT path (CAMetalLayer textured quad;
    // see MetalFrameRenderer). Lazily created on the first VT frame; on
    // failure the legacy displayLayer.contents path takes over permanently.
    private var vtRenderer: MetalFrameRenderer?
    private var vtRendererFailed = false
    private var shmConversionInfo: vImage_YpCbCrToARGB?

    // AVSBDL experiment (NANOKVM_AVSBDL=1): enqueue compressed MJPEG sample
    // buffers directly to AVSampleBufferDisplayLayer — decode happens in
    // mediaserverd, no app VT session, no per-frame CA contents commit.
    // All enqueue/flush calls serialize on avsbdlQueue.
    private let avsbdlEnabled = ProcessInfo.processInfo.environment["NANOKVM_AVSBDL"] != nil
    // Event-tap experiment (NANOKVM_EVENT_TAP=1): session tap consuming
    // mouseMoved in absolute+key mode (see nanoKvmMouseMovedTapCallback).
    // Needs Accessibility permission for this app; without it the tap
    // delivers nothing and behavior is unchanged.
    private let eventTapEnabled = ProcessInfo.processInfo.environment["NANOKVM_EVENT_TAP"] != nil
    private var eventTapThread: Thread?
    private var avsbdlLayer: AVSampleBufferDisplayLayer?
    private let avsbdlQueue = DispatchQueue(label: "com.nanokvm.avsbdl")
    private var avsbdlFmtDesc: CMVideoFormatDescription?
    private var avsbdlFmtW = 0
    private var avsbdlFmtH = 0
    private var avsbdlFrameIndex: Int64 = 0
    private var avsbdlStartPTS = CMTime.zero

    // IOSurface zero-copy display for YUY2 (replaces file-backed mmap)
    var ioSurfaces: [IOSurface?] = [nil, nil]
    var useShmDisplay = false

    // IOSurface seed polling (replaces atomic ctrl block file)
    private var lastSeenSeeds: [UInt32] = [0, 0]
    private var ctrlPollTimer: DispatchSourceTimer?
    private var displayLink: AnyObject?  // CADisplayLink (macOS 14+)
    // Metal YUY2→RGB display pipeline
    private var metalDevice: MTLDevice?
    private var metalCommandQueue: MTLCommandQueue?
    private var metalPipelineState: MTLRenderPipelineState?
    private var metalLayer: CAMetalLayer?
    private var metalTextures: [MTLTexture?] = [nil, nil]
    private let metalRenderQueue = DispatchQueue(label: "com.nanokvm.metal.render", qos: .userInitiated)
    // Coalescing: at most one main-queue block in flight for SHM display
    private var latestShmIndex: Int = -1
    private var shmDisplayScheduled = false

    // Serial tracking
    var currentSerialPath: String?

    // Screenshot
    enum ScreenshotFormat: String { case png, jpeg, heic }
    var screenshotFormat: ScreenshotFormat = .png
    var screenshotQuality: Double = 0.85

    // Audio
    var audioDevice: AVCaptureDevice?
    var audioInputUnit: AudioUnit?
    var audioOutputUnit: AudioUnit?
    var audioRingBuffer: AudioRingBuffer?
    var audioMuted = false
    var audioAccessRequested = false
    var audioRenderBuf: UnsafeMutablePointer<Float32>?
    let audioQueue = DispatchQueue(label: "com.nanokvm.audio")

    // Mouse jiggler
    var jigglerTimer: Timer?
    var isJiggling = false

    // Paste state
    var isPasting = false

    // Freeze frame
    enum FreezeInterval: Double, CaseIterable {
        case off = -1
        case paused = 0
        case sec60 = 60
        case min5 = 300
        case min10 = 600
        var label: String {
            switch self {
            case .off:    return "Off"
            case .paused: return "Stay Paused"
            case .sec60:  return "60 Seconds"
            case .min5:   return "5 Minutes"
            case .min10:  return "10 Minutes"
            }
        }
    }
    var isFrozen = false
    // True when the current freeze is from releaseUSBDevice (overlay must
    // stay; selecting Off must not exitFreezeFrame and re-claim the device).
    var isReleaseFrozen = false
    var isAudioWake = false
    var freezeInterval: FreezeInterval = .sec60
    var refreshTimer: Timer?
    var isGrabbingBackgroundFrame = false
    var grabTimeoutWork: DispatchWorkItem?
    var grabGeneration = 0
    var activeGrabGeneration = -1
    // Written on main (removeAudio/mute/freeze bumps), read on
    // audioQueue (setup/start guards): lock-backed so the cross-thread
    // access is sound, not just arm64-aligned luck (Opus-45).
    private let audioGenLock = OSAllocatedUnfairLock(initialState: 0)
    var audioStartGeneration: Int {
        get { audioGenLock.withLock { $0 } }
        set { audioGenLock.withLock { $0 = newValue } }
    }
    // Dext activation status sheet (approval/reboot), dismissed on connect.
    private var dextStatusAlert: NSAlert?
    var freezeOverlayRemovalPending = false
    var frozenLayer: CALayer?
    var audioWakeEnabled = true
    var audioWakeTimer: Timer?
    var audioWakeRemaining: TimeInterval = 0
    var flushTimer: Timer?
    private var isFramePollingSuspended = false
    private var renderInFlight = false
    var lastAudioDetectTime: UInt64 = 0
    private var startupTime = Date()
    private var ipcConnectedTime: Date?
    private let cgImageLock = NSLock()
    private var _latestCGImage: CGImage?
    var latestCGImage: CGImage? {
        get { cgImageLock.lock(); defer { cgImageLock.unlock() }; return _latestCGImage }
        set { cgImageLock.lock(); _latestCGImage = newValue; cgImageLock.unlock() }
    }
    // Latest VT-decoded pixel buffer (IOSurface display path). CGImage conversion
    // happens lazily and only for rare consumers (screenshots, frozen layer).
    private var _latestPixelBuffer: CVPixelBuffer?
    var latestPixelBuffer: CVPixelBuffer? {
        get { cgImageLock.lock(); defer { cgImageLock.unlock() }; return _latestPixelBuffer }
        set { cgImageLock.lock(); _latestPixelBuffer = newValue; cgImageLock.unlock() }
    }
    // Strong refs to the pixel buffers currently/previously assigned to the display
    // layer, so the VT pixel buffer pool cannot recycle an IOSurface the render
    // server may still be compositing (main thread only).
    private var displayedPixelBuffer: CVPixelBuffer?
    private var previousDisplayedPixelBuffer: CVPixelBuffer?

    // Coalescing frame display: decode writes frame + sets dirty flag,
    // only ONE main queue block is in flight at a time
    private var pendingFrame: (image: CGImage?, pixelBuffer: CVPixelBuffer?, w: Int, h: Int)?
    private let pendingFrameLock = OSAllocatedUnfairLock(initialState: ())
    private var displayUpdateScheduled = false
    // Resize tracking
    var isResizing = false

    // MARK: - Lifecycle

    func applicationDidFinishLaunching(_ n: Notification) {
        setvbuf(stdout, nil, _IOLBF, 0)
        observeDextActivationAlerts()
        startMouseMovedEventTap()
        if let savedInterval = UserDefaults.standard.object(forKey: "freezeInterval") as? Double,
           let interval = FreezeInterval(rawValue: savedInterval) {
            freezeInterval = interval
        }
        if UserDefaults.standard.object(forKey: "audioWakeEnabled") != nil {
            audioWakeEnabled = UserDefaults.standard.bool(forKey: "audioWakeEnabled")
        }
        if UserDefaults.standard.object(forKey: "useClientSystemKeys") != nil {
            Config.useClientSystemKeys = UserDefaults.standard.bool(forKey: "useClientSystemKeys")
        }
        if let fmtStr = UserDefaults.standard.string(forKey: "screenshotFormat"),
           let fmt = ScreenshotFormat(rawValue: fmtStr) {
            screenshotFormat = fmt
        }
        let savedQuality = UserDefaults.standard.integer(forKey: "screenshotQuality")
        if savedQuality > 0 { screenshotQuality = Double(savedQuality) / 100.0 }
        // Metal display path is OFF by default (see Config.useMetalDisplay).
        // Opt in: defaults write com.nanokvm.native metalDisplay -bool YES
        // Emergency kill even when opted in: env NANOKVM_NO_METAL=1.
        if ProcessInfo.processInfo.environment["NANOKVM_NO_METAL"] != nil {
            Config.useMetalDisplay = false
        } else if UserDefaults.standard.object(forKey: "metalDisplay") != nil {
            Config.useMetalDisplay = UserDefaults.standard.bool(forKey: "metalDisplay")
        }
        if Config.useMetalDisplay { print("Display: Metal display path ENABLED (flag)") }
        setupSerial(); setupWindow()
        setupCapture()
        // Mouse flush timer is event-driven (ensureMouseFlushScheduled) — created
        // on the first move event of a burst, torn down when nothing is pending.
    }

    func setupSerial() {
        guard let port = findSerialPorts().first else { print("No serial port. Video only."); return }
        print("Serial: " + port)
        serial.open(path: port) { [weak self] success in
            guard let self else { return }
            if success {
                self.currentSerialPath = port
                self.serial.getInfo { info in
                    if let info = info {
                        print("NanoKVM: " + info.map { String(format:"%02X",$0) }.joined(separator:" "))
                    }
                }
            } else { print("Failed to open " + port) }
        }
    }

    func setupCapture() {
        let wantDext = ProcessInfo.processInfo.environment["NANOKVM_DEXT"] != nil
            || UserDefaults.standard.bool(forKey: "useDextTransport")
        let useDext = wantDext && IOKitClient.dextServiceAvailable()
        if wantDext && !useDext {
            print("Dext: requested but service not found — falling back to helper/XPC")
        }
        let client: XPCClient = useDext ? IOKitClient() : XPCClient()
        print("Capture transport: \(useDext ? "dext (IOKit)" : "helper (XPC)")")
        let decoder = MJPEGDecoder()

        // Available modes list from daemon
        client.onModeList = { [weak self] modes, interval in
            self?.availableModes = modes
            self?.currentInterval = interval
            print("UI: Received \(modes.count) available modes, current interval=\(interval)")
        }

        // MJPEG-only config (no shared memory / IOSurface)
        client.onMJPEGConfig = { [weak self, weak decoder] isUncompressed, width, height in
            guard let decoder else { return }
            decoder.applyFormatConfig(isUncompressed: isUncompressed, width: width, height: height)
            let fmt = isUncompressed ? "YUY2" : "MJPEG"
            print("UI: MJPEG config — \(fmt) \(width)x\(height)")
            // This closure runs off-main: ALL UI/Metal state mutation
            // (teardown, layer visibility, video size) hops to main.
            DispatchQueue.main.async {
                guard let self else { return }
                if self.useShmDisplay {
                    self.teardownShmDisplay()
                    self.displayLayer?.isHidden = false
                }
                if Int(width) != self.videoW || Int(height) != self.videoH {
                    self.videoW = Int(width)
                    self.videoH = Int(height)
                    self.updateAspectRatio()
                    self.recalcRect()
                }
            }
        }

        // IOSurface config — daemon sent us surfaces via XPC
        client.onSurfacesReady = { [weak self] isUncompressed, width, height, surface0, surface1 in
            // Delivered off-main (XPC/IOKit queues): every UI/Metal state
            // mutation below hops to main. useShmDisplay/ioSurfaces are
            // enabled only after pipeline+textures exist — setting them
            // first left a permanently black view on any setup failure.
            DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.lastSeenSeeds = [0, 0]
            // The YUY2/shm pipeline has its own Metal layer — uncover it.
            self.vtRenderer?.layer.isHidden = true
            let fmt = isUncompressed ? "YUY2" : "MJPEG"
            print("UI: IOSurface ready — \(fmt) \(width)x\(height)")

            self.displayScheduled = false
            let resolutionChanged = Int(width) != self.videoW || Int(height) != self.videoH
            if resolutionChanged {
                self.videoW = Int(width)
                self.videoH = Int(height)
                self.updateAspectRatio()
                self.recalcRect()
                self.metalLayer?.removeFromSuperlayer()
                self.metalLayer = nil
                self.metalTextures = [nil, nil]
            }
            // Setup Metal pipeline for zero-copy GPU YUY2→RGB rendering
            if self.metalLayer == nil {
                guard let device = MTLCreateSystemDefaultDevice() else {
                    print("UI: FATAL — no Metal device available")
                    return
                }
                self.metalDevice = device
                self.metalCommandQueue = device.makeCommandQueue()

                // Load YUY2→RGB shader (precompiled metallib or runtime source)
                let library: MTLLibrary
                if let defaultLib = device.makeDefaultLibrary() {
                    library = defaultLib
                } else {
                    let src = """
                    #include <metal_stdlib>
                    using namespace metal;
                    struct V { float4 pos [[position]]; float2 uv; };
                    vertex V yuy2Vertex(uint vid [[vertex_id]]) {
                        float2 p[4] = { float2(-1,-1), float2(1,-1), float2(-1,1), float2(1,1) };
                        float2 u[4] = { float2(0,1), float2(1,1), float2(0,0), float2(1,0) };
                        return V { float4(p[vid],0,1), u[vid] };
                    }
                    fragment float4 yuy2Fragment(V in [[stage_in]],
                                                 texture2d<float> tex [[texture(0)]],
                                                 constant float2& sz [[buffer(0)]]) {
                        float px = in.uv.x * sz.x;
                        int col = int(px);
                        float tw = sz.x * 0.5;
                        constexpr sampler s(filter::nearest);
                        float4 t = tex.sample(s, float2((float(col/2)+0.5)/tw, in.uv.y));
                        float y = (col % 2 == 0) ? t.r : t.b;
                        float cb = t.g - 0.5, cr = t.a - 0.5;
                        return float4(saturate(float3(y+1.402*cr, y-0.344136*cb-0.714136*cr, y+1.772*cb)), 1.0);
                    }
                    """
                    do {
                        library = try device.makeLibrary(source: src, options: nil)
                    } catch {
                        print("UI: Metal shader compile failed: \(error)")
                        return
                    }
                }
                do {
                    let pipeDesc = MTLRenderPipelineDescriptor()
                    pipeDesc.vertexFunction = library.makeFunction(name: "yuy2Vertex")
                    pipeDesc.fragmentFunction = library.makeFunction(name: "yuy2Fragment")
                    pipeDesc.colorAttachments[0].pixelFormat = .bgra8Unorm
                    self.metalPipelineState = try device.makeRenderPipelineState(descriptor: pipeDesc)
                } catch {
                    print("UI: Metal pipeline failed: \(error)")
                    return
                }

                let ml = CAMetalLayer()
                ml.device = device
                ml.pixelFormat = .bgra8Unorm
                ml.colorspace = CGColorSpace(name: CGColorSpace.sRGB)
                ml.framebufferOnly = true
                ml.presentsWithTransaction = false
                ml.actions = ["bounds": NSNull(), "position": NSNull(), "frame": NSNull()]
                ml.frame = self.rRect
                ml.contentsScale = self.window.backingScaleFactor
                ml.drawableSize = CGSize(width: Int(width), height: Int(height))
                self.videoView.layer!.addSublayer(ml)
                self.metalLayer = ml
                self.displayLayer?.isHidden = true
            }

            // Create MTLTexture views directly from IOSurface (true zero-copy — no mmap intermediary)
            let w = Int(width), h = Int(height)
            let texDesc = MTLTextureDescriptor()
            texDesc.textureType = .type2D
            texDesc.pixelFormat = .rgba8Unorm  // YUY2: 4 bytes = 2 pixels → half-width RGBA
            texDesc.width = (w + 1) / 2
            texDesc.height = h
            texDesc.storageMode = .shared
            texDesc.usage = .shaderRead
            self.metalTextures[0] = self.metalDevice!.makeTexture(descriptor: texDesc, iosurface: surface0, plane: 0)
            self.metalTextures[1] = self.metalDevice!.makeTexture(descriptor: texDesc, iosurface: surface1, plane: 0)
            print("UI: Metal YUY2→RGB pipeline created — zero-copy from IOSurface")

            // Pipeline + textures exist — now enable the shm display path.
            self.ioSurfaces = [surface0, surface1]
            self.useShmDisplay = true

            // Start IOSurface seed polling
            self.startCtrlPollTimer()
            }
        }

        // MJPEG frames pushed from daemon via XPC
        client.onMJPEGFrame = { [weak self, weak decoder] data in
            // AVSBDL experiment: compressed enqueue, decoder bypassed.
            // (Freeze-frame grab via decoder callbacks is inert in this mode.)
            if let self, self.avsbdlEnabled, self.avsbdlLayer != nil {
                self.enqueueCompressedMJPEG(data)
                return
            }
            decoder?.decodeFrame(data)
        }

        // Zero-copy MJPEG delivery is unwired: measured worse than the
        // pool copy (~17% vs ~14.5% app) — fallback copies through fresh
        // allocations ate the saving. Decoder support retained for a
        // future retry with a pooled fallback buffer.
        // client.onMJPEGSharedFrame = { [weak decoder] base, bytes in
        //     decoder?.decodeSharedFrame(base: base, bytes: bytes)
        // }

        decoder.onDecodedFrame = { [weak self] cgImage, w, h in
            guard let self else { return }

            // VT callbacks arrive off-main; grab/overlay state is main-owned.
            DispatchQueue.main.async { [weak self] in
                guard let self = self else { return }
                // Background frame grab: update frozen layer, suspend transport.
                // isFrozen re-checked here: a grab completing after refocus
                // must never suspend a live session.
                if self.isFrozen, self.isGrabbingBackgroundFrame, self.activeGrabGeneration == self.grabGeneration {
                    self.isGrabbingBackgroundFrame = false
                    self.frozenLayer?.contents = cgImage
                    self.grabTimeoutWork?.cancel()
                    self.grabTimeoutWork = nil
                    self.suspendTransport()
                    self.pauseFramePolling()
                    return
                }
                if self.freezeOverlayRemovalPending {
                    self.freezeOverlayRemovalPending = false
                    self.removeFrozenOverlay()
                }
                self.latestCGImage = cgImage
                self.latestPixelBuffer = nil
                // Store latest decoded frame and schedule display (coalesced)
                self.pendingFrameLock.withLock { self.pendingFrame = (cgImage, nil, w, h) }
                if !self.displayScheduled {
                    self.displayScheduled = true
                    DispatchQueue.main.async { [weak self] in
                        self?.displayScheduled = false
                        self?.applyPendingFrame()
                    }
                }
            }
        }

        // Zero-render-copy path: VT hands us an IOSurface-backed CVPixelBuffer; we
        // assign the IOSurface directly as layer contents. No CGImage is created on
        // the hot path (CA previously re-rendered every CGImage via CGContextDrawImage).
        decoder.onDecodedPixelBuffer = { [weak self] pixelBuffer, w, h in
            guard let self else { return }

            // pixelBuffer is retained by this closure, so converting on
            // main below is safe — and the grab flag is main-owned, so it
            // must never be read on the VT queue.
            DispatchQueue.main.async { [weak self] in
                guard let self = self else { return }
                // Background frame grab: frozen layer, suspend transport.
                // isFrozen re-checked: a late grab must not suspend live video.
                if self.isFrozen, self.isGrabbingBackgroundFrame, self.activeGrabGeneration == self.grabGeneration,
                   let grabImage = Self.cgImage(from: pixelBuffer) {
                    self.isGrabbingBackgroundFrame = false
                    self.frozenLayer?.contents = grabImage
                    self.grabTimeoutWork?.cancel()
                    self.grabTimeoutWork = nil
                    self.suspendTransport()
                    self.pauseFramePolling()
                    return
                }
                if self.freezeOverlayRemovalPending {
                    self.freezeOverlayRemovalPending = false
                    self.removeFrozenOverlay()
                }
                self.latestPixelBuffer = pixelBuffer
                self.latestCGImage = nil
                self.pendingFrameLock.withLock { self.pendingFrame = (nil, pixelBuffer, w, h) }
                if !self.displayScheduled {
                    self.displayScheduled = true
                    DispatchQueue.main.async { [weak self] in
                        self?.displayScheduled = false
                        self?.applyPendingFrame()
                    }
                }
            }
        }

        client.onConnected = { [weak self] in
            self?.ipcConnectedTime = Date()
            self?.dismissDextStatusAlert()
        }

        client.onDisconnected = { [weak self] in
            print("UI: XPC disconnected")
            self?.ipcConnectedTime = nil
        }

        client.onError = { message in
            print("UI: XPC error — \(message)")
        }

        // Register daemon via SMAppService, then connect
        if #available(macOS 13.0, *) {
            let _ = client.registerDaemon()
        }
        // Force a fresh helper process. The helper's cached io_service_t handles
        // go stale across USB device unplug/replug cycles, causing
        // "Interface service not found for interface 1" until reboot.
        client.resetHelper()
        client.connect()
        // Inform the daemon of current window focus so it can gate aggressive idle entry.
        // The daemon defaults to focused=true; this corrects it if the app launched while
        // the window is not key (e.g., backgrounded launch).
        client.setFocus(window?.isKeyWindow ?? true)
        self.xpcClient = client
        self.mjpegDecoder = decoder

        // Start capture with saved preferences (clamped: a corrupt or
        // hand-edited defaults plist must not trap at launch).
        let fmtIdx = UInt8(clamping: UserDefaults.standard.integer(forKey: "videoFormatIndex"))
        let frmIdx = UInt8(clamping: UserDefaults.standard.integer(forKey: "videoFrameIndex"))
        let interval = UInt32(clamping: UserDefaults.standard.integer(forKey: "videoInterval"))
        client.startCapture(formatIndex: fmtIdx, frameIndex: frmIdx, interval: interval)

        // Audio setup — deferred to avoid blocking main thread during launch.
        // AudioComponentInstanceNew can hang on a Mach IPC call to coreaudiod.
        // Emergency kill (e.g. wedged UAC device hangs every HAL call):
        // launch with NANOKVM_NO_AUDIO=1 to skip audio entirely.
        guard ProcessInfo.processInfo.environment["NANOKVM_NO_AUDIO"] == nil else {
            print("Audio: disabled via NANOKVM_NO_AUDIO")
            return
        }
        // Audio setup is audioQueue-confined (Opus-45): HAL calls there
        // block indefinitely on a wedged coreaudiod, which must never
        // stall main. Generation captured HERE on main at dispatch;
        // capturing inside the audioQueue block would read it after a
        // removeAudio() bump and defeat cancellation.
        let audioGen = audioStartGeneration
        audioQueue.async { [weak self] in
            guard let self, audioGen == self.audioStartGeneration else { return }
            if let audioDev = findMatchingAudioDevice() {
                self.setupAudioDevice(audioDev, gen: audioGen)
            }
        }
    }

    private var applyFrameCount = 0
    private var lastApplyTime: CFAbsoluteTime = 0
    private var displayScheduled = false

    /// Event-tap experiment: tap created disabled on main (port published
    /// before the runloop thread starts = happens-before), enabled only
    /// while the gate is armed. Rebuilds the tap if its runloop stops
    /// (sleep/wake), republishing the gate on main afterwards.
    private var tapArmedMain = false
    /// CG global point (top-left origin) -> view coords (Opus-34 helper).
    /// Primary display is NSScreen.screens[0], not .main.
    private func viewPointFromCG(_ p: CGPoint, view: NSView) -> NSPoint {
        let primaryH = NSScreen.screens.first?.frame.height ?? 0
        let screenPt = NSPoint(x: p.x, y: primaryH - p.y)
        return view.convert(window.convertPoint(fromScreen: screenPt), from: nil)
    }

    private func publishTapGate() {
        guard eventTapEnabled, let window = videoView?.window, let view = videoView,
              let primaryH = NSScreen.screens.first?.frame.height else {
            // Mutate, don't reset: preserve menuTracking + stash across
            // republishes (Opus-36 flag-only menu handling).
            nanoKvmTapGate.withLock { g in
                g.armed = false
                g.rectCG = .null
                g.windowNumber = 0
            }
            tapArmedMain = false
            if let port = nanoKvmTapPort { CGEvent.tapEnable(tap: port, enable: false) }
            return
        }
        let armed = Config.mouseAbsolute && window.isKeyWindow && NSApp.isActive
        var cg = CGRect.null
        if armed {
            let s = window.convertToScreen(view.convert(view.bounds, to: nil))
            cg = CGRect(x: s.minX, y: primaryH - s.maxY, width: s.width, height: s.height)
        }
        // Seed the stash from WindowServer cursor state on arm so the first
        // ticks are correct before any new mouseMoved arrives (Opus-34).
        let seed = armed ? CGEvent(source: nil)?.location : nil
        nanoKvmTapGate.withLock { g in
            g.armed = armed
            g.rectCG = cg
            g.windowNumber = armed ? window.windowNumber : 0
            if let s = seed { g.lastLocCG = s; g.lastLocSeq &+= 1 }
        }
        tapArmedMain = armed
        if let port = nanoKvmTapPort { CGEvent.tapEnable(tap: port, enable: armed) }
        if armed { ensureMouseFlushScheduled() }
    }

    private func startMouseMovedEventTap() {
        guard eventTapEnabled else { return }
        var mask: CGEventMask = 0
        mask |= (1 << CGEventType.mouseMoved.rawValue)
        // Opus-40: button-held motion arrives as dragged types, never
        // mouseMoved. Without these the tap stash freezes at drag start
        // and flushMouse suppresses every HID move during the hold.
        mask |= (1 << CGEventType.leftMouseDragged.rawValue)
        mask |= (1 << CGEventType.rightMouseDragged.rawValue)
        mask |= (1 << CGEventType.otherMouseDragged.rawValue)
        guard let tap = CGEvent.tapCreate(
                tap: .cgSessionEventTap, place: .tailAppendEventTap,
                options: .defaultTap, eventsOfInterest: mask,
                callback: nanoKvmMouseMovedTapCallback, userInfo: nil) else {
            print("EventTap: CGEvent.tapCreate failed (Accessibility not granted?)")
            return
        }
        nanoKvmTapPort = tap
        let makeSource: (CFMachPort) -> CFRunLoopSource? = { CFMachPortCreateRunLoopSource(kCFAllocatorDefault, $0, 0) }
        let thread = Thread { [weak self] in
            var currentTap = tap
            while true {
                guard let src = makeSource(currentTap) else { return }
                CFRunLoopAddSource(CFRunLoopGetCurrent(), src, .commonModes)
                print("EventTap: mouseMoved session tap hosting")
                CFRunLoopRun()
                CFRunLoopRemoveSource(CFRunLoopGetCurrent(), src, .commonModes)
                // Runloop stopped (wake): rebuild the tap on main and republish.
                var rebuilt: CFMachPort?
                DispatchQueue.main.sync {
                    rebuilt = CGEvent.tapCreate(
                        tap: .cgSessionEventTap, place: .tailAppendEventTap,
                        options: .defaultTap, eventsOfInterest: mask,
                        callback: nanoKvmMouseMovedTapCallback, userInfo: nil)
                    if let rebuilt {
                        nanoKvmTapPort = rebuilt
                    }
                }
                guard let rebuilt else { return }
                currentTap = rebuilt
                DispatchQueue.main.async { self?.publishTapGate() }
            }
        }
        thread.name = "com.nanokvm.eventtap"
        thread.qualityOfService = QualityOfService.userInteractive
        eventTapThread = thread
        thread.start()
        publishTapGate()
        // Gate republishes for geometry/session changes (Opus-33 list).
        NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in self?.publishTapGate() }
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in self?.publishTapGate() }
        // Opus-36 Q3 backup: while any menu tracks, pass all moved events
        // (flag only — never toggle `armed`, so the flush timer and
        // following resume untouched when tracking ends).
        NotificationCenter.default.addObserver(forName: NSMenu.didBeginTrackingNotification, object: nil, queue: .main) { _ in
            nanoKvmTapGate.withLock { $0.menuTracking = true }
        }
        NotificationCenter.default.addObserver(forName: NSMenu.didEndTrackingNotification, object: nil, queue: .main) { _ in
            nanoKvmTapGate.withLock { $0.menuTracking = false }
        }
    }

    /// AVSBDL experiment: wrap one compressed MJPEG frame and enqueue it
    /// for display. Serialized on avsbdlQueue; the block buffer copies the
    /// payload (default allocator), so the caller's pooled Data can be
    /// recycled as soon as this returns.
    private func enqueueCompressedMJPEG(_ data: Data) {
        let item = DispatchWorkItem(block: { [weak self] in
            guard let self, let layer = self.avsbdlLayer else { return }
            let w = self.videoW, h = self.videoH
            guard w > 0, h > 0, data.count >= 4 else { return }
            if self.avsbdlFmtDesc == nil || self.avsbdlFmtW != w || self.avsbdlFmtH != h {
                var fmt: CMVideoFormatDescription?
                guard CMVideoFormatDescriptionCreate(
                        allocator: kCFAllocatorDefault,
                        codecType: kCMVideoCodecType_JPEG,
                        width: Int32(w), height: Int32(h),
                        extensions: nil, formatDescriptionOut: &fmt) == noErr,
                      let fmt else { return }
                self.avsbdlFmtDesc = fmt
                self.avsbdlFmtW = w; self.avsbdlFmtH = h
                layer.flush()
                self.avsbdlFrameIndex = 0
                self.avsbdlStartPTS = CMTimeMakeWithSeconds(CACurrentMediaTime(), preferredTimescale: 600)
                print("Display: AVSBDL format \(w)x\(h)")
            }
            guard let fmt = self.avsbdlFmtDesc else { return }
            // Owned copy: AppendMemoryBlock with the default allocator
            // frees the caller's buffer (measured: libmalloc corruption
            // crash in BBufFinalize when it pointed into Swift Data).
            // malloc + custom freeBlock transfers ownership correctly.
            guard let copy = malloc(data.count) else { return }
            data.withUnsafeBytes { src in
                if let base = src.baseAddress { memcpy(copy, base, data.count) }
            }
            var source = CMBlockBufferCustomBlockSource()
            source.version = 0
            source.FreeBlock = nanoKvmAvsbdlFreeBlock
            source.refCon = nil
            var bb: CMBlockBuffer?
            let createStatus = CMBlockBufferCreateWithMemoryBlock(
                allocator: kCFAllocatorDefault,
                memoryBlock: copy,
                blockLength: data.count,
                blockAllocator: nil,
                customBlockSource: &source,
                offsetToData: 0,
                dataLength: data.count,
                flags: CMBlockBufferFlags(),
                blockBufferOut: &bb)
            guard createStatus == noErr, let bb else { free(copy); return }
            let idx = self.avsbdlFrameIndex
            self.avsbdlFrameIndex += 1
            let pts = CMTimeAdd(self.avsbdlStartPTS, CMTimeMake(value: idx * 10, timescale: 600))
            var timing = CMSampleTimingInfo(duration: CMTimeMake(value: 10, timescale: 600),
                                            presentationTimeStamp: pts, decodeTimeStamp: pts)
            var sizes = [data.count]
            var sample: CMSampleBuffer?
            guard CMSampleBufferCreateReady(
                    allocator: kCFAllocatorDefault, dataBuffer: bb,
                    formatDescription: fmt, sampleCount: 1, sampleTimingEntryCount: 1,
                    sampleTimingArray: &timing, sampleSizeEntryCount: 1,
                    sampleSizeArray: &sizes, sampleBufferOut: &sample) == noErr,
                  let sample else { return }
            // Per-sample DisplayImmediately (= @"DisplayImmediately" key).
            sample.attachments["DisplayImmediately"] = .shouldNotPropagate(true)
            layer.enqueue(sample)
            if layer.status == .failed {
                layer.flush()
                layer.enqueue(sample)
            }
        })
        avsbdlQueue.async(execute: item)
    }

    func applyPendingFrame() {
        let frame = pendingFrameLock.withLock { () -> (image: CGImage?, pixelBuffer: CVPixelBuffer?, w: Int, h: Int)? in
            defer { pendingFrame = nil }
            return pendingFrame
        }

        guard let dl = self.displayLayer else { return }

        // MJPEG path (CGImage from ImageIO fallback, or IOSurface from VT)
        guard let frame else { return }

        applyFrameCount += 1

        let now = CFAbsoluteTimeGetCurrent()
        let delta = lastApplyTime > 0 ? (now - lastApplyTime) * 1000 : 0
        lastApplyTime = now

        if frame.w != self.videoW || frame.h != self.videoH {
            print("Display: resolution changed \(self.videoW)x\(self.videoH) -> \(frame.w)x\(frame.h) at frame \(applyFrameCount)")
            self.videoW = frame.w; self.videoH = frame.h
            self.updateAspectRatio()
            self.recalcRect()
        }
        if applyFrameCount <= 20 || applyFrameCount % 500 == 0 {
            let mode = frame.pixelBuffer != nil ? "iosurface" : "cgimage"
            print("Display: frame \(applyFrameCount) \(frame.w)x\(frame.h) delta=\(String(format:"%.1f",delta))ms [\(mode)]")
        }

        if let pb = frame.pixelBuffer, let surface = CVPixelBufferGetIOSurface(pb)?.takeUnretainedValue() {
            // Preferred: Metal presenter — textured quad straight from the pixel
            // buffer (no per-frame CA commit, custom downscale sampler).
            var metalHandled = false
            if let r = ensureVTRenderer() {
                if r.layer.isHidden { r.layer.isHidden = false }
                if r.render(pixelBuffer: pb) {
                    metalHandled = true
                } else if r.consecutiveFailures >= r.maxConsecutiveFailures {
                    // Permanent fallback to the legacy contents path.
                    print("Display: Metal path disabled after \(r.consecutiveFailures) failed draws — using layer.contents")
                    vtRendererFailed = true
                    r.teardown()
                    vtRenderer = nil
                } else {
                    // Transient draw failure: drop this frame's present only
                    // (next frame retries; frame stays retained for redraws).
                    metalHandled = true
                }
            }
            if !metalHandled {
                // Legacy zero-copy display: CA textures directly from the IOSurface,
                // no create_image_by_rendering / CGContextDrawImage per frame.
                if !dl.isOpaque { dl.isOpaque = true }  // frames are opaque BGRA
                // Explicit transaction (Opus-36): no implicit-animation
                // machinery on the per-frame present.
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                dl.contents = surface
                CATransaction.commit()
            }
            // Keep the on-screen + previous surfaces out of the pool's free list.
            previousDisplayedPixelBuffer = displayedPixelBuffer
            displayedPixelBuffer = pb
        } else if let img = frame.image {
            // ImageIO-decoded frame (per-frame VT fallback): only the CA layer
            // can show a CGImage — uncover it if the Metal layer is up.
            if let r = vtRenderer, !r.layer.isHidden { r.layer.isHidden = true }
            dl.contents = img
            displayedPixelBuffer = nil
            previousDisplayedPixelBuffer = nil
        } else {
            return
        }

        // (First-frame PNG diagnostic dump removed: it wrote remote-screen
        // contents to a world-readable predictable /tmp path.)
    }

    /// Lazily create the Metal presenter (first VT frame). Returns nil when the
    /// flag is off or Metal has failed — callers use the legacy contents path.
    private func ensureVTRenderer() -> MetalFrameRenderer? {
        if let r = vtRenderer { return r }
        guard Config.useMetalDisplay, !vtRendererFailed else { return nil }
        guard let r = MetalFrameRenderer(), let host = videoView?.layer, let dl = displayLayer else {
            vtRendererFailed = true
            print("Display: Metal renderer unavailable — using layer.contents path")
            return nil
        }
        r.setLayout(frame: rRect, scale: window.backingScaleFactor, deferDrawable: false)
        // Above the legacy video layer, below any frozen overlay (added later).
        host.insertSublayer(r.layer, above: dl)
        vtRenderer = r
        return r
    }

    /// One-shot CVPixelBuffer → CGImage conversion for cold paths (screenshots,
    /// frozen layer, diagnostics). Never used on the per-frame hot path.
    static func cgImage(from pixelBuffer: CVPixelBuffer) -> CGImage? {
        var cgOut: CGImage?
        VTCreateCGImageFromCVPixelBuffer(pixelBuffer, options: nil, imageOut: &cgOut)
        return cgOut
    }

    private var shmFrameCount = 0

    /// Snapshot the render state on main (all of it is main-owned) and
    /// dispatch the render to metalRenderQueue with value copies, so the
    /// render never races teardownShmDisplay/onSurfacesReady mutations.
    /// Callers must set renderInFlight only when this returns true.
    @discardableResult
    func displayShmFrameOnMain(index: Int) -> Bool {
        guard let ml = metalLayer,
              let pipeline = metalPipelineState,
              let cmdQueue = metalCommandQueue,
              metalTextures.indices.contains(index),
              let texture = metalTextures[index],
              ioSurfaces.indices.contains(index),
              let surface = ioSurfaces[index] else { return false }
        let w = videoW, h = videoH
        metalRenderQueue.async { [weak self] in
            self?.displayShmFrame(ml: ml, pipeline: pipeline, cmdQueue: cmdQueue,
                                  texture: texture, surface: surface, w: w, h: h, index: index)
        }
        return true
    }

    /// Display YUY2 frame via Metal — zero-copy render from mmap, GPU does YUV→RGB.
    /// Must be called on metalRenderQueue (nextDrawable blocks until vsync, providing natural frame pacing).
    /// All state arrives as snapshot parameters; the only property touched
    /// is shmFrameCount (render-queue owned) and renderInFlight clearing.
    func displayShmFrame(ml: CAMetalLayer, pipeline: MTLRenderPipelineState, cmdQueue: MTLCommandQueue,
                         texture: MTLTexture, surface: IOSurface, w: Int, h: Int, index: Int) {
        // Every early return must release the in-flight gate, or the shm
        // display stalls permanently after one failed drawable.
        var committed = false
        defer {
            if !committed {
                DispatchQueue.main.async { [weak self] in self?.renderInFlight = false }
            }
        }

        shmFrameCount += 1
        let frameNum = shmFrameCount

        if frameNum <= 20 || frameNum % 500 == 0 {
            print("Display: shm frame \(frameNum) \(w)x\(h) via Metal (zero-copy)")
        }

        guard let drawable = ml.nextDrawable() else { return }
        guard let cmdBuf = cmdQueue.makeCommandBuffer() else { return }

        let passDesc = MTLRenderPassDescriptor()
        passDesc.colorAttachments[0].texture = drawable.texture
        passDesc.colorAttachments[0].loadAction = .dontCare
        passDesc.colorAttachments[0].storeAction = .store

        guard let encoder = cmdBuf.makeRenderCommandEncoder(descriptor: passDesc) else { return }
        encoder.setRenderPipelineState(pipeline)
        encoder.setFragmentTexture(texture, index: 0)
        var sz = SIMD2<Float>(Float(w), Float(h))
        encoder.setFragmentBytes(&sz, length: MemoryLayout<SIMD2<Float>>.size, index: 0)
        encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
        encoder.endEncoding()

        cmdBuf.present(drawable)
        cmdBuf.addCompletedHandler { [weak self] _ in
            DispatchQueue.main.async { self?.renderInFlight = false }
        }
        cmdBuf.commit()
        committed = true

        if frameNum == 1 {
            if let cgImage = cgImageFromSurface(surface) {
                DispatchQueue.main.async { [weak self] in self?.latestCGImage = cgImage }
            }
        }
    }

    /// Convert shared-memory YUYV frame to CGImage via vImage (same BT.601 full-range conversion as Metal shader)
    func cgImageFromShm(index: Int) -> CGImage? {
        guard ioSurfaces.indices.contains(index), let surface = ioSurfaces[index] else { return nil }
        return cgImageFromSurface(surface)
    }

    /// Surface-based conversion using the surface's OWN dimensions and
    /// row stride (never assumed videoW×videoH), bracketed by a read
    /// lock. Safe to call off-main with a snapshot surface reference.
    func cgImageFromSurface(_ surface: IOSurface) -> CGImage? {
        let w = surface.width
        let h = surface.height
        let yuy2BytesPerRow = surface.bytesPerRow
        guard w > 0, h > 0, w * 2 <= yuy2BytesPerRow else { return nil }
        let ptr = surface.baseAddress
        surface.lock(options: .readOnly, seed: nil)
        defer { surface.unlock(options: .readOnly, seed: nil) }

        // Conversion info built locally: this cold path may run on the
        // render queue, main, or a grab callback — no shared lazy state.
        var info = vImage_YpCbCrToARGB()
        var pixelRange = vImage_YpCbCrPixelRange(
            Yp_bias: 0, CbCr_bias: 128, YpRangeMax: 255, CbCrRangeMax: 255,
            YpMax: 255, YpMin: 0, CbCrMax: 255, CbCrMin: 0
        )
        let err = vImageConvert_YpCbCrToARGB_GenerateConversion(
            kvImage_YpCbCrToARGBMatrix_ITU_R_601_4,
            &pixelRange,
            &info,
            kvImage422YpCbYpCr8,
            kvImageARGB8888,
            vImage_Flags(kvImageNoFlags)
        )
        guard err == kvImageNoError else { return nil }

        let bgraBytesPerRow = w * 4

        // CGBitmapContext in CALayer-native BGRA format — makeImage() produces a
        // self-contained CGImage so Core Animation can cache the texture and go idle.
        guard let ctx = CGContext(
            data: nil,
            width: w, height: h,
            bitsPerComponent: 8,
            bytesPerRow: bgraBytesPerRow,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.noneSkipFirst.rawValue
        ), let destData = ctx.data else { return nil }

        // vImage converts YUY2→ARGB; permuteMap reorders to BGRA in one pass
        let argbSize = bgraBytesPerRow * h
        let argbPtr = UnsafeMutableRawPointer.allocate(byteCount: argbSize, alignment: 16)
        defer { argbPtr.deallocate() }

        var srcBuffer = vImage_Buffer(
            data: UnsafeMutableRawPointer(ptr),
            height: vImagePixelCount(h),
            width: vImagePixelCount(w),
            rowBytes: yuy2BytesPerRow
        )
        var argbBuffer = vImage_Buffer(
            data: argbPtr,
            height: vImagePixelCount(h),
            width: vImagePixelCount(w),
            rowBytes: bgraBytesPerRow
        )

        let convErr = vImageConvert_422YpCbYpCr8ToARGB8888(
            &srcBuffer, &argbBuffer, &info,
            nil, 255,
            vImage_Flags(kvImageNoFlags)
        )
        guard convErr == kvImageNoError else { return nil }

        // Permute ARGB → BGRA directly into the CGContext backing store
        var bgraBuffer = vImage_Buffer(
            data: destData,
            height: vImagePixelCount(h),
            width: vImagePixelCount(w),
            rowBytes: bgraBytesPerRow
        )
        let permuteMap: [UInt8] = [3, 2, 1, 0]
        vImagePermuteChannels_ARGB8888(&argbBuffer, &bgraBuffer, permuteMap, vImage_Flags(kvImageNoFlags))

        return ctx.makeImage()
    }

    // audioQueue only (Opus-45): all assignments below are confined to
    // audioQueue; main reads (menu/icon) tolerate stale values.
    // `gen` was captured on main at dispatch; if removeAudio() bumped
    // it meanwhile, abandon before assigning/starting anything. The
    // pre-assignment guard only saves wasted work — teardown enqueued
    // after this block cannot interleave (serial queue), so anything
    // assigned here is still disposed by that teardown.
    func setupAudioDevice(_ device: AVCaptureDevice, gen: Int) {
        audioDevice = device

        // Microphone input disabled (see Config.microphoneDisabled): skip
        // setup entirely so no HAL input unit is created and no TCC
        // microphone prompt can appear at launch.
        let micDisabled = (UserDefaults.standard.object(forKey: "microphoneDisabled") as? Bool) ?? Config.microphoneDisabled
        guard !micDisabled else {
            print("Audio: microphone input disabled — skipping audio setup")
            return
        }

        // CoreAudio pass-through: HAL input (USB) → ring buffer → default output
        guard let devID = audioDeviceID(for: device) else {
            print("Audio: could not resolve CoreAudio device"); return
        }

        // Canonical format: 48kHz stereo interleaved Float32
        var fmt = AudioStreamBasicDescription(
            mSampleRate: 48000, mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 8, mFramesPerPacket: 1, mBytesPerFrame: 8,
            mChannelsPerFrame: 2, mBitsPerChannel: 32, mReserved: 0)
        let fmtSize = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)

        // Input unit (HAL, input-only from USB device)
        var inDesc = AudioComponentDescription(
            componentType: kAudioUnitType_Output,
            componentSubType: kAudioUnitSubType_HALOutput,
            componentManufacturer: kAudioUnitManufacturer_Apple,
            componentFlags: 0, componentFlagsMask: 0)
        guard let inComp = AudioComponentFindNext(nil, &inDesc) else { return }
        var inUnit: AudioUnit?
        guard AudioComponentInstanceNew(inComp, &inUnit) == noErr, let inUnit else { return }
        var one: UInt32 = 1, zero: UInt32 = 0
        // Every HAL result is checked: a failed CurrentDevice would bind
        // the unit to the default input and could prompt for the mic on
        // the wrong device. Bail with full cleanup on any failure.
        func failIn(_ status: OSStatus, _ what: String) -> Bool {
            if status != noErr {
                print("Audio: \(what) failed (\(status)) — setup aborted")
                AudioComponentInstanceDispose(inUnit)
                audioDevice = nil
                return false
            }
            return true
        }
        guard failIn(AudioUnitSetProperty(inUnit, kAudioOutputUnitProperty_EnableIO,
                             kAudioUnitScope_Input, 1, &one, 4), "EnableIO input") else { return }
        guard failIn(AudioUnitSetProperty(inUnit, kAudioOutputUnitProperty_EnableIO,
                             kAudioUnitScope_Output, 0, &zero, 4), "EnableIO output") else { return }
        var dID = devID
        guard failIn(AudioUnitSetProperty(inUnit, kAudioOutputUnitProperty_CurrentDevice,
                             kAudioUnitScope_Global, 0, &dID,
                             UInt32(MemoryLayout<AudioDeviceID>.size)), "CurrentDevice") else { return }
        // Set client-side format on input unit (bus 1, output scope)
        guard failIn(AudioUnitSetProperty(inUnit, kAudioUnitProperty_StreamFormat,
                             kAudioUnitScope_Output, 1, &fmt, fmtSize), "input StreamFormat") else { return }
        // Larger IO buffer = proportionally fewer callbacks/wakeups. The HAL
        // default (512 frames @ 48kHz = ~94 callbacks/s/unit at ~40µs each) made
        // the audio IO threads the app's entire focused-idle CPU cost. 1024
        // frames = 21.3ms per callback (~47Hz) halves that. Passthrough latency
        // rises by ~+43ms total (input+output), still below video latency.
        var bufFrames: UInt32 = 1024
        var curBuf: UInt32 = 0
        var bufSize = UInt32(MemoryLayout<UInt32>.size)
        AudioUnitSetProperty(inUnit, kAudioDevicePropertyBufferFrameSize,
                             kAudioUnitScope_Global, 0, &bufFrames, bufSize)
        AudioUnitGetProperty(inUnit, kAudioDevicePropertyBufferFrameSize,
                             kAudioUnitScope_Global, 0, &curBuf, &bufSize)
        print("Audio: input IO buffer set \(bufFrames), actual \(curBuf) frames")

        // Output unit (DefaultOutput to speakers)
        var outDesc = AudioComponentDescription(
            componentType: kAudioUnitType_Output,
            componentSubType: kAudioUnitSubType_DefaultOutput,
            componentManufacturer: kAudioUnitManufacturer_Apple,
            componentFlags: 0, componentFlagsMask: 0)
        guard let outComp = AudioComponentFindNext(nil, &outDesc) else {
            AudioComponentInstanceDispose(inUnit); return
        }
        var outUnit: AudioUnit?
        guard AudioComponentInstanceNew(outComp, &outUnit) == noErr, let outUnit else {
            AudioComponentInstanceDispose(inUnit); return
        }
        // Set client-side format on output unit (bus 0, input scope)
        if AudioUnitSetProperty(outUnit, kAudioUnitProperty_StreamFormat,
                             kAudioUnitScope_Input, 0, &fmt, fmtSize) != noErr {
            print("Audio: output StreamFormat failed — setup aborted")
            AudioComponentInstanceDispose(outUnit)
            AudioComponentInstanceDispose(inUnit)
            audioDevice = nil
            return
        }
        // Same callback-rate reduction for the output side (see input unit above).
        curBuf = 0
        AudioUnitSetProperty(outUnit, kAudioDevicePropertyBufferFrameSize,
                             kAudioUnitScope_Global, 0, &bufFrames, bufSize)
        AudioUnitGetProperty(outUnit, kAudioDevicePropertyBufferFrameSize,
                             kAudioUnitScope_Global, 0, &curBuf, &bufSize)
        print("Audio: output IO buffer set \(bufFrames), actual \(curBuf) frames")

        // Generation guard before any assignment (Opus-45): a
        // removeAudio() that landed while HAL calls above blocked
        // abandons setup here with both units disposed, nothing leaked.
        guard gen == audioStartGeneration else {
            print("Audio: setup superseded — disposing units")
            AudioComponentInstanceDispose(outUnit)
            AudioComponentInstanceDispose(inUnit)
            audioDevice = nil
            return
        }

        // Ring buffer: 4096 frames * 2 channels
        audioRingBuffer = AudioRingBuffer(capacity: 4096 * 2)
        audioRenderBuf = .allocate(capacity: 4096 * 2)
        audioInputUnit = inUnit

        // Input callback — called when USB device has new data, pushes to ring buffer
        let refCon = Unmanaged.passUnretained(self).toOpaque()
        var inCb = AURenderCallbackStruct(inputProc: audioInputCallback, inputProcRefCon: refCon)
        AudioUnitSetProperty(inUnit, kAudioOutputUnitProperty_SetInputCallback,
                             kAudioUnitScope_Global, 0, &inCb,
                             UInt32(MemoryLayout<AURenderCallbackStruct>.size))

        // Output callback — called when speakers need data, pulls from ring buffer
        var outCb = AURenderCallbackStruct(inputProc: audioOutputCallback, inputProcRefCon: refCon)
        AudioUnitSetProperty(outUnit, kAudioUnitProperty_SetRenderCallback,
                             kAudioUnitScope_Input, 0, &outCb,
                             UInt32(MemoryLayout<AURenderCallbackStruct>.size))

        if AudioUnitInitialize(inUnit) != noErr || AudioUnitInitialize(outUnit) != noErr {
            print("Audio: AudioUnitInitialize failed — setup aborted")
            AudioComponentInstanceDispose(outUnit)
            AudioComponentInstanceDispose(inUnit)
            audioRingBuffer = nil
            audioRenderBuf?.deallocate()
            audioRenderBuf = nil
            audioDevice = nil
            return
        }
        audioOutputUnit = outUnit
        guard gen == audioStartGeneration else {
            // removeAudio() landed during setup: tear down on this
            // queue (its own teardown block is queued behind us and
            // will find nothing left).
            teardownAudioLocked()
            return
        }
        startAudioUnitsIfPermitted()
        print("Audio: \(device.localizedName)")
    }

    // audioQueue only (Opus-45): snapshot+nil+stop+dispose+free all in
    // one place. Callbacks are stopped before buffers are freed.
    func teardownAudioLocked() {
        let outUnit = audioOutputUnit
        let inUnit = audioInputUnit
        let renderBuf = audioRenderBuf
        audioOutputUnit = nil
        audioInputUnit = nil
        audioRenderBuf = nil
        audioRingBuffer = nil
        audioDevice = nil
        if let out = outUnit { AudioOutputUnitStop(out); AudioComponentInstanceDispose(out) }
        if let inp = inUnit { AudioOutputUnitStop(inp); AudioComponentInstanceDispose(inp) }
        renderBuf?.deallocate()
    }

    func removeAudio() {
        // Never sync-wait on audioQueue from main: a queued HAL start can
        // stall indefinitely (wedged device / TCC), hanging the UI.
        // Bump the generation on main, then snapshot+nil+dispose INSIDE
        // the audioQueue block (Opus-45): snapshotting on main raced a
        // concurrent setup assignment and could leak a running mic unit.
        audioStartGeneration += 1
        audioQueue.async { [weak self] in
            self?.teardownAudioLocked()
        }
        audioDevice = nil
    }

    func switchAudioDevice(_ device: AVCaptureDevice) {
        removeAudio()
        // Capture gen after the bump, on main at dispatch (Opus-45);
        // teardown enqueued by removeAudio runs first on the serial
        // queue, then setup proceeds with the fresh generation.
        let gen = audioStartGeneration
        audioQueue.async { [weak self] in
            guard let self, gen == self.audioStartGeneration else { return }
            self.setupAudioDevice(device, gen: gen)
        }
        updateAudioToolbarIcon()
    }

    func setupWindow() {
        let f = NSMakeRect(100, 100, Config.windowWidth, Config.windowHeight)
        window = NSWindow(contentRect: f,
            styleMask: [.titled,.closable,.resizable,.miniaturizable],
            backing: .buffered, defer: false)
        window.title = "NanoKVM"
        window.collectionBehavior = .fullScreenPrimary
        window.delegate = self
        // Moved events are only consumed in relative mouse mode; absolute mode
        // polls the cursor at the flush tick (see VideoView.updateTrackingAreas).
        window.acceptsMouseMovedEvents = !Config.mouseAbsolute
        window.backgroundColor = .black
        window.contentAspectRatio = NSSize(width: videoW, height: videoH)
        let minH = 270.0
        let minW = minH * CGFloat(videoW) / CGFloat(videoH)
        window.minSize = NSSize(width: minW, height: minH)
        window.toolbar = makeToolbar()
        window.toolbarStyle = .unified
        videoView = VideoView(frame: f)
        videoView.app = self

        // Dedicated video sublayer — isolates content updates from AppKit's root layer management
        let vl = CALayer()
        vl.contentsGravity = .resizeAspect
        vl.isOpaque = true
        // Opus-36 present hygiene: no implicit animations on the video layer.
        vl.actions = ["contents": NSNull(), "bounds": NSNull(), "position": NSNull()]
        vl.backgroundColor = CGColor.black
        vl.frame = videoView.layer!.bounds
        vl.autoresizingMask = [.layerWidthSizable, .layerHeightSizable]
        // Match the layer's pixel backing to the physical display. Sources can be
        // anything from 640x480 to 4K; with contentsScale=1.0 on a Retina display
        // the backing buffer is only half the physical pixels, so a 4K source ends
        // up downsampled to ~2K before being scaled back up to physical pixels.
        vl.contentsScale = window?.backingScaleFactor ?? 2.0
        // Linear filtering: scale smoothly when the window doesn't show the source
        // at exact 1:1 (which is the common case at 4K source on any Retina display).
        // Nearest-neighbor causes visible pixel blocks under any non-integer scale.
        vl.magnificationFilter = .linear
        vl.minificationFilter = .trilinear
        // Disable all implicit animations — frame updates must be instantaneous
        vl.actions = [
            "contents": NSNull(),
            "bounds": NSNull(),
            "position": NSNull(),
            "contentsScale": NSNull(),
            "opacity": NSNull(),
        ]
        videoView.layer!.addSublayer(vl)
        displayLayer = vl
        if avsbdlEnabled {
            let al = AVSampleBufferDisplayLayer()
            al.frame = vl.frame
            al.autoresizingMask = [.layerWidthSizable, .layerHeightSizable]
            al.videoGravity = .resizeAspect
            al.actions = [
                "bounds": NSNull(), "position": NSNull(), "frame": NSNull(),
            ]
            videoView.layer!.addSublayer(al)
            vl.isHidden = true
            avsbdlLayer = al
            print("Display: AVSBDL experiment enabled (NANOKVM_AVSBDL)")
        }

        window.isOpaque = true
        window.contentView = videoView
        window.makeKeyAndOrderFront(nil)
        window.makeFirstResponder(videoView)
        recalcRect()
    }

    /// Start the 30Hz mouse-coalescing flush timer if it isn't running, and flush
    /// the triggering move immediately (lower first-event latency than waiting up
    /// to a full tick). The timer self-invalidates in flushMouse once nothing is
    /// pending, so it costs zero wakeups while the mouse is still. Main thread only.
    func ensureMouseFlushScheduled() {
        guard flushTimer == nil else { return }
        let ft = Timer(timeInterval: Config.flushInterval, repeats: true) {
            [weak self] _ in self?.flushMouse()
        }
        ft.tolerance = 0.005  // 5ms tolerance on 33ms interval
        RunLoop.main.add(ft, forMode: .common)
        flushTimer = ft
        flushMouse()
    }

    func stopMouseFlushTimer() {
        flushTimer?.invalidate()
        flushTimer = nil
    }

    func flushMouse() {
        guard serial.isOpen else { stopMouseFlushTimer(); return }
        if Config.mouseAbsolute {
            // POLL the cursor position instead of consuming the 100-1000Hz
            // moved-event stream (see VideoView.updateTrackingAreas). Reading the
            // position at send time is at least as fresh as the latest coalesced
            // event would have been, at a fixed 60Hz cost independent of the
            // mouse report rate. 60Hz matches the send rate the remote host has
            // always seen (see Config.flushInterval note) — the host cursor, and
            // therefore the captured video during movement, animates at 60fps.
            guard let view = videoView else { stopMouseFlushTimer(); return }
            // Position source (Opus-34): while the event tap is armed, read
            // the callback's stash of the latest mouseMoved location —
            // fresh by construction even for consumed events. No valid stash
            // (post-timeout) falls back to the WindowServer cursor position.
            // Unarmed keeps the original outside-event-stream poll unchanged.
            // Inside/outside derives from bounds each tick — never from
            // entered/exited alone, which consumed events can starve.
            let winLoc = window.mouseLocationOutsideOfEventStream
            // Opus-40 B: while a remote button is held, prefer the live
            // cursor over the stash (the stash only updates on moved/
            // dragged tap events; if the tap is disabled mid-drag the
            // stash would freeze the remote cursor in place).
            let buttonsHeld = mouse.buttons != 0
            let stashLoc: CGPoint? = (tapArmedMain && !buttonsHeld)
                ? nanoKvmTapGate.withLock { $0.lastLocSeq > 0 ? $0.lastLocCG : nil }
                : nil
            let viewLoc: NSPoint
            if let cg = stashLoc {
                viewLoc = viewPointFromCG(cg, view: view)
            } else if tapArmedMain || buttonsHeld, let cg = CGEvent(source: nil)?.location {
                viewLoc = viewPointFromCG(cg, view: view)
            } else {
                viewLoc = view.convert(winLoc, from: nil)
            }
            let inside = view.bounds.contains(viewLoc)
            mouseInsideVideoView = inside
            guard inside else {
                // Cursor left the view: allow a 2s grace period (it often comes
                // right back), then stop ticking until mouseEntered restarts
                // us — unless the event tap is armed, in which case the timer
                // must never stop (consumed re-entry cannot fire mouseEntered;
                // publishTapGate also restarts it on arm).
                mousePollOutsideTicks += 1
                if mousePollOutsideTicks > 120 && !tapArmedMain { stopMouseFlushTimer() }
                return
            }
            mousePollOutsideTicks = 0
            guard let pos = pixelToNorm(viewLoc.x, view.bounds.height - viewLoc.y, rRect, rRectInvW, rRectInvH) else { return }
            if lastSentMousePos == nil || lastSentMousePos! != pos {
                lastSentMousePos = pos
                lastPos = pos
                serial.sendMouseAbsolute(mouse.build(nx: pos.0, ny: pos.1))
                // Movement detected by the poll: keep the daemon's isUserActive
                // alive (previously driven by per-event wakeDisplayPolling calls).
                wakeDisplayPolling()
            }
        } else {
            guard pendingRelDx != 0 || pendingRelDy != 0 else { stopMouseFlushTimer(); return }
            // Cap reports per tick: an unbounded burst stalls main and the
            // CH9329 link. Remainder drains on subsequent ticks.
            var sent = 0
            while (pendingRelDx != 0 || pendingRelDy != 0) && sent < 8 {
                let dx = max(-127, min(127, pendingRelDx))
                let dy = max(-127, min(127, pendingRelDy))
                serial.sendMouseRelative(mouse.buildRelative(dx: dx, dy: dy))
                pendingRelDx -= dx; pendingRelDy -= dy
                sent += 1
            }
        }
    }

    func releaseAll() {
        isPasting = false
        // The reset jumps the host cursor; forget our last-sent position
        // so the absolute poll re-sends the real position instead of
        // suppressing it as "unchanged".
        lastSentMousePos = nil
        guard serial.isOpen else { return }
        serial.sendKeyboard(kb.releaseAll())
        serial.sendMouseAbsolute(mouse.reset())
    }

    private func updateAspectRatio() {
        guard videoW > 0, videoH > 0 else { return }
        window.contentAspectRatio = NSSize(width: videoW, height: videoH)
        let minH = 270.0
        let minW = minH * CGFloat(videoW) / CGFloat(videoH)
        window.minSize = NSSize(width: minW, height: minH)
        // Snap current window size to the new aspect ratio
        if let cv = window.contentView {
            let cw = cv.bounds.width
            let newH = cw * CGFloat(videoH) / CGFloat(videoW)
            let frame = window.frameRect(forContentRect: NSMakeRect(0, 0, cw, newH))
            var wf = window.frame
            let dh = frame.height - wf.height
            wf.origin.y -= dh
            wf.size.height += dh
            window.setFrame(wf, display: true)
        }
    }

    func recalcRect() {
        guard let cv = window.contentView else { return }
        rRect = calcRenderRect(vw: videoW, vh: videoH, ww: cv.bounds.width, wh: cv.bounds.height)
        rRectInvW = rRect.width > 0 ? 1.0 / rRect.width : 0
        rRectInvH = rRect.height > 0 ? 1.0 / rRect.height : 0
        // Keep Metal layer frame in sync with aspect-ratio rect
        if let ml = metalLayer {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            ml.frame = rRect
            ml.drawableSize = CGSize(width: videoW, height: videoH)
            CATransaction.commit()
        }
        // MJPEG Metal presenter: layer frame always tracks; drawable realloc +
        // sharp redraw deferred while live-resizing (the stale drawable scales
        // with the layer, exactly like the old path's contents during tracking).
        vtRenderer?.setLayout(frame: rRect, scale: window.backingScaleFactor, deferDrawable: isResizing)
        publishTapGate()
    }

    func windowDidMove(_ n: Notification) { publishTapGate() }

    // MARK: - Window Delegate

    func windowWillStartLiveResize(_ n: Notification) {
        isResizing = true
        releaseAll()
    }
    func windowDidEndLiveResize(_ n: Notification) {
        isResizing = false
        // Re-sync the Metal drawable to the final size + sharp redraw of the
        // retained last frame (matters when the remote screen is static).
        recalcRect()
    }
    func windowDidResize(_ n: Notification) { recalcRect() }
    func window(_ window: NSWindow, willUseFullScreenPresentationOptions proposed: NSApplication.PresentationOptions) -> NSApplication.PresentationOptions {
        return [.fullScreen, .autoHideMenuBar, .autoHideToolbar]
    }
    func windowDidEnterFullScreen(_ n: Notification) { recalcRect() }
    func windowDidExitFullScreen(_ n: Notification) { recalcRect() }
    func windowDidChangeBackingProperties(_ n: Notification) {
        // Window moved to a display with a different backing scale (e.g. Retina
        // → external 1x). Re-sync the layer so its pixel backing matches.
        let scale = window?.backingScaleFactor ?? 2.0
        displayLayer?.contentsScale = scale
        metalLayer?.contentsScale = scale
        recalcRect()
    }
    func windowDidResignKey(_ n: Notification) {
        publishTapGate()
        if Config.cursorHidden { NSCursor.unhide() }
        releaseAll()
        // Unfocus: drop the client-side throttle gate so the display link can
        // back off promptly. The daemon also throttles via setFocus(false).
        isWindowKey = false
        // Tell the daemon to throttle aggressively while unfocused. Send before
        // freeze-frame so the message goes out while the XPC connection is still up;
        // also matters during the 10s startup grace where freeze-frame is a no-op.
        xpcClient?.setFocus(false)
        // Freeze Off: backgrounding must not freeze/stop capture at all.
        // This is the ONLY policy entry to enterFreezeFrame (Opus-35);
        // releaseUSBDevice still enters freeze for its overlay.
        guard freezeInterval != .off else { return }
        // Skip freeze during startup grace period (e.g. mic permission dialog)
        let sinceStartup = Date().timeIntervalSince(startupTime)
        print("UI: windowDidResignKey — sinceStartup=\(String(format:"%.1f",sinceStartup))s")
        guard sinceStartup > 10 else {
            print("UI: Skipping disconnect (startup grace period)")
            return
        }
        enterFreezeFrame()
    }

    func windowDidBecomeKey(_ n: Notification) {
        publishTapGate()
        if Config.cursorHidden { NSCursor.hide() }
        print("UI: windowDidBecomeKey — frozen=\(isFrozen) audioWake=\(isAudioWake)")
        exitFreezeFrame()
        // Re-arm the client-side throttle gate: focus + reset the 60s grace
        // window so the display link stays at full vsync until the user has
        // been idle for a full minute.
        isWindowKey = true
        lastWakeTime = CACurrentMediaTime()
        // exitFreezeFrame reconnects XPC if needed; tell the daemon we're focused now
        // so it holds off USB idle until 60s past the next inactivity window.
        xpcClient?.setFocus(true)
        window.makeFirstResponder(videoView)
        // Force tracking area refresh so enter/exit (and rel-mode mouseMoved)
        // events resume immediately
        videoView.updateTrackingAreas()
        // Absolute mode polls the cursor — if it is already over the video view
        // (no boundary crossing → no mouseEntered), start the poll timer now.
        if Config.mouseAbsolute, serial.isOpen, let view = videoView {
            let viewLoc = view.convert(window.mouseLocationOutsideOfEventStream, from: nil)
            mouseInsideVideoView = view.bounds.contains(viewLoc)
            if mouseInsideVideoView { ensureMouseFlushScheduled() }
        }
    }

    /// Freeze suspend: the dext client keeps its UC + USB claim
    /// (stopCapture only stops reads) so the helper can never steal VS
    /// during a freeze cycle; the helper-mode client disconnects as before.
    func suspendTransport() {
        if let dext = xpcClient as? IOKitClient {
            dext.stopCapture()
        } else {
            xpcClient?.disconnect()
        }
    }

    func removeFrozenOverlay() {
        if let frozen = frozenLayer {
            frozenLayer = nil
            frozen.removeFromSuperlayer()
        }
    }

    func armGrabTimeout() {
        grabTimeoutWork?.cancel()
        let gen = grabGeneration
        let work = DispatchWorkItem { [weak self] in
            guard let self = self else { return }
            // Clear the flag even when not frozen, or it sticks true and
            // the next decoded frame takes the grab branch spuriously.
            guard self.isGrabbingBackgroundFrame, self.isFrozen, gen == self.grabGeneration else {
                if !self.isFrozen { self.isGrabbingBackgroundFrame = false }
                return
            }
            self.grabGeneration += 1
            self.activeGrabGeneration = -1
            self.isGrabbingBackgroundFrame = false
            print("UI: Background frame grab timed out — keeping stale frozen layer")
            self.suspendTransport()
            self.pauseFramePolling()
        }
        grabTimeoutWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0, execute: work)
    }

    /// Start audio units off-main behind a TCC gate. Never call
    /// AudioOutputUnitStart synchronously on main: with mic permission
    /// undetermined the HAL start can stall until the user answers the
    /// prompt, freezing the UI (and the frozen overlay) behind it.
    func startAudioUnitsIfPermitted() {
        // Units are audioQueue-confined (Opus-45): read them INSIDE the
        // audioQueue block, never on the caller's thread. Muted and the
        // generation are captured on the caller thread (benign stale
        // read; generation itself is lock-backed).
        let gen = audioStartGeneration
        let muted = audioMuted
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized:
            audioQueue.async { [weak self] in
                guard let self = self, !muted, gen == self.audioStartGeneration else { return }
                if let inp = self.audioInputUnit { AudioOutputUnitStart(inp) }
                if let out = self.audioOutputUnit { AudioOutputUnitStart(out) }
            }
        case .notDetermined:
            if !audioAccessRequested {
                audioAccessRequested = true
                AVCaptureDevice.requestAccess(for: .audio) { [weak self] granted in
                    guard granted, let self = self else { return }
                    self.audioQueue.async { [weak self] in
                        guard let self = self, !muted, gen == self.audioStartGeneration else { return }
                        if let inp = self.audioInputUnit { AudioOutputUnitStart(inp) }
                        if let out = self.audioOutputUnit { AudioOutputUnitStart(out) }
                    }
                }
            }
        case .denied, .restricted:
            print("UI: Microphone permission denied/restricted — audio units not started")
        @unknown default:
            break
        }
    }

    func enterFreezeFrame() {
        // Idempotent: a second call must not orphan the first overlay
        // layer (frozenLayer only ever tracks the newest, and
        // removeFrozenOverlay can never reach the orphaned one).
        guard !isFrozen else { return }
        isReleaseFrozen = false
        removeFrozenOverlay()
        freezeOverlayRemovalPending = false
        isFrozen = true
        grabGeneration += 1
        audioStartGeneration += 1
        cancelAudioWake()
        print("UI: Entering freeze frame mode")
        // Overlay frozen layer with latest frame
        if let layer = videoView.layer {
            let frozen = CALayer()
            frozen.frame = layer.bounds
            frozen.contentsScale = window.backingScaleFactor
            frozen.contentsGravity = .resizeAspect
            frozen.backgroundColor = CGColor.black
            frozen.contents = cgImageFromLatestBuffer()
            frozen.autoresizingMask = [.layerWidthSizable, .layerHeightSizable]
            layer.addSublayer(frozen)
            frozenLayer = frozen
        }
        suspendTransport()
        pauseFramePolling()
        stopMouseFlushTimer()
        let outUnit = audioOutputUnit
        let inUnit = audioInputUnit
        let wakeEnabled = audioWakeEnabled
        audioQueue.async {
            if let out = outUnit { AudioOutputUnitStop(out) }
            // Input only needed while frozen as audio-wake detector; when
            // audio-wake is off its IO callbacks are pure waste.
            if !wakeEnabled, let inp = inUnit { AudioOutputUnitStop(inp) }
        }
        startFreezeRefreshTimer()
    }

    func exitFreezeFrame() {
        guard isFrozen else { return }
        isFrozen = false
        isReleaseFrozen = false
        releaseGeneration += 1
        cancelAudioWake()
        refreshTimer?.invalidate()
        refreshTimer = nil
        isGrabbingBackgroundFrame = false
        grabTimeoutWork?.cancel()
        grabTimeoutWork = nil
        grabGeneration += 1
        activeGrabGeneration = -1
        audioStartGeneration += 1
        print("UI: Exiting freeze frame — reconnecting XPC")
        // Reset seeds so displayLink picks up the current frame immediately
        lastSeenSeeds = [0, 0]
        resumeFramePolling()
        xpcClient?.connect()
        xpcClient?.startCapture()
        // (Mouse poll/flush timer restarts from windowDidBecomeKey, mouseEntered,
        // or the next drag/rel-mode move event.)
        // Overlay comes off on the first fresh frame (+1s fallback), never
        // behind synchronous audio starts — AudioOutputUnitStart on main
        // can stall on the mic TCC prompt with the overlay stuck over black.
        freezeOverlayRemovalPending = true
        let overlayGen = grabGeneration
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
            guard let self = self, self.freezeOverlayRemovalPending, overlayGen == self.grabGeneration else { return }
            self.freezeOverlayRemovalPending = false
            self.removeFrozenOverlay()
        }
        // Restart audio units (input may have been stopped if audio-wake is
        // off). Skip when muted: toggleAudioMute owns unit state then.
        if !audioMuted { startAudioUnitsIfPermitted() }
    }

    func startFreezeRefreshTimer() {
        refreshTimer?.invalidate()
        refreshTimer = nil
        // rawValue > 0, not != .paused (Opus-35): .off (-1) must never reach
        // Timer(timeInterval:) — Foundation substitutes 0.1ms for <= 0.
        guard freezeInterval.rawValue > 0 else { return }
        refreshTimer = Timer.scheduledTimer(withTimeInterval: freezeInterval.rawValue, repeats: true) { [weak self] _ in
            // Never grab while an audio wake owns the live session: the
            // grab branch suspends transport+polling with no overlay up.
            guard let self = self, self.isFrozen, !self.isAudioWake, !self.isGrabbingBackgroundFrame else { return }
            self.isGrabbingBackgroundFrame = true
            self.activeGrabGeneration = self.grabGeneration
            self.armGrabTimeout()
            self.resumeFramePolling()
            self.xpcClient?.connect()
            self.xpcClient?.startCapture()
        }
    }

    func audioDetected() {
        DispatchQueue.main.async { [weak self] in
            guard let self = self, self.audioWakeEnabled, self.isFrozen else { return }
            if self.isAudioWake {
                self.audioWakeRemaining += 10
                print("UI: Audio wake extended — \(self.audioWakeRemaining)s remaining")
            } else {
                print("UI: Audio wake triggered — going live for 10s")
                self.releaseGeneration += 1
                self.isAudioWake = true
                self.audioWakeRemaining = 10
                // Remove frozen overlay and reconnect
                if let frozen = self.frozenLayer {
                    self.frozenLayer = nil
                    frozen.removeFromSuperlayer()
                }
                self.isGrabbingBackgroundFrame = false
                self.grabTimeoutWork?.cancel()
                self.grabTimeoutWork = nil
                self.resumeFramePolling()
                let wakeOutUnit = self.audioOutputUnit
                self.audioQueue.async {
                    if let out = wakeOutUnit { AudioOutputUnitStart(out) }
                }
                self.xpcClient?.connect()
                self.xpcClient?.startCapture()
                // .common modes: the default run-loop mode never fires
                // during menu tracking or modal panels, which would keep
                // the audio wake live indefinitely.
                let wakeTimer = Timer(timeInterval: 1.0, repeats: true) { [weak self] timer in
                    guard let self = self else { timer.invalidate(); return }
                    self.audioWakeRemaining -= 1
                    if self.audioWakeRemaining <= 0 {
                        print("UI: Audio wake expired — re-freezing")
                        self.cancelAudioWake()
                        // Re-freeze: overlay frozen layer and disconnect
                        if let layer = self.videoView.layer {
                            let frozen = CALayer()
                            frozen.frame = layer.bounds
                            frozen.contentsScale = self.window.backingScaleFactor
                            frozen.contentsGravity = .resizeAspect
                            frozen.backgroundColor = CGColor.black
                            frozen.contents = self.cgImageFromLatestBuffer()
                            frozen.autoresizingMask = [.layerWidthSizable, .layerHeightSizable]
                            layer.addSublayer(frozen)
                            self.frozenLayer = frozen
                        }
                        self.suspendTransport()
                        self.pauseFramePolling()
                        let expireOutUnit = self.audioOutputUnit
                        self.audioQueue.async {
                            if let out = expireOutUnit { AudioOutputUnitStop(out) }
                        }
                    }
                }
                RunLoop.main.add(wakeTimer, forMode: .common)
                self.audioWakeTimer = wakeTimer
            }
        }
    }

    func cancelAudioWake() {
        isAudioWake = false
        audioWakeRemaining = 0
        audioWakeTimer?.invalidate()
        audioWakeTimer = nil
    }

    func cgImageFromLatestBuffer() -> CGImage? {
        // For IOSurface mode, generate fresh from the latest surface
        let idx = latestShmIndex
        if useShmDisplay, idx >= 0, idx < 2, ioSurfaces[idx] != nil {
            return cgImageFromShm(index: idx)
        }
        // VT pixel-buffer display path: convert the latest frame on demand.
        if let pb = latestPixelBuffer, let cg = Self.cgImage(from: pb) {
            return cg
        }
        return latestCGImage
    }

    func windowWillClose(_ n: Notification) {
        if Config.cursorHidden { NSCursor.unhide(); Config.cursorHidden = false }
        releaseAll(); serial.close()
        // NOTE: no xpcClient.disconnect() here — it used to run before
        // applicationWillTerminate, which made releaseDext's connected
        // guard fail and skipped selector 5 + deactivation entirely.
        // Termination now flows through applicationShouldTerminate.
        // Teardown is now thread-safe via lock — any in-flight decode will complete
        // before the session is invalidated (or will bail out via tornDown flag)
        mjpegDecoder?.teardown()
        NSApp.terminate(nil)
    }
    func applicationShouldTerminateAfterLastWindowClosed(_ a: NSApplication) -> Bool { true }

    /// Dext quit path: release the device (selector 5 ONLY — never
    /// deactivate the extension, Opus-47) BEFORE exit, with a 2 s
    /// timeout fallback so quit cannot hang if the dext is wedged.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let dext = xpcClient as? IOKitClient else { return .terminateNow }
        var replied = false
        let replyOnce = {
            guard !replied else { return }
            replied = true
            sender.reply(toApplicationShouldTerminate: true)
        }
        dext.releaseDext(completion: replyOnce)
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { replyOnce() }
        return .terminateLater
    }

    func applicationWillTerminate(_ notification: Notification) {
        // Dext release happens in applicationShouldTerminate (above) —
        // by here the process is already exiting and a new request
        // could never complete.
    }

    // MARK: - Dext activation self-heal surfacing (Opus-47)
    //
    // DextInstaller submits activation at every launch when the dext is
    // not already active at the embedded version. The two states it
    // cannot complete alone — macOS user approval, and reboot-to-clean
    // a terminated entry — surface here as sheets instead of a silent
    // black window. The connect retry loop runs throughout, so the
    // picture returns by itself once the state clears.

    private func observeDextActivationAlerts() {
        let center = NotificationCenter.default
        center.addObserver(forName: .nanoKvmDextNeedsApproval, object: nil, queue: .main) { [weak self] _ in
            self?.showDextApprovalAlert()
        }
        center.addObserver(forName: .nanoKvmDextWillCompleteAfterReboot, object: nil, queue: .main) { [weak self] _ in
            self?.showDextRebootAlert()
        }
        center.addObserver(forName: .nanoKvmDextActivated, object: nil, queue: .main) { [weak self] _ in
            self?.dismissDextStatusAlert()
        }
    }

    private func showDextApprovalAlert() {
        guard dextStatusAlert == nil, let win = window else { return }
        let alert = NSAlert()
        alert.messageText = "Enable the NanoKVM driver"
        alert.informativeText = "macOS needs your approval once in System Settings → General → Login Items & Extensions → Driver Extensions. Turn on NanoKVM there and the picture returns automatically — no restart or replug needed."
        alert.alertStyle = .warning
        alert.addButton(withTitle: "Open System Settings")
        alert.addButton(withTitle: "Not Now")
        dextStatusAlert = alert
        alert.beginSheetModal(for: win) { [weak self] response in
            self?.dextStatusAlert = nil
            if response == .alertFirstButtonReturn,
               let url = URL(string: "x-apple.systempreferences:com.apple.LoginItems-Settings.extension") {
                NSWorkspace.shared.open(url)
            }
        }
    }

    private func showDextRebootAlert() {
        guard dextStatusAlert == nil, let win = window else { return }
        let alert = NSAlert()
        alert.messageText = "Restart needed to finish driver setup"
        alert.informativeText = "macOS will finish activating the NanoKVM driver after a restart (an old terminated driver entry has to be cleaned up first). Restart now, or later from the Apple menu — NanoKVM will connect by itself after reboot."
        alert.alertStyle = .warning
        alert.addButton(withTitle: "Restart Now")
        alert.addButton(withTitle: "Later")
        dextStatusAlert = alert
        alert.beginSheetModal(for: win) { [weak self] response in
            self?.dextStatusAlert = nil
            if response == .alertFirstButtonReturn {
                let p = Process()
                p.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
                p.arguments = ["-e", "tell application \"System Events\" to restart"]
                try? p.run()
            }
        }
    }

    private func dismissDextStatusAlert() {
        guard let alert = dextStatusAlert, let win = window else { return }
        dextStatusAlert = nil
        win.endSheet(alert.window)
    }

    // MARK: - Toolbar Setup

    func makeToolbar() -> NSToolbar {
        let tb = NSToolbar(identifier: "MainToolbar")
        tb.delegate = self
        tb.displayMode = .iconOnly
        return tb
    }

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [.video, .audio, .audioMute, .serial, .flexibleSpace, .keyboard, .mouse, .flexibleSpace, .screenshot]
    }

    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [.video, .audio, .audioMute, .serial, .keyboard, .mouse, .screenshot, .flexibleSpace]
    }

    func toolbar(_ toolbar: NSToolbar, itemForItemIdentifier id: NSToolbarItem.Identifier,
                 willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
        if id == .audioMute {
            let muteItem = NSToolbarItem(itemIdentifier: id)
            muteItem.label = "Mute Output"
            muteItem.image = NSImage(systemSymbolName: (audioDevice != nil && !audioMuted) ? "speaker.wave.2" : "speaker.slash", accessibilityDescription: "Mute Output")
            muteItem.target = self
            muteItem.action = #selector(toggleAudioMute(_:))
            return muteItem
        }
        let item = NSMenuToolbarItem(itemIdentifier: id)
        let menu = NSMenu()
        menu.delegate = self

        switch id {
        case .video:
            item.image = NSImage(systemSymbolName: "video", accessibilityDescription: "Video")
            item.label = "Video"; menu.title = "Video"
            populateVideoMenu(menu)
        case .audio:
            let iconName = (audioDevice != nil) ? "mic" : "mic.slash"
            item.image = NSImage(systemSymbolName: iconName, accessibilityDescription: "Audio Input")
            item.label = "Audio Input"; menu.title = "Audio Input"
            populateAudioMenu(menu)
        case .serial:
            item.image = NSImage(systemSymbolName: "link", accessibilityDescription: "Serial")
            item.label = "Serial"; menu.title = "Serial"
            populateSerialMenu(menu)
        case .keyboard:
            item.image = NSImage(systemSymbolName: "keyboard", accessibilityDescription: "Keyboard")
            item.label = "Keyboard"; menu.title = "Keyboard"
            populateKeyboardMenu(menu)
        case .mouse:
            item.image = NSImage(systemSymbolName: "cursorarrow", accessibilityDescription: "Mouse")
            item.label = "Mouse"; menu.title = "Mouse"
            populateMouseMenu(menu)
        case .screenshot:
            item.image = NSImage(systemSymbolName: "camera", accessibilityDescription: "Screenshot")
            item.label = "Screenshot"; menu.title = "Screenshot"
            populateScreenshotMenu(menu)
        default: return nil
        }

        item.menu = menu
        return item
    }

    // MARK: - Menu Delegate

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        switch menu.title {
        case "Video":    populateVideoMenu(menu)
        case "Audio":    populateAudioMenu(menu)
        case "Serial":   populateSerialMenu(menu)
        case "Keyboard": populateKeyboardMenu(menu)
        case "Mouse":    populateMouseMenu(menu)
        case "Screenshot": populateScreenshotMenu(menu)
        default: break
        }
    }

    func addMenuGuard(_ menu: NSMenu) {
        let dummy = NSMenuItem(title: "", action: nil, keyEquivalent: "")
        dummy.isHidden = true
        menu.addItem(dummy)
    }

    @discardableResult
    func menuItem(_ menu: NSMenu, _ title: String, _ action: Selector,
                  checked: Bool = false, enabled: Bool = true,
                  icon: String? = nil, obj: Any? = nil, tag: Int = 0) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
        item.target = self
        if let obj { item.representedObject = obj }
        if checked { item.state = .on }
        item.isEnabled = enabled
        if tag != 0 { item.tag = tag }
        if let icon { item.image = NSImage(systemSymbolName: icon, accessibilityDescription: nil) }
        menu.addItem(item)
        return item
    }

    func submenu(_ menu: NSMenu, _ title: String, icon: String? = nil, _ build: (NSMenu) -> Void) {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        if let icon { item.image = NSImage(systemSymbolName: icon, accessibilityDescription: nil) }
        let sub = NSMenu()
        build(sub)
        item.submenu = sub
        menu.addItem(item)
    }

    // Video mode selection info stored in menu item representedObject
    private struct ModeSelection {
        let formatIndex: UInt8
        let frameIndex: UInt8
        let interval: UInt32
        let width: UInt16
        let height: UInt16
        let isMJPEG: Bool
    }

    func populateVideoMenu(_ menu: NSMenu) {
        addMenuGuard(menu)
        let status = xpcClient != nil ? "USB Direct (NanoKVM MacroSilicon 0x\(String(UVC.VID, radix: 16)))" : "No device"
        let item = NSMenuItem(title: status, action: nil, keyEquivalent: "")
        item.isEnabled = false
        menu.addItem(item)
        menu.addItem(.separator())

        if availableModes.isEmpty {
            menuItem(menu, "\(videoW)\u{00D7}\(videoH)", #selector(dummyAction(_:)), checked: true)
        } else {
            // Build deduplicated resolution list, preferring uncompressed over MJPEG.
            // Group by resolution (width×height), collect all available intervals.
            struct ResInfo {
                let mode: UVCFrameDesc  // representative mode (prefer uncompressed)
                var intervals: [UInt32] // sorted ascending (highest fps first = smallest interval first)
            }
            var resByKey: [String: ResInfo] = [:]
            // Process uncompressed first so they win
            let sorted = availableModes.sorted { a, b in
                if a.isMJPEG != b.isMJPEG { return !a.isMJPEG }
                return false
            }
            for mode in sorted {
                let key = "\(mode.width)x\(mode.height)"
                if resByKey[key] == nil {
                    let allIntervals = mode.intervals.isEmpty ? [mode.defaultInterval] : mode.intervals
                    resByKey[key] = ResInfo(mode: mode, intervals: allIntervals.sorted())
                }
            }
            // Sort by pixel count descending
            let resList = resByKey.values.sorted {
                Int($0.mode.width) * Int($0.mode.height) > Int($1.mode.width) * Int($1.mode.height)
            }

            // Primary resolutions shown in main menu
            let primaryKeys: Set<String> = ["2560x1440", "1920x1080", "1280x720"]
            var primaryModes: [ResInfo] = []
            var additionalModes: [ResInfo] = []
            for res in resList {
                let key = "\(res.mode.width)x\(res.mode.height)"
                if primaryKeys.contains(key) {
                    primaryModes.append(res)
                } else {
                    additionalModes.append(res)
                }
            }

            // Add primary resolutions to main menu
            for res in primaryModes {
                addResolutionMenuItem(to: menu, mode: res.mode, intervals: res.intervals)
            }

            // Additional resolutions submenu
            if !additionalModes.isEmpty {
                menu.addItem(.separator())
                submenu(menu, "Additional Resolutions") { sub in
                    for res in additionalModes {
                        self.addResolutionMenuItem(to: sub, mode: res.mode, intervals: res.intervals)
                    }
                }
            }
        }

        menu.addItem(.separator())
        submenu(menu, "Freeze Frame", icon: "pause.circle") { sub in
            for interval in FreezeInterval.allCases {
                menuItem(sub, interval.label, #selector(setFreezeInterval(_:)),
                         checked: freezeInterval == interval,
                         tag: Int(interval.rawValue))
            }
            sub.addItem(.separator())
            menuItem(sub, "Wake on Audio", #selector(toggleAudioWake(_:)),
                     checked: audioWakeEnabled)
        }
    }

    /// Add a resolution entry with FPS submenu to the given menu.
    /// Default selection is 30fps. Shows checkmark on current active mode.
    private func addResolutionMenuItem(to menu: NSMenu, mode: UVCFrameDesc, intervals: [UInt32]) {
        let w = mode.width, h = mode.height

        // Find the 30fps interval (closest to 333333), or fall back to default
        let target30: UInt32 = 333_333
        let interval30 = intervals.min(by: { abs(Int64($0) - Int64(target30)) < abs(Int64($1) - Int64(target30)) }) ?? mode.defaultInterval
        let defaultFPS = interval30 > 0 ? 10_000_000 / interval30 : 30

        let isCurrentRes = w == UInt16(videoW) && h == UInt16(videoH)

        if intervals.count <= 1 {
            // Single FPS — just a menu item
            let title = "\(w)\u{00D7}\(h) @ \(defaultFPS)fps"
            let sel = ModeSelection(formatIndex: mode.formatIndex, frameIndex: mode.frameIndex,
                                    interval: interval30, width: w, height: h, isMJPEG: mode.isMJPEG)
            let isCurrent = isCurrentRes && currentInterval == interval30
            let mi = menuItem(menu, title, #selector(selectVideoMode(_:)), checked: isCurrent)
            mi.representedObject = sel
        } else {
            // Multiple FPS — resolution label (clickable, selects 30fps) with FPS submenu
            let title = "\(w)\u{00D7}\(h)"
            let sel30 = ModeSelection(formatIndex: mode.formatIndex, frameIndex: mode.frameIndex,
                                      interval: interval30, width: w, height: h, isMJPEG: mode.isMJPEG)
            let mi = NSMenuItem(title: title, action: #selector(selectVideoMode(_:)), keyEquivalent: "")
            mi.target = self
            mi.representedObject = sel30
            if isCurrentRes { mi.state = .on }

            // FPS submenu
            let sub = NSMenu()
            for interval in intervals {
                let fps = interval > 0 ? 10_000_000 / interval : 0
                let fpsTitle = "\(fps) fps"
                let sel = ModeSelection(formatIndex: mode.formatIndex, frameIndex: mode.frameIndex,
                                        interval: interval, width: w, height: h, isMJPEG: mode.isMJPEG)
                let fpsItem = NSMenuItem(title: fpsTitle, action: #selector(selectVideoMode(_:)), keyEquivalent: "")
                fpsItem.target = self
                fpsItem.representedObject = sel
                if isCurrentRes && currentInterval == interval {
                    fpsItem.state = .on
                }
                sub.addItem(fpsItem)
            }
            mi.submenu = sub
            menu.addItem(mi)
        }
    }

    @objc func dummyAction(_ sender: Any?) {}

    func populateSerialMenu(_ menu: NSMenu) {
        addMenuGuard(menu)
        let ports = findSerialPorts()
        for port in ports {
            menuItem(menu, port, #selector(serialPortSelected(_:)),
                     checked: port == currentSerialPath, obj: port)
        }
        if ports.isEmpty {
            let item = NSMenuItem(title: "No USB serial devices", action: nil, keyEquivalent: "")
            item.isEnabled = false
            menu.addItem(item)
        }
        menu.addItem(.separator())
        menuItem(menu, "Disconnect", #selector(disconnectSerial(_:)), enabled: serial.isOpen)
        menuItem(menu, "Reset Device", #selector(resetDevice(_:)),
                 enabled: serial.isOpen, icon: "arrow.clockwise")
        menu.addItem(.separator())
        menuItem(menu, "Release USB Device", #selector(releaseUSBDevice(_:)), icon: "eject")
    }

    func populateKeyboardMenu(_ menu: NSMenu) {
        addMenuGuard(menu)
        menuItem(menu, "Paste", #selector(pasteClipboard(_:)), icon: "doc.on.clipboard")
        submenu(menu, "Keyboard", icon: "keyboard") { sub in
            for (title, sel) in [
                ("Ctrl+Alt+Del", #selector(sendCtrlAltDel(_:))),
                ("Win+Tab",      #selector(sendWinTab(_:))),
                ("Alt+F4",       #selector(sendAltF4(_:))),
                ("Ctrl+Esc",     #selector(sendCtrlEsc(_:))),
            ] as [(String, Selector)] {
                menuItem(sub, title, sel)
            }
            sub.addItem(.separator())
            menuItem(sub, "Release All Keys", #selector(sendReleaseAll(_:)))
        }
        submenu(menu, "Shortcuts", icon: "command") { sub in
            for title in ["Cmd+F  Fullscreen", "Cmd+Q  Quit"] {
                let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
                item.isEnabled = false
                sub.addItem(item)
            }
        }
        menu.addItem(.separator())
        menuItem(menu, "Use Client System Keys", #selector(toggleUseClientSystemKeys(_:)),
                 checked: Config.useClientSystemKeys, icon: "arrow.left.arrow.right")
    }

    func populateMouseMenu(_ menu: NSMenu) {
        addMenuGuard(menu)
        submenu(menu, "Cursor", icon: "cursorarrow") { sub in
            menuItem(sub, "Show Cursor", #selector(showCursor(_:)), checked: !Config.cursorHidden)
            menuItem(sub, "Hide Cursor", #selector(hideCursor(_:)), checked: Config.cursorHidden)
        }
        submenu(menu, "Mouse mode", icon: "cursorarrow.motionlines") { sub in
            menuItem(sub, "Absolute", #selector(setMouseAbsolute(_:)), checked: Config.mouseAbsolute)
            menuItem(sub, "Relative", #selector(setMouseRelative(_:)), checked: !Config.mouseAbsolute)
        }
        submenu(menu, "Wheel direction", icon: "arrow.up.arrow.down") { sub in
            menuItem(sub, "Natural", #selector(setScrollNatural(_:)), checked: Config.scrollDirection == -1)
            menuItem(sub, "Inverted", #selector(setScrollInverted(_:)), checked: Config.scrollDirection == 1)
        }
        submenu(menu, "Wheel speed", icon: "speedometer") { sub in
            for (title, val) in [("Slow", 0.003), ("Normal", 0.01), ("Fast", 0.025), ("Very Fast", 0.05)] as [(String, Double)] {
                menuItem(sub, title, #selector(setScrollSpeed(_:)),
                         checked: Config.scrollSpeed == val, tag: Int(val * 10000))
            }
        }
        menu.addItem(.separator())
        menuItem(menu, "Mouse Jiggler", #selector(toggleJiggler(_:)),
                 checked: isJiggling, enabled: serial.isOpen, icon: "sparkle")
    }

    func populateScreenshotMenu(_ menu: NSMenu) {
        addMenuGuard(menu)
        menuItem(menu, "Screenshot", #selector(takeScreenshot(_:)),
                 enabled: latestCGImage != nil || latestPixelBuffer != nil, icon: "camera")
        submenu(menu, "Screenshot format", icon: "photo") { sub in
            for (title, fmt) in [("PNG", ScreenshotFormat.png), ("JPEG", .jpeg), ("HEIC", .heic)] as [(String, ScreenshotFormat)] {
                menuItem(sub, title, #selector(setScreenshotFormat(_:)),
                         checked: screenshotFormat == fmt, obj: fmt.rawValue)
            }
        }
        if screenshotFormat != .png {
            submenu(menu, "Screenshot quality", icon: "slider.horizontal.3") { sub in
                for (title, val) in [("Low (50%)", 0.5), ("Medium (70%)", 0.7), ("High (85%)", 0.85),
                                      ("Very High (95%)", 0.95), ("Maximum (100%)", 1.0)] as [(String, Double)] {
                    menuItem(sub, title, #selector(setScreenshotQuality(_:)),
                             checked: Int(screenshotQuality * 100) == Int(val * 100), tag: Int(val * 100))
                }
            }
        }
    }

    func populateAudioMenu(_ menu: NSMenu) {
        addMenuGuard(menu)
        let audioDevices = findAudioCaptureDevices()
        if audioDevices.isEmpty {
            let item = NSMenuItem(title: "No audio input devices", action: nil, keyEquivalent: "")
            item.isEnabled = false
            menu.addItem(item)
        } else {
            for dev in audioDevices {
                menuItem(menu, dev.localizedName, #selector(audioDeviceSelected(_:)),
                         checked: dev.uniqueID == audioDevice?.uniqueID, obj: dev)
            }
        }
        menu.addItem(.separator())
        menuItem(menu, "Disconnect Audio", #selector(disconnectAudio(_:)),
                 enabled: audioDevice != nil)
    }

    // MARK: - Audio Actions

    @objc func toggleAudioMute(_ sender: Any?) {
        audioMuted.toggle()
        audioStartGeneration += 1
        if audioMuted {
            // Stop both AudioUnits to eliminate idle callbacks (~750Hz each)
            audioQueue.async { [weak self] in
                guard let self = self else { return }
                if let inp = self.audioInputUnit { AudioOutputUnitStop(inp) }
                if let out = self.audioOutputUnit { AudioOutputUnitStop(out) }
            }
        } else {
            // Reset the ring buffer on audioQueue AFTER the stops above
            // have been enqueued (serial queue preserves order): live
            // callbacks must never see a swapped buffer mid-flight.
            audioQueue.async { [weak self] in
                self?.audioRingBuffer = AudioRingBuffer(capacity: 4096 * 2)
            }
            startAudioUnitsIfPermitted()
        }
        updateAudioToolbarIcon()
    }

    @objc func audioDeviceSelected(_ sender: NSMenuItem) {
        guard let dev = sender.representedObject as? AVCaptureDevice else { return }
        // Persist explicit selection only (Opus-48) — the sole write
        // site, on main in the menu action. Auto-picks never write.
        let defaults = UserDefaults.standard
        defaults.set(dev.uniqueID, forKey: audioDeviceUniqueIDKey)
        defaults.set(dev.localizedName, forKey: audioDeviceNameKey)
        switchAudioDevice(dev)
    }

    @objc func disconnectAudio(_ sender: Any?) {
        removeAudio()
        updateAudioToolbarIcon()
        print("Audio disconnected")
    }

    func updateAudioToolbarIcon() {
        guard let items = window?.toolbar?.items else { return }
        for item in items {
            if item.itemIdentifier == .audio {
                item.image = NSImage(systemSymbolName: audioDevice != nil ? "mic" : "mic.slash", accessibilityDescription: "Audio Input")
            } else if item.itemIdentifier == .audioMute {
                item.image = NSImage(systemSymbolName: (audioDevice != nil && !audioMuted) ? "speaker.wave.2" : "speaker.slash", accessibilityDescription: "Mute Output")
            }
        }
    }

    // Adaptive ctrl poll: backs off gently when idle to reduce CPU, snaps back on activity
    private var ctrlPollMissCount = 0
    // Backoff tiers: 60 misses (1s) → 33ms, 120 misses (3s) → 100ms, 300 misses (20s) → 500ms
    private static let backoffTiers: [(missThreshold: Int, intervalMs: Int)] = [
        (0, 16),    // Active: ~60Hz poll
        (60, 33),   // 1s idle: ~30Hz poll
        (120, 100), // ~3s idle: 10Hz poll
        (300, 500)  // ~20s idle: 2Hz poll
    ]
    private var currentPollIntervalMs = 16

    private func startCtrlPollTimer() {
        // Resume-before-cancel via teardownPolling: cancelling a suspended
        // source (replaced while freeze polling is paused) crashes, and
        // the replacement would start unpaused while the flag says paused
        // (later over-resume crash). Re-apply the pause afterwards.
        let wasSuspended = isFramePollingSuspended
        teardownPolling()
        guard ioSurfaces[0] != nil || ioSurfaces[1] != nil else { return }

        // Prefer CADisplayLink on macOS 14+ — synced to display refresh, zero CPU when minimized
        if #available(macOS 14.0, *) {
            startDisplayLinkPoll()
        } else {
            startCtrlPollTimerFallback()
        }
        if wasSuspended {
            pauseFramePolling()
        }
    }

    /// Poll IOSurface seeds to detect new frames from daemon.
    /// Daemon increments seed via IOSurfaceLock/Unlock after writing each frame.
    private func pollSeedAndDisplay() {
        // Snapshot the surface array reference once: main may swap it in
        // onSurfacesReady/teardown concurrently (value-type copy).
        let surfaces = self.ioSurfaces
        for i in 0..<2 {
            guard surfaces.indices.contains(i), let surface = surfaces[i] else { continue }
            let seed = IOSurfaceGetSeed(surface)
            guard seed != self.lastSeenSeeds[i] else { continue }
            self.lastSeenSeeds[i] = seed
            self.latestShmIndex = i

            // New frame arrived — snap back to full speed
            if self.ctrlPollMissCount > 0 {
                if self.currentPollIntervalMs != 16 {
                    self.ctrlPollTimer?.schedule(deadline: .now(), repeating: .milliseconds(16), leeway: .milliseconds(4))
                    self.currentPollIntervalMs = 16
                }
                self.ctrlPollMissCount = 0
            }

            if self.isGrabbingBackgroundFrame, self.activeGrabGeneration == self.grabGeneration {
                // Convert here from the snapshot surface (locked read);
                // every flag/layer decision happens on main below.
                let cgImage = self.cgImageFromSurface(surface)
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.isFrozen,
                          self.isGrabbingBackgroundFrame,
                          self.activeGrabGeneration == self.grabGeneration else { return }
                    self.isGrabbingBackgroundFrame = false
                    self.frozenLayer?.contents = cgImage
                    self.grabTimeoutWork?.cancel()
                    self.grabTimeoutWork = nil
                    self.suspendTransport()
                    self.pauseFramePolling()
                }
                return
            }
            // Render state is main-owned: snapshot there, render here.
            DispatchQueue.main.async { [weak self] in
                self?.displayShmFrameOnMain(index: i)
            }
            return  // display one frame per poll
        }
        // No new frame on either surface
        self.ctrlPollMissCount += 1
        // While the window is focused, hold off the backoff for 60s past last
        // user input so passively-watched screens stay fully live. Once the
        // grace expires (or window unfocuses) the normal tiers take over.
        let canBackoff = !self.isWindowKey || (CACurrentMediaTime() - self.lastWakeTime) > self.focusedIdleDelay
        let newInterval: Int
        if canBackoff {
            newInterval = Self.backoffTiers.last(where: { self.ctrlPollMissCount >= $0.missThreshold })?.intervalMs ?? 16
        } else {
            newInterval = 16
        }
        if newInterval != self.currentPollIntervalMs {
            self.currentPollIntervalMs = newInterval
            self.ctrlPollTimer?.schedule(deadline: .now() + .milliseconds(newInterval), repeating: .milliseconds(newInterval), leeway: .milliseconds(4))
            print("UI: seed poll backed off to \(newInterval)ms (after \(self.ctrlPollMissCount) misses)")
        }
    }

    /// DispatchSourceTimer with adaptive backoff — fallback for macOS 12-13 or when CADisplayLink unavailable
    private func startCtrlPollTimerFallback() {
        ctrlPollMissCount = 0
        currentPollIntervalMs = 16
        // Poll on render queue — keeps main thread free for input events.
        // nextDrawable() inside displayShmFrame naturally throttles to vsync.
        let timer = DispatchSource.makeTimerSource(queue: metalRenderQueue)
        timer.schedule(deadline: .now(), repeating: .milliseconds(16), leeway: .milliseconds(4))
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            self.pollSeedAndDisplay()
        }
        timer.resume()
        ctrlPollTimer = timer
        print("UI: Adaptive seed poll timer started (16ms base, gentle backoff)")
    }

    // MARK: - CADisplayLink polling (macOS 14+)

    @available(macOS 14.0, *)
    private func startDisplayLinkPoll() {
        // Invalidate any existing display link
        (displayLink as? CADisplayLink)?.invalidate()
        displayLink = nil

        // macOS creates CADisplayLink via NSView/NSWindow factory, not the iOS initializer
        guard let link = window?.displayLink(target: self, selector: #selector(displayLinkFired)) else {
            print("UI: CADisplayLink not available — falling back to timer")
            startCtrlPollTimerFallback()
            return
        }
        link.add(to: RunLoop.main, forMode: .common)
        if #available(macOS 15.0, *) {
            link.preferredFrameRateRange = videoFrameRateRange
        }
        displayLink = link
        displayLinkThrottled = false
        let now = CACurrentMediaTime()
        lastFrameArrivalTime = now
        lastWakeTime = now  // seed 60s focus grace so initial-launch users don't immediately throttle
        print("UI: CADisplayLink polling started (capped to video FPS, throttles to 4Hz when idle after 60s focus grace)")
    }

    @available(macOS 15.0, *)
    private var videoFrameRateRange: CAFrameRateRange {
        let fps = currentInterval > 0 ? Float(10_000_000) / Float(currentInterval) : 30
        return CAFrameRateRange(minimum: fps, maximum: fps, preferred: fps)
    }

    private var displayLinkThrottled = false
    private var lastFrameArrivalTime: TimeInterval = 0
    private var idleSeedCheckTimer: DispatchSourceTimer?
    // Client-side throttle gate: while the window is focused, hold off the
    // "no new frames → slow down" backoff for 60s past the last user input.
    // Mirrors the daemon-side `kFocusedIdleDelayNs` gate so the full pipeline
    // (USB + IPC + display link) stays at full rate while the user is watching.
    private var isWindowKey = true
    private let focusedIdleDelay: TimeInterval = 60.0

    /// Wake display polling from idle when user input occurs.
    /// Mouse/keyboard activity means the remote screen is about to change.
    private var lastWakeTime: TimeInterval = 0
    func wakeDisplayPolling() {
        // Callback MJPEG transport: nothing to wake (frames arrive via
        // mach completions). Skipping saves a queue hop + timer churn
        // on every mouse flush tick.
        guard xpcClient?.wakePollingNeeded ?? true else { return }
        // The DispatchSourceTimer fallback may be backed off even when the
        // display link is not throttled (displayLinkThrottled is always
        // false on that path) — snap it back FIRST, unconditionally.
        // Interval state is render-queue owned (pollSeedAndDisplay).
        metalRenderQueue.async { [weak self] in
            guard let self, self.currentPollIntervalMs != 16 || self.ctrlPollMissCount > 0 else { return }
            self.currentPollIntervalMs = 16
            self.ctrlPollMissCount = 0
            self.ctrlPollTimer?.schedule(deadline: .now(), repeating: .milliseconds(16), leeway: .milliseconds(4))
        }
        if !displayLinkThrottled {
            // Already active: only send periodic XPC wakes to keep daemon isUserActive alive
            // 200ms is well within the daemon's 500ms isUserActive timeout
            let now = CACurrentMediaTime()
            if now - lastWakeTime > 0.2 {
                lastWakeTime = now
                xpcClient?.wake()
            }
            return
        }
        // Idle → active transition: resume display link + send immediate wake
        let now = CACurrentMediaTime()
        lastWakeTime = now
        xpcClient?.wake()
        idleSeedCheckTimer?.cancel()
        idleSeedCheckTimer = nil
        displayLinkThrottled = false
        lastFrameArrivalTime = now
        if #available(macOS 14.0, *), let link = displayLink as? CADisplayLink {
            link.isPaused = false
            if #available(macOS 15.0, *) {
                link.preferredFrameRateRange = videoFrameRateRange
            }
        }
        // (DispatchSourceTimer fallback wake handled at function top.)
    }

    @objc private func displayLinkFired(_ link: CADisplayLink) {
        // Poll IOSurface seeds for new frames. The seed is only COMMITTED
        // once the frame will actually be rendered or grabbed — committing
        // before the renderInFlight check permanently drops the frame if
        // a render was already in flight (static screen never redraws).
        var foundFrame = false
        for i in 0..<2 {
            guard ioSurfaces.indices.contains(i), let surface = ioSurfaces[i] else { continue }
            let seed = IOSurfaceGetSeed(surface)
            guard seed != lastSeenSeeds[i] else { continue }
            foundFrame = true

            // New frame — snap back to full speed
            lastFrameArrivalTime = CACurrentMediaTime()
            if displayLinkThrottled {
                displayLinkThrottled = false
                if #available(macOS 15.0, *) {
                    link.preferredFrameRateRange = videoFrameRateRange
                }
            }

            if isGrabbingBackgroundFrame, activeGrabGeneration == grabGeneration {
                lastSeenSeeds[i] = seed
                latestShmIndex = i
                isGrabbingBackgroundFrame = false
                let cgImage = cgImageFromShm(index: i)
                guard isFrozen else { return }
                frozenLayer?.contents = cgImage
                grabTimeoutWork?.cancel()
                grabTimeoutWork = nil
                suspendTransport()
                pauseFramePolling()
                return
            }

            // Render already in flight: leave the seed uncommitted so the
            // next vsync retries this exact frame.
            guard !renderInFlight else { return }
            lastSeenSeeds[i] = seed
            latestShmIndex = i
            if displayShmFrameOnMain(index: i) {
                renderInFlight = true
            }
            break  // one frame per vsync
        }

        if !foundFrame && !displayLinkThrottled {
            // No new frame — after 200ms of inactivity, pause display link
            // and switch to a slow seed-check timer to save CPU.
            // While the window is focused, hold off the throttle for 60s past
            // last user input so passively-watched screens stay fully live.
            let now = CACurrentMediaTime()
            let canThrottle = !isWindowKey || (now - lastWakeTime) > focusedIdleDelay
            if canThrottle && (now - lastFrameArrivalTime) > 0.2 {
                displayLinkThrottled = true
                link.isPaused = true
                startIdleSeedCheckTimer()
            }
        }
    }

    /// Slow timer that checks IOSurface seeds while the display link is paused.
    /// When a new frame is detected, resumes the display link for immediate vsync rendering.
    @available(macOS 14.0, *)
    private func startIdleSeedCheckTimer() {
        idleSeedCheckTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: metalRenderQueue)
        timer.schedule(deadline: .now() + .milliseconds(500), repeating: .milliseconds(500), leeway: .milliseconds(100))
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            // Read-only snapshot: surfaces/seeds are main-owned; this
            // handler only detects change, all mutation happens on main.
            let surfaces = self.ioSurfaces
            let seeds = self.lastSeenSeeds
            for i in 0..<2 {
                guard surfaces.indices.contains(i), seeds.indices.contains(i), let surface = surfaces[i] else { continue }
                let seed = IOSurfaceGetSeed(surface)
                guard seed != seeds[i] else { continue }
                // New frame detected — resume display link on main thread
                DispatchQueue.main.async {
                    self.idleSeedCheckTimer?.cancel()
                    self.idleSeedCheckTimer = nil
                    self.displayLinkThrottled = false
                    self.lastFrameArrivalTime = CACurrentMediaTime()
                    if let link = self.displayLink as? CADisplayLink {
                        link.isPaused = false
                        if #available(macOS 15.0, *) {
                            link.preferredFrameRateRange = self.videoFrameRateRange
                        }
                    }
                }
                return
            }
        }
        timer.resume()
        idleSeedCheckTimer = timer
    }

    func pauseFramePolling() {
        guard !isFramePollingSuspended else { return }
        isFramePollingSuspended = true
        idleSeedCheckTimer?.cancel()
        idleSeedCheckTimer = nil
        if #available(macOS 14.0, *), let link = displayLink as? CADisplayLink {
            link.isPaused = true
        }
        ctrlPollTimer?.suspend()
    }

    func resumeFramePolling() {
        guard isFramePollingSuspended else { return }
        isFramePollingSuspended = false
        displayLinkThrottled = false
        lastFrameArrivalTime = CACurrentMediaTime()
        idleSeedCheckTimer?.cancel()
        idleSeedCheckTimer = nil
        if #available(macOS 14.0, *), let link = displayLink as? CADisplayLink {
            link.isPaused = false
            if #available(macOS 15.0, *) {
                link.preferredFrameRateRange = videoFrameRateRange
            }
        }
        ctrlPollTimer?.resume()
    }

    private func teardownPolling() {
        idleSeedCheckTimer?.cancel()
        idleSeedCheckTimer = nil
        // Must resume before cancelling — cancelling a suspended DispatchSource crashes
        if isFramePollingSuspended {
            ctrlPollTimer?.resume()
            isFramePollingSuspended = false
        }
        ctrlPollTimer?.cancel()
        ctrlPollTimer = nil
        if #available(macOS 14.0, *) {
            // CADisplayLink must be invalidated from the same thread it was added to (main)
            let link = displayLink
            displayLink = nil
            if Thread.isMainThread {
                (link as? CADisplayLink)?.invalidate()
            } else {
                DispatchQueue.main.async { (link as? CADisplayLink)?.invalidate() }
            }
        }
        lastSeenSeeds = [0, 0]
    }

    func teardownShmDisplay() {
        teardownPolling()
        ioSurfaces = [nil, nil]
        useShmDisplay = false
        metalTextures = [nil, nil]
        metalLayer?.removeFromSuperlayer()
        metalLayer = nil
        metalPipelineState = nil
        metalCommandQueue = nil
        metalDevice = nil
    }

    // MARK: - Video Actions

    @objc func selectVideoMode(_ sender: NSMenuItem) {
        guard let sel = sender.representedObject as? ModeSelection else { return }
        let fps = sel.interval > 0 ? 10_000_000 / sel.interval : 0
        print("UI: User selected mode — \(sel.width)x\(sel.height) @ \(fps)fps \(sel.isMJPEG ? "MJPEG" : "YUY2")")

        // Save preference
        UserDefaults.standard.set(Int(sel.formatIndex), forKey: "videoFormatIndex")
        UserDefaults.standard.set(Int(sel.frameIndex), forKey: "videoFrameIndex")
        UserDefaults.standard.set(Int(sel.interval), forKey: "videoInterval")

        // Send mode change to daemon via XPC — it will reply with new surfaces/config
        xpcClient?.changeMode(formatIndex: sel.formatIndex, frameIndex: sel.frameIndex,
                              interval: sel.interval)
    }

    @objc func setFreezeInterval(_ sender: NSMenuItem) {
        let val = Double(sender.tag)
        freezeInterval = FreezeInterval(rawValue: val) ?? .sec60
        UserDefaults.standard.set(val, forKey: "freezeInterval")
        // Selecting Off while frozen exits immediately (Opus-35) — unless
        // this is a release freeze, where the overlay must stay and the
        // device must not be re-claimed.
        if isFrozen && !isReleaseFrozen {
            if freezeInterval == .off {
                exitFreezeFrame()
            } else {
                startFreezeRefreshTimer()
            }
        }
    }

    @objc func toggleAudioWake(_ sender: Any?) {
        audioWakeEnabled.toggle()
        UserDefaults.standard.set(audioWakeEnabled, forKey: "audioWakeEnabled")
        if !audioWakeEnabled { cancelAudioWake() }
    }

    private var releaseGeneration = 0

    @objc func releaseUSBDevice(_ sender: Any?) {
        print("UI: Releasing USB device")
        // Enter freeze frame to show last captured image. Kept even when
        // Freeze Frame is Off: releasing USB stops video regardless, and
        // the overlay shows the last frame (Opus-35).
        if !isFrozen { enterFreezeFrame() }
        isReleaseFrozen = true
        // Cancel freeze refresh timer — otherwise it reconnects and re-claims the device
        refreshTimer?.invalidate()
        refreshTimer = nil
        cancelAudioWake()
        releaseGeneration += 1
        let gen = releaseGeneration
        if let dext = xpcClient as? IOKitClient {
            // Dext path: selector 5 frees the USB open + terminates the
            // dext (selector 1 stopCapture would leave it claimed).
            dext.releaseDeviceOnly()
        } else {
            // Tell daemon to fully stop and release the USB device
            // (need a temporary connection to send the command if already disconnected)
            let needsConnect = xpcClient?.isConnected != true
            if needsConnect { xpcClient?.connect() }
            xpcClient?.stopCapture()
        }
        // Disconnect after a short delay to let the stop message arrive —
        // but only if the user hasn't resumed (freeze exit / audio wake)
        // inside that window.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            guard let self, gen == self.releaseGeneration, self.isFrozen else { return }
            self.xpcClient?.disconnect()
        }
    }

    // MARK: - Serial Actions

    @objc func serialPortSelected(_ sender: NSMenuItem) {
        guard let path = sender.representedObject as? String else { return }
        serial.close()
        serial.open(path: path) { [weak self] success in
            guard let self else { return }
            if success {
                self.currentSerialPath = path
                print("Serial: " + path)
                self.serial.getInfo { info in
                    if let info = info {
                        print("NanoKVM: " + info.map { String(format:"%02X",$0) }.joined(separator:" "))
                    }
                }
            } else {
                self.currentSerialPath = nil
                print("Failed to open " + path)
            }
        }
    }

    @objc func disconnectSerial(_ sender: Any?) {
        serial.close()
        currentSerialPath = nil
        print("Serial disconnected")
    }

    @objc func resetDevice(_ sender: Any?) {
        guard serial.isOpen else { return }
        print("UI: Resetting NanoKVM device — equivalent to a USB unplug/replug")
        serial.sendKeyboard(kb.releaseAll())
        serial.sendMouseAbsolute(mouse.reset())
        serial.sendReset()
        let previousPath = currentSerialPath
        currentSerialPath = nil
        // Close our side after a short drain: attemptSerialReopen requires
        // !serial.isOpen, and the serial layer may never notice the
        // vanished device on its own. Also reopens must prefer the SAME
        // device path over whatever findSerialPorts lists first.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
            self?.serial.close()
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { [weak self] in
            self?.attemptSerialReopen(remainingTries: 10, preferredPath: previousPath)
        }
    }

    private func attemptSerialReopen(remainingTries: Int, preferredPath: String? = nil) {
        let ports = findSerialPorts()
        let port = preferredPath.flatMap { ports.contains($0) ? $0 : nil } ?? ports.first
        if let port, !serial.isOpen {
            print("Serial: reopening \(port) after reset")
            serial.open(path: port) { [weak self] success in
                guard let self else { return }
                if success {
                    self.currentSerialPath = port
                    self.serial.getInfo { info in
                        if let info = info {
                            print("NanoKVM: " + info.map { String(format:"%02X",$0) }.joined(separator:" "))
                        }
                    }
                } else if remainingTries > 0 {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                        self.attemptSerialReopen(remainingTries: remainingTries - 1, preferredPath: preferredPath)
                    }
                } else {
                    print("Serial: gave up reopening after reset")
                }
            }
        } else if remainingTries > 0 {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                self?.attemptSerialReopen(remainingTries: remainingTries - 1, preferredPath: preferredPath)
            }
        } else {
            print("Serial: device did not reappear after reset")
        }
    }

    // MARK: - Keyboard Actions

    @objc func pasteClipboard(_ sender: Any?) {
        guard serial.isOpen, !isPasting else { return }
        guard let text = NSPasteboard.general.string(forType: .string), !text.isEmpty else { return }
        isPasting = true
        typeNextChar(Array(text), index: 0)
    }

    private func typeNextChar(_ chars: [Character], index: Int) {
        guard isPasting, index < chars.count else { isPasting = false; return }
        let ch = chars[index]
        if ch == "\n" || ch == "\r" {
            serial.sendKeyboard(kb.keyDown(0x28))
            serial.sendKeyboard(kb.keyUp(0x28))
        } else if ch == "\t" {
            serial.sendKeyboard(kb.keyDown(0x2B))
            serial.sendKeyboard(kb.keyUp(0x2B))
        } else if let (hid, shift) = asciiToHID[ch] {
            if shift { serial.sendKeyboard(kb.keyDown(0xE1)) }
            serial.sendKeyboard(kb.keyDown(hid))
            serial.sendKeyboard(kb.keyUp(hid))
            if shift { serial.sendKeyboard(kb.keyUp(0xE1)) }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
            self?.typeNextChar(chars, index: index + 1)
        }
    }

    private func sendShortcut(mods: [UInt8], key: UInt8) {
        guard serial.isOpen else { return }
        for m in mods { serial.sendKeyboard(kb.keyDown(m)) }
        serial.sendKeyboard(kb.keyDown(key))
        serial.sendKeyboard(kb.keyUp(key))
        for m in mods.reversed() { serial.sendKeyboard(kb.keyUp(m)) }
    }

    @objc func sendCtrlAltDel(_ sender: Any?) {
        sendShortcut(mods: [0xE0, 0xE2], key: 0x4C) // LCtrl+LAlt+Delete
    }

    @objc func sendWinTab(_ sender: Any?) {
        sendShortcut(mods: [0xE3], key: 0x2B) // LGUI+Tab
    }

    @objc func sendAltF4(_ sender: Any?) {
        sendShortcut(mods: [0xE2], key: 0x3D) // LAlt+F4
    }

    @objc func sendCtrlEsc(_ sender: Any?) {
        sendShortcut(mods: [0xE0], key: 0x29) // LCtrl+Escape
    }

    @objc func sendReleaseAll(_ sender: Any?) {
        releaseAll()
    }

    // MARK: - Mouse Actions

    @objc func showCursor(_ sender: Any?) {
        if Config.cursorHidden { NSCursor.unhide(); Config.cursorHidden = false }
    }

    @objc func hideCursor(_ sender: Any?) {
        if !Config.cursorHidden { NSCursor.hide(); Config.cursorHidden = true }
    }

    @objc func setMouseAbsolute(_ sender: Any?) {
        Config.mouseAbsolute = true
        // Abs mode polls the cursor — drop the moved-event subscription.
        window.acceptsMouseMovedEvents = false
        videoView.updateTrackingAreas()
        lastSentMousePos = nil
        if serial.isOpen, let view = videoView {
            let viewLoc = view.convert(window.mouseLocationOutsideOfEventStream, from: nil)
            mouseInsideVideoView = view.bounds.contains(viewLoc)
            if mouseInsideVideoView { ensureMouseFlushScheduled() }
        }
    }

    @objc func setMouseRelative(_ sender: Any?) {
        Config.mouseAbsolute = false
        // Rel mode needs the per-event delta stream.
        window.acceptsMouseMovedEvents = true
        videoView.updateTrackingAreas()
    }

    @objc func toggleUseClientSystemKeys(_ sender: Any?) {
        // When disabled, release any pinned modifiers so a CTRL/CMD that was held
        // through the toggle doesn't stay latched at the remote.
        serial.sendKeyboard(kb.releaseAll())
        Config.useClientSystemKeys.toggle()
        UserDefaults.standard.set(Config.useClientSystemKeys, forKey: "useClientSystemKeys")
    }

    @objc func setScrollNatural(_ sender: Any?) {
        Config.scrollDirection = -1
    }

    @objc func setScrollInverted(_ sender: Any?) {
        Config.scrollDirection = 1
    }

    @objc func setScrollSpeed(_ sender: NSMenuItem) {
        Config.scrollSpeed = Double(sender.tag) / 10000.0
    }

    @objc func toggleJiggler(_ sender: Any?) {
        if isJiggling {
            jigglerTimer?.invalidate()
            jigglerTimer = nil
            isJiggling = false
            print("Jiggler stopped")
        } else {
            isJiggling = true
            let t = Timer(timeInterval: 30.0, repeats: true) {
                [weak self] _ in
                guard let self = self, self.serial.isOpen else { return }
                let nx = self.lastPos.0, ny = self.lastPos.1
                let jig = (nx > 0.5) ? -0.001 : 0.001
                self.serial.sendMouseAbsolute(self.mouse.build(nx: nx + jig, ny: ny))
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
                    self.serial.sendMouseAbsolute(self.mouse.build(nx: nx, ny: ny))
                }
            }
            RunLoop.main.add(t, forMode: .common)
            jigglerTimer = t
            print("Jiggler started (30s interval)")
        }
    }

    // MARK: - Screenshot Actions

    @objc func takeScreenshot(_ sender: Any?) {
        guard let cgImage = cgImageFromLatestBuffer() else { return }
        let ext: String
        let utType: UTType
        switch screenshotFormat {
        case .png:  ext = "png";  utType = .png
        case .jpeg: ext = "jpg";  utType = .jpeg
        case .heic: ext = "heic"; utType = .heic
        }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [utType]
        panel.nameFieldStringValue = "NanoKVM-Screenshot.\(ext)"
        guard panel.runModal() == .OK, let url = panel.url else { return }

        guard let dest = CGImageDestinationCreateWithURL(url as CFURL, utType.identifier as CFString, 1, nil) else {
            print("Failed to create image destination"); return
        }
        var options: [CFString: Any] = [:]
        if screenshotFormat != .png {
            options[kCGImageDestinationLossyCompressionQuality] = screenshotQuality
        }
        CGImageDestinationAddImage(dest, cgImage, options as CFDictionary)
        if CGImageDestinationFinalize(dest) {
            print("Screenshot saved: \(url.path)")
        } else {
            print("Failed to save screenshot")
        }
    }

    @objc func setScreenshotFormat(_ sender: NSMenuItem) {
        guard let rawValue = sender.representedObject as? String,
              let fmt = ScreenshotFormat(rawValue: rawValue) else { return }
        screenshotFormat = fmt
        UserDefaults.standard.set(rawValue, forKey: "screenshotFormat")
    }

    @objc func setScreenshotQuality(_ sender: NSMenuItem) {
        screenshotQuality = Double(sender.tag) / 100.0
        UserDefaults.standard.set(sender.tag, forKey: "screenshotQuality")
    }

}
