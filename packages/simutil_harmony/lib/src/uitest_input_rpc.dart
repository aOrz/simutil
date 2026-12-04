import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:simutil_harmony/src/harmony_device_service.dart';

/// Opens the TCP socket the RPC client talks on. `Socket.connect` by
/// default; tests substitute a local fake daemon.
typedef UitestSocketFactory = Future<Socket> Function(
  InternetAddress address,
  int port,
);

/// Marker before every request body; the agent replies with the same frame.
const _frameHead = '_uitestkit_rpc_message_head_';

/// Marker after every request body.
const _frameTail = '_uitestkit_rpc_message_tail_';

/// The agent module that serves gestures and hypium calls.
const _module = 'com.ohos.devicetest.hypiumApiHelper';

/// The abstract socket the `uitest` daemon serves RPC on.
const _remoteNode = 'localabstract:uitest_socket';

/// Encodes one request frame: head, session id, body length, body, tail.
Uint8List encodeUitestFrame(int sessionId, List<int> body) {
  final header = ByteData(8)
    ..setUint32(0, sessionId)
    ..setUint32(4, body.length);
  return Uint8List.fromList([
    ...ascii.encode(_frameHead),
    ...header.buffer.asUint8List(),
    ...body,
    ...ascii.encode(_frameTail),
  ]);
}

/// Splits a byte stream into framed request/response bodies.
class UitestFrameReader {
  final _buffer = BytesBuilder(copy: false);
  var _closed = false;

  /// Whether [add] has been called after [close].
  bool get isClosed => _closed;

  /// Buffers [data]; returns every complete frame's (sessionId, body).
  List<(int, Uint8List)> add(List<int> data) {
    if (_closed) return const [];
    _buffer.add(data);
    final bytes = _buffer.takeBytes();
    final frames = <(int, Uint8List)>[];
    var offset = 0;
    final head = ascii.encode(_frameHead);
    final tail = ascii.encode(_frameTail);
    while (bytes.length - offset >= head.length + 8) {
      var start = -1;
      outer:
      for (var i = offset; i <= bytes.length - head.length; i++) {
        for (var j = 0; j < head.length; j++) {
          if (bytes[i + j] != head[j]) continue outer;
        }
        start = i;
        break;
      }
      if (start < 0) break;
      final sessionId = ByteData.sublistView(
        bytes,
        start + head.length,
      ).getUint32(0);
      final length = ByteData.sublistView(
        bytes,
        start + head.length + 4,
      ).getUint32(0);
      final end = start + head.length + 8 + length;
      if (bytes.length < end + tail.length) break;
      var tailOk = true;
      for (var j = 0; j < tail.length; j++) {
        if (bytes[end + j] != tail[j]) {
          tailOk = false;
          break;
        }
      }
      if (!tailOk) {
        offset = start + 1;
        continue;
      }
      frames.add((
        sessionId,
        Uint8List.fromList(
          bytes.sublist(start + head.length + 8, end),
        ),
      ));
      offset = end + tail.length;
    }
    if (offset > 0) {
      _buffer.add(bytes.sublist(offset));
    } else {
      _buffer.add(bytes);
    }
    return frames;
  }

  /// Stops accepting data.
  void close() => _closed = true;
}

/// Low-latency touch injection over the `uitest` agent's RPC socket.
///
/// `uitest uiInput` spawns a process per gesture (~300 ms), which makes
/// drags feel detached from the mouse. The daemon also accepts framed JSON
/// requests on an abstract socket — the protocol DevEco's tooling and the
/// hypium agent use — where a touch event round-trips in single-digit
/// milliseconds.
///
/// The agent (`agent.so`) is DevEco's and stays on the device; SimUtil never
/// bundles it. `start` pushes it from DevEco's mirroring jar when missing,
/// then runs a second `uitest start-daemon` (the screen-casting daemon of a
/// streaming session is a separate process and is left alone), forwards the
/// socket and connects.
abstract interface class UitestInputRpc {
  /// Creates a client for [deviceId]; nothing runs until [start].
  factory UitestInputRpc({
    required String deviceId,
    required HarmonyDeviceService service,
    UitestSocketFactory socketFactory,
  }) = _UitestInputRpc;

  /// The device input goes to.
  String get deviceId;

  /// Brings up the daemon, forward and connection.
  ///
  /// Returns false (and cleans up) when the agent is unavailable — DevEco
  /// Studio not installed, the daemon refusing to start — so callers can
  /// fall back to `uitest uiInput`.
  Future<bool> start();

  /// Whether the connection is up and requests are being answered.
  bool get isReady;

  /// Presses ([x], [y]) down.
  Future<void> touchDown(int x, int y);

  /// Moves the pressed pointer to ([x], [y]).
  Future<void> touchMove(int x, int y);

  /// Lifts the pointer at ([x], [y]).
  Future<void> touchUp(int x, int y);

  /// Closes the connection and removes the forward.
  Future<void> dispose();
}

class _UitestInputRpc implements UitestInputRpc {
  _UitestInputRpc({
    required this.deviceId,
    required HarmonyDeviceService service,
    UitestSocketFactory? socketFactory,
  }) : _service = service,
       _connect = socketFactory ?? Socket.connect;

  @override
  final String deviceId;

  @override
  bool get isReady => _ready && _socket != null;

  final HarmonyDeviceService _service;
  final UitestSocketFactory _connect;

  static const _socketWait = Duration(seconds: 10);
  static const _socketPoll = Duration(milliseconds: 250);
  static const _requestTimeout = Duration(seconds: 3);
  static const _connectTimeout = Duration(seconds: 5);

  final _reader = UitestFrameReader();
  final _pending = <int, Completer<Object?>>{};
  var _sessionId = 0x60000000 + Random().nextInt(0x1fffffff);
  Socket? _socket;
  int? _forwardedPort;
  String? _hdcKey;
  bool _ready = false;

  @override
  Future<bool> start() async {
    if (isReady) return true;
    try {
      _hdcKey = await _service.hdcKeyFor(deviceId);
      final key = _hdcKey!;
      if (!await _service.ensureUitestAgent(deviceId)) return false;
      if (!await _socketListens(key)) {
        await _startDaemon(key);
        final deadline = DateTime.now().add(_socketWait);
        while (!await _socketListens(key)) {
          if (DateTime.now().isAfter(deadline)) return false;
          await Future<void>.delayed(_socketPoll);
        }
      }
      var port = await _freePort();
      for (var attempt = 0; attempt < 3; attempt++) {
        // A forward left behind by an earlier run keeps its entry but no
        // listener; re-adding it makes hdc listen again.
        await _service.removeForwardPort(
          deviceId: key,
          localPort: port,
          remoteNode: _remoteNode,
        );
        if (await _service.forwardPort(
          deviceId: key,
          localPort: port,
          remoteNode: _remoteNode,
        )) {
          break;
        }
        port = await _freePort();
      }
      _forwardedPort = port;
      final socket = await _connect(
        InternetAddress.loopbackIPv4,
        port,
      ).timeout(_connectTimeout);
      socket.setOption(SocketOption.tcpNoDelay, true);
      _socket = socket;
      socket.listen(
        _onData,
        onError: (Object _) => _drop(),
        onDone: _drop,
        cancelOnError: true,
      );
      // A cheap side-effect-free call proves the agent answers: it creates
      // (or returns) the hypium driver.
      await _request(
        'callHypiumApi',
        {
          'api': 'Driver.create',
          'this': null,
          'args': const [],
          'message_type': 'hypium',
        },
      );
      _ready = true;
      return true;
    } catch (_) {
      await dispose();
      return false;
    }
  }

  /// Whether the daemon serves `@uitest_socket` right now.
  Future<bool> _socketListens(String key) async {
    final reply = await _service.shell(key, ['cat', '/proc/net/unix']);
    return reply.stdout.contains('@uitest_socket');
  }

  @override
  Future<void> touchDown(int x, int y) =>
      _gesture('touchDown', x, y);

  @override
  Future<void> touchMove(int x, int y) => _gesture('touchMove', x, y);

  @override
  Future<void> touchUp(int x, int y) => _gesture('touchUp', x, y);

  Future<void> _gesture(String api, int x, int y) async {
    await _request('Gestures', {'api': api, 'args': {'x': x, 'y': y}});
  }

  Future<Object?> _request(String method, Map<String, Object?> params) async {
    final socket = _socket;
    if (socket == null) throw StateError('uitest RPC is not connected');
    // Session id 1 makes the agent reply without the frame markers; every
    // other id gets a framed reply, so skip it while cycling.
    var sessionId = (_sessionId + 2) & 0xffffffff;
    if (sessionId == 1) sessionId = 3;
    _sessionId = sessionId;
    final completer = Completer<Object?>();
    _pending[sessionId] = completer;
    socket.add(
      encodeUitestFrame(
        sessionId,
        utf8.encode(
          jsonEncode({
            'module': _module,
            'method': method,
            'params': params,
          }),
        ),
      ),
    );
    final reply = await completer.future.timeout(_requestTimeout).onError((
      Object _,
      StackTrace _,
    ) {
      throw TimeoutException('uitest RPC did not answer $method');
    });
    _ready = true;
    return reply;
  }

  void _onData(List<int> data) {
    for (final (sessionId, body) in _reader.add(data)) {
      final completer = _pending.remove(sessionId);
      if (completer == null || completer.isCompleted) continue;
      try {
        final decoded = jsonDecode(utf8.decode(body));
        if (decoded is Map && decoded['exception'] != null) {
          completer.completeError(
            StateError('uitest RPC error: ${decoded['exception']}'),
          );
        } else {
          completer.complete(decoded is Map ? decoded['result'] : decoded);
        }
      } catch (error) {
        completer.completeError(error);
      }
    }
  }

  void _drop() {
    _ready = false;
    _socket = null;
    _reader.close();
    for (final completer in _pending.values) {
      if (!completer.isCompleted) {
        completer.completeError(
          StateError('uitest RPC connection closed'),
        );
      }
    }
    _pending.clear();
  }

  @override
  Future<void> dispose() async {
    _ready = false;
    final socket = _socket;
    _socket = null;
    _reader.close();
    for (final completer in _pending.values) {
      if (!completer.isCompleted) {
        completer.completeError(StateError('uitest RPC disposed'));
      }
    }
    _pending.clear();
    if (socket != null) {
      socket.destroy();
    }
    final port = _forwardedPort;
    final key = _hdcKey;
    _forwardedPort = null;
    if (port != null && key != null) {
      try {
        await _service.removeForwardPort(
          deviceId: key,
          localPort: port,
          remoteNode: _remoteNode,
        );
      } catch (_) {
        // The device may be gone already.
      }
    }
  }

  Future<int> _freePort() async {
    final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final port = server.port;
    await server.close();
    return port;
  }

  Future<void> _startDaemon(String key) async {
    await _service.shell(key, [
      'sh',
      '-c',
      'cd /data/local/tmp && /system/bin/uitest start-daemon singleness '
      '>/data/local/tmp/simutil-uitest.log 2>&1 &',
    ]);
  }
}
