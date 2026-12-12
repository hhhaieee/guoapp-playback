import 'dart:convert';

import 'package:flutter/services.dart';

import 'models.dart';

/// 演员条目。
///
/// 身份硬性规则：唯一键 = sourceId + id，绝不用 name 当唯一键。
/// 名字只用于显示与搜索关键词；同名不同人、繁简写法、罗马音并存、
/// 括号备注等都会让名字重复或分裂，因此名字不参与身份合并。
class Actress {
  const Actress({
    required this.id,
    required this.sourceId,
    required this.name,
    this.aliases = const [],
    this.avatarUrl,
    this.worksCount,
  });

  final String id;
  final String sourceId;
  final String name;
  final List<String> aliases;
  final String? avatarUrl;
  final int? worksCount;

  /// 演员身份键（sourceId + id）。同名演员在不同源、同源不同 id 都不串数据。
  String get key => actressKey(sourceId, id);

  factory Actress.fromJson(Map<String, dynamic> json) => Actress(
    id: json['id']?.toString() ?? '',
    sourceId: json['sourceId']?.toString() ?? '',
    name: json['name']?.toString() ?? '',
    aliases: (json['aliases'] as List? ?? const [])
        .map((value) => value.toString())
        .toList(),
    avatarUrl: json['avatarUrl'] as String? ?? json['avatar'] as String?,
    worksCount: switch (json['worksCount']) {
      final int value => value,
      final num value => value.round(),
      _ => null,
    },
  );

  Map<String, dynamic> toJson() => {
    'id': id,
    'sourceId': sourceId,
    'name': name,
    'aliases': aliases,
    'avatarUrl': avatarUrl,
    'worksCount': worksCount,
  };
}

/// 已收藏（追）的演员条目。
///
/// 除演员实体外另存真实站源 [source]（如 missav），因为 Actress.sourceId 是演员 slug，
/// 无法据此判断站源是否限制级 / 是否启用。演员身份仍以 actress.key（sourceId+id）为准。
class FavoriteActress {
  const FavoriteActress({required this.actress, required this.source});

  final Actress actress;

  /// 真实站源 id，用于限制级过滤与站源可用性判断。
  final String source;

  String get key => actress.key;

  factory FavoriteActress.fromJson(Map<String, dynamic> json) {
    final rawActress = json['actress'];
    return FavoriteActress(
      actress: Actress.fromJson(
        rawActress is Map ? Map<String, dynamic>.from(rawActress) : const {},
      ),
      source: json['source']?.toString() ?? '',
    );
  }

  Map<String, dynamic> toJson() => {
    'actress': actress.toJson(),
    'source': source,
  };
}

/// 演员作品分页结果。
class ActressWorks {
  const ActressWorks({
    this.items = const [],
    this.hasMore = false,
    this.degraded = false,
    this.warning = '',
  });
  final List<Drama> items;
  final bool hasMore;

  /// 站源降级为「名字搜索」时为 true，演员页据此标注「结果可能包含同名作品」。
  final bool degraded;
  final String warning;

  factory ActressWorks.fromJson(Map<String, dynamic> json) => ActressWorks(
    items: (json['items'] as List? ?? const [])
        .whereType<Map>()
        .map((row) => Drama.fromJson(Map<String, dynamic>.from(row)))
        .toList(),
    hasMore: json['hasMore'] == true,
    degraded: json['degraded'] == true,
    warning: json['warning']?.toString() ?? '',
  );
}

/// 演员身份键。用分隔符合并，避免 sourceId/id 各自含分隔符时碰撞。
String actressKey(String sourceId, String id) => '$sourceId\u0000$id';

/// 名字归一化：仅用于显示优化与搜索关键词，不参与身份合并。
/// 规则：去首尾空格、全角转半角、去括号内容、常见繁体转简体。
String normalizeActorName(String value) {
  var text = value.trim();
  // 全角 ASCII（0xFF01-0xFF5E）转半角，全角空格（0x3000）转普通空格。
  final buffer = StringBuffer();
  for (final unit in text.runes) {
    if (unit == 0x3000) {
      buffer.writeCharCode(0x20);
    } else if (unit >= 0xFF01 && unit <= 0xFF5E) {
      buffer.writeCharCode(unit - 0xFEE0);
    } else {
      buffer.writeCharCode(unit);
    }
  }
  text = buffer.toString();
  // 去括号内容（中/英文圆括号、方括号、书名号）。
  // 必须反复剥离：显示名可能是嵌套括号，如「楓可怜 (田中柠檬) (楓カレン (田中レモン))」，
  // 单次正则会被内层右括号截断，残留「楓可怜  )」导致搜索不到。
  final brackets = RegExp(r'\([^()]*\)|\[[^\[\]]*\]|（[^（）]*）|【[^】]*】');
  String previous;
  do {
    previous = text;
    text = text.replaceAll(brackets, '');
  } while (text != previous);
  // 常见繁简映射（轻量表，仅用于搜索关键词优化，身份不依赖它）。
  const simplified = <String, String>{
    '瀬': '濑',
    '戸': '户',
    '環': '环',
    '優': '优',
    '亜': '亚',
    '沢': '泽',
    '抜': '拔',
    '姫': '姬',
    '乃': '乃',
    '億': '亿',
    '豊': '丰',
    '麗': '丽',
    '華': '华',
    '風': '风',
    '雲': '云',
    '陳': '陈',
    '劉': '刘',
    '楊': '杨',
    '黃': '黄',
    '張': '张',
    '趙': '赵',
  };
  text = text.split('').map((char) => simplified[char] ?? char).join();
  // 去空格（规格：去空格）：删除所有空白字符，而非仅合并。
  return text.replaceAll(RegExp(r'\s'), '');
}

/// 演员名字搜索候选：把显示名（含任意层嵌套括号的各段）与 aliases 全部作为
/// 可能的搜索词，归一化、去重后按「主名优先」返回。
///
/// 站源里演员常以「中文名 (别名) (日文名 (另一别名))」形式展示，作品却可能
/// 只按其中某一段（如「田中柠檬」）索引。只用整串或只用去括号主名会漏掉
/// 明明存在的作品。逐个候选尝试即可覆盖这种展示名与索引名不一致的情况。
/// 返回至少含主名（即使为空串也会给调用方一个可尝试的项）。
List<String> actressSearchNames(Actress actress) {
  final candidates = <String>[
    actress.name,
    ...actress.aliases,
  ];
  // 反复提取嵌套括号中的每一段：每轮取出最内层括号内容，并把这些最内层
  // 括号从原串抹掉，下一轮就能暴露出外层括号（如「(楓カレン (田中レモン))」
  // 先取到「田中レモン」，抹掉后再取到「楓カレン」）。
  final innermost = RegExp(r'[（(]([^（）()]*)[）)]|\[([^\[\]]*)\]|【([^】]*)】');
  var sources = List<String>.from(candidates);
  for (var round = 0; round < 6; round++) {
    final extracted = <String>[];
    var changed = false;
    for (var i = 0; i < sources.length; i++) {
      var source = sources[i];
      for (final match in innermost.allMatches(source)) {
        final inner = match.group(1) ?? match.group(2) ?? match.group(3) ?? '';
        if (inner.trim().isNotEmpty) extracted.add(inner);
      }
      final stripped = source.replaceAll(innermost, '');
      if (stripped != source) {
        changed = true;
        sources[i] = stripped;
      }
    }
    if (extracted.isEmpty) break;
    candidates.addAll(extracted);
    // 把本轮提取到的片段也纳入下一轮，继续剥它们的嵌套。
    sources.addAll(extracted);
    if (!changed && extracted.every((e) => !innermost.hasMatch(e))) break;
  }
  final seen = <String>{};
  final result = <String>[];
  for (final candidate in candidates) {
    final normalized = normalizeActorName(candidate);
    if (normalized.isEmpty) continue;
    if (seen.add(normalized)) result.add(normalized);
  }
  if (result.isEmpty) result.add('');
  return result;
}

Map<String, String>? _builtinAliases;

/// 加载内置别名表（资源文件），key/value 都做归一化。失败返回空表。
Future<Map<String, String>> loadBuiltinActorAliases() async {
  final cached = _builtinAliases;
  if (cached != null) return cached;
  try {
    final raw = await rootBundle.loadString('assets/actor_aliases.json');
    final decoded = jsonDecode(raw) as Map<String, dynamic>;
    final aliases = <String, String>{};
    decoded.forEach((key, value) {
      aliases[normalizeActorName(key)] = normalizeActorName(value.toString());
    });
    _builtinAliases = aliases;
    return aliases;
  } catch (_) {
    _builtinAliases = const {};
    return const {};
  }
}

/// 合并别名表：内置 + 用户纠正（用户优先）。key/value 都归一化。
Future<Map<String, String>> resolveActorAliases(
  Map<String, String> overrides,
) async {
  final merged = {...await loadBuiltinActorAliases()};
  overrides.forEach((key, value) {
    merged[normalizeActorName(key)] = normalizeActorName(value);
  });
  return merged;
}
