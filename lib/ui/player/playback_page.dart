import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:media_kit/media_kit.dart';

import '../../app_device.dart';
import '../../app_language.dart';
import '../../local_store.dart';
import '../../picture_in_picture.dart';
import '../../playback_session.dart';
import '../../volume_keys_hud.dart';
import '../app_scope.dart';
import 'audio_player_page.dart';
import 'landscape_player_page.dart';
import 'mini_player.dart';
import 'playback_handle.dart';
import 'player_page.dart';
import 'portrait_player_page.dart';
import 'television_player_page.dart';
import 'window_fullscreen.dart';

class PlaybackPage extends StatefulWidget {
  const PlaybackPage({
    super.key,
    required this.store,
    required this.handle,
    this.feedMode = false,
  });
  final LocalStore store;
  final PlaybackHandle handle;
  /// 推荐刷剧流内嵌：禁用竖屏播放器内部的切集滑动，让上滑手势换剧。
  final bool feedMode;

  @override
  State<PlaybackPage> createState() => _PlaybackPageState();
}

class _PlaybackPageState extends State<PlaybackPage> {
  final _padFullscreen = ValueNotifier(false);
  bool _windowFullscreen = false;
  /// 推荐流点全屏后临时置 true，脱离刷剧 UI 走标准播放器；退出时复位。
  bool _feedFullscreen = false;
  /// 进入全屏那一刻锁定的方向：横屏资源走横屏播放器，竖屏资源走竖屏播放器。
  /// 用快照避免全屏期间宽高比变化导致播放器来回切换。
  bool _feedFullscreenWide = false;
  /// 推荐流竖屏资源在常规竖屏播放器里再次点全屏后，进入「常规全屏」
  /// （横屏铺满的 LandscapePlayerPage）的子态。退出全屏时复位。
  bool _feedNormalFullscreen = false;
  final _pageScope = FocusScopeNode(debugLabel: 'playbackPage');
  final _pip = PictureInPicture.instance;
  late bool _wideVideo = _measure();
  late bool _audio = _session.audio;
  MediaQueryData? _media;
  bool _shown = false;
  bool _locked = false;
  Player? _bound;
  StreamSubscription<bool>? _playing;
  // 系统画中画需要 mpv 的真实播放位置校准点播 timeRange（换集/seek 后）。
  // 单独监听 position，只喂画中画时间轴，不触发整页 setState。
  StreamSubscription<Duration>? _pipPosition;

  PlaybackSession get _session => widget.handle.session;

  bool _measure() =>
      _session.aspectKnown && _session.aspectRatio >= 1 && !_session.audio;

  bool get _television =>
      AppScope.formFactorOf(context) == FormFactor.television;

  @override
  void initState() {
    super.initState();
    unawaited(VolumeKeysHud.instance.setPlayerMode(true, hudEnabled: true));
    _session.addListener(_changed);
    _padFullscreen.addListener(_padFullscreenChanged);
    _pip.addListener(_pipChanged);
    _pip.onAction = _action;
    _bind();
    WidgetsBinding.instance.addPostFrameCallback((_) => _sync());
  }

  @override
  void dispose() {
    if (widget.feedMode && _feedFullscreen) {
      recommendFullscreen.value = false;
    }
    unawaited(VolumeKeysHud.instance.setPlayerMode(false, hudEnabled: true));
    _session.removeListener(_changed);
    _pip.removeListener(_pipChanged);
    if (_pip.onAction == _action) _pip.onAction = null;
    _pip.clear();
    if (_pip.window) unawaited(_restore());
    unawaited(_playing?.cancel());
    unawaited(_pipPosition?.cancel());
    _pageScope.dispose();
    if (_padFullscreen.value) _applyPadFullscreen(false);
    _padFullscreen.dispose();
    unawaited(AppDevice.resetBrightness());
    widget.handle.dispose();
    super.dispose();
  }

  void _changed() {
    _bind();
    _sync();
    final wide = _measure();
    final audio = _session.audio;
    if (wide != _wideVideo || audio != _audio) {
      setState(() {
        _wideVideo = wide;
        _audio = audio;
      });
    }
    if (_session.locked != _locked) {
      _locked = _session.locked;
      _holdOrientation(_locked);
    }
  }

  void _holdOrientation(bool locked) {
    if (desktopPlatform) return;
    if (!locked) {
      unawaited(AppDevice.releaseHeldOrientation());
      return;
    }
    final landscape =
        (_media ?? MediaQuery.of(context)).orientation == Orientation.landscape;
    unawaited(AppDevice.holdOrientation(landscape: landscape));
  }

  void _bind() {
    final player = _session.player;
    if (identical(player, _bound)) return;
    _bound = player;
    unawaited(_playing?.cancel());
    unawaited(_pipPosition?.cancel());
    _playing = player.stream.playing.listen((_) => _sync());
    // position 变化只喂画中画时间轴，_pip.update 内部按 0.5 秒去重，
    // 不会产生高频原生通信；不触发整页 setState。
    _pipPosition = player.stream.position.listen((_) => _syncPipPosition());
  }

  /// 仅把播放状态与真实位置同步给系统画中画（点播 timeRange 基准）。
  void _syncPipPosition() {
    if (!mounted) return;
    final session = _session;
    final iosVideo =
        Platform.isIOS &&
        !session.audio &&
        (session.ready && session.aspectKnown || _pip.active);
    if (!iosVideo) return;
    _pip.update(
      aspectRatio: session.aspectRatio,
      playing: session.player.state.playing,
      hasPrevious: session.hasPrevious,
      hasNext: session.hasNext,
      iosPlayer: session.player,
      // autoEnter 只反映「用户是否选了自动画中画模式」，绝不含 playing：
      // 换集/暂停瞬间 playing=false 会把 autoEnter 同步成 false，原生据此误摘
      // 视频源 layer，导致自动画中画时灵时不灵。偏好是稳定值，不受播放状态波动。
      autoEnter:
          !_television &&
          !_audio &&
          // 推荐刷剧流内不自动进入画中画：切剧/切 tab 频繁，系统 PiP 会打断沉浸刷剧。
          !widget.feedMode &&
          widget.store.playbackPreferences.autoPictureInPicture &&
          // 后台播放与自动画中画互斥：选了后台播放就绝不自动进画中画。
          !widget.store.playbackPreferences.backgroundPlayback,
      duration: session.player.state.duration,
      position: session.player.state.position,
    );
  }

  void _sync() {
    if (!mounted) return;
    final session = _session;
    final playing = session.player.state.playing;
    final iosVideo =
        Platform.isIOS &&
        !session.audio &&
        (session.ready && session.aspectKnown || _pip.active);
    _pip.update(
      aspectRatio: session.aspectRatio,
      playing: playing,
      hasPrevious: session.hasPrevious,
      hasNext: session.hasNext,
      iosPlayer: iosVideo ? session.player : null,
      // autoEnter 只反映「用户是否选了自动画中画模式」，绝不含 playing：
      // 换集/暂停瞬间 playing=false 会把 autoEnter 同步成 false，原生据此误摘
      // 视频源 layer，导致自动画中画时灵时不灵。偏好是稳定值，不受播放状态波动。
      autoEnter:
          !_television &&
          !_audio &&
          // 推荐刷剧流内不自动进入画中画：切剧/切 tab 频繁，系统 PiP 会打断沉浸刷剧。
          !widget.feedMode &&
          widget.store.playbackPreferences.autoPictureInPicture &&
          // 后台播放与自动画中画互斥：选了后台播放就绝不自动进画中画。
          !widget.store.playbackPreferences.backgroundPlayback,
      duration: session.player.state.duration,
      position: session.player.state.position,
    );
    _pip.resize(session.aspectRatio);
  }

  void _pipChanged() {
    if (!mounted) return;
    final shown = _pip.shown;
    if (shown && !_shown) _closeRoutesAbove();
    if (!shown && _shown) _pageScope.requestFocus();
    _shown = shown;
    if (!_television) {
      _session.setForeground(
        playerVisible(WidgetsBinding.instance.lifecycleState),
      );
    }
    _sync();
    setState(() {});
  }

  void _closeRoutesAbove() {
    final route = ModalRoute.of(context);
    if (route == null || route.isCurrent) return;
    Navigator.of(context).popUntil((other) => other == route);
  }

  void _action(String action, [double? seconds]) {
    switch (action) {
      case 'play':
        if (!_session.player.state.playing) _session.togglePlayback();
      case 'pause':
        if (_session.player.state.playing) _session.togglePlayback();
      case 'toggle':
        _session.togglePlayback();
      case 'previous':
        unawaited(_session.previous());
      case 'next':
        unawaited(_session.next());
      case 'seek':
        // 系统画中画快进/快退按钮：按系统给的秒数相对跳转。
        if (seconds != null) _session.seekBy(seconds.round());
      case 'restore':
        // 画中画点「返回全屏」：自动解除播放器应用内锁屏（不是系统锁屏）。
        _session.setLocked(false);
    }
  }

  Future<void> _enterMini() async {
    _closeRoutesAbove();
    _session.setLocked(false);
    await _pip.enter(_session.aspectRatio, frame: widget.store.miniWindow);
  }

  Future<void> _restore() async {
    final frame = await _pip.exit();
    if (frame != null) {
      unawaited(widget.store.setMiniWindow(frame).catchError((Object _) {}));
    }
  }

  Future<void> _close() async {
    await _restore();
    if (mounted) Navigator.pop(context);
  }

  void _padFullscreenChanged() {
    _applyPadFullscreen(_padFullscreen.value);
    setState(() {});
  }

  void _applyPadFullscreen(bool full) {
    if (desktopPlatform) {
      unawaited(setWindowFullScreen(full));
      return;
    }
    unawaited(
      AppDevice.setPlayerOrientation(
        full ? PlayerOrientation.lockedLandscape : PlayerOrientation.auto,
      ),
    );
    unawaited(
      SystemChrome.setEnabledSystemUIMode(
        full ? SystemUiMode.immersiveSticky : SystemUiMode.edgeToEdge,
      ).catchError((Object _) {}),
    );
  }

  @override
  Widget build(BuildContext context) {
    final live = MediaQuery.of(context);
    final ios = Platform.isIOS;
    final shown = ios
        ? _pip.systemWindowActive
        : _pip.shown || _pip.leaving && live.size != _media?.size;
    if (!shown || _media == null) _media = live;
    return Stack(
      fit: StackFit.expand,
      children: [
        FocusScope(
          node: _pageScope,
          autofocus: true,
          descendantsAreFocusable: !ios || !shown,
          child: Offstage(
            offstage: shown,
            child: MediaQuery(
              data: _media!,
              child: Builder(builder: _page),
            ),
          ),
        ),
        if (ios && shown)
          Scaffold(
            body: Center(
              child: OutlinedButton(
                onPressed: () => unawaited(_enterMini()),
                child: Text(tr('返回播放器')),
              ),
            ),
          )
        else if (shown)
          _pip.window
              ? MiniWindowView(
                  handle: widget.handle,
                  onRestore: () => unawaited(_restore()),
                  onClose: () => unawaited(_close()),
                )
              : PictureInPictureView(handle: widget.handle),
      ],
    );
  }

  /// 推荐流里点全屏：按资源方向进入对应的常规播放器。
  /// 横屏资源→标准横屏播放器，竖屏资源→常规竖屏播放器，两者都锁相应方向。
  /// 同时把当前剧纳入观看历史：点进全屏视为开始「认真看」这部剧。
  void _enterFeedFullscreen() {
    if (_feedFullscreen) return;
    final wide = _wideVideo;
    setState(() {
      _feedFullscreen = true;
      _feedFullscreenWide = wide;
      _feedNormalFullscreen = false;
    });
    recommendFullscreen.value = true;
    unawaited(_session.beginHistoryRecording());
    unawaited(
      AppDevice.setPlayerOrientation(
        wide ? PlayerOrientation.lockedLandscape : PlayerOrientation.lockedPortrait,
      ),
    );
  }

  /// 标准全屏播放器退出：回到推荐刷剧流。
  void _exitFeedFullscreen() {
    if (!_feedFullscreen) return;
    setState(() {
      _feedFullscreen = false;
      _feedNormalFullscreen = false;
    });
    recommendFullscreen.value = false;
    unawaited(AppDevice.setPlayerOrientation(PlayerOrientation.portrait));
  }

  /// 推荐流竖屏资源的常规竖屏播放器里点「全屏」：进入常规全屏（横屏铺满播放器）。
  /// 与第一次从刷剧点全屏不同——那次按资源方向分流，这次明确进标准横屏全屏。
  /// 退出全屏箭头 / 系统返回仍由 onExit(_exitFeedFullscreen) 回到刷剧流。
  void _enterFeedNormalFullscreen() {
    if (_feedNormalFullscreen) return;
    setState(() => _feedNormalFullscreen = true);
    unawaited(AppDevice.setPlayerOrientation(PlayerOrientation.landscape));
  }

  Widget _page(BuildContext context) {
    // 推荐流的全屏态：脱离刷剧 UI，按资源方向进入对应的常规播放器。
    // 横屏资源→标准横屏播放器；竖屏资源→常规竖屏播放器。两者返回都回刷剧流。
    if (widget.feedMode && _feedFullscreen) {
      final mini = _pip.available && (!Platform.isIOS || !_audio)
          ? () => unawaited(_enterMini())
          : null;
      // 横屏资源，或竖屏资源在常规竖屏播放器里再次点全屏进入的「常规全屏」：
      // 统一走横屏铺满的标准全屏播放器，退出/返回仍回刷剧流。
      if (_feedFullscreenWide || _feedNormalFullscreen) {
        return LandscapePlayerPage(
          store: widget.store,
          handle: widget.handle,
          followSensor: false,
          onFullscreen: _exitFeedFullscreen,
          // 退出全屏箭头/系统返回键都回到推荐刷剧流。
          onExit: _exitFeedFullscreen,
          onMiniWindow: mini,
        );
      }
      // 竖屏资源：常规竖屏播放器（带标题 / 选集 / 详情 / 设置）。
      // 点全屏进入常规全屏（不再直接退回刷剧）；返回箭头仍回刷剧流。
      return PortraitPlayerPage(
        store: widget.store,
        handle: widget.handle,
        onFullscreen: _enterFeedNormalFullscreen,
        onExit: _exitFeedFullscreen,
        onMiniWindow: mini,
      );
    }
    final form = AppScope.formFactorOf(context);
    final mini = _pip.available && (!Platform.isIOS || !_audio)
        ? () => unawaited(_enterMini())
        : null;
    if (_audio && form != FormFactor.television) {
      return AudioPlayerPage(
        store: widget.store,
        handle: widget.handle,
        onMiniWindow: mini,
      );
    }
    if (desktopPlatform) {
      final size = MediaQuery.sizeOf(context);
      return switch (form) {
        FormFactor.phone when _padFullscreen.value => _padPage(context, mini),
        FormFactor.phone
            when _wideVideo &&
                !widget.feedMode &&
                !widget.store.playbackPreferences.portraitStyleForWide =>
          LandscapePlayerPage(
            store: widget.store,
            handle: widget.handle,
            onFullscreen: () => _padFullscreen.value = true,
            onMiniWindow: mini,
          ),
        FormFactor.phone => PortraitPlayerPage(
          store: widget.store,
          handle: widget.handle,
          onShortcutFullscreen: () => _padFullscreen.value = true,
          onMiniWindow: mini,
          feedMode: widget.feedMode,
        ),
        FormFactor.pad => _padPage(context, mini),
        FormFactor.window
            when !_windowFullscreen &&
                (_padFullscreen.value || size.width <= size.height) =>
          _padPage(context, mini),
        FormFactor.window => PlayerPage(
          store: widget.store,
          handle: widget.handle,
          onWindowFullscreen: (value) => _windowFullscreen = value,
          onMiniWindow: mini,
        ),
        FormFactor.television => TelevisionPlayerPage(handle: widget.handle),
      };
    }
    final portraitStyle = widget.store.playbackPreferences.portraitStyleForWide;
    return switch (form) {
      FormFactor.pad || FormFactor.window => _padPage(context, mini),
      FormFactor.phone
          when _wideVideo &&
              !widget.feedMode &&
              !(portraitStyle &&
                  MediaQuery.orientationOf(context) == Orientation.portrait) =>
        LandscapePlayerPage(
          store: widget.store,
          handle: widget.handle,
          followSensor: !portraitStyle,
          onMiniWindow: mini,
        ),
      FormFactor.phone => PortraitPlayerPage(
        store: widget.store,
        handle: widget.handle,
        // 推荐刷剧流：点全屏脱离刷剧 UI，进入与资源方向一致的常规播放器
        // （竖屏剧→竖屏播放器，横屏剧→横屏播放器），由 _enterFeedFullscreen 分流。
        onFullscreen: widget.feedMode
            ? _enterFeedFullscreen
            : _wideVideo
            ? () => unawaited(
                AppDevice.setPlayerOrientation(PlayerOrientation.landscape),
              )
            : null,
        onShortcutFullscreen: widget.feedMode ? _enterFeedFullscreen : null,
        onMiniWindow: mini,
        feedMode: widget.feedMode,
      ),
      FormFactor.television => TelevisionPlayerPage(handle: widget.handle),
    };
  }

  Widget _padPage(BuildContext context, VoidCallback? mini) {
    final size = MediaQuery.sizeOf(context);
    if (_padFullscreen.value || size.width > size.height) {
      return PlayerPage(
        store: widget.store,
        handle: widget.handle,
        padFullscreen: _padFullscreen,
        onMiniWindow: mini,
      );
    }
    final portraitStyle = widget.store.playbackPreferences.portraitStyleForWide;
    return _wideVideo && !portraitStyle
        ? LandscapePlayerPage(
            store: widget.store,
            handle: widget.handle,
            onFullscreen: () => _padFullscreen.value = true,
            onMiniWindow: mini,
          )
        : PortraitPlayerPage(
            store: widget.store,
            handle: widget.handle,
            onFullscreen: _wideVideo ? () => _padFullscreen.value = true : null,
            onShortcutFullscreen: desktopPlatform
                ? () => _padFullscreen.value = true
                : null,
            onMiniWindow: mini,
          );
  }
}
