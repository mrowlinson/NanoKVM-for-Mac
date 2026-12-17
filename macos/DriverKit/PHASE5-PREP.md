# Phase 5 prep — deletion inventory (no deletions yet)

Phase 5 deletions happen only after the dext path is hardware-verified
(activation, lazy claim/release, streaming both formats, mode change,
clean-machine test). Until then the helper/XPC path stays the default
transport and the live fallback. This file is the checklist, not action.

## Delete or retire after dext hardware verification

| Item | Replacement | Gate |
|---|---|---|
| `Sources/HelperMain.swift` (privileged daemon main) | dext Start + user-client claim | dext streams on MS2131 + MS2133 |
| `Sources/USBDaemon.swift` (UVCAssistant kill, claim via helper) | dext lazy claim; killall gone | claim/release + Terminate verified no UVCAssistant fight |
| `Sources/USBVideoStream.swift` (UVC in helper) | `NanoKVMDriver.cpp` Phases 2-3 | frame parity incl. mode list + changeMode |
| `Sources/XPCClient.swift` + `Sources/XPCProtocol.swift` | `Sources/IOKitClient.swift` (subclass removed, callbacks kept) | AppDelegate on dext transport by default |
| `Sources/IPCClient.swift` (legacy socket, mock/test only) | delete with mock-daemon test mode | test scripts updated |
| Helper bundle install (`dev-install.sh`, SMAppService registration) | dext activation via DextInstaller (Xcode bundle only) | activation UX verified clean-machine |
| `build.command` swiftc path | Xcode build (Metal toolchain present) embedding dext | Xcode app+dext build green incl. Metal |
| `UVCAssistant`/`VDCAssistant` killall in helper | none (dext matching + lazy claim) | replug/wake races tested |

## Keep

- `Sources/IOKitClient.swift`, `Sources/DextInstaller.swift` (gate stays:
  submit only when dext embedded).
- `macos/prototype/`, `NanoKVM-monolith.swift`, `NanoKVM-old.swift`
  (reference material, uncompiled; delete only in repo-hygiene pass).
- Hardware test scripts until dext equivalents exist; then port
  `test-hardware.sh` checks to the dext transport.

## Known gaps before Phase 5 can start

1. Hardware activation test (owner present): approve dext, confirm
   `IOServiceNameMatching("NanoKVMDriver")` hits the loaded service,
   confirm entitlements suffice for USB transport + user client.
2. Async frame-ready delivery unverified (app polls GetStatus in v1;
   dext stores completion action and calls AsyncCompletion on publish).
3. Self-terminate on matched (non-Create) service: `Terminate(0)` called
   from selector 5 is best-effort; verify it actually unloads and that
   UVCAssistant rebinds. App-side deactivationRequest is the second path.
4. Mode-change during active streaming unverified on hardware
   (Abort + renegotiate path compiled only).
5. Sleep/wake and replug cycles on dext transport untested.
6. Xcode app build blocked locally by missing Metal toolchain component;
   swiftc build remains the compile check until installed.

## Round 12-13 addendum (2026-12-14)

- Wedge fix shipped as dext 1.0/5 (commits 9ac1b56/f3122ec/42638b7 on
  lanes/dext-phase4). Rollback staged 1.0/6 at main-repo
  tmp/rollback-v6 (signature-verified, not exercised).
- Matrix: kill-9 frozen x3, kill-9 streaming x3, freeze x10,
  freeze->quit->relaunch x3, dext kill-9, mode change x3 all PASS.
  NanoCloseDeferred stayed 0; abortCount <=1/session; zero F4 in matrix.
- Hot-unplug (owner-present, case b frozen + replug): dext rematched
  cleanly (new pid, SessionGen reset, CloseDeferred=0, no error spin),
  claim+stream resumed after replug (3261 completions observed).
  Recovery needed owner window click (becomeKey -> startCapture);
  app has no service-death auto-reconnect (merge blocker, tracked).
- DextInstaller skip-if-current shipped without Xcode-build matrix
  verification; properties-API migration is a merge blocker.
- Copy 3 (helper app) restored live and owner-confirmed after tests.
  Helper/dext coexistence holds: helper owns device while copy 3 runs,
  dext idle-released.

## Full-project Opus review rounds 20-26 (2026-12-14)

Rounds 20-26 (~115 findings) verified against code and fixed where
real; clone commits b9aae55 (dext), d670a85, fe38819, ecdefd3,
b7d4c00, c12c8a6, 8cf7f0f, 29b7cec (dext 1.0/7), 346ba7b; mirrored to
main master 5486d0a + b2469c0. Daily bundle rebuilt from mirror and
hardware-verified live (helper peer accepted, MJPEG streaming).
Backup of prior daily bundle: main-repo tmp/copy3.pre-R26.app;
prior helper binary: tmp/helper-backup-preR22 (hash 37fea31c...).

Verified residuals / deliberate non-fixes:
- Helper peer validation: xpc_connection_set_peer_code_signing_
  requirement registers (libxpc log) but returns 0 in Swift bridging;
  a second anchor-form call crashes the helper. Set once, XPC
  enforces at delivery. Identifier-only (daily build is adhoc).
- Dext owner peer check: v6 rejected our app (no identifier key);
  v7 (creation-time check) failed entRet=kIOReturnNotReady — the
  owning task is not attached yet at NewUserClient. v8 (20a5daf)
  validates in UC Start with bounded retry: VERIFIED on hardware
  2026-12-14: entRet=0x0 ident=U2BLPMMTCS.com.nanokvm.native
  team=U2BLPMMTCS ok=1, claim+streaming negotiated 1920x1080.
  Visual frame confirmation on dext transport still owner-glance
  pending. Rollback: 1.0/9 at main-repo tmp/rollback-v9
  (signature-verified).
- Dext rejected opens leak a NanoKVMUserClient object (retain 5,
  !registered) which makes helper dextClientActive() refuse until
  dext process restarts. Workaround: restart dext. Fix scheduled
  for next dext revision (release path audit).
- R21 EOF-split: only the provably-incomplete YUY2 case tail-saves;
  MJPEG exact-boundary case keeps old complete-truncated behavior.
- R21 #20/#22, R23 pendingFrameLock (fixed), R25 mouse reset()
  absolute jump, JIS keymap entries: documented, unchanged.
- SMAppService registration reports "plist invalid" for swiftc
  bundles; installed helper still runs via launchd (dev-install.sh
  path). Pre-existing, non-blocking.
- Unverified on hardware: dext visual frames on v8 (claim+stream
  verified, owner glance pending), monitor frame-map rejection
  (code-verified only), sleep/wake, cold boot, soak, mode-change
  on v8, F4 fault injection, mic TCC with clone.

## 2026-12-16 night: v15-v17 (reboot ownership, mode preset, catch-up)

- Post-reboot block root cause (log-proven): UVCAssistant opens the VS
  interface at enumeration (initWithInterface, ~20-70ms, already-running
  sysext) and holds it for device lifetime. Dext lazy claim then failed
  NotOpen x5 and the APP's wedge recovery (selector 5) terminated the
  dext service permanently (no respawn without new match event).
- Opus-38 design G implemented (v15, 027aa85): device-level personality
  (IOUSBHostDevice, VID 0x345f PID 0x2133/0x2131, probe 300000) claims at
  Start via SetConfiguration(cfg, matchInterfaces=false) + CopyInterface
  VS open. Interfaces never publish => UVCAssistant never sees them =>
  deterministic win every enumeration, no root, no race. Interface
  personality kept as fallback with eager claim at Start; claim
  contention returns kIOReturnNotReady; app retries StartCapture/connect
  every 2s and never wedge-recovers on contention codes (7fc5b0c).
  Fallback VERIFIED 2026-12-16 03:47: eager claim won, streamed.
  Device-mode path code-complete, NOT yet hardware-verified: needs one
  re-enumeration (owner replug or reboot). Until then fallback applies.
  Note: device mode means macOS camera apps can never see the MS2133
  while v16+ installed (dedicated hardware; owner accepted implicitly
  via "bypass on your own"). Stop republishes SetConfiguration(true)
  best-effort for app-initiated release.
- Mode-drift wedge fix (v16, f54af21): nanoStartCapture presets
  desiredFormat/Frame/Interval BEFORE first claim. Previously first
  claim negotiated 1080p default and the requested 4K60 ChangeMode
  deferred behind a read that never completes at the default mode
  (seq=0 black until dext restart). VERIFIED pattern 03:54: second
  session in-process selected 3840x2160 fmt1 frm6 directly.
- Catch-up fix (v17, bd13ef0): app pollOnce() immediately after
  selector-4 registration + dext replays latest published frame on
  registration. Static screen + late registration previously wedged
  black forever (all later frames deduped, no completion). VERIFIED
  2026-12-16 ~03:57 via ui.log: callback mode, VT session, frames
  decoded+displayed. Window black because target machine asleep
  (identical frames, input does not wake it) — not an app/dext fault.
- Upgrade-swap caveat observed: sysextd "terminating for upgrade via
  delegate" (v15) with v16 activated/enabled coexisted for 10+ min —
  old process kept serving (pid 35429) across app relaunches and app
  quit (3-min watch, no exit). Swap completes only after old process
  exit (historically: replug). RESOLVED for tonight by root-helper
  kill of the serving pid (validation only, not shipped design):
  v16 spawned (40592), its FIRST claim selected 3840x2160 frm6
  directly (preset verified in fresh process); killed again, v17
  spawned (40723) and serves now with identical clean claim +
  app decode/display. Each version bump leaves the previous process
  serving until replug/reboot — on reboot sysextd loads the newest
  activated version (v17).
- Still open: device-mode hardware verification (replug/reboot test
  T1 from Opus-38), dext-death self-heal (app USBDeviceReEnumerate,
  gated on T4), CPU <1% combined goal (Opus-37 experiments remain:
  drain-only floor F vs C with v14 counters now measurable once
  target awake), mirror to main only after device-mode verified.
