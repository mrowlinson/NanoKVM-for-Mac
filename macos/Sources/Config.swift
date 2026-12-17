import Foundation

struct Config {
    static let windowWidth:  CGFloat = 1280
    static let windowHeight: CGFloat = 720
    static var scrollDirection = 1
    static var scrollSpeed: Double = 0.01
    // 60Hz mouse flush. NOTE: this was declared 30Hz, but a launch-order bug
    // leaked a SECOND 30Hz timer (windowDidBecomeKey's defensive timer was
    // created before applicationDidFinishLaunching assigned flushTimer, and the
    // RunLoop kept it alive), so the shipped behavior was always ~60 serial
    // sends/s — and the remote host cursor (and therefore the captured video
    // during cursor movement) updated at 60Hz. The event-driven timer rework
    // fixed the leak; a single 60Hz timer preserves that user-visible
    // smoothness at half the duplicate-timer overhead.
    static let flushInterval = 1.0 / 60.0
    static var mouseAbsolute = true
    // MJPEG/VT display path: render decoded frames via CAMetalLayer
    // (MetalFrameRenderer) instead of layer.contents = IOSurface.
    // DEFAULT OFF (legacy contents): measured at 4K60 with the callback
    // transport — Metal present ≈17% app CPU vs legacy ≈12% under
    // continuous movement (owner-verified: legacy renders both BGRA
    // and native-420 surfaces with correct colors). The presenter's
    // per-frame command submission + nextDrawable machinery costs
    // more than the CA transaction it removes. Opt in:
    //   defaults write com.nanokvm.native metalDisplay -bool YES
    // Emergency kill even when opted in: env NANOKVM_NO_METAL=1.
    // Auto-falls-back to the legacy path on Metal init/draw failure.
    static var useMetalDisplay = false
    static var cursorHidden = false
    // When true, swap macOS CMD ↔ remote CTRL (and right-side equivalents) so that
    // typing on the Mac feels like typing on a Windows/Linux keyboard at the remote.
    // Also lets CMD-modified key presses pass through to the remote (normally suppressed).
    static var useClientSystemKeys = false
    // Microphone (audio capture) input disabled by default. Creating the HAL
    // input unit triggers a TCC microphone prompt keyed to the signing
    // identity; every ad-hoc rebuild changes the cdhash and re-prompts at
    // launch, blocking unattended starts. Video/KVM are unaffected; remote
    // audio passthrough and audio-wake stay off while disabled.
    // Re-enable (after granting mic permission): defaults write com.nanokvm.native microphoneDisabled -bool NO
    static var microphoneDisabled = true
}
