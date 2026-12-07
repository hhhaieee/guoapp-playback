import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';

import '../../subtitle_controller.dart';

/// AI 生成字幕的显示层。
///
/// - 按播放进度在 cues 里二分查找当前字幕（Ticker 每帧读位置）；
/// - 单指拖动改位置、双指捏合改字号、双击开关、长按弹样式面板；
/// - 位置用相对坐标（0~1），横竖屏切换不跑位。
///
/// 只在气泡区域接收手势，空白处不拦截播放器操作。
class SubtitleOverlay extends StatefulWidget {
  const SubtitleOverlay({
    super.key,
    required this.positionProvider,
    this.bottomInset = 0,
  });

  /// 返回当前播放秒数。
  final double Function() positionProvider;

  /// 距画面底部的安全距离（避开控制条）。
  final double bottomInset;

  @override
  State<SubtitleOverlay> createState() => _SubtitleOverlayState();
}

class _SubtitleOverlayState extends State<SubtitleOverlay>
    with SingleTickerProviderStateMixin {
  late final Ticker _ticker = createTicker(_tick);
  final ValueNotifier<String> _text = ValueNotifier<String>('');
  double _lastScale = 1;

  @override
  void initState() {
    super.initState();
    SubtitleController.instance.loadStyle();
    _ticker.start();
  }

  @override
  void dispose() {
    _ticker.dispose();
    _text.dispose();
    super.dispose();
  }

  void _tick([Object? _]) {
    final c = SubtitleController.instance;
    final style = c.style.value;
    final next = style.enabled ? c.textAt(widget.positionProvider()) : '';
    if (next != _text.value) _text.value = next;
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: Listenable.merge([
        SubtitleController.instance,
        SubtitleController.instance.style,
        SubtitleController.instance.progressText,
        SubtitleController.instance.state,
        SubtitleController.instance.note,
        _text,
      ]),
      builder: (context, _) {
        final c = SubtitleController.instance;
        final style = c.style.value;
        final text = _text.value;
        final hasCues = c.cues.isNotEmpty;
        final active = hasCues && text.isNotEmpty;
        final tip = _tipOf(c);

        if (!active && tip.isEmpty) return const SizedBox.shrink();

        final bubble =
            active ? _bubble(context, text, style) : _tipBubble(context, tip);

        return LayoutBuilder(
          builder: (context, constraints) {
            final w = constraints.maxWidth;
            final h = constraints.maxHeight;
            final dx = (style.positionX.clamp(0.0, 1.0)) * w;
            final dy = (style.positionY.clamp(0.0, 1.0)) * h;
            return Stack(
              fit: StackFit.expand,
              children: [
                Positioned(
                  left: dx,
                  top: dy - widget.bottomInset,
                  child: Transform.translate(
                    offset: const Offset(-0.5, -0.5),
                    child: _gestureArea(context, bubble, style),
                  ),
                ),
              ],
            );
          },
        );
      },
    );
  }

  String _tipOf(SubtitleController c) {
    if (c.state.value == 'working') return c.progressText.value;
    if (c.state.value == 'failed') return c.note.value;
    if (c.note.value.isNotEmpty) return c.note.value;
    // 有字幕但当前时间点无命中：不显示提示，保持画面干净。
    return '';
  }

  Widget _gestureArea(BuildContext context, Widget child, SubtitleStyle style) {
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: () {
        if (SubtitleController.instance.cues.isEmpty) return;
        SubtitleController.instance.saveStyle(
          style.copyWith(enabled: !style.enabled),
        );
      },
      onLongPress: () => _showStylePanel(context),
      onScaleStart: (details) {
        _lastScale = 1;
      },
      onScaleUpdate: (details) {
        final c = SubtitleController.instance;
        if (details.pointerCount >= 2) {
          // 双指捏合改字号：details.scale 相对本次手势起点。
          final factor = details.scale / _lastScale;
          if ((factor - 1).abs() > 0.02) {
            final next = (c.style.value.fontSize * factor).clamp(11.0, 34.0);
            c.saveStyle(c.style.value.copyWith(fontSize: next));
            _lastScale = details.scale;
          }
          return;
        }
        // 单指拖动改相对坐标：用整屏尺寸换算，避免气泡自身尺寸导致拖动过快。
        final size = MediaQuery.sizeOf(context);
        if (size.width <= 0 || size.height <= 0) return;
        final dx =
            (c.style.value.positionX + details.focalPointDelta.dx / size.width)
                .clamp(0.02, 0.98);
        final dy =
            (c.style.value.positionY + details.focalPointDelta.dy / size.height)
                .clamp(0.05, 0.95);
        c.saveStyle(c.style.value.copyWith(positionX: dx, positionY: dy));
      },
      child: child,
    );
  }

  Widget _bubble(BuildContext context, String text, SubtitleStyle style) {
    final lines = text.split('\n');
    final primary = lines.isNotEmpty ? lines.first : '';
    final secondary = lines.length > 1 ? lines.sublist(1).join('\n') : '';
    final bg = Color.fromRGBO(0, 0, 0, style.backgroundOpacity);
    return Container(
      constraints: const BoxConstraints(maxWidth: 560),
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 7),
      decoration: BoxDecoration(
        color: bg,
        borderRadius: BorderRadius.circular(8),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(
            primary,
            textAlign: TextAlign.center,
            style: TextStyle(
              color: Color.fromRGBO(255, 255, 255, style.opacity),
              fontSize: style.fontSize,
              height: 1.35,
              fontWeight: FontWeight.w500,
              shadows: const [
                Shadow(
                    offset: Offset(0, 1), blurRadius: 3, color: Colors.black),
              ],
            ),
          ),
          if (secondary.isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(top: 3),
              child: Text(
                secondary,
                textAlign: TextAlign.center,
                style: TextStyle(
                  color: Color.fromRGBO(240, 240, 240, style.opacity),
                  fontSize: style.fontSize * 0.8,
                  height: 1.3,
                  shadows: const [
                    Shadow(
                        offset: Offset(0, 1),
                        blurRadius: 3,
                        color: Colors.black),
                  ],
                ),
              ),
            ),
        ],
      ),
    );
  }

  Widget _tipBubble(BuildContext context, String tip) {
    return Container(
      constraints: const BoxConstraints(maxWidth: 560),
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
      decoration: BoxDecoration(
        color: const Color(0xB3000000),
        borderRadius: BorderRadius.circular(8),
      ),
      child: Text(
        tip,
        textAlign: TextAlign.center,
        style: const TextStyle(
          color: Color(0xFFFFCC80),
          fontSize: 13,
          height: 1.35,
        ),
      ),
    );
  }

  void _showStylePanel(BuildContext context) {
    final c = SubtitleController.instance;
    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      builder: (sheetContext) => StatefulBuilder(
        builder: (sheetContext, setSheetState) {
          final style = c.style.value;
          return SafeArea(
            child: Padding(
              padding: const EdgeInsets.all(20),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text('字幕样式',
                      style: Theme.of(sheetContext).textTheme.titleMedium),
                  const SizedBox(height: 12),
                  _slider(
                    label: '字号',
                    value: style.fontSize,
                    min: 11,
                    max: 34,
                    onChanged: (v) => setSheetState(
                      () => c.saveStyle(c.style.value.copyWith(fontSize: v)),
                    ),
                  ),
                  _slider(
                    label: '文字不透明度',
                    value: style.opacity,
                    min: 0.2,
                    max: 1,
                    onChanged: (v) => setSheetState(
                      () => c.saveStyle(c.style.value.copyWith(opacity: v)),
                    ),
                  ),
                  _slider(
                    label: '背景不透明度',
                    value: style.backgroundOpacity,
                    min: 0,
                    max: 1,
                    onChanged: (v) => setSheetState(
                      () => c.saveStyle(
                        c.style.value.copyWith(backgroundOpacity: v),
                      ),
                    ),
                  ),
                  const SizedBox(height: 8),
                  Row(
                    mainAxisAlignment: MainAxisAlignment.spaceEvenly,
                    children: [
                      TextButton(
                        onPressed: () {
                          c.saveStyle(c.style.value.copyWith(
                            fontSize: 17,
                            opacity: 1,
                            backgroundOpacity: 0.55,
                            positionX: 0.5,
                            positionY: 0.86,
                          ));
                          Navigator.pop(sheetContext);
                        },
                        child: const Text('恢复默认'),
                      ),
                      TextButton(
                        onPressed: () => Navigator.pop(sheetContext),
                        child: const Text('完成'),
                      ),
                    ],
                  ),
                ],
              ),
            ),
          );
        },
      ),
    );
  }

  Widget _slider({
    required String label,
    required double value,
    required double min,
    required double max,
    required ValueChanged<double> onChanged,
  }) {
    return Row(
      children: [
        SizedBox(width: 96, child: Text(label)),
        Expanded(
          child: Slider(
            value: value.clamp(min, max),
            min: min,
            max: max,
            onChanged: onChanged,
          ),
        ),
      ],
    );
  }
}
