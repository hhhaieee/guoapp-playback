import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../app_build.dart';
import '../../app_device.dart';
import '../../app_language.dart';
import '../../core_bridge.dart';
import '../../download_preferences.dart';
import '../../local_store.dart';
import '../../media_controls.dart';
import '../../mini_edge_snap.dart';
import '../../models.dart';
import '../../playback_preferences.dart';
import '../../resource_settings.dart';
import '../../resource_settings_editor.dart';
import '../../subtitle_controller.dart';
import '../../window_on_top.dart';
import '../app_scope.dart';
import '../player/danmaku_settings.dart';
import '../update_prompt.dart';
import '../users/users_view.dart';
import '../widgets/focus_ring.dart';
import '../widgets/form_text_field.dart';
import '../widgets/group_card.dart';
import 'appearance_settings.dart';
import 'backup_actions.dart';
import 'source_diagnosis_view.dart';
import 'boss_key_tile.dart';
import 'diary_view.dart';
import 'settings_rows.dart';
import 'player_bindings_settings.dart';
import 'storage_view.dart';
import 'webdav_card.dart';

enum SettingsGroup {
  appearance('外观', Icons.palette_outlined),
  playback('播放', Icons.play_arrow_rounded),
  bindings('控制', Icons.keyboard_outlined),
  danmaku('弹幕', Icons.subtitles_outlined),
  slacking('摸鱼', Icons.set_meal_outlined),
  download('下载', Icons.download_rounded),
  storage('存储', Icons.folder_outlined),
  backup('备份', Icons.cloud_sync_outlined),
  proxy('代理', Icons.language_rounded),
  users('用户', Icons.manage_accounts_outlined),
  about('关于', Icons.info_outline_rounded),
  diagnostics('诊断', Icons.receipt_long_outlined);

  const SettingsGroup(this._label, this.icon);
  final String _label;
  String get label => tr(_label);
  final IconData icon;

  bool visibleFor({required bool television}) => switch (this) {
    bindings => desktopPlatform && !television,
    slacking => Platform.isWindows || Platform.isMacOS,
    _ => true,
  };
}

typedef OpenSubpage = void Function(String title, WidgetBuilder body);

String get adminOnly => tr('需要管理员');
String get _noDownload => tr('当前用户没有下载权限');
Map<String, String> get _proxyModes => {
  'auto': tr('自动'),
  'direct': tr('直连'),
  'manual': tr('手动代理'),
};
Map<String, String> get _sourceProxyModes => {
  'follow': tr('跟随全局'),
  ..._proxyModes,
};
const _counts = {1: '1', 2: '2', 3: '3', 4: '4', 5: '5', 6: '6'};
Map<AndroidPlayerEngine, String> get _androidEngines => {
  AndroidPlayerEngine.exoplayer: tr('ExoPlayer（默认）'),
  AndroidPlayerEngine.mpv: tr('mpv（兼容）'),
};
Map<TelevisionDecoder, String> get _exoDecoders => {
  TelevisionDecoder.optimized: tr('默认（硬解优先）'),
  TelevisionDecoder.software: tr('软解（兼容）'),
};
Map<TelevisionDecoder, String> get _decoders => {
  TelevisionDecoder.optimized: tr('默认'),
  TelevisionDecoder.hardware: tr('硬解（兼容）'),
  TelevisionDecoder.software: tr('软解（兼容）'),
};
Map<TelevisionDecoder, String> get _iosDecoders => {
  ..._decoders,
  TelevisionDecoder.hardwareDirect: tr('硬解（直通）'),
};
Map<TelevisionDecoder, String> get _androidDecoders => {
  ..._decoders,
  TelevisionDecoder.hardwareDirect: tr('硬解（直通）'),
};
const _links = [
  [
    ('GitHub · 重建版', 'https://github.com/hhhaieee/guoapp-playback'),
    ('GitHub · 原作者', 'http://github.com/Xanerix/guoapp'),
  ],
  [
    ('Telegram · 交流群组', 'https://t.me/+YSqr4JMPdSg2YWJl'),
    ('Telegram · 更新频道', 'https://t.me/+Wzj_vGsELV04OTc9'),
  ],
];

class SettingsSection extends StatelessWidget {
  const SettingsSection({
    super.key,
    required this.group,
    required this.store,
    required this.editor,
    required this.open,
  });
  final SettingsGroup group;
  final LocalStore store;
  final ResourceSettingsEditor editor;
  final OpenSubpage open;

  Future<void> _saveResource(BuildContext context, ResourceSettings settings) =>
      saveSetting(context, () => editor.save(settings));

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: Listenable.merge([store, editor]),
    builder: (context, _) => group == SettingsGroup.appearance
        ? AppearanceSettings(store: store)
        : Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            spacing: 12,
            children: switch (group) {
              SettingsGroup.playback => _playback(context),
              SettingsGroup.danmaku => _danmaku(context),
              SettingsGroup.bindings => [PlayerBindingsSettings(store: store)],
              SettingsGroup.slacking => _slacking(context),
              SettingsGroup.download => _download(context),
              SettingsGroup.storage => _storage(),
              SettingsGroup.backup => _backup(),
              SettingsGroup.proxy => _proxy(context),
              SettingsGroup.users => [UsersView(store: store, open: open)],
              SettingsGroup.about => _about(context),
              SettingsGroup.diagnostics => _diagnostics(context),
              _ => const [],
            },
          ),
  );

  Widget? _editorError() => switch (editor.error) {
    final error? => SettingsTile(
      title: tr('无法读取网络与下载设置'),
      subtitle: error,
      trailing: const Icon(Icons.refresh_rounded),
      onTap: editor.load,
    ),
    null => null,
  };

  List<Widget> _danmaku(BuildContext context) {
    final preferences = store.playbackPreferences;
    void savePreferences(PlaybackPreferences next) =>
        saveSetting(context, () => store.setPlaybackPreferences(next));
    return [
      SettingsCard(
        children: [
          SwitchTile(
            title: tr('显示弹幕'),
            subtitle: tr('与播放页的弹幕开关同步'),
            value: preferences.danmaku,
            onChanged: (value) =>
                savePreferences(preferences.copyWith(danmaku: value)),
          ),
        ],
      ),
      SettingsCard(
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 4, 16, 12),
            child: DanmakuSettings(
              preferences: preferences,
              save: savePreferences,
            ),
          ),
        ],
      ),
    ];
  }

  List<Widget> _playback(BuildContext context) {
    final preferences = store.playbackPreferences;
    final television = AppScope.of(context).television;
    void savePreferences(PlaybackPreferences next) =>
        saveSetting(context, () => store.setPlaybackPreferences(next));
    return [
      SettingsCard(
        children: [
          ValueTile<double>(
            title: tr('默认倍速'),
            subtitle: tr('与播放器内设置同步'),
            options: {for (final speed in playbackSpeeds) speed: '${speed}x'},
            value: preferences.speed,
            onChanged: (speed) =>
                savePreferences(preferences.copyWith(speed: speed)),
          ),
          ValueTile<double>(
            title: tr('长按倍速'),
            subtitle: tr('按住画面或方向键时临时使用的倍速'),
            options: {for (final speed in boostSpeeds) speed: '${speed}x'},
            value: preferences.boostSpeed,
            onChanged: (speed) =>
                savePreferences(preferences.copyWith(boostSpeed: speed)),
          ),
          ValueTile<int>(
            title: tr('默认清晰度'),
            subtitle: tr('指定清晰度不可用时，使用源站可用画质'),
            options: {
              for (final quality in {
                ...DownloadPreferences.qualities,
                preferences.quality,
              }.toList()..sort((a, b) => b - a))
                quality: quality == 0 ? tr('自动（优先高清）') : '${quality}P',
            },
            value: preferences.quality,
            onChanged: (quality) =>
                savePreferences(preferences.copyWith(quality: quality)),
          ),
        ],
      ),
      SettingsCard(
        children: [
          if (Platform.isAndroid)
            ValueTile<AndroidPlayerEngine>(
              title: tr('播放内核'),
              subtitle: tr(
                'ExoPlayer 占用更低、支持单实例无感连播；播放失败会自动改用 mpv，也可手动切换，下次打开视频时生效',
              ),
              options: _androidEngines,
              value: preferences.androidEngine,
              onChanged: (engine) =>
                  savePreferences(preferences.copyWith(androidEngine: engine)),
            ),
          ValueTile<TelevisionDecoder>(
            title: tr('解码方式'),
            subtitle: Platform.isIOS
                ? tr('默认和硬解直通支持画中画，遇到播放问题可切换兼容模式。下次打开视频时生效')
                : Platform.isAndroid &&
                      preferences.androidEngine == AndroidPlayerEngine.exoplayer
                ? tr('硬解失败会自动回退系统软解，画面异常时可手动切换软解。下次打开视频时生效')
                : tr('有声音没画面或卡顿时可换兼容方式，下次打开视频时生效'),
            options: Platform.isAndroid
                ? (preferences.androidEngine == AndroidPlayerEngine.exoplayer
                      ? _exoDecoders
                      : _androidDecoders)
                : Platform.isIOS
                ? _iosDecoders
                : _decoders,
            value:
                Platform.isAndroid &&
                    preferences.androidEngine ==
                        AndroidPlayerEngine.exoplayer &&
                    preferences.televisionDecoder != TelevisionDecoder.software
                ? TelevisionDecoder.optimized
                : preferences.televisionDecoder,
            onChanged: (decoder) => savePreferences(
              preferences.copyWith(televisionDecoder: decoder),
            ),
          ),
          if (Platform.isAndroid) const _RenderingTile(),
          if (!Platform.isAndroid ||
              preferences.androidEngine == AndroidPlayerEngine.mpv)
            SwitchTile(
              title: tr('预开下一集'),
              subtitle: tr('提前打开下一集的播放器，切集无需等待'),
              value: preferences.preopens(television: television),
              onChanged: (value) =>
                  savePreferences(preferences.copyWith(preopen: value)),
            ),
          if (!television)
            SwitchTile(
              title: tr('横屏视频也使用竖屏样式'),
              subtitle: Platform.isAndroid || Platform.isIOS
                  ? tr('竖屏观看横屏视频时画面居中，上下滑动切集，点选集右边的按钮进入全屏')
                  : tr('窗口竖长时横屏视频画面居中，滚轮切集，点选集右边的按钮进入全屏'),
              value: preferences.portraitStyleForWide,
              onChanged: (value) => savePreferences(
                preferences.copyWith(portraitStyleForWide: value),
              ),
            ),
          if (!television)
            SwitchTile(
              title: tr('点开剧集直接播放'),
              subtitle: tr('跳过详情页直接进入播放，返回时回到列表'),
              value: preferences.directPlay,
              onChanged: (value) =>
                  savePreferences(preferences.copyWith(directPlay: value)),
            ),
        ],
      ),
      if (!television)
        SettingsCard(
          children: [
            ValueTile<PlayerActionButton>(
              title: tr('控制栏附加按钮'),
              subtitle: tr('选择播放器控制栏显示画中画或投屏按钮；选择不显示则彻底隐藏'),
              options: {
                for (final action in PlayerActionButton.values)
                  action: action.label,
              },
              value: preferences.actionButton,
              onChanged: (value) =>
                  savePreferences(preferences.copyWith(actionButton: value)),
            ),
            ValueTile<PrebufferSize>(
              title: tr('长视频预缓冲'),
              subtitle: tr('播放时从当前位置向后预先缓存到本机，弱网拖动与连续观看更流畅；短剧仍预加载后续 3-4 集'),
              options: {
                for (final size in PrebufferSize.values) size: size.label,
              },
              value: preferences.prebufferSize,
              onChanged: (value) =>
                  savePreferences(preferences.copyWith(prebufferSize: value)),
            ),
            SwitchTile(
              title: tr('去除片源插播广告'),
              subtitle: tr('自动过滤 HLS 中的插播广告片段（含异域名短段、明文短段与重复片段）'),
              value: preferences.removeAds,
              onChanged: (value) =>
                  savePreferences(preferences.copyWith(removeAds: value)),
            ),
            if (Platform.isIOS) ...[
              _TextSettingTile(
                title: tr('字幕片源白名单'),
                value: store.subtitleSourcesRaw,
                hint: tr('填写 sourceId，多个用逗号分隔，如 missav,insav；留空则所有片源都不启用字幕'),
                subtitle: store.subtitleSources.isEmpty
                    ? tr('当前为空：所有片源都不显示字幕功能')
                    : tr('已启用：{0}', [store.subtitleSources.join(', ')]),
                onSaved: store.setSubtitleSourcesRaw,
              ),
              ValueListenableBuilder<Map<String, dynamic>>(
                valueListenable: SubtitleController.instance.modelStatus,
                builder: (context, status, _) {
                  final selected = status['selected'] as String? ?? 'small';
                  final label = selected == 'base' ? tr('快速（base）') : tr('标准（small）');
                  final ready = SubtitleController.instance.modelReady;
                  return SettingsTile(
                    title: tr('识别模型'),
                    value: '$label · ${ready ? tr('已下载') : tr('未下载')}',
                    subtitle: tr('本地离线识别，首次需下载模型；标准精度更高、速度较慢'),
                    onTap: () => showDialog(
                      context: context,
                      builder: (_) => const _ModelDialog(),
                    ),
                  );
                },
              ),
              ValueTile<String>(
                title: tr('识别语种'),
                subtitle: tr('默认跟随片源，也可手动指定'),
                options: SubtitleController.languages,
                value: store.subtitleLanguage,
                onChanged: store.setSubtitleLanguage,
              ),
              SwitchTile(
                title: tr('进入播放器自动加载字幕'),
                subtitle: tr('已有缓存时自动显示，不重复生成'),
                value: store.autoLoadSubtitle,
                onChanged: store.setAutoLoadSubtitle,
              ),
            ],
          ],
        ),
      if ((Platform.isAndroid || Platform.isIOS) && !television)
        SettingsCard(
          children: [
            SwitchTile(
              title: tr('双击快退/快进'),
              subtitle: tr('左侧双击快退，右侧双击快进，关闭时均为暂停'),
              value: preferences.doubleTapSeek,
              onChanged: (value) =>
                  savePreferences(preferences.copyWith(doubleTapSeek: value)),
            ),
            SwitchTile(
              title: tr('滑动调节亮度/音量'),
              subtitle: preferences.swipeEpisodes
                  ? tr('左边缘调亮度，右边缘调音量，中间上下滑切集')
                  : tr('左侧上下滑动调整亮度，右侧上下滑动调整音量'),
              value: preferences.swipeLevels,
              onChanged: (value) =>
                  savePreferences(preferences.copyWith(swipeLevels: value)),
            ),
            SwitchTile(
              title: tr('上下滑动切换剧集'),
              subtitle: preferences.swipeLevels
                  ? tr('左边缘调亮度，右边缘调音量，中间上下滑切集')
                  : tr('横屏全屏时上滑播放下一集，下滑播放上一集'),
              value: preferences.swipeEpisodes,
              onChanged: (value) =>
                  savePreferences(preferences.copyWith(swipeEpisodes: value)),
            ),
            SwitchTile(
              title: tr('竖屏自动隐藏播控'),
              subtitle: tr('竖屏播放几秒后隐藏标题、进度条和选集，单击暂停时重新显示'),
              value: preferences.autoHideControls,
              onChanged: (value) => savePreferences(
                preferences.copyWith(autoHideControls: value),
              ),
            ),
            SwitchTile(
              title: tr('状态栏跟随播控隐藏'),
              subtitle: preferences.autoHideControls
                  ? tr('播控隐藏时一起收起系统状态栏和导航栏')
                  : tr('需先打开竖屏自动隐藏播控'),
              value: preferences.hideSystemBars,
              onChanged: preferences.autoHideControls
                  ? (value) => savePreferences(
                      preferences.copyWith(hideSystemBars: value),
                    )
                  : null,
            ),
            SwitchTile(
              title: tr('横屏底部进度线'),
              subtitle: tr('横屏全屏播控隐藏后，在画面底边保留一条细进度线'),
              value: preferences.progressLine,
              onChanged: (value) =>
                  savePreferences(preferences.copyWith(progressLine: value)),
            ),
          ],
        ),
      SettingsCard(
        children: [
          SwitchTile(
            title: tr('全屏显示时间'),
            subtitle: tr('全屏播放时在画面顶部显示当前时间'),
            value: preferences.showClock,
            onChanged: (value) =>
                savePreferences(preferences.copyWith(showClock: value)),
          ),
          SwitchTile(
            title: tr('全屏显示网速'),
            subtitle: tr('全屏播放时在画面顶部显示当前下载速度'),
            value: preferences.showNetworkSpeed,
            onChanged: (value) =>
                savePreferences(preferences.copyWith(showNetworkSpeed: value)),
          ),
        ],
      ),
      _LeaveBehaviorCard(
        preferences: preferences,
        television: television,
        onChanged: savePreferences,
      ),
      if (Platform.isWindows || Platform.isMacOS || Platform.isLinux)
        SettingsCard(
          children: [
            ValueListenableBuilder(
              valueListenable: windowOnTop,
              builder: (context, enabled, _) => SwitchTile(
                title: tr('窗口置顶'),
                subtitle: tr('窗口始终显示在其他窗口上方，重启应用后仍然生效'),
                value: enabled,
                onChanged: (value) =>
                    saveSetting(context, () => setWindowOnTop(value)),
              ),
            ),
            if (Platform.isWindows)
              ValueListenableBuilder(
                valueListenable: miniWindowOnTop,
                builder: (context, enabled, _) => SwitchTile(
                  title: tr('小窗置顶'),
                  subtitle: tr('进入小窗播放时自动置顶窗口，关闭后小窗不再强制置顶'),
                  value: enabled,
                  onChanged: (value) =>
                      saveSetting(context, () => setMiniWindowOnTop(value)),
                ),
              ),
          ],
        ),
    ];
  }

  List<Widget> _slacking(BuildContext context) => [
    SettingsCard(
      children: [
        const BossKeySwitchTile(),
        if (Platform.isWindows)
          ValueListenableBuilder(
            valueListenable: miniEdgeSnap,
            builder: (context, enabled, _) => SwitchTile(
              title: tr('小窗贴边隐藏'),
              subtitle: tr('小窗拖到屏幕边缘时自动收起，鼠标移到边缘展开'),
              value: enabled,
              onChanged: (value) =>
                  saveSetting(context, () => setMiniEdgeSnap(value)),
            ),
          ),
        if (Platform.isWindows)
          ListenableBuilder(
            listenable: Listenable.merge([miniEdgeSnap, miniEdgePause]),
            builder: (context, _) => SwitchTile(
              title: tr('贴边自动暂停'),
              subtitle: tr('小窗贴边收起时暂停播放，展开后继续'),
              value: miniEdgePause.value,
              onChanged: miniEdgeSnap.value
                  ? (value) =>
                        saveSetting(context, () => setMiniEdgePause(value))
                  : null,
            ),
          ),
      ],
    ),
  ];

  List<Widget> _download(BuildContext context) {
    final canDownload = store.canDownload;
    final admin = store.profile.admin;
    final preferences = store.downloadPreferences;
    final settings = editor.settings;
    final editable = settings != null && !editor.saving;
    void savePreferences(DownloadPreferences next) =>
        saveSetting(context, () => store.setDownloadPreferences(next));
    return [
      SettingsCard(
        children: [
          ValueTile<int>(
            title: tr('默认画质'),
            subtitle: canDownload ? tr('指定画质不可用时，使用源站可用画质') : _noDownload,
            options: {
              for (final quality in DownloadPreferences.qualities)
                quality: quality == 0 ? tr('自动（优先高清）') : '${quality}P',
            },
            value: preferences.quality,
            onChanged: canDownload
                ? (quality) =>
                      savePreferences(preferences.copyWith(quality: quality))
                : null,
          ),
          SwitchTile(
            title: tr('默认包含 VIP 集'),
            subtitle: canDownload
                ? tr('VIP 集可能仅提供试看内容，下载前仍可调整选择')
                : _noDownload,
            value: preferences.includeVip,
            onChanged: canDownload
                ? (value) =>
                      savePreferences(preferences.copyWith(includeVip: value))
                : null,
          ),
          SwitchTile(
            title: tr('下载时同时缓存弹幕'),
            subtitle: canDownload
                ? tr('支持弹幕的站源在视频下载完成后自动缓存弹幕，离线播放时优先使用')
                : _noDownload,
            value: preferences.downloadDanmaku,
            onChanged: canDownload
                ? (value) => savePreferences(
                    preferences.copyWith(downloadDanmaku: value),
                  )
                : null,
          ),
        ],
      ),
      SettingsCard(
        children: [
          ?_editorError(),
          ValueTile<int>(
            title: tr('同时下载数量'),
            subtitle: admin ? null : adminOnly,
            options: _counts,
            value: settings?.downloadConcurrency,
            onChanged: editable
                ? (value) => _saveResource(
                    context,
                    settings.copyWith(downloadConcurrency: value),
                  )
                : null,
          ),
          SwitchTile(
            title: tr('按站源分类保存'),
            subtitle: admin ? tr('新任务放入各站源的子目录，已有下载继续使用原位置') : adminOnly,
            value: settings?.downloadBySource ?? false,
            onChanged: editable
                ? (value) => _saveResource(
                    context,
                    settings.copyWith(downloadBySource: value),
                  )
                : null,
          ),
        ],
      ),
      if (Platform.isAndroid)
        SettingsCard(
          children: [
            SwitchTile(
              title: tr('下载完成后自动导出'),
              subtitle: canDownload
                  ? tr('导出到 Movies/剧名/，相册和文件管理器可见，卸载后保留')
                  : _noDownload,
              value: store.autoExport,
              onChanged: canDownload
                  ? (value) => _setAutoExport(context, value)
                  : null,
            ),
            SwitchTile(
              title: tr('自动导出后删除 App 内副本'),
              subtitle: canDownload ? tr('删除后 App 内不能再离线播放') : _noDownload,
              value: store.deleteAfterAutoExport,
              onChanged: canDownload
                  ? (value) => saveSetting(
                      context,
                      () => store.setDeleteAfterAutoExport(value),
                    )
                  : null,
            ),
            SwitchTile(
              title: tr('手动导出后删除 App 内副本'),
              subtitle: canDownload ? tr('在已下载剧页「编辑」里点「导出」后删除') : _noDownload,
              value: store.deleteAfterManualExport,
              onChanged: canDownload
                  ? (value) => saveSetting(
                      context,
                      () => store.setDeleteAfterManualExport(value),
                    )
                  : null,
            ),
          ],
        ),
      if (Platform.isIOS) _Note(tr('iOS 下载和媒体处理需要保持应用在前台；切到后台会暂停，回到前台后可继续。')),
    ];
  }

  Future<void> _setAutoExport(BuildContext context, bool value) =>
      saveSetting(context, () async {
        if (value && !await AppDevice.requestVideoExport()) {
          throw AppFailure(tr('未获得存储权限，无法自动导出'));
        }
        await store.setAutoExport(value);
      });

  List<Widget> _storage() => [
    if (!store.canDownload) _Note(_noDownload),
    StorageView(store: store),
  ];

  List<Widget> _backup() => [
    WebDavCard(store: store),
    _BackupCard(store: store),
    _Note(tr('WebDAV 仅同步当前用户的追剧、追剧更新状态、观看记录和搜索历史，密码仅保存在本机，不会进入备份文件。')),
  ];

  List<Widget> _proxy(BuildContext context) {
    final admin = store.profile.admin;
    final settings = editor.settings;
    final editable = settings != null && !editor.saving;
    final mode = settings?.proxyMode;
    return [
      if (settings != null && settings.warning.isNotEmpty)
        _Note(settings.warning),
      SettingsCard(
        children: [
          ?_editorError(),
          ValueTile<String>(
            title: tr('连接方式'),
            subtitle: !admin
                ? adminOnly
                : switch (mode) {
                    'auto' when settings!.systemProxyStatus.isNotEmpty =>
                      settings.systemProxyStatus,
                    'auto' => tr('使用系统静态代理；未配置时使用环境变量或直连'),
                    _ => null,
                  },
            options: _proxyModes,
            value: mode,
            onChanged: editable
                ? (value) => value == 'manual'
                      ? _editProxy(context, settings)
                      : _saveResource(
                          context,
                          settings.copyWith(proxyMode: value),
                        )
                : null,
          ),
          if (mode == 'manual')
            SettingsTile(
              title: tr('代理地址'),
              subtitle: tr('支持 HTTP、HTTPS、SOCKS5；仅保存在本机，不进入配置备份'),
              value: settings!.proxyUrl.isEmpty ? tr('未设置') : tr('已设置'),
              enabled: editable,
              onTap: () => _editProxy(context, settings),
            ),
        ],
      ),
      if (settings != null) ..._sourceProxies(context, settings, editable),
    ];
  }

  List<Widget> _sourceProxies(
    BuildContext context,
    ResourceSettings settings,
    bool editable,
  ) {
    final groups = <String, String>{
      for (final site in SourceSite.allValues) site.groupId: site.groupName,
    };
    if (groups.isEmpty) return const [];
    return [
      _Note(tr('站源单独设置后，该站源的请求、播放与下载优先使用这里的方式')),
      SettingsCard(
        children: [
          for (final MapEntry(key: group, value: name) in groups.entries) ...[
            ValueTile<String>(
              title: name,
              options: _sourceProxyModes,
              value: settings.sourceProxies[group]?.mode ?? 'follow',
              onChanged: editable
                  ? (value) => switch (value) {
                      'manual' => _editSourceProxy(context, settings, group),
                      'follow' => _saveResource(
                        context,
                        settings.withSourceProxy(group, null),
                      ),
                      _ => _saveResource(
                        context,
                        settings.withSourceProxy(group, SourceProxy(value)),
                      ),
                    }
                  : null,
            ),
            if (settings.sourceProxies[group]?.mode == 'manual')
              SettingsTile(
                title: tr('{0} · 代理地址', [name]),
                value: tr('已设置'),
                enabled: editable,
                onTap: () => _editSourceProxy(context, settings, group),
              ),
          ],
        ],
      ),
    ];
  }

  Future<void> _editSourceProxy(
    BuildContext context,
    ResourceSettings settings,
    String group,
  ) async {
    final address = await showDialog<String>(
      context: context,
      builder: (_) =>
          _ProxyDialog(initial: settings.sourceProxies[group]?.url ?? ''),
    );
    if (address == null || !context.mounted) return;
    await _saveResource(
      context,
      settings.withSourceProxy(group, SourceProxy('manual', address)),
    );
  }

  Future<void> _editProxy(
    BuildContext context,
    ResourceSettings settings,
  ) async {
    final address = await showDialog<String>(
      context: context,
      builder: (_) => _ProxyDialog(initial: settings.proxyUrl),
    );
    if (address == null || !context.mounted) return;
    await _saveResource(
      context,
      settings.copyWith(proxyMode: 'manual', proxyUrl: address),
    );
  }

  List<Widget> _about(BuildContext context) {
    final version = AppScope.of(context).version;
    return [
      SettingsCard(
        children: [
          SettingsTile(
            title: appName,
            value: version.isEmpty ? tr('版本未知') : tr('版本 {0}', [version]),
          ),
          const _UpdateCheckTile(),
          SwitchTile(
            title: '启动时检查更新',
            subtitle: '有新版本时每次启动都会提示，可在提示里忽略此版本',
            value: store.checkUpdates,
            onChanged: (value) =>
                saveSetting(context, () => store.setCheckUpdates(value)),
          ),
        ],
      ),
      for (final links in _links)
        if (links.any((link) => link.$2.isNotEmpty))
          SettingsCard(
            children: [
              for (final (title, url) in links)
                if (url.isNotEmpty)
                  SettingsTile(
                    title: title,
                    subtitle: url.replaceFirst('https://', ''),
                    onTap: () => _openLink(context, url),
                  ),
            ],
          ),
    ];
  }

  Future<void> _openLink(BuildContext context, String url) async {
    final opened = await launchUrl(
      Uri.parse(url),
      mode: LaunchMode.externalApplication,
    ).catchError((_) => false);
    if (opened) return;
    await Clipboard.setData(ClipboardData(text: url));
    if (context.mounted) {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text(tr('无法打开浏览器，链接已复制'))));
    }
  }

  List<Widget> _diagnostics(BuildContext context) => [
    SettingsCard(
      children: [
        SettingsTile(
          title: '数据源诊断',
          subtitle: '逐源探测可用性，定位卡在哪一步，可一键关闭异常源',
          icon: Icons.monitor_heart_outlined,
          onTap: () => open(
            '数据源诊断',
            (_) => SourceDiagnosisView(store: store, open: open),
          ),
        ),
        SettingsTile(
          title: tr('播放调试日记'),
          subtitle: tr('查看并复制应用运行与播放器的详细事件日志'),
          onTap: () => open(tr('播放调试日记'), (_) => const DiaryView()),
        ),
      ],
    ),
    _BackupCard(store: store),
  ];
}

class _UpdateCheckTile extends StatefulWidget {
  const _UpdateCheckTile();

  @override
  State<_UpdateCheckTile> createState() => _UpdateCheckTileState();
}

class _UpdateCheckTileState extends State<_UpdateCheckTile> {
  var _busy = false;

  Future<void> _check() async {
    setState(() => _busy = true);
    try {
      await checkUpdateManually(context);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) => SettingsTile(
    title: tr('检查更新'),
    value: _busy ? tr('检查中') : null,
    enabled: !_busy,
    onTap: _check,
  );
}

class _BackupCard extends StatefulWidget {
  const _BackupCard({required this.store});
  final LocalStore store;

  @override
  State<_BackupCard> createState() => _BackupCardState();
}

class _BackupCardState extends State<_BackupCard> {
  var _busy = false;

  Future<void> _run(Future<String?> Function() task) async {
    setState(() => _busy = true);
    String? message;
    try {
      message = await task();
    } catch (failure) {
      message = '$failure';
    } finally {
      if (mounted) setState(() => _busy = false);
    }
    if (message != null && mounted) {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text(message)));
    }
  }

  @override
  Widget build(BuildContext context) {
    final admin = widget.store.profile.admin;
    return SettingsCard(
      children: [
        SettingsTile(
          title: tr('导出备份'),
          subtitle: admin
              ? tr('包含本地用户、追剧、观看记录、设置、站源开关和已安装模块，不含视频文件')
              : adminOnly,
          enabled: admin && !_busy,
          onTap: () => _run(() => exportBackupFile(context, widget.store)),
        ),
        SettingsTile(
          title: tr('恢复备份'),
          subtitle: admin
              ? tr('替换本机的用户、追剧、观看记录、设置和站源开关，已下载视频保留，完成后可安装备份里的模块')
              : adminOnly,
          enabled: admin && !_busy,
          onTap: () => _run(() => restoreBackupFile(context, widget.store)),
        ),
      ],
    );
  }
}

class _RenderingTile extends StatefulWidget {
  const _RenderingTile();

  @override
  State<_RenderingTile> createState() => _RenderingTileState();
}

class _RenderingTileState extends State<_RenderingTile> {
  bool? _compatible;

  @override
  void initState() {
    super.initState();
    AppDevice.compatibleRendering().then((value) {
      if (mounted) setState(() => _compatible = value);
    });
  }

  Future<void> _switch(bool enabled) async {
    final accepted = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text(enabled ? tr('开启兼容渲染模式？') : tr('关闭兼容渲染模式？')),
        content: Text(tr('需要重启应用才能生效，正在进行的下载会中断。')),
        actions: [
          FocusRing(
            radius: 20,
            child: TextButton(
              autofocus: true,
              onPressed: () => Navigator.pop(dialogContext, false),
              child: Text(tr('取消')),
            ),
          ),
          FocusRing(
            radius: 20,
            child: FilledButton(
              onPressed: () => Navigator.pop(dialogContext, true),
              child: Text(tr('立即重启')),
            ),
          ),
        ],
      ),
    );
    if (accepted != true || !mounted) return;
    if (!await AppDevice.setCompatibleRendering(enabled) && mounted) {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text(tr('兼容渲染模式未能保存，请重试'))));
    }
  }

  @override
  Widget build(BuildContext context) => SwitchTile(
    title: tr('兼容渲染模式'),
    subtitle: tr('改用 Skia 渲染（关闭 Impeller），用于换了解码方式仍没有画面的设备'),
    value: _compatible ?? false,
    onChanged: _compatible == null ? null : _switch,
  );
}

class _Note extends StatelessWidget {
  const _Note(this.text);
  final String text;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.symmetric(horizontal: 16),
    child: Text(
      text,
      style: Theme.of(context).textTheme.bodyMedium?.copyWith(
        color: Theme.of(context).colorScheme.onSurfaceVariant,
      ),
    ),
  );
}

/// 识别模型选择/下载对话框。
class _ModelDialog extends StatefulWidget {
  const _ModelDialog();

  @override
  State<_ModelDialog> createState() => _ModelDialogState();
}

class _ModelDialogState extends State<_ModelDialog> {
  @override
  void initState() {
    super.initState();
    SubtitleController.instance.refreshModelStatus();
  }

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<Map<String, dynamic>>(
      valueListenable: SubtitleController.instance.modelStatus,
      builder: (context, status, _) =>
          ValueListenableBuilder<String>(
        valueListenable: SubtitleController.instance.progressText,
        builder: (context, progressText, _) {
          final selected = status['selected'] as String? ?? 'small';
          final working = SubtitleController.instance.state.value == 'working';
          return AlertDialog(
            title: Text(tr('识别模型')),
            content: SizedBox(
              width: 320,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  for (final type in ['base', 'small'])
                    _modelRow(context, status, type, selected, working),
                  if (working && progressText.isNotEmpty) ...[
                    const SizedBox(height: 12),
                    Text(progressText,
                        style: TextStyle(
                            fontSize: 12,
                            color: Theme.of(context).colorScheme.onSurfaceVariant)),
                    LinearProgressIndicator(
                        value: SubtitleController.instance.progress.value),
                  ],
                  const SizedBox(height: 12),
                  Text(
                    tr('模型下载到应用文档目录，不打包进安装包；base 约 57MB 快但精度一般，small 约 181MB 精度更高'),
                    style: TextStyle(
                        fontSize: 11,
                        color: Theme.of(context).colorScheme.onSurfaceVariant),
                  ),
                ],
              ),
            ),
            actions: [
              if (working)
                TextButton(
                  onPressed: () => SubtitleController.instance.cancelDownload(),
                  child: Text(tr('取消下载')),
                ),
              TextButton(
                onPressed: () => Navigator.of(context).pop(),
                child: Text(tr('关闭')),
              ),
            ],
          );
        },
      ),
    );
  }

  Widget _modelRow(BuildContext context, Map<String, dynamic> status,
      String type, String selected, bool working) {
    final m = status[type];
    final ready = m is Map && m['ready'] == true;
    final downloaded = m is Map ? (m['downloadedBytes'] as num?)?.toInt() ?? 0 : 0;
    final expected = m is Map ? (m['expectedBytes'] as num?)?.toInt() ?? 0 : 0;
    final name = type == 'base' ? tr('快速 base') : tr('标准 small');
    final sizeText = expected > 0
        ? '${(downloaded / 1024 / 1024).toStringAsFixed(0)}/${(expected / 1024 / 1024).toStringAsFixed(0)} MB'
        : '';
    return ListTile(
      contentPadding: EdgeInsets.zero,
      title: Text('$name${selected == type ? ' · ${tr('当前使用')}' : ''}'),
      subtitle: Text(ready ? tr('已下载') : tr('未下载 $sizeText')),
      trailing: ready
          ? (selected == type
              ? Icon(Icons.check_circle,
                  color: Theme.of(context).colorScheme.primary)
              : TextButton(
                  onPressed: () => SubtitleController.instance.setModel(type),
                  child: Text(tr('使用')),
                ))
          : TextButton(
              onPressed: working
                  ? null
                  : () => SubtitleController.instance.downloadModel(type),
              child: Text(tr('下载')),
            ),
    );
  }
}

/// 通用文本设置项：点击弹输入框，保存后回调。
class _TextSettingTile extends StatelessWidget {
  const _TextSettingTile({
    required this.title,
    required this.value,
    required this.hint,
    required this.onSaved,
    this.subtitle,
    this.obscure = false,
  });

  final String title;
  final String value;
  final String hint;
  final Future<void> Function(String) onSaved;
  final String? subtitle;
  final bool obscure;

  Future<void> _edit(BuildContext context) async {
    final controller = TextEditingController(text: value);
    final saved = await showDialog<String>(
      context: context,
      builder: (_) => AlertDialog(
        title: Text(title),
        content: SizedBox(
          width: 420,
          child: FormTextField(
            controller: controller,
            autofocus: true,
            obscure: obscure,
            url: !obscure,
            onSubmitted: (text) => Navigator.pop(context, text.trim()),
            decoration: InputDecoration(hintText: hint),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: Text(tr('取消')),
          ),
          TextButton(
            onPressed: () => Navigator.pop(context, controller.text.trim()),
            child: Text(tr('保存')),
          ),
        ],
      ),
    );
    controller.dispose();
    if (saved != null) await onSaved(saved);
  }

  @override
  Widget build(BuildContext context) => SettingsTile(
    title: title,
    subtitle: subtitle,
    value: value.isEmpty
        ? tr('未设置')
        : obscure
        ? '••••••'
        : value,
    onTap: () => _edit(context),
  );
}

class _ProxyDialog extends StatefulWidget {
  const _ProxyDialog({required this.initial});
  final String initial;

  @override
  State<_ProxyDialog> createState() => _ProxyDialogState();
}

class _ProxyDialogState extends State<_ProxyDialog> {
  late final _address = TextEditingController(text: widget.initial);

  @override
  void dispose() {
    _address.dispose();
    super.dispose();
  }

  void _submit() {
    final address = _address.text.trim();
    if (address.isNotEmpty) Navigator.pop(context, address);
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: Text(tr('代理地址')),
    content: SizedBox(
      width: 420,
      child: FormTextField(
        controller: _address,
        autofocus: true,
        url: true,
        onSubmitted: (_) => _submit(),
        decoration: InputDecoration(
          hintText: 'http://127.0.0.1:7890',
          helperText: tr('支持 HTTP、HTTPS、SOCKS5'),
        ),
      ),
    ),
    actions: [
      FocusRing(
        radius: 20,
        child: TextButton(
          onPressed: () => Navigator.pop(context),
          child: Text(tr('取消')),
        ),
      ),
      FocusRing(
        radius: 20,
        child: FilledButton(onPressed: _submit, child: Text(tr('保存'))),
      ),
    ],
  );
}

/// 离开应用后的播放方式：三选一互斥（离开即暂停 / 后台播放 / 自动画中画）。
/// 后台播放与自动画中画争用同一后台播放角色，故合并为一组单选，
/// 选中任一项即写死两个开关，杜绝同时开启。
enum _LeaveMode { pause, background, pip }

class _LeaveBehaviorCard extends StatelessWidget {
  const _LeaveBehaviorCard({
    required this.preferences,
    required this.television,
    required this.onChanged,
  });
  final PlaybackPreferences preferences;
  final bool television;
  final ValueChanged<PlaybackPreferences> onChanged;

  _LeaveMode get _mode {
    if (preferences.autoPictureInPicture) return _LeaveMode.pip;
    if (preferences.backgroundPlayback) return _LeaveMode.background;
    return _LeaveMode.pause;
  }

  void _select(_LeaveMode mode) {
    onChanged(
      preferences.copyWith(
        backgroundPlayback: mode == _LeaveMode.background,
        autoPictureInPicture: mode == _LeaveMode.pip,
      ),
    );
  }

  Widget _option(
    BuildContext context, {
    required _LeaveMode mode,
    required IconData icon,
    required String title,
    required String subtitle,
  }) {
    final colors = Theme.of(context).colorScheme;
    final selected = _mode == mode;
    return ListTile(
      contentPadding: const EdgeInsets.fromLTRB(16, 4, 12, 4),
      minTileHeight: 72,
      leading: Container(
        width: 40,
        height: 40,
        decoration: BoxDecoration(
          color: selected ? colors.primaryContainer : colors.secondaryContainer,
          shape: BoxShape.circle,
        ),
        child: Icon(
          icon,
          size: 22,
          color: selected
              ? colors.onPrimaryContainer
              : colors.onSecondaryContainer,
        ),
      ),
      title: Text(title),
      subtitle: Text(subtitle),
      trailing: Radio<_LeaveMode>(
        value: mode,
        groupValue: _mode,
        onChanged: (value) {
          if (value != null) _select(value);
        },
      ),
      onTap: () => _select(mode),
    );
  }

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final mobile = Platform.isAndroid || Platform.isIOS;
    final options = <Widget>[
      _option(
        context,
        mode: _LeaveMode.pause,
        icon: Icons.pause_circle_outlined,
        title: tr('离开即暂停'),
        subtitle: tr('离开应用或锁屏后停止播放'),
      ),
      if (MediaControls.supported)
        _option(
          context,
          mode: _LeaveMode.background,
          icon: Icons.headphones_rounded,
          title: tr('后台播放'),
          subtitle: mobile
              ? tr('离开应用或锁屏后继续播放，可在通知栏、锁屏和耳机上控制')
              : tr('最小化后继续播放，可用键盘媒体键和系统媒体控件控制'),
        ),
      if (mobile && !television)
        _option(
          context,
          mode: _LeaveMode.pip,
          icon: Icons.picture_in_picture_alt_rounded,
          title: tr('自动画中画'),
          subtitle: tr('播放中回到桌面时自动进入画中画（横竖屏均可）'),
        ),
    ];
    return SettingsCard(
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 14, 16, 8),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            spacing: 12,
            children: [
              Icon(Icons.exit_to_app_rounded, size: 20, color: colors.primary),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  spacing: 2,
                  children: [
                    Text(
                      tr('离开应用后'),
                      style: Theme.of(context).textTheme.titleMedium?.copyWith(
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                    Text(
                      tr('以下三种方式互斥，只能选择其中一项'),
                      style: Theme.of(context).textTheme.bodySmall?.copyWith(
                        color: colors.onSurfaceVariant,
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
        for (final option in options) option,
      ],
    );
  }
}
