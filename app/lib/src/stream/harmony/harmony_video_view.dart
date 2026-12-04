import 'dart:async';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter/widgets.dart';
import 'package:simutil_core/simutil_core.dart';
import 'package:simutil_h264/simutil_h264.dart';
import 'package:simutil_harmony/simutil_harmony.dart';

import 'package:simutil_app/src/stream/stream_fps.dart';

/// Shows a [HarmonyEmulatorSession]'s shared-memory frames on a texture.
///
/// The emulator publishes RGBA frames; the session scales and converts each
/// new frame into the RGB888 shared file this view maps through
/// `SharedFrameTexture`, the same path Android emulators use.
class HarmonyEmulatorVideoView extends StatefulWidget {
  /// Shows [session]'s screen.
  const HarmonyEmulatorVideoView({super.key, required this.session});

  /// The session whose screen is shown.
  final HarmonyEmulatorSession session;

  @override
  State<HarmonyEmulatorVideoView> createState() =>
      _HarmonyEmulatorVideoViewState();
}

class _HarmonyEmulatorVideoViewState extends State<HarmonyEmulatorVideoView> {
  SharedFrameTexture? _texture;
  StreamSubscription<HarmonyFrame>? _frames;
  Timer? _resize;
  bool _disposed = false;

  (int, int)? _requested;
  (int, int)? _wanted;

  static const _settle = Duration(milliseconds: 150);

  void _want(Size size, double pixelRatio) {
    final live = widget.session.status;
    if (live is! SessionLive || size.isEmpty) return;
    final wanted = (
      min((size.width * pixelRatio).round(), live.width),
      min((size.height * pixelRatio).round(), live.height),
    );
    if (wanted == _wanted) return;
    _wanted = wanted;
    _resize?.cancel();
    _resize = Timer(_requested == null ? Duration.zero : _settle, _request);
  }

  Future<void> _request() async {
    final wanted = _wanted;
    if (wanted == null || wanted == _requested || _disposed) return;
    _requested = wanted;
    final (width, height) = wanted;
    await _frames?.cancel();
    _frames = null;
    final capacity = width * height * 3;
    var texture = _texture;
    try {
      if (texture == null) {
        texture = await SharedFrameTexture.create(capacity);
        if (_disposed) return unawaited(texture.dispose());
        setFrameCounter(widget.session, texture.framesShown);
        setState(() => _texture = texture);
      } else {
        await texture.resize(capacity);
      }
    } catch (_) {
      _requested = null;
      return;
    }
    if (_disposed || _requested != wanted) return;
    _frames = widget.session
        .frames(path: texture.path, width: width, height: height)
        .listen(
          (frame) => texture!.present(frame.width, frame.height),
          onError: (Object _) {},
        );
  }

  @override
  void dispose() {
    _disposed = true;
    _resize?.cancel();
    unawaited(_frames?.cancel());
    if (_texture case final texture?) {
      removeFrameCounter(widget.session, texture.framesShown);
      unawaited(texture.dispose());
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final pixelRatio = MediaQuery.devicePixelRatioOf(context);
    return LayoutBuilder(
      builder: (context, constraints) {
        _want(constraints.biggest, pixelRatio);
        return switch (_texture) {
          final texture? => Texture(
            textureId: texture.textureId,
            filterQuality: FilterQuality.low,
          ),
          null => const ColoredBox(color: Color(0xFF000000)),
        };
      },
    );
  }
}

/// Decodes a [HarmonyDeviceSession]'s H.264 feed into a texture.
///
/// The frame format is the same as scrcpy's (Annex-B access units, key
/// frames prefixed with SPS/PPS), so it reuses [H264Decoder].
class HarmonyDeviceVideoView extends StatefulWidget {
  /// Shows [session]'s screen.
  const HarmonyDeviceVideoView({super.key, required this.session});

  /// The session whose video is decoded.
  final HarmonyDeviceSession session;

  @override
  State<HarmonyDeviceVideoView> createState() => _HarmonyDeviceVideoViewState();
}

class _HarmonyDeviceVideoViewState extends State<HarmonyDeviceVideoView> {
  H264Decoder? _decoder;
  StreamSubscription<Uint8List>? _video;

  @override
  void initState() {
    super.initState();
    _open();
  }

  Future<void> _open() async {
    final decoder = await H264Decoder.create();
    if (!mounted) return unawaited(decoder.dispose());
    setState(() => _decoder = decoder);
    setFrameCounter(widget.session, decoder.framesShown);
    _video = widget.session.video.listen(
      (frame) =>
          decoder.decode(frame, onKeyFrameNeeded: widget.session.requestKeyFrame),
    );
  }

  @override
  void dispose() {
    removeFrameCounter(widget.session, _decoder?.framesShown ?? () async => 0);
    unawaited(_video?.cancel());
    _decoder?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => switch (_decoder) {
    final decoder? => Texture(
      textureId: decoder.textureId,
      filterQuality: FilterQuality.low,
    ),
    null => const ColoredBox(color: Color(0xFF000000)),
  };
}
