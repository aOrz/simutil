import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:simutil_core/simutil_core.dart';
import 'package:simutil_harmony/src/harmony_device_service.dart';
import 'package:simutil_harmony/src/session/harmony_emulator_session.dart';
import 'package:simutil_harmony/src/session/harmony_scrcpy_client.dart';
import 'package:simutil_harmony/src/uitest_input_rpc.dart';

/// Streams a HarmonyOS phone or tablet over `hdc` and the screen-casting
/// extension DevEco Studio's mirroring uses.
///
/// `start` pushes DevEco's `libscreen_casting.z.so` to the device, starts the
/// `uitest` extension daemon, forwards its `scrcpy_grpc_socket` and connects
/// to `ScrcpyService.onStart`. The server sends H.264 Annex-B access units
/// (SPS/PPS configuration, then an IDR key frame, then deltas), which [video]
/// exposes for `H264Decoder`. Touch input goes through the `uitest` agent's
/// RPC socket when it answers, and through `uitest uiInput` otherwise.
abstract interface class HarmonyDeviceSession implements DeviceSession {
  /// Creates a session for a physical HarmonyOS [deviceId].
  factory HarmonyDeviceSession({
    required String deviceId,
    required HarmonyDeviceService service,
    int? frameRate,
    int? bitRate,
  }) = _HarmonyDeviceSession;

  /// H.264 Annex-B access units, key frames prefixed with SPS/PPS. A late
  /// listener first receives the latest key frame.
  Stream<Uint8List> get video;

  /// The low-latency input connection serving touches, once it has come up;
  /// null while it starts, and for good when the agent is unavailable (the
  /// session then injects through `uitest uiInput`).
  UitestInputRpc? get inputRpc;

  /// Asks the device for a fresh key frame.
  void requestKeyFrame();

  /// Types [text] on the device.
  void typeText(String text);
}

class _HarmonyDeviceSession extends HarmonySessionBase
    implements HarmonyDeviceSession {
  _HarmonyDeviceSession({
    required super.deviceId,
    required super.service,
    int? frameRate,
    int? bitRate,
  }) : frameRate = frameRate ?? 60,
       bitRate = bitRate ?? (30 << 20);

  /// Encoder frame rate requested from the device.
  final int frameRate;

  /// Encoder bit rate requested from the device, in bits per second.
  final int bitRate;

  static const _socketWait = Duration(seconds: 10);
  static const _socketPoll = Duration(milliseconds: 250);
  static const _firstFrameTimeout = Duration(seconds: 12);
  static const _remoteNode = 'localabstract:scrcpy_grpc_socket';

  final _video = StreamController<Uint8List>.broadcast();
  HarmonyScrcpyClient? _client;
  int? _forwardedPort;
  bool _started = false;
  Uint8List? _lastKeyFrame;
  String _lastDaemonLog = '';

  @override
  Stream<Uint8List> get video => _video.stream;

  @override
  Future<void> start() async {
    emit(const SessionConnecting());
    await resolveHdcKey();
    try {
      await readScreenSize();
    } catch (_) {
      // dumpLayout may fail on a locked screen; the frame size is reported
      // by the decoder anyway.
    }
    _video.onListen = () {
      final keyFrame = _lastKeyFrame;
      if (keyFrame != null) _video.add(keyFrame);
    };
    try {
      final candidates = await service.screenCastingLibraries(deviceId);
      if (candidates.isEmpty) {
        throw StateError(
          'DevEco Studio has no screen-casting build for this device; '
          'update DevEco Studio.',
        );
      }
      String? failure;
      for (final entry in candidates) {
        if (isStopped) return;
        try {
          await service.pushScreenCastingLibrary(deviceId, entry: entry);
          if (isStopped) return;
          if (!await _startDaemon()) {
            failure =
                '${_entryName(entry)} did not start the daemon'
                '${_lastDaemonLog.isEmpty ? '' : ': $_lastDaemonLog'}';
            continue;
          }
          if (isStopped) return;
          await _connect();
          failure = null;
          break;
        } catch (error) {
          failure = '${_entryName(entry)}: ${_message(error)}';
        }
      }
      if (failure != null) {
        throw StateError('Could not stream this HarmonyOS device: $failure');
      }
    } catch (error) {
      await fail(_message(error));
    }
  }

  static String _entryName(String entry) => entry.split('/').last;

  String _message(Object error) => switch (error) {
    StateError(:final message) => message,
    _ => '$error',
  };

  /// Restarts the extension daemon and waits for its gRPC socket.
  ///
  /// A daemon that once served a stream stops its writer until it is
  /// restarted, and a build that loads on a device can still fail to serve,
  /// so callers try candidates until this returns true.
  Future<bool> _startDaemon() async {
    // A suspended screen cannot be mirrored (the encoder's buffer requests
    // fail); DevEco wakes the device the same way.
    await service.shell(hdcKey, ['power-shell', 'wakeup']);
    await service.shell(hdcKey, [
      'sh',
      '-c',
      'kill -9 \$(pidof uitest) 2>/dev/null; exit 0',
    ]);
    // The old daemon releases its virtual screen asynchronously; starting a
    // new one too early leaves the encoder without frames.
    for (var i = 0; i < 20; i++) {
      final running = await service.shell(hdcKey, ['pidof', 'uitest']);
      if (running.stdout.trim().isEmpty) break;
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
    await Future<void>.delayed(const Duration(milliseconds: 300));
    final launch =
        'cd /data/local/tmp && /system/bin/uitest start-daemon singleness '
        '--extension-name libscreen_casting.z.so '
        '-scale 1 -frameRate $frameRate -bitRate $bitRate -p 5000 '
        '-iFrameInterval 2000 -repeatInterval 33 '
        '>/data/local/tmp/simutil-scrcpy.log 2>&1 &';
    await service.shell(hdcKey, ['sh', '-c', launch]);
    final deadline = DateTime.now().add(_socketWait);
    while (!isStopped) {
      final reply = await service.shell(hdcKey, ['cat', '/proc/net/unix']);
      if (reply.stdout.contains('scrcpy_grpc_socket')) return true;
      if (DateTime.now().isAfter(deadline)) {
        final log = await service.shell(hdcKey, [
          'cat',
          '/data/local/tmp/simutil-scrcpy.log',
        ]);
        _lastDaemonLog = log.stdout.trim();
        return false;
      }
      await Future<void>.delayed(_socketPoll);
      if (isStopped) return false;
    }
    return false;
  }

  /// Forwards a free local port and opens the gRPC stream.
  Future<void> _connect() async {
    var port = await _freePort();
    var forwarded = false;
    for (var attempt = 0; attempt < 3; attempt++) {
      forwarded = await service.forwardPort(
        deviceId: hdcKey,
        localPort: port,
        remoteNode: _remoteNode,
      );
      if (forwarded) break;
      port = await _freePort();
    }
    if (!forwarded) {
      throw StateError('Could not forward a port to the screen-casting daemon');
    }
    _forwardedPort = port;
    final client = _client = HarmonyScrcpyClient(port);
    final firstFrame = Completer<void>();
    final subscription = client.video.listen(
      (frame) {
        _lastKeyFrame = frame;
        if (!_video.isClosed) _video.add(frame);
        if (!firstFrame.isCompleted) firstFrame.complete();
      },
      onError: (Object error) {
        if (!firstFrame.isCompleted) firstFrame.completeError(error);
      },
    );
    await client.start();
    try {
      await firstFrame.future.timeout(_firstFrameTimeout);
    } on TimeoutException {
      await subscription.cancel();
      await client.close();
      _client = null;
      await service.removeForwardPort(
        deviceId: hdcKey,
        localPort: port,
        remoteNode: _remoteNode,
      );
      _forwardedPort = null;
      throw StateError(
        'The screen-casting daemon accepted the connection but sent no '
        'frames; try again, or check /data/local/tmp/simutil-scrcpy.log',
      );
    }
    if (isStopped) {
      await subscription.cancel();
      return;
    }
    _started = true;
    emitLive();
    // The screen-casting daemon is a separate `uitest` process; a second,
    // agent-serving daemon next to it takes over touch input, which is far
    // faster than `uitest uiInput`. Until it answers, touches fall back.
    unawaited(_startInputRpc());
  }

  Future<void> _startInputRpc() async {
    final rpc = UitestInputRpc(deviceId: deviceId, service: service);
    try {
      if (!await rpc.start()) return;
    } catch (_) {
      return;
    }
    if (isStopped) {
      await rpc.dispose();
      return;
    }
    inputRpc = rpc;
    // stop() may have run while the connection was coming up; take the
    // client back so the forward does not leak.
    if (isStopped) {
      inputRpc = null;
      await rpc.dispose();
    }
  }

  Future<int> _freePort() async {
    final socket = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final port = socket.port;
    await socket.close();
    return port;
  }

  @override
  void requestKeyFrame() {
    unawaited(
      _client?.requestKeyFrame().catchError((Object _) {
        // The server may have stopped already; the stream reports the end.
      }),
    );
  }

  @override
  Future<void> stop() async {
    markStopped();
    final rpc = inputRpc;
    inputRpc = null;
    if (rpc != null) {
      try {
        await rpc.dispose();
      } catch (_) {
        // The device may be gone already.
      }
    }
    final client = _client;
    _client = null;
    if (client != null) {
      if (_started) {
        try {
          await client.end();
        } catch (_) {
          // The daemon may already be gone.
        }
      }
      await client.close();
    }
    final port = _forwardedPort;
    _forwardedPort = null;
    if (port != null) {
      try {
        await service.removeForwardPort(
          deviceId: hdcKey,
          localPort: port,
          remoteNode: _remoteNode,
        );
      } catch (_) {
        // The device may be disconnected.
      }
    }
    if (!_video.isClosed) await _video.close();
    await super.stop();
  }
}
