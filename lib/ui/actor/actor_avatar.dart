import 'dart:io';

import 'package:flutter/material.dart';

import '../../actress.dart';
import '../../core_bridge.dart';
import '../app_scope.dart';

/// 演员圆形头像：走 native 缓存桥（key=sourceId+id，复用 Referer/UA），
/// 失败重试一次，仍失败用首字占位。avatarUrl 为空直接占位，不发请求。
class ActorAvatar extends StatefulWidget {
  const ActorAvatar({
    super.key,
    required this.actress,
    this.size = 48,
    this.retryable = true,
  });
  final Actress actress;
  final double size;
  final bool retryable;

  @override
  State<ActorAvatar> createState() => _ActorAvatarState();
}

class _ActorAvatarState extends State<ActorAvatar> {
  Future<String>? _file;
  int _attempt = 0;
  late AppRepository _repository;
  static const _maxAttempts = 2;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _repository = AppScope.of(context).repository;
    if (_file == null && _attempt == 0) _load();
  }

  @override
  void didUpdateWidget(covariant ActorAvatar oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.actress.key != widget.actress.key ||
        oldWidget.actress.avatarUrl != widget.actress.avatarUrl) {
      _attempt = 0;
      _load();
    }
  }

  void _load() {
    final url = widget.actress.avatarUrl;
    if (url == null || url.isEmpty) {
      _file = null;
      return;
    }
    _file = _repository.actressAvatar(widget.actress, force: _attempt > 0);
  }

  void _retry() {
    if (!widget.retryable || _attempt >= _maxAttempts - 1) return;
    setState(() {
      _attempt++;
      _load();
    });
  }

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final placeholder = _placeholder(colors);
    return ClipOval(
      child: SizedBox(
        width: widget.size,
        height: widget.size,
        child: _file == null
            ? placeholder
            : FutureBuilder<String>(
                future: _file,
                builder: (context, snapshot) {
                  if (snapshot.connectionState != ConnectionState.done ||
                      !snapshot.hasData ||
                      snapshot.data!.isEmpty) {
                    return placeholder;
                  }
                  return Image.file(
                    File(snapshot.data!),
                    fit: BoxFit.cover,
                    width: widget.size,
                    height: widget.size,
                    errorBuilder: (_, _, _) {
                      _retry();
                      return placeholder;
                    },
                  );
                },
              ),
      ),
    );
  }

  Widget _placeholder(ColorScheme colors) {
    final initial =
        normalizeActorName(widget.actress.name).characters.firstOrNull ?? '?';
    return Container(
      color: colors.brightness == Brightness.dark
          ? const Color(0xFF2A2A2A)
          : colors.surfaceContainerHighest,
      alignment: Alignment.center,
      child: Text(
        initial,
        style: TextStyle(
          color: colors.onSurface.withValues(alpha: 0.6),
          fontSize: widget.size * 0.4,
          fontWeight: FontWeight.w600,
        ),
      ),
    );
  }
}
