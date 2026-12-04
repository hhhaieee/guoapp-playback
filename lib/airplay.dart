import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import 'app_language.dart';

/// iOS 系统隔空播放（AirPlay）通道。
///
/// 片源由 Go 层转成本机流服务地址后交给系统 AVPlayer 播放；系统自带的
/// AVPlayerViewController 右上角有「隔空播放」路由按钮，点击后弹出的正是
/// 系统设备面板（可列出 Apple TV / 支持 AirPlay 的电视和音箱）。
class AirPlay {
  AirPlay._();

  static final instance = AirPlay._();
  static const MethodChannel _channel = MethodChannel('duanju/airplay');

  static bool get supported => defaultTargetPlatform == TargetPlatform.iOS;

  final _events = StreamController<String>.broadcast();
  StreamSubscription<dynamic>? _subscription;

  Stream<String> get events => _events.stream;

  bool _listening = false;
  void _ensureListening() {
    if (_listening) return;
    _listening = true;
    _subscription = _channel.setMethodCallHandler((call) async {
      if (call.method == 'ended' || call.method == 'dismissed') {
        _events.add(call.method);
      }
    });
  }

  Future<bool> available() async {
    if (!supported) return false;
    try {
      return await _channel.invokeMethod<bool>('supported') ?? false;
    } catch (_) {
      return false;
    }
  }

  Future<bool> play({
    required String url,
    required String title,
    double position = 0,
  }) async {
    if (!supported) return false;
    _ensureListening();
    try {
      return await _channel.invokeMethod<bool>('play', {
        'url': url,
        'title': title,
        'positionMs': position * 1000,
      }) ?? false;
    } catch (_) {
      return false;
    }
  }

  Future<({String state, double position, double duration})> status() async {
    final result = await _channel.invokeMapMethod<String, dynamic>('status') ??
        const <String, dynamic>{};
    return (
      state: result['state'] as String? ?? 'stopped',
      position: (result['positionMs'] as num?)?.toDouble() ?? 0,
      duration: (result['durationMs'] as num?)?.toDouble() ?? 0,
    );
  }

  Future<void> stop() async {
    try {
      await _channel.invokeMethod<void>('stop');
    } catch (_) {}
  }

  static String label(String state) => switch (state) {
    'playing' => tr('正在播放'),
    'paused' => tr('已暂停'),
    'loading' => tr('正在加载…'),
    _ => tr('已停止'),
  };
}
