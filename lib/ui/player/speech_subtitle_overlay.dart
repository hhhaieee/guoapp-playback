import 'package:flutter/material.dart';

import '../../speech_subtitle.dart';

/// AI 实时识别字幕叠层。
///
/// 有识别文字时显示在画面底部；仅在开启字幕但识别失败时，显示一条简短提示，
/// 便于判断是否生效。始终 IgnorePointer，不拦截任何播放器手势。
class SpeechSubtitleOverlay extends StatelessWidget {
  const SpeechSubtitleOverlay({super.key, this.bottom = 96});

  /// 距画面底部的距离。竖屏控制栏较高，横屏可传更小值。
  final double bottom;

  @override
  Widget build(BuildContext context) => ValueListenableBuilder<String>(
    valueListenable: SpeechSubtitle.instance.text,
    builder: (context, text, _) => ValueListenableBuilder<String>(
      valueListenable: SpeechSubtitle.instance.note,
      builder: (context, note, _) {
        final label = text.isNotEmpty ? text : note;
        if (label.isEmpty) return const SizedBox.shrink();
        final failure = text.isEmpty;
        return Positioned(
          left: 0,
          right: 0,
          bottom: bottom,
          child: IgnorePointer(
            child: Center(
              child: Container(
                constraints: const BoxConstraints(maxWidth: 560),
                padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
                decoration: BoxDecoration(
                  color: const Color(0xB3000000),
                  borderRadius: BorderRadius.circular(8),
                ),
                child: Text(
                  label,
                  textAlign: TextAlign.center,
                  maxLines: 3,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    color: failure ? const Color(0xFFFFCC80) : Colors.white,
                    fontSize: failure ? 13 : 16,
                    height: 1.35,
                    fontWeight: FontWeight.w500,
                    shadows: const [
                      Shadow(
                        offset: Offset(0, 1),
                        blurRadius: 3,
                        color: Colors.black,
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        );
      },
    ),
  );
}
