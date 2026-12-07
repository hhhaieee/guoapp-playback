import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

/// 本地离线 AI 字幕引擎（whisper.cpp，纯端上识别）。
///
/// Dart 只做 UI 与调用；抽音轨、识别、时间轴、缓存全在 Swift 侧完成。
/// 对外暴露文档第 2 节要求的三个方法：
///   - isModelReady()                 → bool
///   - downloadModel(type)            → 进度流（监听 progressStream）
///   - generate(GenerateRequest)      → 进度流 + 结果（监听 progressStream / cues）
///
/// 进度事件由 EventChannel 回传：{stage, progress, message, cues?}。
/// 仅 iOS 可用；其它平台所有调用都是空操作。
class SubtitleController extends ChangeNotifier {
  SubtitleController._() {
    _methodChannel.setMethodCallHandler(_handleMethod);
    _eventChannel.receiveBroadcastStream().listen(
          _onEvent,
          onError: (_) {},
        );
  }

  static final instance = SubtitleController._();
  static const _methodChannel = MethodChannel('duanju/subtitle');
  static const _eventChannel = EventChannel('duanju/subtitleEvents');

  /// 可选识别语言（第一版单语：输出原声语种）。
  static const languages = <String, String>{
    'ja': '日语',
    'zh': '中文',
    'en': '英语',
    'auto': '自动检测',
  };

  bool get _ios => defaultTargetPlatform == TargetPlatform.iOS;
  bool get supported => _ios;

  /// 字幕条目：s/e 秒（相对视频 0 点），t 原文。
  final List<SubtitleCue> cues = [];

  /// 进度文本（抽音轨 x% / 识别 y/z 块 / 模型下载 w%）。
  final ValueNotifier<String> progressText = ValueNotifier<String>('');
  final ValueNotifier<double> progress = ValueNotifier<double>(0);

  /// 阶段：idle / extract / download / recognize / working / done / failed。
  final ValueNotifier<String> state = ValueNotifier<String>('idle');
  final ValueNotifier<String> note = ValueNotifier<String>('');

  /// 模型状态：{base:{ready,downloadedBytes,expectedBytes}, small:{...}, selected}。
  final ValueNotifier<Map<String, dynamic>> modelStatus =
      ValueNotifier<Map<String, dynamic>>({});

  /// 显示样式（相对坐标 0~1）。
  final ValueNotifier<SubtitleStyle> style =
      ValueNotifier<SubtitleStyle>(const SubtitleStyle());

  String? _sourceId;
  String? _videoId;
  String _language = 'ja';
  bool _working = false;

  bool get working => _working;
  String get language => _language;

  Future<void> _handleMethod(MethodCall call) async {
    // 原生目前只通过 EventChannel 回进度，这里保留给未来扩展。
  }

  void _onEvent(dynamic raw) {
    final args = raw is Map ? Map<dynamic, dynamic>.from(raw) : const {};
    final stage = args['stage'] as String? ?? '';
    final p = (args['progress'] as num?)?.toDouble() ?? 0;
    final message = args['message'] as String? ?? '';

    if (stage == 'done') {
      final rawCues = args['cues'] as String?;
      if (rawCues != null) _finishWithCues(rawCues);
      return;
    }
    if (stage == 'error') {
      _fail(message.isEmpty ? '生成失败' : message);
      return;
    }

    progress.value = p;
    _setProgress(message);
    // 模型下载阶段刷新状态显示。
    if (stage == 'download') unawaited(refreshModelStatus());
    if (stage == 'extract' || stage == 'recognize' || stage == 'download') {
      _setState('working');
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

  // ---- 样式 ----
  Future<void> loadStyle() async {
    if (!_ios) return;
    try {
      final map = await _methodChannel.invokeMethod<Map>('getStyle');
      if (map != null) {
        style.value = SubtitleStyle.fromMap(Map<String, dynamic>.from(map));
      }
    } on MissingPluginException {
    } on PlatformException {}
  }

  Future<void> saveStyle(SubtitleStyle value) async {
    style.value = value;
    notifyListeners();
    if (!_ios) return;
    try {
      await _methodChannel.invokeMethod('setStyle', value.toMap());
    } on MissingPluginException {
    } on PlatformException {}
  }

  // ---- 模型 ----
  /// 文档 API 1：模型是否已就绪（默认 small）。
  Future<bool> isModelReady([String type = 'small']) async {
    if (!_ios) return false;
    try {
      final status = await _methodChannel.invokeMethod<Map>('modelStatus');
      if (status == null) return false;
      final m = status[type];
      return m is Map && m['ready'] == true;
    } on MissingPluginException {
      return false;
    } on PlatformException {
      return false;
    }
  }

  /// 刷新模型状态（设置页/按钮置灰用）。
  Future<void> refreshModelStatus() async {
    if (!_ios) return;
    try {
      final status = await _methodChannel.invokeMethod<Map>('modelStatus');
      if (status != null) modelStatus.value = Map<String, dynamic>.from(status);
    } on MissingPluginException {
    } on PlatformException {}
  }

  Future<void> setModel(String type) async {
    if (!_ios) return;
    try {
      final status =
          await _methodChannel.invokeMethod<Map>('setModel', {'type': type});
      if (status != null) modelStatus.value = Map<String, dynamic>.from(status);
    } on MissingPluginException {
    } on PlatformException {}
  }

  /// 文档 API 2：下载模型。进度通过 progressStream（EventChannel）回传。
  Future<void> downloadModel(String type) async {
    if (!_ios) return;
    _setState('working');
    _setProgress('准备下载模型…');
    try {
      await _methodChannel.invokeMethod('downloadModel', {'type': type});
    } on MissingPluginException {
      _fail('字幕组件未就绪');
    } on PlatformException catch (e) {
      _fail(e.message ?? '下载失败');
    }
  }

  Future<void> cancelDownload() async {
    if (!_ios) return;
    try {
      await _methodChannel.invokeMethod('cancelDownload');
    } on MissingPluginException {
    } on PlatformException {}
  }

  /// 按当前选中的模型判断是否就绪（生成按钮置灰用）。
  bool get modelReady {
    final selected = modelStatus.value['selected'] as String? ?? 'small';
    final m = modelStatus.value[selected];
    return m is Map && m['ready'] == true;
  }

  // ---- 缓存 ----
  Future<bool> loadCached({
    required String sourceId,
    required String videoId,
    required String language,
  }) async {
    if (!_ios || sourceId.isEmpty || videoId.isEmpty) return false;
    try {
      final raw = await _methodChannel.invokeMethod<String>('readCache', {
        'sourceId': sourceId,
        'videoId': videoId,
        'language': language,
      });
      if (raw == null || raw.isEmpty) return false;
      final parsed = parseCueJson(raw);
      if (parsed.isEmpty) return false;
      _sourceId = sourceId;
      _videoId = videoId;
      _language = language;
      cues
        ..clear()
        ..addAll(parsed);
      _setState('done');
      _setNote('');
      _setProgress('');
      notifyListeners();
      return true;
    } on MissingPluginException {
      return false;
    } on PlatformException {
      return false;
    }
  }

  // ---- 生成 ----
  /// 文档 API 3：生成本地字幕。进度/结果通过 progressStream 与 cues 回传。
  Future<void> generate(GenerateRequest req) async {
    if (!_ios || _working) return;
    if (!modelReady) {
      _setState('failed');
      _setNote('识别模型未下载，请到设置页下载后再试');
      return;
    }
    final hasSource = req.localPath != null && req.localPath!.isNotEmpty;
    if (!hasSource && req.playUrl.trim().isEmpty) {
      _setState('failed');
      _setNote('片源地址已失效，请重新打开这一集');
      return;
    }

    _working = true;
    _sourceId = req.sourceId;
    _videoId = req.videoId;
    _language = req.lang;
    cues.clear();
    _setNote('');
    _setProgress('正在准备音轨…');
    progress.value = 0;
    _setState('working');
    notifyListeners();

    try {
      await _methodChannel.invokeMethod('generate', {
        'sourceId': req.sourceId,
        'videoId': req.videoId,
        'playUrl': req.playUrl,
        'headers': req.headers,
        'localPath': req.localPath ?? '',
        'language': req.lang,
      });
    } on MissingPluginException {
      _fail('字幕组件未就绪');
    } on PlatformException catch (e) {
      _fail(e.message ?? '生成失败');
    }
  }

  void _finishWithCues(String raw) {
    _working = false;
    final parsed = parseCueJson(raw);
    cues
      ..clear()
      ..addAll(parsed);
    _setProgress('');
    progress.value = 1;
    if (parsed.isEmpty) {
      _setState('failed');
      _setNote('没有识别到可显示的字幕');
    } else {
      _setState('done');
      _setNote('');
    }
    notifyListeners();
  }

  void _fail(String reason) {
    _working = false;
    _setState('failed');
    _setProgress('');
    _setNote(reason);
    notifyListeners();
  }

  /// 取消当前生成。
  Future<void> cancel() async {
    _working = false;
    if (!_ios) return;
    try {
      await _methodChannel.invokeMethod('cancel');
    } on MissingPluginException {
    } on PlatformException {}
  }

  /// 退出播放器清理（保留缓存、样式、模型）。
  Future<void> reset() async {
    await cancel();
    cues.clear();
    _sourceId = null;
    _videoId = null;
    _setState('idle');
    _setProgress('');
    _setNote('');
    notifyListeners();
  }

  /// 按播放秒数二分查找命中的 cue。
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
    return hit?.text ?? '';
  }
}

/// 生成请求（文档第 2 节字段）。
class GenerateRequest {
  const GenerateRequest({
    required this.sourceId,
    required this.videoId,
    required this.playUrl,
    required this.headers,
    required this.lang,
    this.localPath,
  });

  final String sourceId;
  final String videoId;
  final String playUrl;
  final Map<String, String> headers;
  final String lang;
  final String? localPath;
}

/// 单条字幕。
class SubtitleCue {
  const SubtitleCue(this.start, this.end, this.text);

  final double start;
  final double end;
  final String text;
}

/// 显示样式：相对坐标 0~1，换机型/横竖屏不跑位。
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

/// 解析字幕 JSON（cues: [{s,e,t}]）。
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
      result.add(SubtitleCue(s, e, t));
    }
    result.sort((a, b) => a.start.compareTo(b.start));
    return result;
  } catch (_) {
    return const [];
  }
}
