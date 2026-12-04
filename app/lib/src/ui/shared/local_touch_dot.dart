import 'package:flutter/widgets.dart';
import 'package:simutil_app/src/ui/design/tokens.dart';

/// A dot where this machine's pointer is touching the streamed screen: it
/// appears the moment the pointer goes down — before the device echoes the
/// touch back — follows the pointer while it moves, and fades shortly after
/// it lifts so a quick tap is still visible.
///
/// `TouchSurface` drives it; agent touches are shown by [TouchDot] instead.
class LocalTouchDot extends StatelessWidget {
  const LocalTouchDot({
    super.key,
    required this.position,
    required this.visible,
  });

  /// The pointer's last position, normalized to the video bounds.
  final Offset? position;

  /// Whether the dot is shown at all.
  final bool visible;

  @override
  Widget build(BuildContext context) {
    final at = position;
    if (at == null) return const SizedBox.shrink();
    final accent = SimuTokens.of(context).accent;
    const size = 14.0;
    return IgnorePointer(
      child: LayoutBuilder(
        builder: (context, box) => Stack(
          clipBehavior: Clip.none,
          children: [
            Positioned(
              left: at.dx * box.maxWidth - size / 2,
              top: at.dy * box.maxHeight - size / 2,
              child: AnimatedOpacity(
                opacity: visible ? 1 : 0,
                duration: Duration(milliseconds: visible ? 0 : 250),
                child: Container(
                  width: size,
                  height: size,
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    color: accent.withValues(alpha: 0.7),
                    border: Border.all(color: const Color(0xFFFFFFFF)),
                    boxShadow: const [
                      BoxShadow(color: Color(0x66000000), blurRadius: 4),
                    ],
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
