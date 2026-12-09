import 'dart:async';

import 'package:flutter/material.dart';

import '../../app_language.dart';
import '../../core_bridge.dart';
import '../../local_store.dart';
import '../../models.dart';
import '../../source_catalog.dart';
import '../app_scope.dart';
import '../detail/detail_page.dart';
import '../shell/app_shell.dart';
import '../widgets/drama_grid.dart';

/// 「推荐」标签页：照搬 THLRedGuo 的推荐频道做法，走 core 的
/// recommendations action（本项目里是按站源各自的 find_drama 推荐）。
/// 顶部可切换支持推荐的站源；下拉/按钮刷新，滚动到底加载更多。
class RecommendPage extends StatefulWidget {
  const RecommendPage({super.key, required this.store});

  final LocalStore store;

  @override
  State<RecommendPage> createState() => _RecommendPageState();
}

class _RecommendPageState extends State<RecommendPage> {
  late final AppRepository _repo = AppScope.of(context).repository;
  late final ScrollController _scroll = ScrollController()
    ..addListener(_onScroll);

  List<SourceSite> _sources = const [];
  String _sourceId = '';
  List<Drama> _items = const [];
  bool _hasMore = true;
  bool _loading = false;
  bool _more = false;
  bool _failedMore = false;
  String? _error;
  int _generation = 0;

  @override
  void initState() {
    super.initState();
    _sources = [
      for (final site in widget.store.sources)
        if (site.available && site.recommends) site,
    ];
    if (_sources.isNotEmpty) _sourceId = _sources.first.id;
    _repo.catalogUpdates.addListener(_metadataChanged);
    unawaited(_load());
  }

  @override
  void dispose() {
    _generation++;
    _repo.catalogUpdates.removeListener(_metadataChanged);
    _scroll.dispose();
    super.dispose();
  }

  void _metadataChanged() {
    final drama = _repo.catalogUpdates.latest;
    if (!mounted || drama == null) return;
    setState(() {
      _items = [
        for (final item in _items)
          item.id == drama.id ? item.merge(drama) : item,
      ];
    });
  }

  void _onScroll() {
    if (!_scroll.hasClients || _loading || _more || !_hasMore) return;
    final position = _scroll.position;
    final remaining = position.maxScrollExtent - position.pixels;
    if (remaining < 400) unawaited(_load(more: true));
  }

  Future<void> _load({bool more = false, bool force = false}) async {
    if (_sourceId.isEmpty) return;
    if (more && (_loading || _more || !_hasMore)) return;
    final generation = ++_generation;
    setState(() {
      _loading = !more;
      _more = more;
      _error = null;
      _failedMore = more;
    });
    // 不主动 cancelRecommendations()：它与首页推荐流共用同一个读 key
    // (recommendations-<source>-find_drama)，取消会误伤首页的推荐加载。
    // 本页用 _generation 自己防竞态即可。
    try {
      final page = await _repo.recommendations(
        _sourceId,
        SourceCatalog.recommendGenre,
        more: more,
        force: force,
      );
      if (!mounted || generation != _generation) return;
      setState(() {
        _items = more ? [..._items, ...page.items] : page.items;
        _hasMore = page.hasMore;
        _error = page.warning.isEmpty ? null : page.warning;
        _loading = _more = false;
      });
    } catch (error) {
      if (!mounted || generation != _generation) return;
      setState(() {
        _loading = _more = false;
        if (more) {
          _failedMore = true;
        } else {
          _error = error.toString();
        }
      });
    }
  }

  void _selectSource(String id) {
    if (id == _sourceId) return;
    setState(() {
      _sourceId = id;
      _items = const [];
      _hasMore = true;
      _error = null;
    });
    if (_scroll.hasClients) _scroll.jumpTo(0);
    unawaited(_load());
  }

  void _open(Drama drama) => openPage<void>(
    context,
    (_) => DetailPage(store: widget.store, drama: drama),
  );

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: Text(tr('推荐')),
        actions: [
          IconButton(
            tooltip: tr('刷新推荐'),
            icon: const Icon(Icons.refresh_rounded),
            onPressed: _loading ? null : () => unawaited(_load(force: true)),
          ),
        ],
      ),
      body: _sources.isEmpty
          ? Center(child: Text(tr('当前没有支持推荐的站源')))
          : RefreshIndicator(
              onRefresh: () => _load(force: true),
              child: CustomScrollView(
                controller: _scroll,
                slivers: [
                  SliverToBoxAdapter(
                    child: _SourceChips(
                      sources: _sources,
                      selected: _sourceId,
                      onSelect: _selectSource,
                    ),
                  ),
                  if (_error != null)
                    SliverToBoxAdapter(
                      child: Padding(
                        padding: const EdgeInsets.all(16),
                        child: Column(
                          children: [
                            Text(
                              _error!,
                              style: TextStyle(
                                color: Theme.of(context).colorScheme.error,
                              ),
                              textAlign: TextAlign.center,
                            ),
                            const SizedBox(height: 8),
                            OutlinedButton(
                              onPressed: () => unawaited(_load(force: true)),
                              child: Text(tr('重试')),
                            ),
                          ],
                        ),
                      ),
                    ),
                  if (_loading && _items.isEmpty)
                    const SliverFillRemaining(
                      hasScrollBody: false,
                      child: Center(child: CircularProgressIndicator()),
                    )
                  else
                    DramaSliverGrid(
                      width: MediaQuery.sizeOf(context).width,
                      items: _items,
                      onOpen: _open,
                    ),
                  if (_more)
                    const SliverToBoxAdapter(
                      child: Padding(
                        padding: EdgeInsets.all(20),
                        child: Center(child: CircularProgressIndicator()),
                      ),
                    )
                  else if (_failedMore && _items.isNotEmpty)
                    SliverToBoxAdapter(
                      child: Padding(
                        padding: const EdgeInsets.all(16),
                        child: Center(
                          child: OutlinedButton(
                            onPressed: () => unawaited(_load(more: true)),
                            child: Text(tr('加载更多失败，点击重试')),
                          ),
                        ),
                      ),
                    )
                  else if (!_hasMore && _items.isNotEmpty)
                    SliverToBoxAdapter(
                      child: Padding(
                        padding: const EdgeInsets.all(20),
                        child: Center(
                          child: Text(
                            tr('没有更多了'),
                            style: TextStyle(
                              color: Theme.of(context)
                                  .colorScheme
                                  .onSurfaceVariant,
                            ),
                          ),
                        ),
                      ),
                    ),
                ],
              ),
            ),
    );
  }
}

class _SourceChips extends StatelessWidget {
  const _SourceChips({
    required this.sources,
    required this.selected,
    required this.onSelect,
  });

  final List<SourceSite> sources;
  final String selected;
  final ValueChanged<String> onSelect;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return SizedBox(
      height: 52,
      child: ListView.separated(
        scrollDirection: Axis.horizontal,
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
        itemCount: sources.length,
        separatorBuilder: (_, _) => const SizedBox(width: 8),
        itemBuilder: (context, index) {
          final site = sources[index];
          final active = site.id == selected;
          return FilterChip(
            label: Text(site.name),
            selected: active,
            onSelected: (_) => onSelect(site.id),
            selectedColor: colors.primaryContainer,
            labelStyle: TextStyle(
              color: active ? colors.onPrimaryContainer : colors.onSurfaceVariant,
            ),
          );
        },
      ),
    );
  }
}
