import 'dart:io';

import 'package:flutter/material.dart';
import 'package:url_launcher/url_launcher.dart';

import 'app_language.dart';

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
