import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

/// AI 自动生成字幕（路线 A：自建服务端）。
///
/// 客户端只做三件事：
/// - 把「播放地址 + 请求头」或「本地抽出的音轨」提交给服务端；
/// - 轮询任务状态拿回带时间轴的 cues；
/// - 命中本地缓存时直接用，不重复生成。
///
/// 所有语音识别都在服务端完成，客户端不申请麦克风/语音识别权限。
/// 仅 iOS 可用；其它平台所有调用都是空操作。
class SubtitleController extends ChangeNotifier {
  SubtitleController._() {
    _channel.setMethodCallHandler(_handle);
  }

  static final instance = SubtitleController._();
  static const _channel = MethodChannel('duanju/subtitle');

  /// 可选识别语言。服务端按此选 ASR 语种；ja=日语、zh=中文、en=英语。
  static const languages = <String, String>{
    'ja': '日语',
    'zh': '中文',
    'en': '英语',
    'ko': '韩语',
  };

  bool get _ios => defaultTargetPlatform == TargetPlatform.iOS;
  bool get supported => _ios;

  /// 一条字幕：s/e 为秒（相对视频起点），t 原文，tr 可选译文。
  final List<SubtitleCue> cues = [];

  /// 进行阶段提示（抽音频 x% / 上传 y/z 段 / 生成中…）。
  final ValueNotifier<String> progressText = ValueNotifier<String>('');

  /// 生成状态：idle / working / done / failed。
  final ValueNotifier<String> state = ValueNotifier<String>('idle');

  /// 失败或提示信息。
  final ValueNotifier<String> note = ValueNotifier<String>('');

  /// 字幕显示样式（相对坐标 0~1）。
  final ValueNotifier<SubtitleStyle> style = ValueNotifier<SubtitleStyle>(
    const SubtitleStyle(),
  );

  String? _videoKey;
  String _language = 'ja';
  String? _taskId;
  Timer? _pollTimer;
  bool _working = false;

  bool get working => _working;
  String get language => _language;

  Future<void> _handle(MethodCall call) async {
    final args = call.arguments as Map? ?? const {};
    switch (call.method) {
      case 'progress':
        _setProgress(args['text'] as String? ?? '');
        break;
      case 'styleChanged':
        final map = args.cast<String, dynamic>();
        style.value = SubtitleStyle.fromMap(map);
        notifyListeners();
        break;
    }
  }

  void _setProgress(String value) {
    if (progressText.value == value) return;
    progressText.value = value;
    notifyListeners();
  }

  void _setState(String value) {
    if (state.value == value) return;
    state.value = value;
    notifyListeners();
  }

  void _setNote(String value) {
    if (note.value == value) return;
    note.value = value;
    notifyListeners();
  }

  /// 进入播放器时恢复已保存的样式。
  Future<void> loadStyle() async {
    if (!_ios) return;
    try {
      final map = await _channel.invokeMethod<Map>('getStyle');
      if (map != null)
        style.value = SubtitleStyle.fromMap(map.cast<String, dynamic>());
    } on MissingPluginException {
      // 原生未就绪：忽略。
    } on PlatformException {
      // 忽略。
    }
  }

  Future<void> saveStyle(SubtitleStyle value) async {
    style.value = value;
    notifyListeners();
    if (!_ios) return;
    try {
      await _channel.invokeMethod('setStyle', value.toMap());
    } on MissingPluginException {
      // 忽略。
    } on PlatformException {
      // 忽略。
    }
  }

  /// 查询本地缓存；命中返回 true 并填入 cues。
  /// [videoKey] = 站点+番号+集数的稳定标识（不含清晰度，在线/本地共用）。
  Future<bool> loadCached(String videoKey, String language) async {
    if (!_ios || videoKey.isEmpty) return false;
    try {
      final raw = await _channel.invokeMethod<String>('readCache', {
        'videoKey': videoKey,
        'language': language,
      });
      if (raw == null || raw.isEmpty) return false;
      final parsed = parseCueJson(raw);
      if (parsed.isEmpty) return false;
      _videoKey = videoKey;
      _language = language;
      cues
        ..clear()
        ..addAll(parsed);
      _setState('done');
      _setNote('');
      _setProgress('');
      return true;
    } on MissingPluginException {
      return false;
    } on PlatformException {
      return false;
    }
  }

  /// 生成字幕。[onlineUrl] 为播放地址，[headers] 为请求头；
  /// [localPath] 为已下载 mp4 的本地路径（非空时走本地抽音轨）。
  Future<void> generate({
    required String videoKey,
    required String sourceId,
    required String language,
    required String baseUrl,
    required String token,
    String? onlineUrl,
    Map<String, String>? headers,
    String? localPath,
  }) async {
    if (!_ios || _working) return;
    if (baseUrl.trim().isEmpty) {
      _setState('failed');
      _setNote('未配置字幕服务');
      return;
    }
    final isLocal = localPath != null && localPath.isNotEmpty;
    if (!isLocal && (onlineUrl == null || onlineUrl.isEmpty)) {
      _setState('failed');
      _setNote('当前片源没有可提交的地址');
      return;
    }

    _working = true;
    _videoKey = videoKey;
    _language = language;
    cues.clear();
    _setNote('');
    _setProgress(isLocal ? '正在抽取音轨…' : '正在提交片源…');
    _setState('working');
    notifyListeners();

    try {
      final result = await _channel.invokeMethod<Map>('generate', {
        'videoKey': videoKey,
        'sourceId': sourceId,
        'language': language,
        'baseUrl': baseUrl.trim(),
        'token': token,
        'localPath': localPath ?? '',
        'url': onlineUrl ?? '',
        'headers': headers ?? const <String, String>{},
      });
      if (result == null)
        throw const PlatformException(code: 'empty', message: '服务无响应');
      final map = result.cast<String, dynamic>();

      // 直接命中服务端已有结果（服务端侧缓存）。
      final immediate = map['cues'] as String?;
      if (immediate != null && immediate.isNotEmpty) {
        _finishWithCues(immediate);
        return;
      }
      final taskId = map['taskId'] as String? ?? '';
      if (taskId.isEmpty)
        throw const PlatformException(code: 'no_task', message: '服务未返回任务号');
      _taskId = taskId;
      _startPolling(baseUrl.trim(), token, taskId);
    } on MissingPluginException {
      _fail('字幕组件未就绪');
    } on PlatformException catch (e) {
      _fail(e.message ?? '提交失败');
    }
  }

  void _startPolling(String baseUrl, String token, String taskId) {
    _pollTimer?.cancel();
    // 首轮立即查询，之后每 1.5 秒一次（服务端转写较慢，别刷太频）。
    _pollOnce(baseUrl, token, taskId);
    _pollTimer = Timer.periodic(const Duration(milliseconds: 1500), (_) {
      _pollOnce(baseUrl, token, taskId);
    });
  }

  Future<void> _pollOnce(String baseUrl, String token, String taskId) async {
    if (!_working || _taskId != taskId) return;
    try {
      final result = await _channel.invokeMethod<Map>('poll', {
        'baseUrl': baseUrl,
        'token': token,
        'taskId': taskId,
      });
      if (result == null || _taskId != taskId) return;
      final map = result.cast<String, dynamic>();
      final status = map['status'] as String? ?? '';
      if (status == 'done') {
        final raw = map['cues'] as String? ?? '';
        _finishWithCues(raw);
      } else if (status == 'failed') {
        _fail(map['reason'] as String? ?? '生成失败，可重试');
      } else {
        final p = map['progress'];
        final pct = p is num ? (p.clamp(0, 1) * 100).round() : 0;
        _setProgress(pct > 0 ? '服务端识别中 $pct%' : '服务端识别中…');
      }
    } on MissingPluginException {
      _fail('字幕组件未就绪');
    } on PlatformException catch (e) {
      // 单次轮询失败不打断，交给下一轮重试；连续失败由服务端超时兜底。
      _setProgress(e.message ?? '等待服务端…');
    }
  }

  void _finishWithCues(String raw) {
    _pollTimer?.cancel();
    _pollTimer = null;
    _taskId = null;
    _working = false;
    final parsed = parseCueJson(raw);
    cues
      ..clear()
      ..addAll(parsed);
    _setProgress('');
    if (parsed.isEmpty) {
      _setState('failed');
      _setNote('没有识别到可显示的字幕');
    } else {
      _setState('done');
      _setNote('');
      // 生成成功写入本地缓存，下次同一条片直接命中（0 次网络请求）。
      unawaited(_writeCache(raw));
    }
    notifyListeners();
  }

  Future<void> _writeCache(String raw) async {
    if (!_ios || _videoKey == null) return;
    try {
      await _channel.invokeMethod('writeCache', {
        'videoKey': _videoKey,
        'language': _language,
        'cues': raw,
      });
    } on MissingPluginException {
      // 忽略。
    } on PlatformException {
      // 忽略。
    }
  }

  void _fail(String reason) {
    _pollTimer?.cancel();
    _pollTimer = null;
    _taskId = null;
    _working = false;
    _setState('failed');
    _setProgress('');
    _setNote(reason);
    notifyListeners();
  }

  /// 取消当前生成任务。
  Future<void> cancel() async {
    _pollTimer?.cancel();
    _pollTimer = null;
    _taskId = null;
    _working = false;
    if (!_ios) return;
    try {
      await _channel.invokeMethod('cancel');
    } on MissingPluginException {
      // 忽略。
    } on PlatformException {
      // 忽略。
    }
  }

  /// 退出播放器时清理（保留缓存与样式）。
  Future<void> reset() async {
    await cancel();
    cues.clear();
    _videoKey = null;
    _setState('idle');
    _setProgress('');
    _setNote('');
    notifyListeners();
  }

  /// 按播放秒数二分查找命中的 cue，返回可显示文本（原文 + 可选译文）。
  String textAt(double seconds) {
    if (cues.isEmpty) return '';
    var lo = 0;
    var hi = cues.length - 1;
    SubtitleCue? hit;
    while (lo <= hi) {
      final mid = (lo + hi) >> 1;
      final cue = cues[mid];
      if (seconds < cue.start) {
        hi = mid - 1;
      } else if (seconds > cue.end) {
        lo = mid + 1;
      } else {
        hit = cue;
        break;
      }
    }
    if (hit == null) return '';
    final buffer = StringBuffer(hit.text);
    if (hit.translation != null && hit.translation!.isNotEmpty) {
      buffer.writeln();
      buffer.write(hit.translation);
    }
    return buffer.toString();
  }
}

/// 单条字幕。
class SubtitleCue {
  const SubtitleCue(this.start, this.end, this.text, [this.translation]);

  final double start;
  final double end;
  final String text;
  final String? translation;
}

/// 字幕显示样式：位置用相对坐标（0~1），换机型/横竖屏不跑位。
class SubtitleStyle {
  const SubtitleStyle({
    this.fontSize = 17,
    this.opacity = 1,
    this.backgroundOpacity = 0.55,
    this.positionX = 0.5,
    this.positionY = 0.86,
    this.enabled = true,
  });

  final double fontSize;
  final double opacity;
  final double backgroundOpacity;
  final double positionX;
  final double positionY;
  final bool enabled;

  SubtitleStyle copyWith({
    double? fontSize,
    double? opacity,
    double? backgroundOpacity,
    double? positionX,
    double? positionY,
    bool? enabled,
  }) =>
      SubtitleStyle(
        fontSize: fontSize ?? this.fontSize,
        opacity: opacity ?? this.opacity,
        backgroundOpacity: backgroundOpacity ?? this.backgroundOpacity,
        positionX: positionX ?? this.positionX,
        positionY: positionY ?? this.positionY,
        enabled: enabled ?? this.enabled,
      );

  Map<String, dynamic> toMap() => {
        'fontSize': fontSize,
        'opacity': opacity,
        'backgroundOpacity': backgroundOpacity,
        'positionX': positionX,
        'positionY': positionY,
        'enabled': enabled,
      };

  static SubtitleStyle fromMap(Map<String, dynamic> map) => SubtitleStyle(
        fontSize: (map['fontSize'] as num?)?.toDouble() ?? 17,
        opacity: (map['opacity'] as num?)?.toDouble() ?? 1,
        backgroundOpacity:
            (map['backgroundOpacity'] as num?)?.toDouble() ?? 0.55,
        positionX: (map['positionX'] as num?)?.toDouble() ?? 0.5,
        positionY: (map['positionY'] as num?)?.toDouble() ?? 0.86,
        enabled: map['enabled'] as bool? ?? true,
      );
}

/// 解析服务端返回的字幕 JSON（cues: [{s,e,t,tr?}]）。
List<SubtitleCue> parseCueJson(String raw) {
  try {
    final decoded = jsonDecode(raw);
    final list = decoded is Map ? decoded['cues'] : decoded;
    if (list is! List) return const [];
    final result = <SubtitleCue>[];
    for (final item in list) {
      if (item is! Map) continue;
      final s = (item['s'] as num?)?.toDouble();
      final e = (item['e'] as num?)?.toDouble();
      final t = item['t'] as String? ?? '';
      if (s == null || e == null || t.isEmpty || e <= s) continue;
      final tr = item['tr'] as String?;
      result.add(SubtitleCue(s, e, t, tr));
    }
    result.sort((a, b) => a.start.compareTo(b.start));
    return result;
  } catch (_) {
    return const [];
  }
}
