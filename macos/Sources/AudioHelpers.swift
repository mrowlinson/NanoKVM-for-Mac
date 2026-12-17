import Accelerate
import AudioToolbox
import AVFoundation
import Foundation

// Remembered explicit mic selection (Opus-48): written ONLY in
// AppDelegate.audioDeviceSelected (menu action), never on auto-picks.
let audioDeviceUniqueIDKey = "audioDeviceUniqueID"
let audioDeviceNameKey = "audioDeviceName"

func findAudioCaptureDevices() -> [AVCaptureDevice] {
    var types: [AVCaptureDevice.DeviceType]
    if #available(macOS 14.0, *) { types = [.external, .microphone] }
    else { types = [.externalUnknown, .builtInMicrophone] }
    return AVCaptureDevice.DiscoverySession(
        deviceTypes: types, mediaType: .audio, position: .unspecified).devices
        .filter { !$0.uniqueID.contains("CADefaultDeviceAggregate") }
}

func findMatchingAudioDevice() -> AVCaptureDevice? {
    let audioDevices = findAudioCaptureDevices()
    guard !audioDevices.isEmpty else { return nil }
    // Remembered explicit selection (Opus-48): uniqueID first, then an
    // unambiguous localized-name match (uniqueID can embed a location
    // ID that changes across ports). Absent/stale saved device falls
    // through to the heuristic below without clearing the saved keys.
    let defaults = UserDefaults.standard
    if let uid = defaults.string(forKey: audioDeviceUniqueIDKey), !uid.isEmpty,
       let match = audioDevices.first(where: { $0.uniqueID == uid }) {
        return match
    }
    if let name = defaults.string(forKey: audioDeviceNameKey), !name.isEmpty {
        let byName = audioDevices.filter { $0.localizedName == name }
        if byName.count == 1 { return byName[0] }
    }
    // Prefer USB transport audio devices (same bus as NanoKVM)
    // USB transport type = 'usb ' = 0x75736220
    let usbAudio = audioDevices.filter { $0.transportType == 0x75736220 }
    if let dev = usbAudio.first { return dev }
    return audioDevices.first
}

func audioDeviceID(for device: AVCaptureDevice) -> AudioDeviceID? {
    let uid = device.uniqueID as CFString
    var addr = AudioObjectPropertyAddress(
        mSelector: kAudioHardwarePropertyTranslateUIDToDevice,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain)
    var deviceID: AudioDeviceID = 0
    var size = UInt32(MemoryLayout<AudioDeviceID>.size)
    var qualifier = uid
    let err = withUnsafePointer(to: &qualifier) { ptr in
        AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject), &addr,
            UInt32(MemoryLayout<CFString>.size), ptr,
            &size, &deviceID)
    }
    return err == noErr ? deviceID : nil
}

// Called by USB hardware when new input samples are available
func audioInputCallback(
    _ inRefCon: UnsafeMutableRawPointer,
    _ ioActionFlags: UnsafeMutablePointer<AudioUnitRenderActionFlags>,
    _ inTimeStamp: UnsafePointer<AudioTimeStamp>,
    _ inBusNumber: UInt32,
    _ inNumberFrames: UInt32,
    _ ioData: UnsafeMutablePointer<AudioBufferList>?
) -> OSStatus {
    let app = Unmanaged<AppDelegate>.fromOpaque(inRefCon).takeUnretainedValue()
    guard let inputUnit = app.audioInputUnit, let ring = app.audioRingBuffer,
          let ptr = app.audioRenderBuf else { return noErr }
    let samples = Int(inNumberFrames) * 2
    // audioRenderBuf holds 4096 frames × 2 channels (setupAudioDevice);
    // a larger HAL slice must never write past it.
    guard samples <= 4096 * 2 else { return noErr }
    var abl = AudioBufferList(
        mNumberBuffers: 1,
        mBuffers: AudioBuffer(mNumberChannels: 2,
                              mDataByteSize: UInt32(samples * 4),
                              mData: UnsafeMutableRawPointer(ptr)))
    let err = AudioUnitRender(inputUnit, ioActionFlags, inTimeStamp, inBusNumber, inNumberFrames, &abl)
    if err == noErr {
        ring.write(ptr, count: samples)
        // Detect non-silence for freeze-frame audio wake (vectorized peak scan)
        var peak: Float32 = 0
        vDSP_maxmgv(ptr, 1, &peak, vDSP_Length(samples))
        if peak > 0.01 {
            // Nanoseconds from CLOCK_UPTIME_RAW. mach_absolute_time()
            // returns TICKS (~41.7ns each on Apple Silicon), so comparing
            // against 1e9 throttled ~40x harder than the intended 1s.
            let now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
            if now &- app.lastAudioDetectTime > 1_000_000_000 {
                app.lastAudioDetectTime = now
                app.audioDetected()
            }
        }
    }
    return noErr
}

// Called by speakers when they need more samples
func audioOutputCallback(
    _ inRefCon: UnsafeMutableRawPointer,
    _ ioActionFlags: UnsafeMutablePointer<AudioUnitRenderActionFlags>,
    _ inTimeStamp: UnsafePointer<AudioTimeStamp>,
    _ inBusNumber: UInt32,
    _ inNumberFrames: UInt32,
    _ ioData: UnsafeMutablePointer<AudioBufferList>?
) -> OSStatus {
    let app = Unmanaged<AppDelegate>.fromOpaque(inRefCon).takeUnretainedValue()
    guard let ring = app.audioRingBuffer, let abl = ioData else { return noErr }
    // Never assume one interleaved stereo buffer: a non-interleaved
    // layout (2 buffers) or short mData would overflow the callback.
    guard abl.pointee.mNumberBuffers == 1, let data = abl.pointee.mBuffers.mData else { return noErr }
    let ptr = data.assumingMemoryBound(to: Float32.self)
    let samples = min(Int(inNumberFrames) * 2, Int(abl.pointee.mBuffers.mDataByteSize) / 4)
    ring.read(ptr, count: samples)
    if app.audioMuted { memset(ptr, 0, samples * 4) }
    return noErr
}
