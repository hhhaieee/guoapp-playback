import 'package:flutter/material.dart';

import '../../speech_subtitle.dart';

/// AI 实时识别字幕叠层。
///
/// 只在有识别文字时显示，位于画面底部；不拦截任何手势（IgnorePointer），
/// 不影响播放器原有的点击/滑动/双击交互。未开启或无文字时完全透明。
class SpeechSubtitleOverlay extends StatelessWidget {
  const SpeechSubtitleOverlay({super.key, this.bottom = 96});

  /// 距画面底部的距离。竖屏控制栏较高，横屏可传更小值。
  final double bottom;

  @override
  Widget build(BuildContext context) => ValueListenableBuilder<String>(
    valueListenable: SpeechSubtitle.instance.text,
    builder: (context, text, _) {
      if (text.isEmpty) return const SizedBox.shrink();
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
                text,
                textAlign: TextAlign.center,
                maxLines: 3,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(
                  color: Colors.white,
                  fontSize: 16,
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
  );
}
