import 'package:flutter/material.dart';

import '../../actress.dart';
import '../../app_language.dart';
import '../../core_bridge.dart';
import '../../local_store.dart';
import '../../models.dart';
import '../app_scope.dart';
import '../detail/detail_page.dart';
import '../shell/app_shell.dart';
import '../widgets/category_tabs.dart';
import '../widgets/choice_panel.dart';
import '../widgets/drama_grid.dart';
import '../widgets/focus_ring.dart';
import 'actor_avatar.dart';

/// 演员作品页第一页内存缓存（10 分钟）。key 含演员身份键（sourceId+id）与筛选值。
class _FirstPageCache {
  static const _ttl = Duration(minutes: 10);
  static final _data = <String, ({ActressWorks value, DateTime at})>{};

  static ActressWorks? get(String key) {
    final entry = _data[key];
    if (entry == null) return null;
    if (DateTime.now().difference(entry.at) >= _ttl) {
      _data.remove(key);
      return null;
    }
    return entry.value;
  }

  static void put(String key, ActressWorks value) =>
      _data[key] = (value: value, at: DateTime.now());

  static void invalidate(String key) => _data.remove(key);
}

/// 演员作品页（通用页，不写在任何单个站源模块里）。
class ActorWorksPage extends StatefulWidget {
  const ActorWorksPage({
    super.key,
    required this.actress,
    required this.sourceName,
    required this.store,
    this.source = '',
  });
  final Actress actress;
  final String sourceName;
  final LocalStore store;

  /// 真实站源 id（如 missav），与 actress.sourceId（演员 slug）不同。
  /// native 定位站源要用它，不能用演员 slug。
  final String source;

  @override
  State<ActorWorksPage> createState() => _ActorWorksPageState();
}

class _ActorWorksPageState extends State<ActorWorksPage> {
  /// 筛选值透传给模块 actressWorks(filter)。'全部' 用空串。
  /// 用模块 sortAliases 认识的通用排序键（最新=发行时间 release，最热=浏览量 views）；
  /// 旧的中文 '最新'/'最热' 不在模块别名表里，会被当成默认排序导致三个 tab 结果一样。
  static const _filters = ['', 'release', 'views'];
  static const _filterLabels = ['全部', '最新', '最热'];
  late String _filter;
  late AppRepository _repository;
  final _items = <Drama>[];
  bool _hasMore = false;
  bool _degraded = false;
  String _warning = '';
  bool _loading = false;
  bool _initial = true;
  String? _error;
  int _page = 1;
  final _scroll = ScrollController();

  String get _cacheKey => '${widget.actress.key}\u0000$_filter';

  bool _depsReady = false;

  @override
  void initState() {
    super.initState();
    _filter = _filters.first;
    _scroll.addListener(_onScroll);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_depsReady) return;
    _repository = AppScope.of(context).repository;
    _depsReady = true;
    _loadFirst(useCache: true);
  }

  @override
  void dispose() {
    _scroll.removeListener(_onScroll);
    _scroll.dispose();
    super.dispose();
  }

  void _onScroll() {
    if (_loading || !_hasMore || _error != null) return;
    if (_scroll.position.extentAfter < 400) _loadNext();
  }

  void _selectFilter(String value) {
    if (value == _filter) return;
    setState(() {
      _filter = value;
      _items.clear();
      _hasMore = false;
      _degraded = false;
      _warning = '';
      _error = null;
      _initial = true;
    });
    _loadFirst(useCache: true);
  }

  Future<void> _loadFirst({required bool useCache}) async {
    final cached = useCache ? _FirstPageCache.get(_cacheKey) : null;
    if (cached != null) {
      if (!mounted) return;
      setState(() {
        _items
          ..clear()
          ..addAll(cached.items);
        _hasMore = cached.hasMore;
        _degraded = cached.degraded;
        _warning = cached.warning;
        _error = null;
        _page = 1;
        _initial = false;
      });
      return;
    }
    await _fetch(page: 1, replace: true, cache: true);
  }

  Future<void> _refresh() async {
    _FirstPageCache.invalidate(_cacheKey);
    await _loadFirst(useCache: false);
  }

  Future<void> _loadNext() async {
    if (_loading || !_hasMore) return;
    await _fetch(page: _page + 1, replace: false, cache: false);
  }

  Future<void> _fetch({
    required int page,
    required bool replace,
    required bool cache,
  }) async {
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final result = await _repository.actressWorks(
        widget.actress,
        page,
        source: widget.source,
        filter: _filter,
      );
      if (!mounted) return;
      setState(() {
        if (replace) {
          _items
            ..clear()
            ..addAll(result.items);
        } else {
          _items.addAll(result.items);
        }
        _hasMore = result.hasMore;
        _degraded = result.degraded;
        _warning = result.warning;
        _page = page;
        _loading = false;
        _initial = false;
        _error = null;
      });
      if (cache && replace) _FirstPageCache.put(_cacheKey, result);
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _initial = false;
        _error = error.toString();
      });
    }
  }

  void _openDrama(Drama drama) => openPage<void>(
    context,
    (_) => DetailPage(store: widget.store, drama: drama),
  );

  Future<void> _toggleFollow() async {
    await widget.store
        .toggleFavoriteActress(widget.actress, widget.source)
        .catchError((Object failure) {
          if (!mounted) return;
          ScaffoldMessenger.of(
            context,
          ).showSnackBar(SnackBar(content: Text('$failure')));
        });
  }

  Widget _followButton(ColorScheme colors) => ListenableBuilder(
    listenable: widget.store,
    builder: (context, _) {
      final followed = widget.store.isFavoriteActress(widget.actress.key);
      return FocusRing(
        radius: 24,
        child: FilledButton.tonalIcon(
          onPressed: _toggleFollow,
          style: FilledButton.styleFrom(
            minimumSize: const Size(0, 40),
            padding: const EdgeInsets.symmetric(horizontal: 20),
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(24),
            ),
          ),
          icon: Icon(
            followed ? Icons.bookmark_rounded : Icons.bookmark_add_outlined,
            size: 18,
          ),
          label: Text(tr(followed ? '已追演员' : '追演员')),
        ),
      );
    },
  );

  Future<void> _searchByName() async {
    // 逐个候选名尝试（主名 + 各层括号别名 + aliases）：复合展示名里的作品
    // 常只按别名索引（如「楓可怜 (田中柠檬)」实际按「田中柠檬」搜才有），
    // 只查主名会误报「暂无作品」。
    CatalogPage? found;
    for (final name in actressSearchNames(widget.actress)) {
      final results = await _repository.catalog(
        widget.actress.sourceId,
        query: name,
      );
      if (results.items.isNotEmpty) {
        found = results;
        break;
      }
    }
    if (!mounted) return;
    final results = found;
    if (results == null || results.items.isEmpty) {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text(tr('该演员暂无作品'))));
      return;
    }
    setState(() {
      _items
        ..clear()
        ..addAll(results.items);
      _hasMore = results.hasMore;
      _degraded = true;
      _initial = false;
      _error = null;
      _warning = '';
    });
  }

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final countLabel = widget.actress.worksCount != null
        ? tr('{0} 部作品', [widget.actress.worksCount])
        : '';
    final width = MediaQuery.sizeOf(context).width;
    return Scaffold(
      appBar: AppBar(
        title: Text(
          widget.actress.name,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
        ),
      ),
      body: RefreshIndicator(
        onRefresh: _refresh,
        child: CustomScrollView(
          controller: _scroll,
          slivers: [
            SliverToBoxAdapter(
              child: Column(
                children: [
                  const SizedBox(height: 12),
                  ActorAvatar(
                    actress: widget.actress,
                    size: 72,
                    store: widget.store,
                  ),
                  const SizedBox(height: 8),
                  Text(
                    widget.actress.name,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: Theme.of(context).textTheme.titleMedium?.copyWith(
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                  if (countLabel.isNotEmpty)
                    Padding(
                      padding: const EdgeInsets.only(top: 4),
                      child: Text(
                        countLabel,
                        style: Theme.of(context).textTheme.bodySmall?.copyWith(
                          color: colors.onSurfaceVariant,
                        ),
                      ),
                    ),
                  const SizedBox(height: 6),
                  Text(
                    tr('来源：{0}', [widget.sourceName]),
                    style: Theme.of(context).textTheme.labelSmall?.copyWith(
                      color: colors.onSurfaceVariant,
                    ),
                  ),
                  const SizedBox(height: 12),
                  _followButton(colors),
                  if (_degraded)
                    Padding(
                      padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
                      child: Text(
                        tr('结果可能包含同名作品'),
                        textAlign: TextAlign.center,
                        style: Theme.of(
                          context,
                        ).textTheme.bodySmall?.copyWith(color: colors.primary),
                      ),
                    ),
                  if (_warning.isNotEmpty)
                    Padding(
                      padding: const EdgeInsets.fromLTRB(16, 6, 16, 0),
                      child: Text(
                        _warning,
                        textAlign: TextAlign.center,
                        style: Theme.of(context).textTheme.bodySmall?.copyWith(
                          color: colors.onSurfaceVariant,
                        ),
                      ),
                    ),
                  const SizedBox(height: 10),
                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 8),
                    child: CategoryTabs<String>(
                      options: [
                        ChoiceOption(_filters[0], tr(_filterLabels[0])),
                        ChoiceOption(_filters[1], tr(_filterLabels[1])),
                        ChoiceOption(_filters[2], tr(_filterLabels[2])),
                      ],
                      selected: _filter,
                      onSelected: _selectFilter,
                    ),
                  ),
                  const SizedBox(height: 6),
                ],
              ),
            ),
            if (_initial && _loading)
              const SliverFillRemaining(
                hasScrollBody: false,
                child: Center(child: CircularProgressIndicator()),
              )
            else if (_error != null && _items.isEmpty)
              SliverFillRemaining(
                hasScrollBody: false,
                child: _errorState(colors),
              )
            else if (!_loading && _items.isEmpty)
              SliverFillRemaining(
                hasScrollBody: false,
                child: _emptyState(colors),
              )
            else ...[
              SliverPadding(
                padding: const EdgeInsets.fromLTRB(12, 0, 12, 12),
                sliver: DramaSliverGrid(
                  width: width - 24,
                  items: _items,
                  onOpen: _openDrama,
                ),
              ),
              if (_loading)
                const SliverToBoxAdapter(
                  child: Padding(
                    padding: EdgeInsets.all(16),
                    child: Center(child: CircularProgressIndicator()),
                  ),
                )
              else if (_error != null)
                SliverToBoxAdapter(child: _errorState(colors))
              else if (!_hasMore)
                SliverToBoxAdapter(
                  child: Padding(
                    padding: const EdgeInsets.all(20),
                    child: Center(
                      child: Text(
                        tr('没有更多了'),
                        style: Theme.of(context).textTheme.bodySmall?.copyWith(
                          color: colors.onSurfaceVariant,
                        ),
                      ),
                    ),
                  ),
                ),
            ],
          ],
        ),
      ),
    );
  }

  Widget _emptyState(ColorScheme colors) => Center(
    child: Padding(
      padding: const EdgeInsets.all(24),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(
            Icons.person_off_outlined,
            size: 48,
            color: colors.onSurfaceVariant,
          ),
          const SizedBox(height: 12),
          Text(tr('该演员暂无作品')),
          const SizedBox(height: 16),
          FocusRing(
            radius: 20,
            child: OutlinedButton.icon(
              onPressed: _searchByName,
              icon: const Icon(Icons.search),
              label: Text(tr('用名字搜索')),
            ),
          ),
        ],
      ),
    ),
  );

  Widget _errorState(ColorScheme colors) => Center(
    child: Padding(
      padding: const EdgeInsets.all(24),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(Icons.cloud_off, size: 48, color: colors.error),
          const SizedBox(height: 12),
          Text(tr('该源暂不支持按演员浏览'), textAlign: TextAlign.center),
          const SizedBox(height: 16),
          Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              FocusRing(
                radius: 20,
                child: OutlinedButton.icon(
                  onPressed: _searchByName,
                  icon: const Icon(Icons.search),
                  label: Text(tr('用名字搜索')),
                ),
              ),
              const SizedBox(width: 12),
              FocusRing(
                radius: 20,
                child: FilledButton.icon(
                  onPressed: () => _loadFirst(useCache: false),
                  icon: const Icon(Icons.refresh),
                  label: Text(tr('重试')),
                ),
              ),
            ],
          ),
        ],
      ),
    ),
  );
}
