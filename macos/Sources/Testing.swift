import AVFoundation
import CoreGraphics
import CoreImage
import CoreMedia
import Foundation
import ImageIO
import Network

// MARK: - Mock Daemon (for testing without USB/root)

class MockDaemon {
    private var listener: NWListener?
    private var connection: NWConnection?
    private let queue = DispatchQueue(label: "com.nanokvm.mock")
    private var testJPEG: Data?
    private var sendTimer: DispatchSourceTimer?
    var uiPID: pid_t = 0

    // Separate mock socket path: never unlink or chmod the REAL daemon's
    // socket. Point the UI at it with NANOKVM_SOCK=<this path>.
    private var mockSocketPath: String { kSocketPath + ".mock" }

    func start() {
        // Generate a valid test JPEG using Core Graphics
        testJPEG = generateTestJPEG()
        guard testJPEG != nil else {
            print("Mock: Failed to generate test JPEG")
            exit(1)
        }
        print("Mock: Generated test JPEG (\(testJPEG!.count) bytes)")

        let params = NWParameters()
        params.defaultProtocolStack.transportProtocol = NWProtocolTCP.Options()
        params.requiredLocalEndpoint = NWEndpoint.unix(path: mockSocketPath)
        unlink(mockSocketPath)

        do {
            listener = try NWListener(using: params)
        } catch {
            print("Mock: Failed to create listener: \(error)")
            exit(1)
        }

        listener?.newConnectionHandler = { [weak self] newConn in
            guard let self else { return }
            self.connection?.cancel()
            self.connection = newConn
            newConn.stateUpdateHandler = { [weak self, weak newConn] state in
                switch state {
                case .ready:
                    print("Mock: UI connected")
                    self?.startSending()
                case .failed(let error):
                    guard let self, self.connection === newConn else { return }
                    print("Mock: UI disconnected (failed: \(error))")
                    self.connection = nil
                    self.stopSending()
                case .cancelled:
                    guard let self, self.connection === newConn else { return }
                    print("Mock: UI disconnected (cancelled)")
                    self.connection = nil
                    self.stopSending()
                default: break
                }
            }
            newConn.start(queue: self.queue)
        }

        listener?.stateUpdateHandler = { [weak self] state in
            if case .ready = state {
                // Owner-only socket (was 0o777: any local user could connect).
                chmod(self?.mockSocketPath ?? "", 0o600)
                print("Mock: Listening on \(self?.mockSocketPath ?? "?")")
            }
        }

        listener?.start(queue: queue)
        print("Mock: Started (sending 1920x1080 test frames at 30fps)")
    }

    private func stopSending() {
        sendTimer?.cancel()
        sendTimer = nil
    }

    private func startSending() {
        // Send frames at ~30fps
        sendTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now(), repeating: .milliseconds(33))
        timer.setEventHandler { [weak self] in
            self?.sendFrame()
        }
        timer.resume()
        sendTimer = timer
    }

    private func sendFrame() {
        guard let conn = connection, conn.state == .ready, let jpeg = testJPEG else { return }
        var len = UInt32(jpeg.count).bigEndian
        var packet = Data(bytes: &len, count: 4)
        packet.append(jpeg)
        conn.send(content: packet, completion: .contentProcessed { error in
            if let error { print("Mock: Send error: \(error)") }
        })
    }

    private func generateTestJPEG() -> Data? {
        let w = 1920, h = 1080
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(data: nil, width: w, height: h,
                                  bitsPerComponent: 8, bytesPerRow: w * 4,
                                  space: colorSpace,
                                  bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue)
        else { return nil }

        // Blue background
        ctx.setFillColor(red: 0.1, green: 0.3, blue: 0.8, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))

        // White rectangle in center as visual indicator
        ctx.setFillColor(red: 1, green: 1, blue: 1, alpha: 1)
        ctx.fill(CGRect(x: w/4, y: h/4, width: w/2, height: h/2))

        // Red inner rectangle
        ctx.setFillColor(red: 0.9, green: 0.2, blue: 0.2, alpha: 1)
        ctx.fill(CGRect(x: w/3, y: h/3, width: w/3, height: h/3))

        guard let image = ctx.makeImage() else { return nil }
        let mutableData = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(mutableData, "public.jpeg" as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(dest, image, [kCGImageDestinationLossyCompressionQuality: 0.7] as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return mutableData as Data
    }
}

// MARK: - AVFoundation A/B Test

/// Captures frames via AVFoundation (UVCAssistant path) for comparison with our USB bulk frames.
/// Usage: NanoKVM --ab-test [frame-count]
class AVFVideoCapture: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate {
    // One context for the whole capture: creating CIContext per frame is
    // expensive and skews the A/B timing this tool exists to measure.
    private let ciContext = CIContext()
    private let session = AVCaptureSession()
    private let outputDir: String
    private let maxFrames: Int
    private var frameCount = 0
    private let queue = DispatchQueue(label: "avf-capture")

    init(outputDir: String = "/tmp/nanokvm_ab_test", maxFrames: Int = 30) {
        self.outputDir = outputDir
        self.maxFrames = maxFrames
        super.init()
    }

    func start() {
        try? FileManager.default.createDirectory(atPath: outputDir, withIntermediateDirectories: true)

        // Find video capture device matching our MS2131
        let types: [AVCaptureDevice.DeviceType]
        if #available(macOS 14.0, *) { types = [.external] }
        else { types = [.externalUnknown] }
        let devices = AVCaptureDevice.DiscoverySession(
            deviceTypes: types, mediaType: .video, position: .unspecified).devices

        guard let device = devices.first(where: { $0.transportType == 0x75736220 }) ?? devices.first else {
            print("AB-Test: No video capture device found. Is the device connected?")
            print("AB-Test: Available devices: \(devices.map { $0.localizedName })")
            exit(1)
        }
        print("AB-Test: Using device: \(device.localizedName) (\(device.uniqueID))")

        guard let input = try? AVCaptureDeviceInput(device: device) else {
            print("AB-Test: Failed to create capture input")
            exit(1)
        }

        session.beginConfiguration()
        session.sessionPreset = .high
        if session.canAddInput(input) { session.addInput(input) }

        let output = AVCaptureVideoDataOutput()
        output.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
        output.setSampleBufferDelegate(self, queue: queue)
        output.alwaysDiscardsLateVideoFrames = true
        if session.canAddOutput(output) { session.addOutput(output) }
        session.commitConfiguration()

        print("AB-Test: Starting capture of \(maxFrames) frames to \(outputDir)/")
        session.startRunning()
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer,
                       from connection: AVCaptureConnection) {
        guard frameCount < maxFrames else { return }
        frameCount += 1

        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        let ciImage = CIImage(cvPixelBuffer: pixelBuffer)
        let context = ciContext
        let width = CVPixelBufferGetWidth(pixelBuffer)
        let height = CVPixelBufferGetHeight(pixelBuffer)
        let rect = CGRect(x: 0, y: 0, width: width, height: height)

        guard let cgImage = context.createCGImage(ciImage, from: rect) else { return }

        let url = URL(fileURLWithPath: "\(outputDir)/avf_frame_\(String(format: "%03d", frameCount)).jpg")
        if let dest = CGImageDestinationCreateWithURL(url as CFURL, "public.jpeg" as CFString, 1, nil) {
            CGImageDestinationAddImage(dest, cgImage, [kCGImageDestinationLossyCompressionQuality: 0.95] as CFDictionary)
            CGImageDestinationFinalize(dest)
        }

        let ts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        print("AB-Test: frame \(frameCount)/\(maxFrames) \(width)x\(height) pts=\(String(format:"%.3f",ts.seconds))")

        if frameCount >= maxFrames {
            session.stopRunning()
            print("AB-Test: Capture complete. Frames saved to \(outputDir)/")
            print("AB-Test: Compare with /tmp/nanokvm_diag/frame_*.jpg to check for differences.")
            exit(0)
        }
    }
}
