import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:media_kit/media_kit.dart';

import '../../app_device.dart';
import '../../diary_service.dart';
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
  // 系统画中画需要 mpv 的真实播放位置持续驱动原生时间轴。session 内部的
  // position 监听只更新弹幕/预加载，不会 notifyListeners 到本页，因此这里
  // 单独监听 position，把最新位置经 _pip.update 传给 Swift。
  StreamSubscription<Duration>? _pipPosition;
  // 返回全屏后的恢复窗口（2 秒）：这段时间里 App 正从后台回前台，lifecycle
  // 滞后、PiP 又已退出。此间禁止用 lifecycle 覆盖播放状态、也屏蔽系统补发的
  // setPlaying 转发，让 _pipRestored 按小窗最后状态设好的播放/暂停稳定下来。
  DateTime? _pipRestoreGuardUntil;
  bool get _pipRestoring =>
      _pipRestoreGuardUntil != null &&
      DateTime.now().isBefore(_pipRestoreGuardUntil!);

  PlaybackSession get _session => widget.handle.session;

  bool _measure() =>
      _session.aspectKnown && _session.aspectRatio >= 1 && !_session.audio;

  bool get _television =>
      AppScope.formFactorOf(context) == FormFactor.television;

  @override
  void initState() {
    super.initState();
    DiaryService.add(
      '[Diag/D] ★PlaybackPage.initState pos=${widget.handle.session.player.state.position} lifecycle=${WidgetsBinding.instance.lifecycleState?.name ?? '?'}',
    );
    unawaited(
      VolumeKeysHud.instance.setPlayerMode(
        true,
        hudEnabled: widget.store.playbackPreferences.volumeKeysHud,
      ),
    );
    _session.addListener(_changed);
    _padFullscreen.addListener(_padFullscreenChanged);
    _pip.addListener(_pipChanged);
    _pip.onAction = _action;
    _pip.onRestore = _pipRestored;
    _bind();
    WidgetsBinding.instance.addPostFrameCallback((_) => _sync());
  }

  @override
  void dispose() {
    // 全链路诊断：播放页销毁往往是「画面卡住」的直接原因（clear → 原生 handle=nil）。
    // 记录销毁时刻的 PiP 状态与播放器状态，判断是正常退出还是画中画返回误触发。
    DiaryService.add(
      '[Diag/D] ★PlaybackPage.dispose lifecycle=${WidgetsBinding.instance.lifecycleState?.name ?? '?'} '
      'pipShown=${_pip.shown} pipActive=${_pip.active} pipLeaving=${_pip.leaving} '
      'pipRestoring=$_pipRestoring playing=${_session.player.state.playing} '
      'ready=${_session.ready} pos=${_session.player.state.position}\n'
      '${StackTrace.current}',
    );
    unawaited(VolumeKeysHud.instance.setPlayerMode(false, hudEnabled: true));
    _session.removeListener(_changed);
    _pip.removeListener(_pipChanged);
    if (_pip.onAction == _action) _pip.onAction = null;
    if (_pip.onRestore == _pipRestored) _pip.onRestore = null;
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
    // position 变化只喂给画中画时间轴，不触发整页 setState。
    // _pip.update 内部按 0.5 秒去重，高频调用不会产生高频原生通信。
    _pipPosition = player.stream.position.listen((_) => _syncPipPosition());
  }

  // 诊断：每 2 秒读一次 mpv 的 vid / current-vo，确认「字幕在动但画面卡住」
  // 是不是 vid 被设成 no（关视频输出）导致。
  DateTime? _vidDiagAt;

  /// 仅把播放状态与真实位置同步给系统画中画（iOS 真 PiP 时间轴驱动）。
  void _syncPipPosition() {
    if (!mounted) return;
    final session = _session;
    final diagNow = DateTime.now();
    if (_vidDiagAt == null ||
        diagNow.difference(_vidDiagAt!).inSeconds >= 2) {
      _vidDiagAt = diagNow;
      final platform = session.player.platform;
      if (platform is NativePlayer) {
        unawaited(() async {
          try {
            final vid = await platform.getProperty('vid');
            final vo = await platform.getProperty('current-vo');
            DiaryService.add(
              '[Diag/S] mpv状态 vid=$vid vo=$vo playing=${session.player.state.playing} pipActive=${_pip.active}',
            );
          } catch (_) {}
        }());
      }
    }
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
      autoEnter:
          session.player.state.playing &&
          !_television &&
          !_audio &&
          widget.store.playbackPreferences.autoPictureInPicture,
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
      autoEnter:
          playing &&
          !_television &&
          !_audio &&
          widget.store.playbackPreferences.autoPictureInPicture,
      duration: session.player.state.duration,
      position: session.player.state.position,
    );
    _pip.resize(session.aspectRatio);
  }

  void _pipChanged() {
    if (!mounted) return;
    final shown = _pip.shown;
    DiaryService.add(
      '[Diag/D] _pipChanged shown=$shown active=${_pip.active} leaving=${_pip.leaving} lifecycle=${WidgetsBinding.instance.lifecycleState?.name ?? '?'} mounted=$mounted',
    );
    if (shown && !_shown) _closeRoutesAbove();
    if (!shown && _shown) _pageScope.requestFocus();
    _shown = shown;
    // 系统画中画激活期间保留媒体控制，控制中心/线控/画中画的换集、
    // 选集面板切季命令才能送达（此时后台播放被互斥关闭）。
    if (Platform.isIOS) _session.setPipActive(_pip.systemWindowActive);
    if (!_television) {
      // 点「返回全屏」时，系统先发 restore（_pipRestored 已按小窗状态设好
      // 播放/暂停），随后 PiP stop 才走到这里。此刻 lifecycle 还滞后在后台
      // （hidden/paused），PiP 又已退出，playerVisible 会误判为不可见，
      // setForeground(false) 会把刚恢复的播放又暂停。恢复窗口内跳过，
      // 播放状态只由 _pipRestored 决定；真正的可见性由随后 App 回到
      // resumed 时各播放器页的 didChangeAppLifecycleState 正常更新。
      if (!_pipRestoring) {
        _session.setForeground(
          playerVisible(WidgetsBinding.instance.lifecycleState),
        );
      }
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
    DiaryService.add('[PiP/D] ★执行action=$action seconds=$seconds 当前pos=${_session.player.state.position}');
    // 返回全屏恢复窗口内，忽略系统补发的 play/pause/toggle：状态已由
    // _pipRestored 按小窗最后状态设好，系统默认的「恢复即播放」会把它翻反。
    // seek/换集命令不受影响，画中画内的正常点按也早于恢复窗口，不受影响。
    if ((action == 'play' || action == 'pause' || action == 'toggle') &&
        _pipRestoring) {
      DiaryService.add('[PiP/D] 恢复窗口内忽略系统补发 $action');
      return;
    }
    switch (action) {
      // 系统画中画点快进/后退时，iOS 会在同一瞬间连发 pause→seek→play。
      // 绝不能用 togglePlayback() 的翻转语义：pause 尚未异步生效时 play 读到的
      // player.state.playing 仍是旧值 true，导致 play 被跳过、播放器停在暂停态，
      // 表现为「快进失效 / 后退时好时坏」。改用幂等的显式设置，不受异步状态影响。
      case 'play':
        _session.resumeFromPictureInPicture();
      case 'pause':
        _session.pauseFromPictureInPicture();
      case 'toggle':
        _session.togglePlayback();
      case 'previous':
        unawaited(_session.previous());
      case 'next':
        unawaited(_session.next());
      case 'seek':
        // 系统画中画快进/快退按钮：按系统给的秒数相对跳转。
        if (seconds != null) _session.seekBy(seconds.round());
    }
  }

  /// 画中画点「返回」：解除画面锁，并按小窗里最后的播放状态对齐播放器——
  /// 小窗在播则继续播，小窗已暂停则保持暂停，不被系统默认恢复播放覆盖。
  void _pipRestored(bool playing) {
    DiaryService.add('[PiP/D] ★_pipRestored playing=$playing 当前pos=${_session.player.state.position} 当前playing=${_session.player.state.playing}');
    // 开启 2 秒恢复窗口：随后的 PiP stop 不得用滞后 lifecycle 覆盖状态，
    // 系统补发的 setPlaying 转发也在此窗口内被忽略。时间窗自动失效，无残留。
    _pipRestoreGuardUntil = DateTime.now().add(const Duration(seconds: 2));
    // 关键：在 session 层也开启恢复保护，且必须早于下面的 resume/pause。
    // 竖屏视频走 PortraitPlayerPage，它自己的 didChangeAppLifecycleState
    // 会用滞后的 lifecycle 调 setForeground(false)，把刚恢复的播放又暂停；
    // 这条路径不经过本页的 _pipChanged，只有下沉到 session 才挡得住。
    _session.beginPipRestore(playing);
    _session.setLocked(false);
    // 无条件按小窗里的播放状态幂等设置：在播则续播、暂停则保持暂停。
    // 不比较 player.state.playing —— 恢复瞬间它可能还没反映 PiP 里的操作，
    // 比较会导致判断失效。两个方法都是幂等的，重复调用无副作用。
    if (playing) {
      _session.resumeFromPictureInPicture();
    } else {
      _session.pauseFromPictureInPicture();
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

  KeyEventResult _key(FocusNode _, KeyEvent event) {
    final key = event.logicalKey;
    final size = MediaQuery.sizeOf(context);
    final form = AppScope.formFactorOf(context);
    if (!desktopPlatform ||
        form != FormFactor.window && form != FormFactor.pad ||
        _padFullscreen.value ||
        _windowFullscreen ||
        size.width > size.height ||
        key != LogicalKeyboardKey.f11 &&
            key != LogicalKeyboardKey.enter &&
            key != LogicalKeyboardKey.numpadEnter) {
      return KeyEventResult.ignored;
    }
    if (event is KeyDownEvent) _padFullscreen.value = true;
    return KeyEventResult.handled;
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
          onKeyEvent: _key,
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
                child: const Text('返回播放器'),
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
        FormFactor.phone
            when _wideVideo &&
                !widget.store.playbackPreferences.portraitStyleForWide =>
          LandscapePlayerPage(
            store: widget.store,
            handle: widget.handle,
            onMiniWindow: mini,
          ),
        FormFactor.phone => PortraitPlayerPage(
          store: widget.store,
          handle: widget.handle,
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
            onMiniWindow: mini,
          );
  }
}
