import AppKit

class VideoView: NSView {
    weak var app: AppDelegate?

    override init(frame: NSRect) {
        super.init(frame: frame)
        // Layer-hosting view: we own the layer, AppKit won't redraw/clear it
        let root = CALayer()
        root.backgroundColor = NSColor.black.cgColor
        root.isOpaque = true
        self.layer = root
        self.wantsLayer = true
    }
    required init?(coder: NSCoder) { nil }
    override func updateTrackingAreas() {
        trackingAreas.forEach { removeTrackingArea($0) }
        // Absolute mode: NO .mouseMoved subscription. The moved-event stream costs
        // ~3% CPU during movement at 4K (NSEventThread decode + main-thread event
        // machinery), scaling with the mouse report rate — a 1000Hz mouse is 10x a
        // 100Hz one. Instead the app polls the cursor at the 60Hz flush tick
        // (AppDelegate.flushMouse): same send rate, position read AT send time, so
        // effective latency is equal or better. .mouseEnteredAndExited (one event
        // per crossing) wakes the poll timer.
        // Relative mode keeps .mouseMoved: it needs per-event deltas (the host
        // cursor pins at screen edges, so positions can't be differenced).
        var opts: NSTrackingArea.Options = [.activeInActiveApp, .inVisibleRect, .mouseEnteredAndExited]
        if !Config.mouseAbsolute { opts.insert(.mouseMoved) }
        addTrackingArea(NSTrackingArea(rect: bounds, options: opts, owner: self, userInfo: nil))
        super.updateTrackingAreas()
    }

    override func mouseEntered(with event: NSEvent) {
        guard let app = app else { return }
        app.mouseInsideVideoView = true
        if Config.mouseAbsolute, app.serial.isOpen, !app.isResizing {
            app.ensureMouseFlushScheduled()
        }
    }

    override func mouseExited(with event: NSEvent) {
        app?.mouseInsideVideoView = false
    }
    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    // MARK: - Keyboard

    // HID code actually sent per macOS keyCode, so a keyUp releases
    // exactly what its keyDown pressed even if remap settings flip
    // mid-press.
    private var sentHIDByKeyCode: [UInt16: UInt8] = [:]

    override func keyDown(with event: NSEvent) {
        guard let app = app, app.serial.isOpen, !app.isResizing else { return }
        // Normally CMD-held key presses are swallowed so Mac shortcuts (Cmd+Q, Cmd+F)
        // reach the menu bar. With useClientSystemKeys on, the user wants Cmd+C to
        // become Ctrl+C at the remote, so let the key through.
        if event.modifierFlags.contains(.command) && !Config.useClientSystemKeys { return }
        app.wakeDisplayPolling()
        guard let h = hidForKey(event.keyCode) else { return }
        sentHIDByKeyCode[event.keyCode] = h
        app.serial.sendKeyboard(app.kb.keyDown(h))
        // macOS suppresses keyUp for non-modifier keys while CMD is held, leaving
        // the letter stuck down on the remote. Auto-release immediately; OS auto-
        // repeat will fire keyDown again at the normal cadence for held shortcuts.
        if Config.useClientSystemKeys && event.modifierFlags.contains(.command) {
            app.serial.sendKeyboard(app.kb.keyUp(h))
        }
    }

    override func keyUp(with event: NSEvent) {
        // Release path: never gated by isResizing — dropping a keyUp
        // leaves the key stuck down on the remote.
        guard let app = app, app.serial.isOpen else { return }
        let h = sentHIDByKeyCode.removeValue(forKey: event.keyCode) ?? hidForKey(event.keyCode)
        if let h { app.serial.sendKeyboard(app.kb.keyUp(h)) }
    }

    override func flagsChanged(with event: NSEvent) {
        // Release path: never gated by isResizing (stuck modifiers).
        guard let app = app, app.serial.isOpen else { return }
        // Skip Mac CMD events unless the remap is on — otherwise the menu bar's
        // Cmd shortcuts double-fire as remote keys.
        if (event.keyCode == 0x37 || event.keyCode == 0x36) && !Config.useClientSystemKeys {
            // Cmd going down suppresses the pending keyUps of non-modifier
            // keys held with it (macOS never delivers them) — clear any
            // held keys so nothing stays stuck on the remote.
            if event.modifierFlags.contains(.command) {
                app.serial.sendKeyboard(app.kb.releaseAll())
                sentHIDByKeyCode.removeAll()
            }
            return
        }
        if let h0 = hidForKey(event.keyCode) {
            let h = remapModifierForClientKeys(h0)
            let raw = event.modifierFlags.rawValue
            let isDown: Bool
            switch event.keyCode {
            case 0x38: isDown = raw & 0x00000002 != 0  // Left Shift
            case 0x3C: isDown = raw & 0x00000004 != 0  // Right Shift
            case 0x3B: isDown = raw & 0x00000001 != 0  // Left Control
            case 0x3E: isDown = raw & 0x00002000 != 0  // Right Control
            case 0x3A: isDown = raw & 0x00000020 != 0  // Left Option
            case 0x3D: isDown = raw & 0x00000040 != 0  // Right Option
            case 0x37: isDown = raw & 0x00000008 != 0  // Left Cmd
            case 0x36: isDown = raw & 0x00000010 != 0  // Right Cmd
            case 0x39: isDown = event.modifierFlags.contains(.capsLock)
            default: isDown = false
            }
            if event.keyCode == 0x39 {
                // Caps Lock: flagsChanged reports the TOGGLE state, not a
                // physical press. Send a tap (down+up) every event so the
                // remote toggles exactly once per press and never sees
                // Caps held between presses.
                app.serial.sendKeyboard(app.kb.keyDown(h))
                app.serial.sendKeyboard(app.kb.keyUp(h))
                return
            }
            if isDown {
                sentHIDByKeyCode[event.keyCode] = h
                app.serial.sendKeyboard(app.kb.keyDown(h))
            } else {
                let released = sentHIDByKeyCode.removeValue(forKey: event.keyCode) ?? h
                app.serial.sendKeyboard(app.kb.keyUp(released))
            }
        }
    }

    // MARK: - Mouse move / drag

    private func handleMove(_ event: NSEvent) {
        guard let app = app, app.serial.isOpen, !app.isResizing else { return }
        let viewLoc = convert(event.locationInWindow, from: nil)
        guard bounds.contains(viewLoc) else { return }
        app.wakeDisplayPolling()
        if Config.mouseAbsolute {
            // Position is read by the 30Hz poll in flushMouse — this handler only
            // fires for DRAGS in absolute mode (no .mouseMoved subscription) and
            // just guarantees the poll timer is running.
            app.mouseInsideVideoView = true
            app.ensureMouseFlushScheduled()
        } else {
            // Accumulate fractional deltas: Int() truncation per event
            // loses all slow movement and biases toward zero.
            relFracX += event.deltaX; relFracY += event.deltaY
            let dx = Int(relFracX), dy = Int(relFracY)
            relFracX -= Double(dx); relFracY -= Double(dy)
            if dx != 0 || dy != 0 {
                app.pendingRelDx += dx; app.pendingRelDy += dy
                app.ensureMouseFlushScheduled()
            }
        }
    }

    override func mouseMoved(with event: NSEvent) { handleMove(event) }
    override func mouseDragged(with event: NSEvent) { handleMove(event) }
    override func rightMouseDragged(with event: NSEvent) { handleMove(event) }
    override func otherMouseDragged(with event: NSEvent) { handleMove(event) }

    // MARK: - Mouse down / up

    private func handleDown(_ event: NSEvent) {
        guard let app = app, app.serial.isOpen, !app.isResizing else { return }
        let viewLoc = convert(event.locationInWindow, from: nil)
        guard bounds.contains(viewLoc) else { return }
        app.mouse.buttonDown(event.buttonNumber)
        if Config.mouseAbsolute {
            if let pos = pixelToNorm(viewLoc.x, bounds.height - viewLoc.y, app.rRect, app.rRectInvW, app.rRectInvH) {
                app.lastPos = pos
                app.serial.sendMouseAbsolute(app.mouse.build(nx: pos.0, ny: pos.1))
            }
        } else {
            app.serial.sendMouseRelative(app.mouse.buildRelative(dx: 0, dy: 0))
        }
    }

    private func handleUp(_ event: NSEvent) {
        // Release path: ALWAYS delivered (only isOpen gates). A mouse-up
        // outside bounds or during resize must still release the button,
        // or the remote keeps it held forever.
        guard let app = app, app.serial.isOpen else { return }
        let viewLoc = convert(event.locationInWindow, from: nil)
        app.mouse.buttonUp(event.buttonNumber)
        if Config.mouseAbsolute {
            // Use the event's exact position when inside (lastPos is only
            // as fresh as the last 60Hz poll tick); when outside, keep
            // lastPos (clamped by the poll's inside check next tick).
            if bounds.contains(viewLoc),
               let pos = pixelToNorm(viewLoc.x, bounds.height - viewLoc.y, app.rRect, app.rRectInvW, app.rRectInvH) {
                app.lastPos = pos
            }
            app.serial.sendMouseAbsolute(app.mouse.build(nx: app.lastPos.0, ny: app.lastPos.1))
        } else {
            app.serial.sendMouseRelative(app.mouse.buildRelative(dx: 0, dy: 0))
        }
    }

    override func mouseDown(with event: NSEvent) { handleDown(event) }
    override func rightMouseDown(with event: NSEvent) { handleDown(event) }
    override func otherMouseDown(with event: NSEvent) { handleDown(event) }
    override func mouseUp(with event: NSEvent) { handleUp(event) }
    override func rightMouseUp(with event: NSEvent) { handleUp(event) }
    override func otherMouseUp(with event: NSEvent) { handleUp(event) }

    // MARK: - Scroll

    // Fractional relative-delta remainders (see handleMove).
    private var relFracX: Double = 0
    private var relFracY: Double = 0

    override func scrollWheel(with event: NSEvent) {
        guard let app = app, app.serial.isOpen, !app.isResizing else { return }
        app.wakeDisplayPolling()
        // Precise trackpad deltas are pixel counts (scrollSpeed scales
        // them down); classic wheel deltas are ±1 per notch — applying
        // the same scale made the wheel effectively dead (~100 notches
        // per remote step). Non-precise: one step per line.
        if event.hasPreciseScrollingDeltas {
            app.scrollAccum += event.scrollingDeltaY * Config.scrollSpeed * Double(Config.scrollDirection)
        } else {
            app.scrollAccum += event.scrollingDeltaY * Double(Config.scrollDirection)
        }
        let s = Int(app.scrollAccum)
        guard s != 0 else { return }
        app.scrollAccum -= Double(s)
        let clamped = max(-127, min(127, s))
        if Config.mouseAbsolute {
            app.serial.sendMouseAbsolute(app.mouse.build(nx: app.lastPos.0, ny: app.lastPos.1, scroll: clamped))
        } else {
            app.serial.sendMouseRelative(app.mouse.buildRelative(dx: 0, dy: 0, scroll: clamped))
        }
    }
}
