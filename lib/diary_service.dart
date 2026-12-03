import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';

class DiaryService {
  static final List<String> _entries = <String>[];
  static const int maxEntries = 500;
  static String? nativeLogPath;
  static String _nativeText = '';
  static int _clears = 0;
  static final ValueNotifier<int> revision = ValueNotifier<int>(0);

  /// 播放诊断元数据：版本/平台由启动时写入；线路、片名集数、失败原因由播放会话写入。
  /// 这些「基础信息」始终保留，供「复制播放诊断日志」生成摘要。
  static String version = '';
  static String platform = '';
  static String currentTitle = '';
  static String currentRoute = '';
  static String lastFailure = '';

  /// 拖动与缓冲细节是否记录。基础信息始终记录，只有细节受此开关控制。
  static bool detailLogEnabled = false;

  /// 设置应用元数据（版本、平台），在启动时调用。
  static void setAppInfo({required String version, required String platform}) {
    DiaryService.version = version;
    DiaryService.platform = platform;
  }

  /// 更新当前播放上下文（片名/集数、线路）。
  static void setPlaybackContext({String? title, String? route}) {
    if (title != null) currentTitle = title;
    if (route != null) currentRoute = route;
  }

  /// 记录一次播放失败原因（供摘要展示最近一次失败）。
  static void setFailure(String reason) => lastFailure = reason;

  /// 仅当「拖动与缓冲细节」开关开启时记录。基础日志请用 [add]。
  static void addDetail(String message) {
    if (!detailLogEnabled) return;
    add(message);
  }

  /// 播放诊断摘要：版本、平台、当前线路和播放失败原因。
  static String get playbackSummary {
    final buffer = StringBuffer()
      ..writeln('版本: ${version.isEmpty ? '未知' : version}')
      ..writeln('平台: ${platform.isEmpty ? '未知' : platform}');
    if (currentTitle.isNotEmpty) buffer.writeln('当前播放: $currentTitle');
    if (currentRoute.isNotEmpty) buffer.writeln('当前线路: $currentRoute');
    if (lastFailure.isNotEmpty) {
      buffer.writeln('最近播放失败原因: $lastFailure');
    } else {
      buffer.writeln('最近播放失败原因: 无');
    }
    return buffer.toString().trimRight();
  }

  static void add(String message) {
    final entry = '[${_clock(DateTime.now())}] $message';
    _entries.add(entry);
    if (_entries.length > maxEntries) {
      _entries.removeRange(0, _entries.length - maxEntries);
    }
    revision.value++;
    debugPrint('[Diary] $message');
  }

  static List<String> get entries => List<String>.unmodifiable([
    ..._entries,
    if (_nativeText.isNotEmpty) ..._nativeText.split('\n'),
  ]);

  static Future<void> clear() async {
    _entries.clear();
    _nativeText = '';
    _clears++;
    revision.value++;
    final path = nativeLogPath;
    if (path == null) return;
    for (final name in [path, '$path.1', '$path.2']) {
      try {
        await File(name).delete();
      } on FileSystemException {
        continue;
      }
    }
  }

  static String get fullText => [_entries.join('\n'), _nativeText].join('\n');

  static Future<void> refreshNativeLogs() async {
    final path = nativeLogPath;
    if (path == null) return;
    final clears = _clears;
    final lines = <String>[];
    for (final name in ['$path.1', path]) {
      RandomAccessFile? file;
      try {
        file = await File(name).open();
        final size = await file.length();
        final start = size > 128 * 1024 ? size - 128 * 1024 : 0;
        await file.setPosition(start);
        final text = utf8.decode(
          await file.read(size - start),
          allowMalformed: true,
        );
        for (final line in text.split('\n').skip(start > 0 ? 1 : 0)) {
          try {
            final event = jsonDecode(line) as Map<String, dynamic>;
            final name = event['event'] as String? ?? '';
            if (name.startsWith('stream.')) {
              lines.add(_nativeLine(event, name.substring('stream.'.length)));
            } else if (name == 'video.decoder') {
              final time = DateTime.parse(event['time'] as String).toLocal();
              lines.add('[${_clock(time)}] [Video] ${event['message']}');
            }
          } catch (_) {}
        }
      } on FileSystemException {
        continue;
      } finally {
        await file?.close();
      }
    }
    if (clears != _clears) return;
    _nativeText = lines
        .skip(lines.length > 500 ? lines.length - 500 : 0)
        .join('\n');
  }

  static String _nativeLine(Map<String, dynamic> event, String name) {
    final time = DateTime.parse(event['time'] as String).toLocal();
    final status = event['httpStatus'];
    return [
      '[${_clock(time)}] [Stream] $name',
      event['host'],
      if (status != null) 'HTTP $status',
      event['responseType'],
      event['message'],
    ].whereType<String>().where((part) => part.isNotEmpty).join(' ');
  }

  static String _clock(DateTime time) =>
      '${time.hour.toString().padLeft(2, '0')}:${time.minute.toString().padLeft(2, '0')}:${time.second.toString().padLeft(2, '0')}.${time.millisecond ~/ 100}';
}
