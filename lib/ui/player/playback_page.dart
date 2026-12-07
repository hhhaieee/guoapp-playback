import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:media_kit/media_kit.dart';

import '../../app_device.dart';
import '../../app_language.dart';
import '../../diary_service.dart';
import '../../local_store.dart';
import '../../picture_in_picture.dart';
import '../../playback_session.dart';
import '../../subtitle_controller.dart';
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
  const PlaybackPage({super.key, required this.store, required this.handle});
  final LocalStore store;
  final PlaybackHandle handle;

  @override
  State<PlaybackPage> createState() => _PlaybackPageState();
}

class _PlaybackPageState extends State<PlaybackPage> {
  final _padFullscreen = ValueNotifier(false);
  bool _windowFullscreen = false;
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
    widget.store.addListener(_storeChanged);
    _padFullscreen.addListener(_padFullscreenChanged);
    _pip.addListener(_pipChanged);
    _pip.onAction = _action;
    _bind();
    if (Platform.isIOS) {
      unawaited(SubtitleController.instance.loadStyle());
      unawaited(SubtitleController.instance.refreshModelStatus());
    }
    WidgetsBinding.instance.addPostFrameCallback((_) => _sync());
  }

  @override
  void dispose() {
    unawaited(VolumeKeysHud.instance.setPlayerMode(false, hudEnabled: true));
    _session.removeListener(_changed);
    widget.store.removeListener(_storeChanged);
    _pip.removeListener(_pipChanged);
    if (_pip.onAction == _action) _pip.onAction = null;
    _pip.clear();
    if (_pip.window) unawaited(_restore());
    unawaited(_playing?.cancel());
    unawaited(_pipPosition?.cancel());
    unawaited(SubtitleController.instance.reset());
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
    _syncSubtitle();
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
          widget.store.playbackPreferences.autoPictureInPicture &&
          // 后台播放与自动画中画互斥：选了后台播放就绝不自动进画中画。
          !widget.store.playbackPreferences.backgroundPlayback,
      duration: session.player.state.duration,
      position: session.player.state.position,
    );
    _pip.resize(session.aspectRatio);
  }

  /// 换集时自动加载已缓存字幕（仅在用户开启自动加载时）。生成仍需手动点按钮。
  String? _lastSubtitleKey;
  String? _lastLoggedSource;

  void _syncSubtitle() {
    if (!Platform.isIOS || _session.audio) return;
    // 打日志：宿主实际传来的 sourceId 原值 + 归一化值 + 白名单命中结果，
    // 用于核对它与站源模块 manifest 里的 id 是否一致（每个片源只打一次）。
    final rawSource = _session.subtitleSourceId;
    if (rawSource.isNotEmpty && rawSource != _lastLoggedSource) {
      _lastLoggedSource = rawSource;
      final normalized = LocalStore.normalizeSourceId(rawSource);
      DiaryService.add(
        '[Subtitle] sourceId 探测: 原值="$rawSource" 归一化="$normalized" '
        '命中白名单=${widget.store.subtitleEnabledFor(rawSource)} '
        '白名单=${widget.store.subtitleSources.join(",")}',
      );
    }
    if (!widget.store.autoLoadSubtitle) return;
    // 只有命中 sourceId 白名单的片源才可能加载字幕；短剧等其它片源直接跳过。
    if (!_session.subtitleEnabled) return;
    final key = _session.subtitleVideoKey;
    if (key.isEmpty || key == _lastSubtitleKey) return;
    _lastSubtitleKey = key;
    unawaited(_session.loadCachedSubtitle());
  }

  /// store 变化时无需再自动同步字幕：新方案由用户在播放器面板手动点「生成字幕」。
  void _storeChanged() {
    if (!mounted) return;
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

  Widget _page(BuildContext context) {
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
        onFullscreen: _wideVideo
            ? () => unawaited(
                AppDevice.setPlayerOrientation(PlayerOrientation.landscape),
              )
            : null,
        onMiniWindow: mini,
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
