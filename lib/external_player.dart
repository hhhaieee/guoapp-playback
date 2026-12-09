import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:url_launcher/url_launcher.dart';

import 'app_language.dart';
import 'core_bridge.dart';
import 'diary_service.dart';
import 'local_store.dart';
import 'models.dart';
import 'playback_loader.dart';

/// 外部播放期间，本 App 退到后台后 Go 流服务的 goroutine 会被 iOS 挂起，
/// 外部播放器拿不到分片。用静音音频播放维持后台运行；回到前台时停止。
class ExternalPlaybackKeepAlive {
  ExternalPlaybackKeepAlive._();
  static const MethodChannel _channel = MethodChannel('duanju/externalKeepAlive');
  static bool _active = false;

  static Future<void> start() async {
    if (!Platform.isIOS || _active) return;
    _active = true;
    try {
      await _channel.invokeMethod<void>('start');
    } catch (_) {}
  }

  static Future<void> stop() async {
    if (!Platform.isIOS || !_active) return;
    _active = false;
    try {
      await _channel.invokeMethod<void>('stop');
    } catch (_) {}
  }
}

/// 播放器分发：把当前集的播放地址交给外部播放器。
///
/// 清单顺序、scheme 模板来自 INSAV 1.3.1 包内真值表，写死在本地，不从网络拉。
/// 安装检测不用 canOpenURL，直接 launch 靠返回值判断（false=没装）。
/// 地址分三档编码：x-callback 型必须编码，nplayer-http:// 前缀型绝不能编码。

/// 编码档位。
enum EncodingMode {
  auto('auto'), // 按播放器习惯自动判断（默认）
  encode('encode'), // 强制百分号编码
  raw('raw'); // 强制不编码

  const EncodingMode(this.rawValue);
  final String rawValue;

  static EncodingMode fromRaw(String raw) =>
      EncodingMode.values.firstWhere(
        (e) => e.rawValue == raw,
        orElse: () => EncodingMode.auto,
      );
}

/// 播放器规格。template 含 {url}（编码后）/ {raw}（原样）占位符，或末尾留空待拼接。
/// template == null 表示内置播放器（本 App 自己播）。
class PlayerSpec {
  const PlayerSpec({
    required this.id,
    required this.name,
    required this.template,
    required this.encoding,
    required this.supportsHeaders,
    this.appStoreUrl,
    this.needsVerification = false,
  });

  final String id;
  final String name;
  final String? template;
  final EncodingMode encoding;
  final bool supportsHeaders;
  final String? appStoreUrl;

  /// 该播放器的 scheme/传参尚未真机实测，界面需提示用户。
  final bool needsVerification;

  bool get builtin => template == null;
}

/// 顺序 = 界面列表顺序（不要按字母/拼音排）。
const kPlayers = <PlayerSpec>[
  PlayerSpec(
    id: 'builtin',
    name: '内置播放器',
    template: null,
    encoding: EncodingMode.auto,
    supportsHeaders: true,
  ),
  PlayerSpec(
    id: 'lumenic',
    name: 'Lumenic',
    template: 'lumenic://play?url=',
    encoding: EncodingMode.auto,
    supportsHeaders: true,
  ),
  PlayerSpec(
    id: 'lenna',
    name: 'lenna',
    template: 'lenna://x-callback-url/play?url=',
    encoding: EncodingMode.auto,
    supportsHeaders: false,
  ),
  PlayerSpec(
    id: 'senplayer',
    name: 'SenPlayer',
    template: 'SenPlayer://x-callback-url/play?url=',
    encoding: EncodingMode.auto,
    supportsHeaders: true,
  ),
  PlayerSpec(
    id: 'senplayerDownload',
    name: 'SenPlayer（下载）',
    template: 'SenPlayer://x-callback-url/download?url=',
    encoding: EncodingMode.auto,
    supportsHeaders: true,
  ),
  PlayerSpec(
    id: 'infuse',
    name: 'Infuse',
    template: 'infuse://x-callback-url/play?url=',
    encoding: EncodingMode.auto,
    supportsHeaders: true,
  ),
  PlayerSpec(
    id: 'fileball',
    name: 'Fileball',
    template: 'filebox://play?url=',
    encoding: EncodingMode.auto,
    supportsHeaders: false,
  ),
  PlayerSpec(
    id: 'vidhub',
    name: 'VidHub',
    template: 'open-vidhub://x-callback-url/play?url=',
    encoding: EncodingMode.auto,
    supportsHeaders: false,
  ),
  PlayerSpec(
    id: 'iina',
    name: 'IINA',
    template: 'iina://weblink?url=',
    encoding: EncodingMode.auto,
    supportsHeaders: false,
  ),
  // 以下 9~12 项在 INSAV 包内只出现显示名，没有 scheme 模板，需真机实测。
  PlayerSpec(
    id: 'alook',
    name: 'Alook',
    template: 'alook://x-callback-url/play?url=',
    encoding: EncodingMode.auto,
    supportsHeaders: false,
    needsVerification: true,
  ),
  PlayerSpec(
    id: 'kmplayer',
    name: 'KMPlayer',
    template: 'kmplayer://x-callback-url/play?url=',
    encoding: EncodingMode.auto,
    supportsHeaders: false,
    needsVerification: true,
  ),
  PlayerSpec(
    id: 'nplayer',
    name: 'nPlayer',
    // 前缀替换型：把 http 的 scheme 换成 nplayer-http，绝不能编码整条地址。
    template: 'nplayer-http://{rawNoScheme}',
    encoding: EncodingMode.raw,
    supportsHeaders: false,
    needsVerification: true,
  ),
  PlayerSpec(
    id: 'safari',
    name: 'Safari',
    template: 'https://{rawNoScheme}',
    encoding: EncodingMode.raw,
    supportsHeaders: false,
  ),
  PlayerSpec(
    id: 'custom',
    name: '自定义',
    template: 'myplayer://play?url={url}', // 默认值，用户可改
    encoding: EncodingMode.auto,
    supportsHeaders: false,
  ),
];

PlayerSpec specById(String id) =>
    kPlayers.firstWhere((p) => p.id == id, orElse: () => kPlayers.first);

/// 线路信息（由播放地址解析得到）。
class PlayLine {
  const PlayLine({
    required this.url,
    this.requiresHeaders = false,
    this.headers = const {},
    this.subtitlePath,
  });
  final String url;
  final bool requiresHeaders;
  final Map<String, String> headers;
  final String? subtitlePath;
}

/// 跳转结果。
enum LaunchOutcome {
  ok, // 已交给外部 App
  notInstalled, // 没装或 scheme 不对
  invalidUrl, // 拼出来的地址无效
  emptyLine, // 没有可用线路
}

/// 百分号编码：unreserved 字符集（与 Dart Uri.encodeComponent 一致）。
/// 不用 Uri.encodeQueryComponent（它会保留 = & 等，字符集太宽）。
String encodeUnreserved(String s) => Uri.encodeComponent(s);

/// 去掉 URL 的 scheme 前缀（http:// 或 https://），用于前缀替换型。
String stripScheme(String url) => url.replaceFirst(RegExp(r'^https?://', caseSensitive: false), '');

/// 判断模板是否为「前缀替换型」（编码方式 auto 时不编码）。
bool _isPrefixStyle(String template) =>
    template.startsWith('nplayer-http://') ||
    template.startsWith('https://') ||
    template.contains('{rawNoScheme}');

/// 按编码档位解析最终地址。
/// 返回 null 表示模板无占位符且不是可拼接结尾（不合法）。
String? buildExternalUrl({
  required PlayerSpec spec,
  required String lineUrl,
  required EncodingMode encodingMode,
  String? customTemplate,
}) {
  final template = spec.id == 'custom' && customTemplate != null && customTemplate.isNotEmpty
      ? customTemplate
      : spec.template;
  if (template == null || template.isEmpty) return null;

  final encoded = encodeUnreserved(lineUrl);
  final raw = lineUrl;
  final rawNoScheme = stripScheme(lineUrl);

  // 全局档位非 auto 时覆盖占位符语义，保证「强制编码/不编码」开关真的生效（验收 8）。
  // auto 时按占位符自身语义 / 播放器习惯。
  String Function(String line)? pick;
  switch (encodingMode) {
    case EncodingMode.encode:
      pick = (_) => encoded;
      break;
    case EncodingMode.raw:
      pick = (_) => raw;
      break;
    case EncodingMode.auto:
      pick = null; // 下面按占位符决定
      break;
  }

  if (template.contains('{url}')) {
    // auto 下 {url} 表示编码后地址；强制档位已由 pick 覆盖。
    return template.replaceAll('{url}', pick != null ? pick(lineUrl) : encoded);
  }
  if (template.contains('{raw}')) {
    return template.replaceAll('{raw}', pick != null ? pick(lineUrl) : raw);
  }
  if (template.contains('{rawNoScheme}')) {
    // 前缀替换型：强制编码档位下也要保留 scheme 剥离（否则播放器不认识）。
    return template.replaceAll('{rawNoScheme}', rawNoScheme);
  }

  // 无占位符、末尾带 = / url= 的模板：按档位决定接编码还是原样。
  // auto：前缀替换型不编码，x-callback 型（?url=）编码。
  final bool shouldEncode = switch (encodingMode) {
    EncodingMode.encode => true,
    EncodingMode.raw => false,
    EncodingMode.auto => !_isPrefixStyle(template),
  };
  final value = shouldEncode ? encoded : raw;
  if (template.endsWith('=') || template.endsWith('?url=')) {
    return template + value;
  }
  // 其它无占位符模板原样打开（如某些播放器只接受裸 scheme 打开首页）。
  return template;
}

/// 真正跳转。completion 的 bool 即需求书的 open success。
Future<LaunchOutcome> launchExternal({
  required PlayerSpec spec,
  required String lineUrl,
  required EncodingMode encodingMode,
  String? customTemplate,
}) async {
  if (lineUrl.trim().isEmpty) return LaunchOutcome.emptyLine;
  final built = buildExternalUrl(
    spec: spec,
    lineUrl: lineUrl,
    encodingMode: encodingMode,
    customTemplate: customTemplate,
  );
  if (built == null || built.trim().isEmpty) return LaunchOutcome.invalidUrl;
  final uri = Uri.tryParse(built);
  if (uri == null || uri.scheme.isEmpty) return LaunchOutcome.invalidUrl;
  DiaryService.add('[ExternalPlayer] 交给${spec.name}的完整URL: $built');
  final ok = await launchUrl(uri, mode: LaunchMode.externalApplication);
  return ok ? LaunchOutcome.ok : LaunchOutcome.notInstalled;
}

/// 无头打开网页（在网页中打开）。
Future<bool> launchInBrowser(String url) =>
    launchUrl(Uri.parse(url), mode: LaunchMode.externalApplication);

/// 文案表（与需求书第 10 节一致，列表页与播放页共用）。
String t1NotInstalled(String name) => tr('{0}：没装这个 App，或设置不对', [name]);
String get t2CustomEmpty => tr('还没填自定义播放器：我的 → 播放 → 默认播放器');
String t3NeedsHeaders(String name) => tr(
    '这条线路要带请求头，{0} 带不了，可能播不出来。\n可以换 Lumenic 或 SenPlayer，或用内置播放器。',
    [name]);
String get t4BuiltinCantPlay =>
    tr('内置播放器打不开这个格式。可以用外部播放器（Infuse / VLC 等）试试。');
String get t5NoLine => tr('没有可用的播放线路');
String get t6Copied => tr('已复制播放链接');

/// 是否 iOS（外部播放器分发目前主要针对 iOS；Android 走系统 Intent 另说）。
bool get externalPlayerSupported => Platform.isIOS;

/// 「点播放」时的外部分发拦截。返回 true 表示已交给外部 App，调用方不要再启动内置播放器；
/// 返回 false 表示继续走内置播放（未命中/失败已回退）。
///
/// 命中条件：iOS + 默认播放器非 builtin。解析当前集地址后拼 URL 跳转。
/// 任何失败（没装、地址无效、线路为空）都会 toast 并回退内置，绝不让用户看不了片。
Future<bool> handoffToExternalPlayer({
  required BuildContext context,
  required LocalStore store,
  required AppRepository repository,
  required DramaDetail detail,
  required int index,
}) async {
  if (!Platform.isIOS) return false;
  final kind = store.defaultPlayerKind;
  if (kind == 'builtin') return false;
  final spec = specById(kind);
  if (spec.builtin) return false;

  final encoding = EncodingMode.fromRaw(store.playerEncodingMode);
  DiaryService.add(
    '[ExternalPlayer] 点播放拦截: 默认=${spec.id} 编码=${encoding.rawValue} '
    'source=${detail.drama.source} 集=$index',
  );

  // 自定义未填 → 回退内置。
  if (spec.id == 'custom' && store.customPlayerTemplate.trim().isEmpty) {
    DiaryService.add('[ExternalPlayer] 自定义模板为空，回退内置');
    _toast(context, t2CustomEmpty);
    return false;
  }

  if (index < 0 || index >= detail.episodes.length) {
    DiaryService.add('[ExternalPlayer] 集索引越界，回退内置');
    return false;
  }

  // 独立解析当前集地址（不经 session，避免启动内置播放器）。
  // 必须走 loadExternal：它不调 cancelPlayback，避免和详情页预热 handle
  // 争用同一个 playbackSequence，导致双方解析都被 context canceled。
  final loader = PlaybackLoader(repository);
  PlaybackPlan? plan;
  String? recoveredUrl;
  try {
    plan = await loader.loadExternal(
      detail.drama,
      detail.episodes[index],
      quality: store.playbackPreferences.quality,
    );
  } catch (e) {
    final text = e.toString();
    DiaryService.add('[ExternalPlayer] 地址解析异常: $text');
    // 解析失败（如片源服务器 connection reset）时，异常里往往带着原始 m3u8 地址。
    // 抢救出来交给外部播放器：它用自己的网络栈/出口试播，至少真正调用了它，
    // 而不是一失败就回退、让用户以为分发没生效。不保证播得出，但绝不黑屏静默。
    final match = RegExp(r'"(https?://[^"]+)"').firstMatch(text);
    if (match != null) {
      recoveredUrl = match.group(1);
      DiaryService.add('[ExternalPlayer] 从异常抢救到 URL，交给外部播放器试播');
    }
  }

  final url = plan?.decryptedOrRawUrl ?? recoveredUrl ?? '';
  final headers = plan?.headers ?? const <String, String>{};
  // 桥地址(127.0.0.1)的请求头由 Go 桥代发，外部播放器只需请求本机地址，
  // 不需要也不应该自己带源站 header，所以这类地址不该触发 T3 请求头警告。
  // 只有交出去的是裸源站地址时，才需要按播放器能力判断请求头兼容性。
  final isBridgeUrl = url.startsWith('http://127.0.0.1:') ||
      url.startsWith('https://127.0.0.1:');
  final needsHeaders = !isBridgeUrl && headers.isNotEmpty;
  if (url.trim().isEmpty) {
    DiaryService.add('[ExternalPlayer] 无可用线路，回退内置');
    if (context.mounted) _toast(context, t5NoLine);
    return false;
  }
  DiaryService.add(
    '[ExternalPlayer] 解析到地址: ${url.length > 160 ? url.substring(0, 160) : url} '
    '需请求头=$needsHeaders headers=${headers.keys.join(",")}',
  );

  // 请求头不兼容 → 警告 + 替代，不静默跳黑屏。
  if (needsHeaders && !spec.supportsHeaders) {
    DiaryService.add('[ExternalPlayer] 请求头不兼容，弹 T3 警告');
    if (!context.mounted) return false;
    final choice = await showDialog<String>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(tr('请求头不兼容')),
        content: Text(t3NeedsHeaders(spec.name)),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, 'lumenic'),
            child: const Text('Lumenic'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(context, 'senplayer'),
            child: const Text('SenPlayer'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(context, 'builtin'),
            child: Text(tr('内置播放器')),
          ),
        ],
      ),
    );
    if (choice == null || !context.mounted) return false;
    if (choice == 'builtin') {
      DiaryService.add('[ExternalPlayer] 用户选内置，回退');
      return false;
    }
    // 用替代播放器跳转（它们 supportsHeaders=true）。
    final alt = specById(choice);
    final outcome = await launchExternal(
      spec: alt,
      lineUrl: url,
      encodingMode: encoding,
      customTemplate: store.customPlayerTemplate,
    );
    // 跳转成功后保留 Go 侧流会话：外部播放器要按这个地址逐片取流，
    // 提前 release 会让 session 变 410/404，播放器直接报「打不开输入流」。
    if (outcome == LaunchOutcome.ok) unawaited(ExternalPlaybackKeepAlive.start());
    _reportOutcome(context, alt, outcome);
    return outcome == LaunchOutcome.ok;
  }

  final outcome = await launchExternal(
    spec: spec,
    lineUrl: url,
    encodingMode: encoding,
    customTemplate: store.customPlayerTemplate,
  );
  if (outcome == LaunchOutcome.ok) unawaited(ExternalPlaybackKeepAlive.start());
  _reportOutcome(context, spec, outcome);
  return outcome == LaunchOutcome.ok;
}

void _reportOutcome(BuildContext context, PlayerSpec spec, LaunchOutcome outcome) {
  switch (outcome) {
    case LaunchOutcome.ok:
      DiaryService.add('[ExternalPlayer] 已交给 ${spec.name} 播放');
      break;
    case LaunchOutcome.notInstalled:
      DiaryService.add('[ExternalPlayer] ${spec.name} 未安装/打不开，回退内置');
      if (context.mounted) _toast(context, t1NotInstalled(spec.name));
      break;
    case LaunchOutcome.invalidUrl:
      DiaryService.add('[ExternalPlayer] 拼出的地址无效，回退内置');
      if (context.mounted) _toast(context, t4BuiltinCantPlay);
      break;
    case LaunchOutcome.emptyLine:
      DiaryService.add('[ExternalPlayer] 线路为空，回退内置');
      if (context.mounted) _toast(context, t5NoLine);
      break;
  }
}

void _toast(BuildContext context, String message) {
  if (!context.mounted) return;
  ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(message)));
}
