import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

/// AI 实时识别字幕的 Dart 桥接。
///
/// 原生（iOS）用 AVAssetReader 抽当前视频音轨，交给系统语音识别，
/// 把识别出的文字通过 MethodChannel 回传。这里只负责：
/// - 开关/授权状态与失败原因（供界面提示）
/// - 接收并节流字幕文字
/// - 由播放页在合适时机 start/stop（切集、暂停、退出）
///
/// 仅 iOS 可用；其它平台 [supported] 恒为 false，所有调用都是空操作。
class SpeechSubtitle extends ChangeNotifier {
  SpeechSubtitle._() {
    _channel.setMethodCallHandler(_handle);
  }

  static final instance = SpeechSubtitle._();
  static const _channel = MethodChannel('duanju/speech');

  /// 可选识别语言（BCP-47 → 显示名）。
  static const languages = <String, String>{
    'zh-CN': '中文',
    'ja-JP': '日语',
    'en-US': '英语',
  };

  bool get _ios => defaultTargetPlatform == TargetPlatform.iOS;

  final ValueNotifier<String> text = ValueNotifier<String>('');

  /// 状态提示文字：识别失败时展示简短原因，成功出字时自动清空。
  final ValueNotifier<String> note = ValueNotifier<String>('');

  bool _supported = false;
  bool _enabled = false;
  bool _authorized = false;

  /// 当前正在识别的媒体地址，用于避免重复 start。
  String? _url;
  String _language = 'zh-CN';

  bool get supported => _ios && _supported;
  bool get enabled => _enabled;
  bool get authorized => _authorized;

  Future<void> _handle(MethodCall call) async {
    final args = call.arguments as Map? ?? const {};
    switch (call.method) {
      case 'text':
        _setText(args['text'] as String? ?? '');
        break;
      case 'status':
        final status = args['status'] as String? ?? '';
        final reason = args['reason'] as String? ?? '';
        switch (status) {
          case 'unsupported':
            _enabled = false;
            _setText('');
            _setNote('此视频无法识别音轨');
            break;
          case 'denied':
            _enabled = false;
            _setText('');
            _setNote('未授权语音识别');
            break;
          case 'error':
            _enabled = false;
            _setText('');
            _setNote('识别中断，可切换剧集重试');
            break;
          case 'eof':
            // 本集音频读完：字幕由播放页在切集时统一清理，这里不主动清。
            break;
        }
        notifyListeners();
        break;
    }
  }

  void _setText(String value) {
    if (text.value == value) return;
    text.value = value;
    // 一旦真的出字，清掉失败提示。
    if (value.isNotEmpty && note.value.isNotEmpty) _setNote('');
  }

  void _setNote(String value) {
    if (note.value == value) return;
    note.value = value;
  }

  /// 查询设备是否支持语音识别。播放页在进入时调用一次。
  Future<void> refreshSupported() async {
    if (!_ios) return;
    try {
      final value = await _channel.invokeMethod<bool>('supported') ?? false;
      if (value != _supported) {
        _supported = value;
        notifyListeners();
      }
    } on MissingPluginException {
      _supported = false;
    } on PlatformException {
      _supported = false;
    }
  }

  /// 播放页按偏好调用：[enabled]=false 或 [url] 为空则停止。
  /// [positionMs] 是开始识别时的播放位置，避免字幕与画面错位。
  Future<void> setEnabled({
    required bool enabled,
    required String url,
    int positionMs = 0,
    String language = 'zh-CN',
  }) async {
    if (!_ios || !enabled || url.isEmpty) {
      await stop();
      return;
    }
    if (_enabled && _url == url && _language == language) return;

    // 先确认授权，未授权时弹系统授权框；用户拒绝就安静关闭。
    try {
      final ok = await _channel.invokeMethod<bool>('authorize') ?? false;
      if (!ok) {
        _enabled = false;
        _authorized = false;
        _setText('');
        _setNote('未授权语音识别');
        notifyListeners();
        return;
      }
      _authorized = true;
    } on MissingPluginException {
      return;
    } on PlatformException {
      return;
    }

    _enabled = true;
    _url = url;
    _language = language;
    _setText('');
    _setNote('');
    notifyListeners();
    try {
      await _channel.invokeMethod('start', {
        'url': url,
        'positionMs': positionMs,
        'language': language,
      });
    } on MissingPluginException {
      _setNote('字幕组件未就绪');
    } on PlatformException catch (e) {
      _setNote(e.message ?? '识别启动失败');
    }
  }

  /// 停止识别并清空字幕/提示（暂停、切集、退出播放器时调用）。
  Future<void> stop() async {
    if (!_enabled && text.value.isEmpty && note.value.isEmpty) return;
    _enabled = false;
    _url = null;
    _setText('');
    _setNote('');
    notifyListeners();
    if (!_ios) return;
    try {
      await _channel.invokeMethod('stop');
    } on MissingPluginException {
      // 原生未实现：忽略。
    } on PlatformException {
      // 忽略。
    }
  }
}
