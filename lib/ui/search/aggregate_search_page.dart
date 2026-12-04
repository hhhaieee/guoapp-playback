import 'dart:async';

import 'package:flutter/material.dart';

import '../../core_bridge.dart';
import '../../drama_feed.dart';
import '../../local_store.dart';
import '../../models.dart';
import '../app_scope.dart';
import '../player/playback_launcher.dart';
import '../shell/app_shell.dart';
import '../widgets/drama_tile.dart';
import '../widgets/follow_button.dart';
import 'search_page.dart';

/// 聚合搜索结果页：按站点分组展示各站搜索结果。
/// 每个站点可横滑浏览结果，点「更多」进入该站点的完整搜索结果页。
class AggregateSearchPage extends StatefulWidget {
  const AggregateSearchPage({
    super.key,
    required this.store,
    required this.query,
    required this.sources,
  });

  final LocalStore store;
  final String query;
  final List<SourceSite> sources;

  @override
  State<AggregateSearchPage> createState() => _AggregateSearchPageState();
}

class _SiteResult {
  _SiteResult(this.site);
  final SourceSite site;
  late final DramaFeed feed;
  bool loading = true;
  String error = '';

  void dispose() => feed.dispose();
}

class _AggregateSearchPageState extends State<AggregateSearchPage> {
  late final AppRepository _repository;
  late final List<_SiteResult> _results;
  bool _ready = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_ready) return;
    _ready = true;
    _repository = AppScope.of(context).repository;
    _results = [
      for (final site in widget.sources)
        _SiteResult(site)..feed = DramaFeed(load: (page, force) async {
          if (page > 1) return _emptyPage();
          return _repository.catalog(
            site.id,
            query: widget.query,
            page: 1,
            force: force,
          );
        }),
    ];
    for (final result in _results) {
      result.feed.addListener(() => _onFeedChanged(result));
    }
    for (final result in _results) {
      unawaited(_load(result));
    }
  }

  static CatalogPage _emptyPage() => CatalogPage(const []);

  Future<void> _load(_SiteResult result) async {
    if (!mounted) return;
    setState(() {
      result.loading = true;
      result.error = '';
    });
    await result.feed.reload(force: true);
  }

  void _onFeedChanged(_SiteResult result) {
    if (!mounted) return;
    final feed = result.feed;
    final loading = feed.loading;
    final error = feed.error;
    if (result.loading != loading || result.error != error) {
      setState(() {
        result.loading = loading;
        result.error = error;
      });
    }
  }

  @override
  void dispose() {
    for (final result in _results) {
      result.feed.dispose();
    }
    super.dispose();
  }

  void _open(Drama drama) => unawaited(
    openDrama(context, store: widget.store, drama: drama),
  );

  void _openSource(SourceSite site) => unawaited(
    openPage<void>(
      context,
      (_) => SearchPage(
        store: widget.store,
        source: site,
        query: widget.query,
      ),
    ),
  );

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return Scaffold(
      appBar: AppBar(
        title: Text(
          widget.query,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
        ),
      ),
      body: ListView.separated(
        padding: const EdgeInsets.fromLTRB(0, 8, 0, 24),
        itemCount: _results.length,
        separatorBuilder: (_, _) => const Divider(height: 1, indent: 16),
        itemBuilder: (context, index) => _siteBlock(_results[index], colors),
      ),
    );
  }

  Widget _siteBlock(_SiteResult result, ColorScheme colors) {
    final feed = result.feed;
    final items = feed.items;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 8, 12, 8),
          child: Row(
            children: [
              Container(
                width: 8,
                height: 8,
                decoration: BoxDecoration(
                  color: colors.primary,
                  shape: BoxShape.circle,
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  result.site.name,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: Theme.of(context).textTheme.titleMedium?.copyWith(
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ),
              if (items.isNotEmpty)
                TextButton(
                  onPressed: () => _openSource(result.site),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text('更多'),
                      const Icon(Icons.chevron_right, size: 18),
                    ],
                  ),
                ),
            ],
          ),
        ),
        if (result.loading && items.isEmpty)
          const Padding(
            padding: EdgeInsets.symmetric(vertical: 18),
            child: Center(child: CircularProgressIndicator()),
          )
        else if (result.error.isNotEmpty && items.isEmpty)
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 8, horizontal: 16),
            child: Row(
              children: [
                Expanded(
                  child: Text(
                    result.error,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 13,
                      color: colors.onSurfaceVariant,
                    ),
                  ),
                ),
                TextButton(
                  onPressed: () => _load(result),
                  child: const Text('重试'),
                ),
              ],
            ),
          )
        else if (items.isEmpty)
          Padding(
            padding: const EdgeInsets.fromLTRB(32, 4, 16, 12),
            child: Text(
              '没有结果',
              style: TextStyle(fontSize: 13, color: colors.onSurfaceVariant),
            ),
          )
        else
          SizedBox(
            height: 176,
            child: ListView.separated(
              scrollDirection: Axis.horizontal,
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
              itemCount: items.length,
              separatorBuilder: (_, _) => const SizedBox(width: 10),
              itemBuilder: (context, index) {
                final drama = items[index];
                return SizedBox(
                  width: 108,
                  child: DramaTile(
                    drama: drama,
                    onTap: () => _open(drama),
                    onMore: () => quickFollow(context, widget.store, drama),
                  ),
                );
              },
            ),
          ),
      ],
    );
  }
}
