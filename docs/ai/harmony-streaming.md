# HarmonyOS streaming

`simutil_harmony` exposes two `DeviceSession` implementations and the desktop
app shows both in the stream grid.

| Device | Session | Video | Rate |
| --- | --- | --- | --- |
| DevEco emulator | `HarmonyEmulatorSession` | RGBA frames from the emulator's POSIX shared-memory segment | display rate (~50–60 fps while the screen changes) |
| Phone / tablet | `HarmonyDeviceSession` | H.264 over gRPC from DevEco's screen-casting extension | 30–60 fps, frames only while the screen changes |

Both inject input through `HarmonyDeviceService.tap` / `swipe` / `keyEvent` /
`inputText`, so a touch works the same in either stream. Sessions first call
`hdcKeyFor` so a DevEco instance name (`simutil_test`) becomes its hdc serial
(`127.0.0.1:5555`); that keeps input on the fast `uitest uiInput` path instead
of restarting the Emulator CLI for every touch.

`uitest uiInput` still spawns a process per gesture (~300 ms round-trip), too
slow for drags on a phone. Phones therefore also start the agent RPC below,
which injects in single-digit milliseconds and falls back to `uiInput` when
the agent is unavailable; the fallback drag passes the pointer's own speed
(`swipe(speed:)`) so the device animates it as long as the user dragged.

Recording is not implemented; `startRecording` throws `UnsupportedError`.

## Emulator: `-streamOutput` shared memory

`HarmonyDeviceService.launchDevice` always passes `-streamOutput`. The
emulator then publishes the newest screen frame in a POSIX shared-memory
object named after its hdc port:

```
name = /emu-shm-frame-<hdc port>     e.g. /emu-shm-frame-5555
```

The object is 44 bytes of header followed by tightly packed RGBA8888 pixels,
top-down, no padding:

| Offset | Type | Meaning |
| --- | --- | --- |
| 0 | u32 | magic `HMFR` (`0x52464d48` little-endian) |
| 4 | u32 | ready flag, `1` when the frame is complete |
| 8 | u64 | frame counter; advances only when the screen changes |
| 16 | u64 | capture time, microseconds since the Unix epoch |
| 24 | u32 | width in pixels |
| 28 | u32 | height in pixels |
| 32 | u64 | reserved (0) |
| 40 | u32 | payload size = `width * height * 4` |
| 44 | bytes | RGBA8888 pixels |

macOS refuses an `mmap` longer than the shared object, and the object is only
slightly larger than one frame, so `SharedFrameSegment` maps a small prefix to
read the header and then remaps exactly `44 + payload`. A frame counter that
did not change since the last read is skipped; if it changed while copying,
the copy is discarded and retried on the next tick (16 ms).

`HarmonyEmulatorSession.frames(path: …)` scales each new frame with
nearest-neighbour sampling, drops alpha, and writes RGB888 into the file
behind a `SharedFrameTexture` (`simutil_h264`). No video codec is involved.
The view asks for a new size when the grid tile resizes, as
`EmulatorVideoView` does on Android.

An emulator started outside SimUtil (without `-streamOutput`) has no segment;
the session waits 30 seconds and then fails with a message asking for a
restart from SimUtil.

## Phones: gRPC/H.264 through the `uitest` extension

Huawei's own screen mirroring (`hosScrcpy`) is an `uitest` extension: a
native library pushed to the device, loaded by `/system/bin/uitest
start-daemon`, which serves H.264 over gRPC on a Unix abstract socket.
`HarmonyDeviceSession` drives that chain directly; `HarmonyScrcpyClient`
speaks the protocol with `grpc-dart` and hand-written protobuf parsing.

### Device prerequisites

Two files must be in `/data/local/tmp`:

- `agent.so` — DevEco's `uitest_agent_1.2.6.so` (592054 bytes);
- `libscreen_casting.z.so` — the screen-casting build extracted from
  DevEco's `hosScrcpy-*.jar` under
  `/Applications/DevEco-Studio.app/Contents/plugins/screen-mirroring/lib`.

The jar holds several builds. On a HarmonyOS 7.0.0(26.0.0) phone
(`uitest --version` 7.0.0.1) the `libscrcpy_server_unix_6.8-20260801.z.so`
build (247989 bytes) initializes; `6.9` does not even create the socket, and
the older builds do not serve. DevEco picks by the device's `uitest`
version (≥ 6.0.2.1 uses the `libscrcpy_server_unix_*` family) and by whether
the build already on the device matches one it ships; `screenCastingLibraries`
does the same and `HarmonyDeviceSession` tries the candidates newest first.

`hdc file send` cannot overwrite a library DevEco pushed (the send fails with
`operation not permitted`), so the service removes the remote file first.
The proprietary libraries are extracted at runtime from the installed DevEco
Studio and never committed or bundled.

### Starting the daemon

```sh
power-shell wakeup                       # a suspended screen produces no frames
kill -9 $(pidof uitest)                  # old daemons stop their writer
cd /data/local/tmp && /system/bin/uitest start-daemon singleness \
  --extension-name libscreen_casting.z.so \
  -scale 1 -frameRate 30 -bitRate 8000000 -p 5000 \
  -iFrameInterval 2000 -repeatInterval 33 &
```

The daemon logs `Server Listening on Unix Abstract Socket:
scrcpy_grpc_socket` and `/proc/net/unix` then lists `@scrcpy_grpc_socket`.
The session polls `/proc/net/unix` for it. The daemon must be restarted for
every session: after its gRPC stream ends it logs `Server has called stop.`
and never resumes its encoder. Only the extension named on the command line
loads, so this daemon serves no `@uitest_socket`; the input RPC below runs
as a second daemon next to it.

### Transport

Forward the socket (not `uitest_socket`):

```sh
hdc fport tcp:<localPort> localabstract:scrcpy_grpc_socket
```

The server speaks plaintext HTTP/2 gRPC with service `ScrcpyService` (no
package):

| Path | Kind | Purpose |
| --- | --- | --- |
| `/ScrcpyService/onStart` | server streaming | start the encoder; every reply is a `ReplyMessage` |
| `/ScrcpyService/onEnd` | unary | stop the stream |
| `/ScrcpyService/onRequestIDRFrame` | unary | ask for a key frame |

`ReplyMessage` (protobuf field numbers):

- `1 data` string — legacy, unused by the daemon;
- `2 reply_type` int32 — 0 for video;
- `3 payload` map<string, ParamValue>; `ParamValue` is a oneof where
  `1 val_int` int64, `5 val_bytes` bytes.

The video entries are:

| Key | Value | Meaning |
| --- | --- | --- |
| `flags` | int | 8 = codec configuration (SPS/PPS), 2 = key frame, 0 = delta |
| `pts` | int | capture timestamp in milliseconds |
| `len` | int | length of `data` |
| `data` | bytes | H.264 Annex-B access unit |

The daemon sends the configuration once, then an IDR key frame, then deltas
when the screen changes; `HarmonyVideoAssembler` prefixes the cached SPS/PPS
to every key frame, so `H264Decoder` (`simutil_h264`) can start from any key
frame. `onRequestIDRFrame` asks for a fresh key frame when the decoder needs
one.

### History: the `UNIMPLEMENTED` detour

A hand-encoded HTTP/2 request (preface + SETTINGS, HPACK literal headers,
`POST /ScrcpyService/onStart`, an empty gRPC DATA frame) completed the
handshake but returned `grpc-status: 12` (UNIMPLEMENTED). The vendored Java
`ScrcpyServiceGrpc` stub returns the same when a prerequisite is missing;
with both libraries in place and a freshly restarted daemon it streams
frames. The Dart client therefore uses `grpc-dart` with the paths above
rather than a bespoke HTTP/2 client. If a future device returns
UNIMPLEMENTED again, check the pushed library build and `agent.so` first.

## Phones: touch input over the agent RPC

`uitest uiInput` costs a process spawn per gesture (~300 ms; five
back-to-back taps ≈ 1.9 s), which is why drags felt detached from the
mouse. The `uitest` daemon also serves a framed JSON RPC — the protocol
DevEco's tooling and the hypium agent speak — and a touch event
round-trips in single-digit milliseconds over it.

`UitestInputRpc` (`uitest_input_rpc.dart`) drives that protocol:

1. `HarmonyDeviceService.ensureUitestAgent` makes sure `agent.so` is in
   `/data/local/tmp` (pushed from DevEco's `hosScrcpy-*.jar`, never bundled)
   and `persist.ace.testmode.enabled` is 1 — the agent's injections need
   test mode.
2. A plain `uitest start-daemon singleness` runs next to the screen-casting
   daemon (two processes; only the first `--extension-name` is used, so one
   daemon cannot serve both sockets). The plain daemon auto-loads
   `agent.so` and serves `@uitest_socket`.
3. `hdc fport tcp:<localPort> localabstract:uitest_socket`; a forward left
   by an earlier run keeps its hdc entry but no listener, so the client
   removes and re-adds it before connecting.
4. Requests are framed:

   ```
   _uitestkit_rpc_message_head_ <u32 session id> <u32 body length>
   <JSON body> _uitestkit_rpc_message_tail_
   ```

   with body
   `{"module":"com.ohos.devicetest.hypiumApiHelper","method":"Gestures",
   "params":{"api":"touchDown"|"touchMove"|"touchUp","args":{"x":…,"y":…}}}`.
   The reply frame echoes the session id; session id `1` makes the agent
   reply without the markers, so the client never uses it. `callHypiumApi`
   with `Driver.create` is the side-effect-free ping.

`HarmonyDeviceSession` starts the RPC after the stream is live (a second or
two, not blocking the video) and `HarmonySessionBase.touch` then sends
down/move/up as the pointer moves (moves throttled to 12 ms). If the
connection dies mid-gesture, the release falls back to a `uiInput` swipe at
the pointer's own speed instead of losing the gesture. Measured on a Pura X
over USB: 1–11 ms per touch event, 3–7 ms per tap, five taps in ~20 ms.

### Verification

Verified end to end on a HUAWEI Pura X (HarmonyOS 7.0.0(26.0.0), USB):
`HarmonyDeviceSession.start` pushed both libraries, started the daemon,
forwarded the socket, received the SPS/PPS + IDR, and delivered ~110 H.264
frames in six seconds to `H264Decoder`. Port forwards are removed on stop.
