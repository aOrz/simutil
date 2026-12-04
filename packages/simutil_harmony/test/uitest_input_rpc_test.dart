import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:simutil_core/simutil_core.dart';
import 'package:simutil_harmony/simutil_harmony.dart';
import 'package:test/test.dart';

/// The requests a fake agent received: method, params.
final _requests = <(String, Map<String, dynamic>)>[];

/// A local stand-in for the device's agent daemon: speaks the framed JSON
/// protocol on the forwarded port.
ServerSocket? _daemon;

/// A [HarmonyDeviceService] with only the calls the RPC client makes; the
/// agent is present and the daemon socket listed.
class _FakeService implements HarmonyDeviceService {
  final forwards = <(int, String)>[];
  final removedForwards = <(int, String)>[];
  var agentPresent = true;

  @override
  Future<String> hdcKeyFor(String deviceId) async => deviceId;

  @override
  Future<bool> ensureUitestAgent(String deviceId, {String? jarPath}) async =>
      agentPresent;

  @override
  Future<CommandResult> shell(String deviceId, List<String> command) async =>
      const CommandResult(
        stdout: '00000002 0 10000 1 1 1 @uitest_socket\n',
        stderr: '',
        exitCode: 0,
      );

  @override
  Future<bool> forwardPort({
    String? deviceId,
    required int localPort,
    required String remoteNode,
  }) async {
    forwards.add((localPort, remoteNode));
    _daemon = await _FakeDaemon.bind(InternetAddress.loopbackIPv4, localPort);
    return true;
  }

  @override
  Future<bool> removeForwardPort({
    String? deviceId,
    required int localPort,
    String? remoteNode,
  }) async {
    removedForwards.add((localPort, remoteNode ?? ''));
    return true;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnsupportedError('${invocation.memberName} is not faked');
}

/// Serves framed replies the way the agent does.
class _FakeDaemon {
  static final _sockets = <Socket>[];

  static Future<ServerSocket> bind(InternetAddress address, int port) {
    return ServerSocket.bind(address, port).then((server) {
      server.listen((socket) {
        _sockets.add(socket);
        var pending = Uint8List(0);
        socket.listen((data) {
          pending = Uint8List.fromList([
            ...pending,
            ...data as List<int>,
          ]);
          for (final (sessionId, body) in UitestFrameReader().add(pending)) {
            _requests.add(_decode(body));
            socket.add(
              encodeUitestFrame(
                sessionId,
                utf8.encode('{"result":null,"pts":0}'),
              ),
            );
          }
          pending = Uint8List(0);
        });
      });
      return server;
    });
  }

  /// Closes the listener and every accepted connection.
  static Future<void> close(ServerSocket server) async {
    for (final socket in _sockets) {
      try {
        await socket.close();
      } catch (_) {
        // The client may be gone already.
      }
    }
    _sockets.clear();
    await server.close();
  }

  static (String, Map<String, dynamic>) _decode(Uint8List body) {
    final decoded = jsonDecode(utf8.decode(body)) as Map<String, dynamic>;
    return (
      decoded['method'] as String,
      (decoded['params'] as Map).cast<String, dynamic>(),
    );
  }
}

UitestInputRpc _rpc(_FakeService service) => UitestInputRpc(
  deviceId: 'device',
  service: service,
);

void main() {
  tearDown(() async {
    final daemon = _daemon;
    _daemon = null;
    if (daemon != null) await _FakeDaemon.close(daemon);
    _requests.clear();
  });

  group('encodeUitestFrame', () {
    test('writes head, session id, length, body and tail', () {
      final head = utf8.encode('_uitestkit_rpc_message_head_');
      final tail = utf8.encode('_uitestkit_rpc_message_tail_');
      final frame = encodeUitestFrame(0x12345678, utf8.encode('{}'));
      expect(frame.sublist(0, head.length), head);
      expect(frame[head.length], 0x12);
      expect(frame[head.length + 1], 0x34);
      expect(frame[head.length + 2], 0x56);
      expect(frame[head.length + 3], 0x78);
      expect(frame[head.length + 4], 0);
      expect(frame[head.length + 5], 0);
      expect(frame[head.length + 6], 0);
      expect(frame[head.length + 7], 2);
      expect(frame[head.length + 8], '{'.codeUnitAt(0));
      expect(frame.sublist(frame.length - tail.length), tail);
      expect(frame.length, head.length + tail.length + 8 + 2);
    });
  });

  group('UitestFrameReader', () {
    test('parses frames that arrive in pieces', () {
      final reader = UitestFrameReader();
      final frame = encodeUitestFrame(7, utf8.encode('{"a":1}'));
      final first = reader.add(frame.sublist(0, 20));
      expect(first, isEmpty);
      final rest = reader.add(frame.sublist(20));
      expect(rest, hasLength(1));
      expect(rest.single.$1, 7);
      expect(utf8.decode(rest.single.$2), '{"a":1}');
    });

    test('skips junk between frames and keeps a partial tail', () {
      final reader = UitestFrameReader();
      final frame = encodeUitestFrame(9, utf8.encode('x'));
      final frames = reader.add([...utf8.encode('noise'), ...frame]);
      expect(frames, hasLength(1));
      expect(reader.add(utf8.encode('more')).length, 0);
      expect(frames.single.$1, 9);
    });
  });

  group('UitestInputRpc', () {
    test('starts, injects touches and removes the forward on dispose', () async {
      final service = _FakeService();
      final rpc = _rpc(service);
      addTearDown(rpc.dispose);
      expect(await rpc.start(), isTrue);
      expect(rpc.isReady, isTrue);

      await rpc.touchDown(660, 1500);
      await rpc.touchMove(660, 900);
      await rpc.touchUp(660, 900);

      expect(
        _requests.map((request) => (request.$1, request.$2['api'])),
        [
          ('callHypiumApi', 'Driver.create'),
          ('Gestures', 'touchDown'),
          ('Gestures', 'touchMove'),
          ('Gestures', 'touchUp'),
        ],
      );
      expect(
        _requests[1].$2['args'],
        {'x': 660, 'y': 1500},
      );
      expect(
        service.forwards.single.$2,
        'localabstract:uitest_socket',
      );

      await rpc.dispose();
      expect(rpc.isReady, isFalse);
      expect(service.removedForwards, isNotEmpty);
    });

    test('reports unavailable when the agent cannot be pushed', () async {
      final service = _FakeService()..agentPresent = false;
      final rpc = _rpc(service);
      expect(await rpc.start(), isFalse);
      expect(rpc.isReady, isFalse);
      expect(service.forwards, isEmpty);
    });

    test('a dropped connection clears readiness', () async {
      final service = _FakeService();
      final rpc = _rpc(service);
      addTearDown(rpc.dispose);
      expect(await rpc.start(), isTrue);
      final daemon = _daemon;
      if (daemon != null) await _FakeDaemon.close(daemon);
      for (var i = 0; i < 20 && rpc.isReady; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      expect(rpc.isReady, isFalse);
    });
  });
}
