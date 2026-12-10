import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:media_kit/media_kit.dart';
import 'package:window_manager/window_manager.dart';

import 'app_device.dart';
import 'window_on_top.dart';

typedef MiniWindowFrame = ({double left, double top, double extent});

/// 系统画中画发出的操作。[seconds] 仅 seek 动作携带（快进为正、快退为负）。
typedef PictureInPictureAction = void Function(String action, [double? seconds]);

const desktopMinimumSize = Size(960, 640);
const _miniExtent = 480.0;

double _clampRatio(double aspectRatio) =>
    aspectRatio.isFinite && aspectRatio > 0
    ? aspectRatio.clamp(1 / 2.39, 2.39)
    : 16 / 9;

Map<String, int> _ratio(double aspectRatio) {
  final ratio = _clampRatio(aspectRatio);
  return ratio >= 1
      ? {'width': (1000 * ratio).round(), 'height': 1000}
      : {'width': 1000, 'height': (1000 / ratio).round()};
}

Size _miniSize(double ratio, double extent) =>
    ratio >= 1 ? Size(extent, extent / ratio) : Size(extent * ratio, extent);

class PictureInPicture extends ChangeNotifier {
  PictureInPicture._() {
    if (!_system) return;
    _channel.setMethodCallHandler(_handle);
    AppLifecycleListener(onStateChange: _lifecycleChanged);
    unawaited(_status());
  }

  static final instance = PictureInPicture._();
  static const _iosChannel = MethodChannel('duanju/ios_pip');

  bool get _ios => defaultTargetPlatform == TargetPlatform.iOS;
  bool get _system => _ios || defaultTargetPlatform == TargetPlatform.android;
  MethodChannel get _channel => _ios ? _iosChannel : AppDevice.channel;

  PictureInPictureAction? onAction;
  bool _supported = false;
  bool _iosPossible = false;
  bool _active = false;
  bool _pending = false;
  bool _leaving = false;
  bool _window = false;
  double? _windowRatio;
  Timer? _timer;
  Map<String, Object>? _sent;
  ({Player player, bool playing, bool autoEnter, double duration, double position, bool suppress})? _iosSent;
  int _iosUpdate = 0;
  // 用户原始偏好（未经抑制），供抑制切换时按正确的值重发自动进入开关。
  bool _autoEnterPreference = false;
  // 临时抑制「自动进入画中画」。打开播放器选择页这类「只是选个设置、还要
  // 回来继续看」的页面时置 true：iOS 会把内联视频被新页面覆盖也当成用户
  // 离开视频，凭 canStartPictureInPictureAutomaticallyFromInline 自动起画中画，
  // 用户返回后还得手动关，多一步。抑制期间只关自动进入，不影响手动画中画。
  bool _autoEnterSuppressed = false;
  ({Rect bounds, bool maximized, bool fullScreen})? _macRestore;

  bool get available => switch (defaultTargetPlatform) {
    TargetPlatform.android => _supported,
    // iOS 只以「系统是否支持画中画」为准。之前用 (_iosPossible || _active)
    // 判断，但跳外部播放器抑制期间原生会物理摘掉画中画 layer，导致
    // isPictureInPicturePossible 变 false 并回传，画中画按钮随之消失；
    // 手动点画中画时原生会重新挂 layer 并补一帧，因此按钮应始终可见。
    TargetPlatform.iOS => _supported,
    TargetPlatform.windows ||
    TargetPlatform.macOS ||
    TargetPlatform.linux => true,
    _ => false,
  };

  bool get shown => _active || _pending || _window;
  bool get leaving => _leaving;
  bool get window => _window;

  bool get active => _active || _ios && _pending;
  bool get systemWindowActive => _active;

  Future<void> _status() async {
    try {
      final status = await _channel.invokeMapMethod<String, dynamic>(
        'pictureInPictureStatus',
      );
      _supported = status?['supported'] == true;
      _iosPossible = status?['possible'] == true;
    } catch (_) {
      _supported = false;
    }
    notifyListeners();
  }

  Future<void> _handle(MethodCall call) async {
    final arguments = call.arguments;
    switch (call.method) {
      case 'pictureInPictureChanged':
        _setActive(arguments is Map && arguments['active'] == true);
      case 'pictureInPicturePending':
        if (_ios) {
          _setPending();
        } else {
          _pending = true;
          notifyListeners();
        }
      case 'pictureInPicturePossible':
        final possible = arguments == true;
        if (_iosPossible == possible) return;
        _iosPossible = possible;
        notifyListeners();
      case 'pictureInPictureAction':
        if (arguments is Map && arguments['action'] is String) {
          final action = arguments['action'] as String;
          // play/pause/toggle 不带 seconds；seek 才带。
          final seconds = arguments['seconds'];
          onAction?.call(
            action,
            seconds is num ? seconds.toDouble() : null,
          );
        }
    }
  }

  void _setPending() {
    _pending = true;
    _timer?.cancel();
    _timer = Timer(const Duration(seconds: 2), () {
      if (!_pending) return;
      _pending = false;
      notifyListeners();
    });
    notifyListeners();
  }

  void _setActive(bool active) {
    _timer?.cancel();
    _leaving = _active && !active;
    _active = active;
    _pending = false;
    if (_leaving) {
      _timer = Timer(const Duration(milliseconds: 700), () {
        _leaving = false;
        notifyListeners();
      });
    }
    notifyListeners();
  }

  void _lifecycleChanged(AppLifecycleState state) {
    if (_ios || !_pending || state == AppLifecycleState.inactive) return;
    _pending = false;
    notifyListeners();
  }

  /// 临时抑制/恢复「自动进入画中画」。抑制只关系统的自动进入开关，不影响
  /// 用户手动点画中画按钮，也不改变用户偏好本身；[value] 为 true 时，即便
  /// 用户偏好是自动画中画，传给原生的 autoEnter 也强制为 false。
  /// 返回一个 Future：调用方可 await，确保原生开关在「跳外部 App 导致本 App
  /// 进后台」之前已经更新——Swift 的 willResignActive 是即时判定，若晚于它
  /// 才把 autoEnter 关掉，系统仍会拉起画中画。
  Future<void> setAutoEnterSuppressed(bool value) async {
    if (_autoEnterSuppressed == value) return;
    _autoEnterSuppressed = value;
    // 立即用最近一次的状态重发，让原生开关即时生效，不必等下一次 _sync。
    final effective = _autoEnterPreference && !value;
    if (_ios) {
      final sent = _iosSent;
      if (sent == null) {
        // 播放器状态还没同步/已释放，也要把抑制状态同步给原生，否则
        // externalSessionSuppress 残留 true，画中画 layer 一直被摘，
        // 自动画中画与手动画中画按钮都会失效。原生 update 在 handle 为
        // nil 时只更新抑制状态，不会误选播放器。
        await _iosChannel.invokeMethod<void>('updatePictureInPicture', {
          'suppress': value,
          'autoEnter': effective,
        }).catchError((Object _) {});
        return;
      }
      final next = (
        player: sent.player,
        playing: sent.playing,
        autoEnter: effective,
        duration: sent.duration,
        position: sent.position,
        suppress: value,
      );
      if (_iosSent == next) return;
      _iosSent = next;
      await _updateIOS(
        next.player, next.playing, next.autoEnter, next.duration,
        next.position, ++_iosUpdate, suppress: value,
      );
    } else if (_sent != null) {
      final next = <String, Object>{
        ..._sent!,
        'autoEnter': effective,
      };
      if (mapEquals(next, _sent)) return;
      _sent = next;
      await _channel
          .invokeMethod<void>('updatePictureInPicture', next)
          .catchError((Object _) {});
    }
  }

  void update({
    required double aspectRatio,
    required bool playing,
    required bool hasPrevious,
    required bool hasNext,
    required bool autoEnter,
    Player? iosPlayer,
    Duration duration = Duration.zero,
    Duration position = Duration.zero,
  }) {
    if (!_system || !_supported) return;
    _autoEnterPreference = autoEnter;
    final effectiveAutoEnter = autoEnter && !_autoEnterSuppressed;
    if (_ios) {
      if (iosPlayer == null) {
        clear();
        return;
      }
      // duration/position 取整到 0.5 秒再去重，避免 position 每帧微变都触发
      // 原生通信；position 是 Swift 点播 timeRange 的真实基准，seek 后须跟上。
      final durationSeconds = (duration.inMilliseconds / 500).round() / 2;
      final positionSeconds = (position.inMilliseconds / 500).round() / 2;
      final next = (
        player: iosPlayer,
        playing: playing,
        autoEnter: effectiveAutoEnter,
        duration: durationSeconds,
        position: positionSeconds,
        suppress: _autoEnterSuppressed,
      );
      if (_iosSent == next) return;
      _iosSent = next;
      unawaited(_updateIOS(
        iosPlayer, playing, effectiveAutoEnter, durationSeconds, positionSeconds,
        ++_iosUpdate, suppress: _autoEnterSuppressed,
      ));
      return;
    }
    final next = <String, Object>{
      ..._ratio(aspectRatio),
      'playing': playing,
      'hasPrevious': hasPrevious,
      'hasNext': hasNext,
      'autoEnter': effectiveAutoEnter,
    };
    if (mapEquals(next, _sent)) return;
    _sent = next;
    unawaited(
      AppDevice.channel
          .invokeMethod<void>('updatePictureInPicture', next)
          .catchError((Object _) {}),
    );
  }

  Future<void> _updateIOS(
    Player player,
    bool playing,
    bool autoEnter,
    double duration,
    double position,
    int revision, {
    bool suppress = false,
  }) async {
    try {
      final handle = await player.handle;
      if (_iosUpdate != revision) return;
      await _iosChannel.invokeMethod<void>('updatePictureInPicture', {
        'handle': handle,
        'playing': playing,
        'autoEnter': autoEnter,
        'duration': duration,
        'position': position,
        'suppress': suppress,
      });
    } catch (_) {}
  }

  void clear() {
    if (_ios) {
      if (_iosSent == null) return;
      _iosSent = null;
      _iosUpdate++;
    } else {
      if (_sent == null) return;
      _sent = null;
    }
    unawaited(
      _channel
          .invokeMethod<void>('updatePictureInPicture')
          .catchError((Object _) {}),
    );
  }

  Future<void> enter(double aspectRatio, {MiniWindowFrame? frame}) async {
    if (_ios && _active) {
      await _iosChannel
          .invokeMethod<void>('stopPictureInPicture')
          .catchError((Object _) {});
      return;
    }
    if (shown || !available) return;
    if (_system) {
      return _enterSystem(aspectRatio);
    }
    final ratio = _clampRatio(aspectRatio);
    _window = true;
    _windowRatio = ratio;
    notifyListeners();
    await WidgetsBinding.instance.endOfFrame;
    try {
      if (defaultTargetPlatform == TargetPlatform.windows) {
        await AppDevice.channel.invokeMethod<void>('setMiniWindow', {
          'enabled': true,
          'aspect': ratio,
          'alwaysOnTop': miniWindowOnTop.value,
          if (frame != null) ...{
            'left': frame.left.round(),
            'top': frame.top.round(),
            'extent': frame.extent.round(),
          },
        });
      } else {
        await _enterMac(ratio, frame);
      }
    } catch (_) {
      _window = false;
      notifyListeners();
    }
  }

  Future<void> _enterSystem(double aspectRatio) async {
    if (_ios) {
      _setPending();
    } else {
      _timer?.cancel();
      _pending = true;
      notifyListeners();
    }
    try {
      final status = await _channel.invokeMapMethod<String, dynamic>(
        'enterPictureInPicture',
        _ratio(aspectRatio),
      );
      if (status?['active'] == true || status?['requested'] == true) {
        if (!_ios && _pending) _setPending();
        return;
      }
    } catch (_) {}
    _pending = false;
    notifyListeners();
  }

  Future<void> _enterMac(double ratio, MiniWindowFrame? frame) async {
    final fullScreen = await windowManager.isFullScreen();
    if (fullScreen) {
      await windowManager.setFullScreen(false);
      await Future<void>.delayed(const Duration(milliseconds: 800));
    }
    final maximized = await windowManager.isMaximized();
    _macRestore = (
      bounds: await windowManager.getBounds(),
      maximized: maximized,
      fullScreen: fullScreen,
    );
    if (maximized) await windowManager.unmaximize();
    await windowManager.setTitleBarStyle(
      TitleBarStyle.hidden,
      windowButtonVisibility: false,
    );
    await windowManager.setMinimumSize(const Size(120, 120));
    await windowManager.setAlwaysOnTop(true);
    await windowManager.setAspectRatio(ratio);
    final size = _miniSize(ratio, frame?.extent ?? _miniExtent);
    if (frame != null) {
      await windowManager.setBounds(
        Rect.fromLTWH(frame.left, frame.top, size.width, size.height),
      );
    } else {
      await windowManager.setSize(size);
      await windowManager.setAlignment(Alignment.bottomRight);
    }
  }

  void resize(double aspectRatio) {
    final ratio = _clampRatio(aspectRatio);
    if (!_window || ratio == _windowRatio) return;
    _windowRatio = ratio;
    if (defaultTargetPlatform == TargetPlatform.windows) {
      unawaited(
        AppDevice.channel
            .invokeMethod<void>('setMiniWindow', {
              'enabled': true,
              'aspect': ratio,
            })
            .catchError((Object _) {}),
      );
      return;
    }
    unawaited(() async {
      try {
        final size = await windowManager.getSize();
        await windowManager.setAspectRatio(ratio);
        await windowManager.setSize(
          _miniSize(ratio, math.max(size.width, size.height)),
        );
      } catch (_) {}
    }());
  }

  Future<MiniWindowFrame?> exit() async {
    if (!_window) return null;
    MiniWindowFrame? frame;
    try {
      if (defaultTargetPlatform == TargetPlatform.windows) {
        final values = await AppDevice.channel.invokeMapMethod<String, dynamic>(
          'setMiniWindow',
          {'enabled': false},
        );
        if (values case {
          'left': final int left,
          'top': final int top,
          'extent': final int extent,
        }) {
          frame = (
            left: left.toDouble(),
            top: top.toDouble(),
            extent: extent.toDouble(),
          );
        }
      } else {
        frame = await _exitMac();
      }
    } catch (_) {}
    await applyWindowOnTop();
    await WidgetsBinding.instance.endOfFrame;
    _window = false;
    _windowRatio = null;
    notifyListeners();
    return frame;
  }

  Future<MiniWindowFrame> _exitMac() async {
    final bounds = await windowManager.getBounds();
    await windowManager.setAlwaysOnTop(false);
    await windowManager.setAspectRatio(0);
    await windowManager.setTitleBarStyle(TitleBarStyle.normal);
    await windowManager.setMinimumSize(desktopMinimumSize);
    if (_macRestore case final restore?) {
      await windowManager.setBounds(restore.bounds);
      if (restore.maximized) await windowManager.maximize();
      if (restore.fullScreen) await windowManager.setFullScreen(true);
    }
    _macRestore = null;
    return (
      left: bounds.left,
      top: bounds.top,
      extent: math.max(bounds.width, bounds.height),
    );
  }
}
