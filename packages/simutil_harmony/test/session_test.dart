import 'dart:io';
import 'dart:typed_data';

import 'package:simutil_core/simutil_core.dart';
import 'package:simutil_harmony/simutil_harmony.dart';
import 'package:test/test.dart';

/// A [HarmonyDeviceService] with only the calls the input path makes.
class _FakeService implements HarmonyDeviceService {
  _FakeService({this.size = (2, 2)});

  final (int, int) size;
  final taps = <(int, int)>[];
  final swipes = <(int, int, int, int)>[];
  final keys = <String>[];
  final texts = <String>[];

  @override
  Future<String> hdcKeyFor(String deviceId) async => deviceId;

  @override
  Future<(int, int)> screenSize(String deviceId) async => size;

  @override
  Future<CommandResult> shell(String deviceId, List<String> command) async =>
      const CommandResult(stdout: '', stderr: '', exitCode: 0);

  @override
  Future<void> tap(String deviceId, int x, int y) async => taps.add((x, y));

  @override
  Future<void> swipe(
    String deviceId, {
    required int fromX,
    required int fromY,
    required int toX,
    required int toY,
  }) async => swipes.add((fromX, fromY, toX, toY));

  @override
  Future<void> keyEvent(String deviceId, String key) async => keys.add(key);

  @override
  Future<void> inputText(String deviceId, String text) async => texts.add(text);

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnsupportedError('${invocation.memberName} is not faked');
}

/// The shared input plumbing without touching a device.
class _TestSession extends HarmonySessionBase {
  _TestSession(HarmonyDeviceService service)
    : super(deviceId: 'device', service: service);

  @override
  Future<void> start() async {}

  @override
  Future<void> stop() async => markStopped();
}

List<int> _varint(int value) {
  final bytes = <int>[];
  while (value >= 0x80) {
    bytes.add((value & 0x7f) | 0x80);
    value >>= 7;
  }
  bytes.add(value);
  return bytes;
}

List<int> _bytesField(int number, List<int> payload) => [
  ..._varint((number << 3) | 2),
  ..._varint(payload.length),
  ...payload,
];

List<int> _intField(int number, int value) => [
  ..._varint(number << 3),
  ..._varint(value),
];

List<int> _paramBytes(List<int> bytes) => _bytesField(5, bytes);

/// A `ReplyMessage` with the payload map entries the daemon sends.
Uint8List _reply({
  int replyType = 0,
  int? flags,
  int? pts,
  int? length,
  List<int>? data,
}) {
  final message = <int>[
    if (replyType != 0) ..._intField(2, replyType),
    if (data != null)
      ..._bytesField(
        3,
        _bytesField(1, 'data'.codeUnits) + _bytesField(2, _paramBytes(data)),
      ),
    if (flags != null)
      ..._bytesField(
        3,
        _bytesField(1, 'flags'.codeUnits) + _bytesField(2, _intField(1, flags)),
      ),
    if (pts != null)
      ..._bytesField(
        3,
        _bytesField(1, 'pts'.codeUnits) + _bytesField(2, _intField(1, pts)),
      ),
    if (length != null)
      ..._bytesField(
        3,
        _bytesField(1, 'len'.codeUnits) + _bytesField(2, _intField(1, length)),
      ),
  ];
  return Uint8List.fromList(message);
}

void main() {
  group('parseSharedFrameHeader', () {
    Uint8List header({
      int magic = sharedFrameMagic,
      int ready = 1,
      int index = 7,
      int width = 2,
      int height = 3,
      int? payload,
    }) {
      final data = ByteData(sharedFrameHeaderSize)
        ..setUint32(0, magic, Endian.host)
        ..setUint32(4, ready, Endian.host)
        ..setUint64(8, index, Endian.host)
        ..setUint64(16, 1234, Endian.host)
        ..setUint32(24, width, Endian.host)
        ..setUint32(28, height, Endian.host)
        ..setUint32(40, payload ?? width * height * 4, Endian.host);
      return data.buffer.asUint8List();
    }

    test('reads the emulator header', () {
      expect(parseSharedFrameHeader(header()), (
        index: 7,
        timestampMicros: 1234,
        width: 2,
        height: 3,
        payloadSize: 24,
      ));
    });

    test('rejects a frame being written and foreign segments', () {
      expect(parseSharedFrameHeader(header(ready: 0)), isNull);
      expect(parseSharedFrameHeader(header(magic: 0)), isNull);
      expect(parseSharedFrameHeader(header(payload: 23)), isNull);
      expect(parseSharedFrameHeader(Uint8List(8)), isNull);
    });
  });

  group('writeRgbaAsRgb', () {
    test('drops alpha and keeps pixels in order', () {
      final rgba = Uint8List.fromList([
        1, 2, 3, 255, 4, 5, 6, 255, //
        7, 8, 9, 0, 10, 11, 12, 128,
      ]);
      final rgb = Uint8List(2 * 2 * 3);
      writeRgbaAsRgb(
        rgba: rgba,
        sourceWidth: 2,
        sourceHeight: 2,
        rgb: rgb,
        width: 2,
        height: 2,
      );
      expect(rgb, [1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12]);
    });

    test('nearest-neighbour sampling picks the top-left pixel', () {
      final rgba = Uint8List.fromList([
        1, 2, 3, 255, 4, 5, 6, 255, //
        7, 8, 9, 255, 10, 11, 12, 255,
      ]);
      final rgb = Uint8List(3);
      writeRgbaAsRgb(
        rgba: rgba,
        sourceWidth: 2,
        sourceHeight: 2,
        rgb: rgb,
        width: 1,
        height: 1,
      );
      expect(rgb, [1, 2, 3]);
    });
  });

  group('RgbFrameFile', () {
    test('writes RGB into the existing file without truncating it', () async {
      final temp = await Directory.systemTemp.createTemp('simutil_rgb_');
      addTearDown(() => temp.delete(recursive: true));
      final file = File('${temp.path}/frames')
        ..writeAsBytesSync(List.filled(12, 0));

      final mapped = RgbFrameFile.open(file.path, 12)!;
      final rgba = Uint8List.fromList(List.filled(16, 200));
      writeRgbaAsRgb(
        rgba: rgba,
        sourceWidth: 2,
        sourceHeight: 2,
        rgb: mapped.bytes,
        width: 2,
        height: 2,
      );
      mapped.close();

      expect(await file.readAsBytes(), List.filled(12, 200));
      expect(await file.length(), 12);
    });
  });

  group('parseHarmonyReply', () {
    test('reads the payload map', () {
      final reply = parseHarmonyReply(
        _reply(flags: 2, pts: 1796349614729, length: 4, data: [0, 0, 0, 1]),
      );
      expect(reply.flags, 2);
      expect(reply.pts, 1796349614729);
      expect(reply.length, 4);
      expect(reply.data, [0, 0, 0, 1]);
      expect(reply.replyType, 0);
    });

    test('ignores unknown fields', () {
      final bytes = Uint8List.fromList([
        ..._bytesField(1, 'legacy'.codeUnits),
        ..._intField(2, 3),
        ..._intField(9, 1),
      ]);
      final reply = parseHarmonyReply(bytes);
      expect(reply.replyType, 3);
      expect(reply.data, isNull);
    });
  });

  group('HarmonyVideoAssembler', () {
    test('prefixes SPS/PPS to key frames and passes deltas through', () {
      final assembler = HarmonyVideoAssembler();
      final config = Uint8List.fromList([0, 0, 0, 1, 0x67]);
      final key = Uint8List.fromList([0, 0, 0, 1, 0x65]);
      final delta = Uint8List.fromList([0, 0, 0, 1, 0x61]);

      expect(
        assembler.add((
          replyType: 0,
          data: config,
          flags: harmonyConfigFlag,
          pts: 0,
          length: config.length,
        )),
        isNull,
      );
      expect(
        assembler.add((
          replyType: 0,
          data: key,
          flags: harmonyKeyFrameFlag,
          pts: 0,
          length: key.length,
        )),
        [...config, ...key],
      );
      expect(
        assembler.add((
          replyType: 0,
          data: delta,
          flags: 0,
          pts: 0,
          length: delta.length,
        )),
        delta,
      );
    });
  });

  group('harmonyFrameSegmentName', () {
    test('uses the emulator hdc port', () {
      expect(harmonyFrameSegmentName('127.0.0.1:5555'), '/emu-shm-frame-5555');
      expect(harmonyFrameSegmentName('5557'), '/emu-shm-frame-5557');
    });
  });

  group('HarmonySessionBase', () {
    test('taps on release and swipes when the pointer moved', () async {
      final service = _FakeService(size: (100, 200));
      _TestSession(service)
        ..width = 100
        ..height = 200
        ..touch(TouchPhase.down, 0.1, 0.2)
        ..touch(TouchPhase.up, 0.1, 0.2)
        ..touch(TouchPhase.down, 0.1, 0.2)
        ..touch(TouchPhase.move, 0.5, 0.6)
        ..touch(TouchPhase.up, 0.5, 0.6)
        ..press(DeviceButton.back)
        ..typeText('hi');
      await pumpEventQueue();

      expect(service.taps, [(10, 40)]);
      expect(service.swipes, [(10, 40, 50, 120)]);
      expect(service.keys, ['back']);
      expect(service.texts, ['hi']);
    });

    test('recording is not supported', () {
      final session = _TestSession(_FakeService());
      expect(session.isRecording, isFalse);
      expect(
        () => session.startRecording('/tmp/x.mp4'),
        throwsUnsupportedError,
      );
    });
  });
}
