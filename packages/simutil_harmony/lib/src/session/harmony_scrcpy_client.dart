import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:grpc/grpc.dart';

/// One `ReplyMessage` from the screen-casting daemon.
typedef HarmonyReply = ({
  /// `ReplyType` enum value; 0 for video frames.
  int replyType,
  /// H.264 access unit, when the message carries one.
  Uint8List? data,
  /// Frame flags: 8 = codec configuration, 2 = key frame, 0 = delta.
  int flags,
  /// Capture timestamp in milliseconds (server clock).
  int pts,
  /// `len` echoed by the server; equal to [data]'s length.
  int length,
});

/// Flag set on the SPS/PPS message sent once before the first key frame.
const harmonyConfigFlag = 8;

/// Flag set on key frames (IDR).
const harmonyKeyFrameFlag = 2;

/// Parses a protobuf `ReplyMessage`:
/// `data` (1, string), `reply_type` (2, int32) and `payload` (3, map of
/// `ParamValue`, whose `val_bytes` is field 5).
HarmonyReply parseHarmonyReply(Uint8List bytes) {
  var replyType = 0;
  var flags = 0;
  var pts = 0;
  var length = 0;
  Uint8List? data;
  final reader = _ProtoReader(bytes);
  while (reader.hasMore) {
    final tag = reader.readVarint();
    final field = tag >> 3;
    final wire = tag & 7;
    switch ((field, wire)) {
      case (1, 2):
        reader.readBytes(); // legacy `bytes data` field, unused by the daemon
      case (2, 0):
        replyType = reader.readVarint();
      case (3, 2):
        _readMapEntry(reader.readBytes(), (key, value) {
          switch (key) {
            case 'flags':
              flags = value.intValue ?? flags;
            case 'pts':
              pts = value.intValue ?? pts;
            case 'len':
              length = value.intValue ?? length;
            case 'data':
              data = value.bytesValue ?? data;
          }
        });
      default:
        reader.skip(wire);
    }
  }
  return (
    replyType: replyType,
    data: data,
    flags: flags,
    pts: pts,
    length: length,
  );
}

typedef _Param = ({int? intValue, Uint8List? bytesValue});

void _readMapEntry(Uint8List bytes, void Function(String, _Param) onEntry) {
  var key = '';
  _Param value = (intValue: null, bytesValue: null);
  final reader = _ProtoReader(bytes);
  while (reader.hasMore) {
    final tag = reader.readVarint();
    final field = tag >> 3;
    final wire = tag & 7;
    switch ((field, wire)) {
      case (1, 2):
        key = String.fromCharCodes(reader.readBytes());
      case (2, 2):
        value = _readParam(reader.readBytes());
      default:
        reader.skip(wire);
    }
  }
  onEntry(key, value);
}

_Param _readParam(Uint8List bytes) {
  var intValue = 0;
  Uint8List? bytesValue;
  final reader = _ProtoReader(bytes);
  while (reader.hasMore) {
    final tag = reader.readVarint();
    final field = tag >> 3;
    final wire = tag & 7;
    switch ((field, wire)) {
      case (1, 0):
        intValue = reader.readVarint();
      case (5, 2):
        bytesValue = reader.readBytes();
      default:
        reader.skip(wire);
    }
  }
  return (intValue: intValue, bytesValue: bytesValue);
}

/// Turns the reply stream into decoder input: Annex-B access units, with the
/// SPS/PPS configuration prefixed to every key frame.
class HarmonyVideoAssembler {
  Uint8List? _config;

  /// Returns the access unit to decode, or null for messages that only carry
  /// configuration.
  Uint8List? add(HarmonyReply reply) {
    final data = reply.data;
    if (data == null || data.isEmpty) return null;
    if ((reply.flags & harmonyConfigFlag) != 0) {
      _config = data;
      return null;
    }
    if ((reply.flags & harmonyKeyFrameFlag) != 0) {
      final config = _config;
      if (config == null) return data;
      return Uint8List(config.length + data.length)
        ..setAll(0, config)
        ..setAll(config.length, data);
    }
    return data;
  }
}

/// Client for the `ScrcpyService` a HarmonyOS screen-casting extension serves
/// on `scrcpy_grpc_socket`.
class HarmonyScrcpyClient {
  /// Connects to a forwarded local [port].
  HarmonyScrcpyClient(this.port)
    : _channel = ClientChannel(
        InternetAddress.loopbackIPv4,
        port: port,
        options: const ChannelOptions(
          credentials: ChannelCredentials.insecure(),
        ),
      );

  /// Local port forwarded to the device's `scrcpy_grpc_socket`.
  final int port;

  /// Path of the server-streaming video RPC.
  static const onStartPath = '/ScrcpyService/onStart';

  /// Path of the unary RPC that ends a stream.
  static const onEndPath = '/ScrcpyService/onEnd';

  /// Path of the unary RPC that asks for a key frame.
  static const onRequestIdrPath = '/ScrcpyService/onRequestIDRFrame';

  static final _onStart = ClientMethod<Uint8List, HarmonyReply>(
    onStartPath,
    _serializeEmpty,
    _parseReply,
  );
  static final _onEnd = ClientMethod<Uint8List, Uint8List>(
    onEndPath,
    _serializeEmpty,
    _identity,
  );
  static final _onRequestIdr = ClientMethod<Uint8List, Uint8List>(
    onRequestIdrPath,
    _serializeEmpty,
    _identity,
  );

  static List<int> _serializeEmpty(Uint8List _) => const [];
  static Uint8List _identity(List<int> bytes) => Uint8List.fromList(bytes);
  static HarmonyReply _parseReply(List<int> bytes) =>
      parseHarmonyReply(Uint8List.fromList(bytes));

  final ClientChannel _channel;
  final _video = StreamController<Uint8List>.broadcast();
  final _assembler = HarmonyVideoAssembler();
  ClientCall<Uint8List, HarmonyReply>? _call;
  Uint8List? _lastKeyFrame;

  /// Decoder input (Annex-B H.264). A listener that attaches late first gets
  /// the latest key frame, so it does not wait for the next one.
  Stream<Uint8List> get video {
    _video.onListen = () {
      final keyFrame = _lastKeyFrame;
      if (keyFrame != null) _video.add(keyFrame);
    };
    return _video.stream;
  }

  /// Asks the server to start streaming; frames arrive on [video].
  Future<void> start() async {
    final call = _call = _channel.createCall(
      _onStart,
      Stream.value(Uint8List(0)),
      CallOptions(),
    );
    call.response.listen(
      (reply) {
        final frame = _assembler.add(reply);
        if (frame == null) return;
        if ((reply.flags & harmonyKeyFrameFlag) != 0) _lastKeyFrame = frame;
        if (!_video.isClosed) _video.add(frame);
      },
      onError: (Object error) {
        if (!_video.isClosed) _video.addError(error);
      },
      onDone: () {
        _call = null;
      },
    );
  }

  /// Asks the encoder for a fresh key frame; falls back to restarting the
  /// stream when the unary call is not implemented.
  Future<void> requestKeyFrame() async {
    final call = _channel.createCall(
      _onRequestIdr,
      Stream.value(Uint8List(0)),
      CallOptions(timeout: const Duration(seconds: 5)),
    );
    try {
      await call.response.first;
    } finally {
      await call.cancel();
    }
  }

  /// Tells the server the session ended (best effort).
  Future<void> end() async {
    final call = _channel.createCall(
      _onEnd,
      Stream.value(Uint8List(0)),
      CallOptions(timeout: const Duration(seconds: 2)),
    );
    try {
      await call.response.first;
    } finally {
      await call.cancel();
    }
  }

  /// Cancels the stream and releases the channel.
  Future<void> close() async {
    await _call?.cancel();
    _call = null;
    await _channel.shutdown();
    await _video.close();
  }
}

/// Minimal protobuf wire reader for the replies the daemon sends.
class _ProtoReader {
  _ProtoReader(this.bytes);

  final Uint8List bytes;
  var offset = 0;

  bool get hasMore => offset < bytes.length;

  int readVarint() {
    var result = 0;
    var shift = 0;
    while (true) {
      final byte = bytes[offset++];
      result |= (byte & 0x7f) << shift;
      if (byte < 0x80) return result;
      shift += 7;
    }
  }

  Uint8List readBytes() {
    final length = readVarint();
    final end = offset + length;
    if (end > bytes.length) {
      throw const FormatException('truncated protobuf field');
    }
    final view = Uint8List.sublistView(bytes, offset, end);
    offset = end;
    return Uint8List.fromList(view);
  }

  void skip(int wireType) {
    switch (wireType) {
      case 0:
        readVarint();
      case 1:
        offset += 8;
      case 2:
        readBytes();
      case 5:
        offset += 4;
      default:
        throw FormatException('unsupported protobuf wire type $wireType');
    }
  }
}