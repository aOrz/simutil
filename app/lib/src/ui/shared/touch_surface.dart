import 'dart:async';

import 'package:flutter/widgets.dart';
import 'package:simutil_app/src/ui/shared/local_touch_dot.dart';
import 'package:simutil_app/src/ui/shared/session_view.dart';
import 'package:simutil_app/src/ui/shared/touch_dot.dart';
import 'package:simutil_core/simutil_core.dart';

/// The session's video with pointer input normalized to the video bounds.
/// Callers size it to the video's aspect ratio.
///
/// The pointer's own dot shows immediately — the streamed frames lag behind
/// the device by a few frames, so without it a tap feels ignored.
class TouchSurface extends StatefulWidget {
  const TouchSurface({super.key, required this.session});

  final DeviceSession session;

  @override
  State<TouchSurface> createState() => _TouchSurfaceState();
}

class _TouchSurfaceState extends State<TouchSurface> {
  Offset? _pointer;
  Timer? _hideDot;

  @override
  void dispose() {
    _hideDot?.cancel();
    super.dispose();
  }

  void _send(TouchPhase phase, Offset p, Size surface) {
    // Normalized for the dot, exact for the session.
    final normalized = Offset(
      p.dx / surface.width,
      p.dy / surface.height,
    );
    setState(() => _pointer = normalized);
    if (phase == TouchPhase.up) {
      // A tap's down and up are a few frames apart on the stream; hold the
      // dot long enough to see.
      _hideDot?.cancel();
      _hideDot = Timer(const Duration(milliseconds: 350), () {
        if (mounted) setState(() => _pointer = null);
      });
    }
    widget.session.touch(phase, normalized.dx, normalized.dy);
  }

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, constraints) {
        final surface = Size(constraints.maxWidth, constraints.maxHeight);
        void send(TouchPhase phase, Offset p) => _send(phase, p, surface);
        return Listener(
          onPointerDown: (e) => send(TouchPhase.down, e.localPosition),
          onPointerMove: (e) => send(TouchPhase.move, e.localPosition),
          onPointerUp: (e) => send(TouchPhase.up, e.localPosition),
          child: Stack(
            children: [
              RepaintBoundary(child: SessionView(session: widget.session)),
              Positioned.fill(
                child: TouchDot(deviceId: widget.session.deviceId),
              ),
              Positioned.fill(
                child: LocalTouchDot(
                  position: _pointer,
                  visible: _pointer != null,
                ),
              ),
            ],
          ),
        );
      },
    );
  }
}
