# NanoKVM for Mac

A native macOS client for the NanoKVM USB KVM: a Swift app backed by a C++ DriverKit extension that claims the MS2133 (PID 0x2133) or MS2131 (PID 0x2131) capture device through IOKit matching at the USB-device level, so macOS never hands it to UVCAssistant. The dext speaks UVC to the chip directly, reassembles frames from bulk transfers, and delivers them to the app as zero-copy IOSurfaces. No root daemon, no `killall -9 UVCAssistant` loop, no kernel extension.

> Unofficial community project. Not affiliated with GL.iNet.

## Features

- **Video.** Pick from the UVC modes the device advertises, up to 3840×2160@60.
- **Input.** Keyboard and mouse forwarding through a session event tap, with mouse following, click-and-hold drag, and optional forwarding of client system keys.
- **Audio.** Audio passthrough: choose the audio input device from the toolbar microphone menu, mute the output with the toolbar speaker button, or disconnect. Playback always goes to the system default output; there is no output selection. Audio input is not accessed at launch; picking a device may trigger the macOS Microphone permission prompt. An audio-wake option is available in Settings. The input choice persists across launches.
- **Background behavior.** Freeze-frame when the app is backgrounded, at a configurable interval or off.
- **Screenshots.** Configurable format and quality.
- **Driver state in the UI.** Pending approval and reboot-required states are reported in the app.

## Supported hardware

Support is by USB ID: any device enumerating as Macrosilicon VID `0x345F`, PID `0x2133` (MS2133) or `0x2131` (MS2131).

| Device | Chip | PID | Status |
|---|---|---|---|
| NanoKVM-USB 4K (USB3, 4K@60) | MS2133 | `0x2133` | Verified |
| NanoKVM-USB (original, FHD) | MS2131 | `0x2131` | Verified |

Not supported: NanoKVM Cube Lite/Full, PCIe, Pro. They capture HDMI internally (LT6911 → SoC) and serve a web UI, so no MS213x device appears on the host.

## How it works

```
MS2133 ──USB bulk──▶ DriverKit dext ──IOSurface──▶ app ──VideoToolbox──▶ Core Animation
```

1. **Matching.** The dext matches the device at the USB-device level, so it owns the interface before the system UVC stack can bind to it.
2. **Negotiation.** It runs a standard UVC probe/commit to select format, frame size, and interval.
3. **Transfer.** It issues `AsyncIOBundled` bulk reads over a ring of 16 × 1 MB buffers.
4. **Reassembly.** UVC payload headers are stripped and frames are reassembled byte-exact.
5. **Dedup.** A frame that is an exact match of the previous one is dropped in the driver. Driver CPU stays low on a static screen because duplicates never cross into userspace.
6. **Transport.** Frames are passed zero-copy through IOSurface, with async callbacks into the app.
7. **Decode and present.** VideoToolbox decodes the MJPEG, and Core Animation presents the result.

Input does not go through the dext. The app captures events with a session event tap and forwards them to the target.

## Requirements

- A NanoKVM device (MS2133 or MS2131)
- macOS 14 or later
- A recent Xcode to build from source (developed with Xcode 27.3)

## Install and first run

`/Applications` is the recommended install location. Development builds also activate from DerivedData.

1. Launch the app. It requests activation of the driver extension.
2. Approve the extension once in System Settings. Until you do, the app shows a pending-approval state rather than a black window.
3. Reboot if the app reports that one is needed.
4. Grant Accessibility permission when prompted. Input forwarding requires it.

### Gatekeeper

Builds are development-signed. Either right-click the app and choose **Open**, or clear the quarantine attribute:

```sh
xattr -dr com.apple.quarantine "NanoKVM.app"
```

## Building

Open `macos/NanoKVM.xcodeproj` in Xcode and build the `NanoKVM` scheme. From the command line:

```sh
xcodebuild -project macos/NanoKVM.xcodeproj -scheme NanoKVM -configuration Release build
```

## Permissions

| Permission | Used for |
|---|---|
| Driver Extension approval | Lets the dext claim the capture device. Approved once. |
| Accessibility | The session event tap used for keyboard and mouse forwarding. |

## Troubleshooting

- **No video, app reports a pending extension.** Approve the driver extension in System Settings.
- **No video, app reports a reboot is required.** Reboot. The dext activates on the next boot.
- **Video works but input does nothing.** Check that Accessibility is granted to the app.
- **App blocked on launch.** See [Gatekeeper](#gatekeeper).

## Layout

```
macos/
├── Sources/              Swift app: UI, decode, presentation, input, audio
├── DriverKit/            C++ DriverKit extension: matching, UVC, bulk I/O, IOSurface
└── NanoKVM.xcodeproj
```

## License

Released under the MIT License. See [LICENSE](LICENSE).
