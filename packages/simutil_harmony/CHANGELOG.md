# Changelog

## 1.0.0

- `HarmonyDeviceService` implements `DeviceService` for HarmonyOS:
  discovery of hardware devices and DevEco emulators, launch, shutdown,
  delete and wipe.
- Emulator lifecycle through the DevEco Emulator CLI (`Emulator`):
  `-list`, `-create`, `-start` (with `-noWindow`), `-stop` and `-delete`.
  Instance names with hyphens are rejected up front, and an unaccepted
  HarmonyOS licence produces an actionable `-license accept` message.
- hdc operations: `list targets`, `install`, `uninstall`, `shell`, `hilog`,
  `file send` / `file recv`, `fport` / `rport`, `tconn`.
- Screenshots on hardware through `snapshot_display` + `file recv`, and on
  emulator instances through `Emulator -instance -screenshot`.
- Input through `uitest uiInput` (hardware) and `-click` / `-slide` /
  `-power` / `-volume` (emulator instances), including accessibility-tree
  taps parsed from `uitest dumpLayout`.
- `HarmonyAutomation` implements `DeviceAutomation` (install, launch,
  type, elements, tap element).
- `HarmonyEmulatorSession` and `HarmonyDeviceSession` implement
  `DeviceSession`, so HarmonyOS devices stream in the desktop app. Emulators
  publish RGBA frames in a POSIX shared-memory segment (`-streamOutput`,
  `SharedFrameSegment`, RGB888 written into a `SharedFrameTexture`); phones
  stream H.264 through DevEco Studio's screen-casting extension:
  `HarmonyDeviceService.screenCastingLibraries` /
  `pushScreenCastingLibrary` push the extension and its `agent.so`,
  `HarmonyDeviceSession` starts the `uitest` daemon and forwards
  `scrcpy_grpc_socket`, and `HarmonyScrcpyClient` (with
  `HarmonyVideoAssembler`) feeds `simutil_h264`'s `H264Decoder`.
  `launchDevice` passes `-streamOutput`, and `hdcKeyFor` is part of the
  service interface; `removeForwardPort` takes the remote node so `hdc`
  removes the rule.
- `Emulator -list -details` JSON and `hdc list targets` output parsers.
- Touch input goes through the `uitest` agent's RPC (`UitestInputRpc`):
  framed JSON requests over `@uitest_socket`, the same protocol DevEco's
  tooling uses, round-trip in single-digit milliseconds instead of the
  ~300 ms a `uitest uiInput` process costs. `HarmonyDeviceSession` starts
  the agent-serving daemon next to the screen-casting one, sends
  down/move/up as the pointer moves, and falls back to `uitest uiInput`
  when the agent is unavailable; `HarmonyDeviceService.ensureUitestAgent`
  pushes `agent.so` from DevEco's mirroring jar and sets
  `persist.ace.testmode.enabled`.
- `HarmonyDeviceService.swipe` takes `speed` in pixels per second
  (clamped to the tool's 200–40000) and the fallback drag replays at the
  pointer's own pace, so a slow drag no longer ends in a fast jump.
