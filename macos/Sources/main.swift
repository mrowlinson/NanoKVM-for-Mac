import AppKit
import Foundation

// MARK: - Bootstrap

// Disable stdout buffering so print() appears immediately when piped
setbuf(stdout, nil)
setbuf(stderr, nil)

// Allow overriding paths via env vars (for automated testing)
// Logs live in the per-user Library/Logs dir — never predictable
// world-writable /tmp names (freopen follows symlinks).
let kSocketPath = ProcessInfo.processInfo.environment["NANOKVM_SOCK"] ?? "/tmp/nanokvm.sock"
let nanoKVMLogDir = FileManager.default.homeDirectoryForCurrentUser
    .appendingPathComponent("Library/Logs/NanoKVM")
    .path
try? FileManager.default.createDirectory(atPath: nanoKVMLogDir, withIntermediateDirectories: true)
let kDaemonLog = ProcessInfo.processInfo.environment["NANOKVM_DAEMON_LOG"] ?? "\(nanoKVMLogDir)/daemon.log"
let kUILog = ProcessInfo.processInfo.environment["NANOKVM_UI_LOG"] ?? "\(nanoKVMLogDir)/ui.log"

if CommandLine.arguments.contains("--ab-test") {
    // AVFoundation A/B test mode: capture frames via UVCAssistant for comparison
    let count: Int
    if let idx = CommandLine.arguments.firstIndex(of: "--ab-test"),
       idx + 1 < CommandLine.arguments.count,
       let n = Int(CommandLine.arguments[idx + 1]) {
        count = n
    } else {
        count = 30
    }
    let capture = AVFVideoCapture(maxFrames: count)
    capture.start()
    dispatchMain()
} else if CommandLine.arguments.contains("--mock-daemon") {
    // Mock daemon: generates test frames, no USB/root needed
    // NOTE: Uses legacy UNIX socket IPC — for testing with old IPCClient only
    freopen(kDaemonLog, "w", stdout)
    freopen(kDaemonLog, "a", stderr)
    setlinebuf(stdout)
    setlinebuf(stderr)
    let mock = MockDaemon()
    mock.start()
    dispatchMain()
} else {
    // UI mode: must NOT run as root (breaks UserDefaults, drag-and-drop, security)
    if getuid() == 0 {
        print("Error: UI must not run as root.")
        exit(1)
    }

    // Redirect UI stdout/stderr to log file for debugging
    freopen(kUILog, "w", stdout)
    freopen(kUILog, "a", stderr)
    setlinebuf(stdout)
    setlinebuf(stderr)
    print("UI: Started, PID=\(ProcessInfo.processInfo.processIdentifier)")

    // Install/update the DriverKit extension for USB capture device access
    _ = DextInstaller.shared

    // Daemon is now managed by SMAppService — no osascript launch needed.
    // The helper daemon (com.nanokvm.helper) is registered via SMAppService.daemon()
    // in AppDelegate.setupCapture() and launched on-demand by launchd when
    // the XPC client connects to the Mach service.

    let app = NSApplication.shared
    app.setActivationPolicy(.regular)
    let mainMenu = NSMenu()
    let appMenuItem = NSMenuItem()
    mainMenu.addItem(appMenuItem)
    let appMenu = NSMenu()
    appMenu.addItem(withTitle: "Toggle Fullscreen",
        action: #selector(NSWindow.toggleFullScreen(_:)), keyEquivalent: "f")
    appMenu.addItem(withTitle: "Quit NanoKVM",
        action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
    appMenuItem.submenu = appMenu
    app.mainMenu = mainMenu
    let delegate = AppDelegate()
    app.delegate = delegate
    app.activate(ignoringOtherApps: true)
    print("NanoKVM -- Cmd+F fullscreen, Cmd+Q quit")
    app.run()
}
