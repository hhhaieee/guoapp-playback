import 'dart:async';
import 'dart:math';

import 'package:flutter/material.dart';

import '../../app_language.dart';
import '../../core_bridge.dart';
import '../../local_store.dart';
import '../../models.dart';
import '../../source_catalog.dart';
import '../app_scope.dart';
import '../player/playback_handle.dart';
import '../player/playback_page.dart';
import '../widgets/choice_panel.dart';

/// 推荐页是否处于可见 tab。切到首页/找剧/搜索等其它 tab 时应释放播放器，
/// 避免刷剧音频在后台继续播放（IndexedStack 会保活页面，不会自动 dispose）。
final ValueNotifier<bool> recommendActive = ValueNotifier<bool>(true);

/// 「推荐」标签页：抖音式全屏短剧刷剧流。
/// 上滑换下一部剧、下滑回上一部；每部剧懒加载详情并进入完整播放器，
/// 追剧/选集/全屏/弹幕/详情/设置等能力全部复用现有 [PlaybackPage]。
/// 数据沿用 core 的 recommendations action（按站源各自的 find_drama 推荐）。
class RecommendPage extends StatefulWidget {
  const RecommendPage({super.key, required this.store});

  final LocalStore store;

  @override
  State<RecommendPage> createState() => _RecommendPageState();
}

class _RecommendPageState extends State<RecommendPage> {
  late final AppRepository _repo = AppScope.of(context).repository;
  late final PageController _pages = PageController();

  List<SourceSite> _sources = const [];
  String _sourceId = '';
  List<Drama> _items = const [];
  bool _loading = false;
  bool _more = false;
  bool _hasMore = true;
  String? _error;
  int _generation = 0;
  int _current = 0;
  // 随机推荐：core 返回的推荐顺序固定，这里在 Dart 层打乱。
  // 每次强制刷新换一个 seed，保证「点刷新」能重新随机，而不是老顺序。
  int _shuffleSeed = 0;
  // 支持的站源（含可切换）。不支持 recommends 的源会用「全部剧」随机填充。
  // 不是 late final：模块排序/卸载、站源开关、隐藏片源解锁后都要同步刷新。
  List<SourceSite> _allSources = const [];
  // 「全部剧」模式的分页游标（catalog 用递增 page，与推荐接口的 more 不同）。
  int _catalogPage = 1;

  /// 实时从 store 读取当前可用站源：已按模块排序排列，且已排除隐藏/锁定/关闭的源。
  List<SourceSite> get _freshSources => [
    for (final site in widget.store.sources)
      if (site.available) site,
  ];

  bool get _currentRecommends {
    if (_sourceId.isEmpty) return false;
    for (final site in _allSources) {
      if (site.id == _sourceId) return site.recommends;
    }
    return false;
  }

  bool _pageActive = true;
  bool _fullscreen = false;

  @override
  void initState() {
    super.initState();
    _pageActive = recommendActive.value;
    _fullscreen = recommendFullscreen.value;
    recommendActive.addListener(_onActiveChanged);
    recommendFullscreen.addListener(_onFullscreenChanged);
    // 初始 seed 用时间戳，保证每次进推荐页顺序都不同。
    _shuffleSeed = DateTime.now().microsecondsSinceEpoch;
    // 模块排序/卸载、站源开关、隐藏片源解锁都会 notify store，监听后同步刷新选源。
    widget.store.addListener(_onSourcesChanged);
    // 可切换站源：所有可用源都列出；支持 recommends 的走推荐，
    // 不支持的走「全部剧」并随机洗牌。
    _allSources = _freshSources;
    _sources = _allSources;
    if (_sources.isNotEmpty) {
      // 优先恢复上次在刷剧流选的源（仍在可用列表里才恢复），
      // 否则默认优先选中支持推荐的源，再退到第一个可用源。
      final remembered = widget.store.recommendSource;
      SourceSite? restored;
      if (remembered.isNotEmpty) {
        for (final site in _sources) {
          if (site.id == remembered) {
            restored = site;
            break;
          }
        }
      }
      final preferred =
          restored ??
          _sources.firstWhere(
            (s) => s.recommends,
            orElse: () => _sources.first,
          );
      _sourceId = preferred.id;
    }
    unawaited(_load());
  }

  void _onActiveChanged() {
    if (!mounted || _pageActive == recommendActive.value) return;
    setState(() => _pageActive = recommendActive.value);
  }

  /// store 变化（模块排序/卸载、站源开关、隐藏片源解锁）时刷新选源列表。
  /// 只有站源 id 列表或顺序真的变了才重建，避免无关设置变更触发重载。
  void _onSourcesChanged() {
    if (!mounted) return;
    final fresh = _freshSources;
    final before = _allSources.map((s) => s.id).toList();
    final after = fresh.map((s) => s.id).toList();
    if (before.length == after.length && _sameIds(before, after)) {
      return;
    }
    // 当前源若被卸载/隐藏，回退到记忆源（仍可用）或第一个推荐源/第一个源。
    String next = _sourceId;
    if (!after.contains(next)) {
      final remembered = widget.store.recommendSource;
      SourceSite? fallback;
      if (after.contains(remembered)) {
        fallback = fresh.firstWhere((s) => s.id == remembered);
      }
      fallback ??= fresh.firstWhere(
        (s) => s.recommends,
        orElse: () => fresh.isNotEmpty ? fresh.first : _fallbackSite,
      );
      next = fallback.id;
    }
    final sourceGone = next != _sourceId;
    setState(() {
      _sources = fresh;
      _allSources = fresh;
      _sourceId = next;
      if (sourceGone) {
        _items = const [];
        _hasMore = true;
        _error = null;
        _current = 0;
        _catalogPage = 1;
        _shuffleSeed = DateTime.now().microsecondsSinceEpoch;
      }
    });
    // 必须在 setState 之后写回：setRecommendSource 会同步 notify，
    // 若在此之前调用，_allSources/_sourceId 还是旧值会导致本回调递归。
    if (sourceGone) {
      if (next.isNotEmpty) unawaited(widget.store.setRecommendSource(next));
      unawaited(_load());
    }
  }

  static bool _sameIds(List<String> a, List<String> b) {
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }

  static const _fallbackSite = SourceSite('', '', '');

  void _onFullscreenChanged() {
    if (!mounted || _fullscreen == recommendFullscreen.value) return;
    setState(() => _fullscreen = recommendFullscreen.value);
  }

  @override
  void dispose() {
    _generation++;
    recommendActive.removeListener(_onActiveChanged);
    recommendFullscreen.removeListener(_onFullscreenChanged);
    widget.store.removeListener(_onSourcesChanged);
    _pages.dispose();
    super.dispose();
  }

  Future<void> _load({bool more = false, bool force = false}) async {
    if (_sourceId.isEmpty) return;
    if (more && (_loading || _more || !_hasMore)) return;
    final generation = ++_generation;
    setState(() {
      _loading = !more;
      _more = more;
      _error = null;
    });
    try {
      // 强制刷新时换 seed，让同一批剧也能洗出不同顺序。
      if (force) _shuffleSeed = DateTime.now().microsecondsSinceEpoch;
      // 支持推荐接口用 recommendations；不支持的源用「全部剧」随机填充。
      final CatalogPage page;
      if (_currentRecommends) {
        page = await _repo.recommendations(
          _sourceId,
          SourceCatalog.recommendGenre,
          more: more,
          force: force,
        );
      } else {
        if (!more) _catalogPage = 1;
        page = await _repo.catalog(
          _sourceId,
          page: _catalogPage,
          category: '',
          force: force,
        );
        if (page.hasMore) _catalogPage++;
      }
      if (!mounted || generation != _generation) return;
      // 随机化：按 seed 洗牌，避免每次进推荐页/刷新都是固定顺序。
      // 每批用不同的偏移，保证「加载更多」追加的批次顺序也彼此不同。
      final shuffled = List<Drama>.from(page.items)
        ..shuffle(Random(_shuffleSeed + _items.length + (force ? 1 : 0)));
      setState(() {
        _items = more ? [..._items, ...shuffled] : shuffled;
        _hasMore = page.hasMore;
        _error = page.warning.isEmpty ? null : page.warning;
        _loading = _more = false;
      });
      // 到底部且还有更多 → 继续拉，凑够一屏可刷的剧。
      if (_items.length <= 2 && _hasMore && !more) {
        unawaited(_load(more: true));
      }
    } catch (error) {
      if (!mounted || generation != _generation) return;
      setState(() {
        _loading = _more = false;
        _error = error.toString();
      });
    }
  }

  void _selectSource(String id) {
    if (id == _sourceId) return;
    // 记住刷剧流选择的站源，重启 app 后仍然沿用（与常规播放器 source 分开）。
    unawaited(widget.store.setRecommendSource(id));
    setState(() {
      _sourceId = id;
      _items = const [];
      _hasMore = true;
      _error = null;
      _current = 0;
      _catalogPage = 1;
      _shuffleSeed = DateTime.now().microsecondsSinceEpoch;
    });
    unawaited(_load());
  }

  /// 顶部站源按钮：弹出选源面板，切换到其它站源后重新随机加载。
  Future<void> _pickSource() async {
    if (_allSources.isEmpty) return;
    final value = await showChoicePanel<String>(
      context: context,
      title: tr('选择站源'),
      options: [
        for (final site in _allSources) ChoiceOption(site.id, site.name),
      ],
      selected: _sourceId,
      grid: ChoiceGrid.sources,
    );
    if (value == null || !mounted) return;
    _selectSource(value);
  }

  void _step(int delta) {
    if (_items.isEmpty) return;
    final target = (_current + delta).clamp(0, _items.length - 1);
    _pages.animateToPage(
      target,
      duration: const Duration(milliseconds: 260),
      curve: Curves.easeOut,
    );
  }

  void _onPageChanged(int index) {
    if (index == _current) return;
    setState(() => _current = index);
    // 刷到最后几部且还有更多 → 自动加载下一批。
    if (index >= _items.length - 3 && _hasMore && !_more && !_loading) {
      unawaited(_load(more: true));
    }
  }

  @override
  Widget build(BuildContext context) {
    final source = _sources.isEmpty
        ? null
        : _sources.firstWhere(
            (s) => s.id == _sourceId,
            orElse: () => _sources.first,
          );
    return Scaffold(
      backgroundColor: Colors.black,
      body: Stack(
        fit: StackFit.expand,
        children: [
          if (_items.isEmpty)
            _emptyState()
          else
            PageView.builder(
              controller: _pages,
              scrollDirection: Axis.vertical,
              itemCount: _items.length,
              onPageChanged: _onPageChanged,
              itemBuilder: (context, index) => _FeedCell(
                key: ValueKey(_items[index].id),
                store: widget.store,
                drama: _items[index],
                active: _pageActive && index == _current,
              ),
            ),
          // 顶部「推荐 · 官方免费短剧 · 上滑换剧」条。
          // 进入标准全屏播放器时隐藏，让全屏画面独占屏幕。
          if (!_fullscreen)
            Positioned(top: 0, left: 0, right: 0, child: _topBar(source)),
        ],
      ),
    );
  }

  Widget _emptyState() {
    if (_loading) {
      return const ColoredBox(
        color: Colors.black,
        child: Center(child: CircularProgressIndicator()),
      );
    }
    return ColoredBox(
      color: Colors.black,
      child: Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                _error ?? tr('当前没有支持推荐的站源'),
                style: const TextStyle(color: Colors.white70, fontSize: 15),
                textAlign: TextAlign.center,
              ),
              const SizedBox(height: 12),
              OutlinedButton.icon(
                onPressed: () => unawaited(_load(force: true)),
                icon: const Icon(Icons.refresh_rounded),
                label: Text(tr('刷新推荐')),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _topBar(SourceSite? source) {
    final padding = MediaQuery.paddingOf(context);
    return Container(
      decoration: const BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: [Color(0xB3000000), Color(0x00000000)],
        ),
      ),
      padding: EdgeInsets.fromLTRB(16, padding.top + 8, 12, 14),
      child: Row(
        children: [
          Text(
            tr('推荐'),
            style: const TextStyle(
              color: Colors.white,
              fontSize: 20,
              fontWeight: FontWeight.w800,
            ),
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              tr('官方免费短剧 · 上滑换剧'),
              style: const TextStyle(color: Colors.white70, fontSize: 12),
              overflow: TextOverflow.ellipsis,
            ),
          ),
          IconButton(
            tooltip: tr('刷新推荐'),
            icon: const Icon(Icons.refresh_rounded, color: Colors.white),
            onPressed: _loading ? null : () => unawaited(_load(force: true)),
          ),
          IconButton(
            tooltip: tr('上一部'),
            icon: const Icon(
              Icons.keyboard_arrow_up_rounded,
              color: Colors.white,
            ),
            onPressed: () => _step(-1),
          ),
          IconButton(
            tooltip: tr('下一部'),
            icon: const Icon(
              Icons.keyboard_arrow_down_rounded,
              color: Colors.white,
            ),
            onPressed: () => _step(1),
          ),
          if (source != null)
            Padding(
              padding: const EdgeInsets.only(left: 2),
              child: InkWell(
                onTap: _pickSource,
                borderRadius: BorderRadius.circular(12),
                child: Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 6,
                    vertical: 4,
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(
                        source.name,
                        style: const TextStyle(
                          color: Colors.white,
                          fontSize: 12,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                      const SizedBox(width: 2),
                      const Icon(
                        Icons.keyboard_arrow_down_rounded,
                        color: Colors.white,
                        size: 16,
                      ),
                    ],
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }
}

/// 单部剧的刷剧页：仅当 [active] 时懒加载详情并创建播放器，
/// 滑走后释放，保证任意时刻只有一个播放器实例。
class _FeedCell extends StatefulWidget {
  const _FeedCell({
    super.key,
    required this.store,
    required this.drama,
    required this.active,
  });

  final LocalStore store;
  final Drama drama;
  final bool active;

  @override
  State<_FeedCell> createState() => _FeedCellState();
}

class _FeedCellState extends State<_FeedCell> {
  PlaybackHandle? _handle;
  String? _error;
  int _generation = 0;

  @override
  void initState() {
    super.initState();
    if (widget.active) _ensure();
  }

  @override
  void didUpdateWidget(covariant _FeedCell old) {
    super.didUpdateWidget(old);
    if (widget.active && !old.active) {
      _ensure();
    } else if (!widget.active && old.active) {
      _release();
    }
  }

  Future<void> _ensure() async {
    if (_handle != null || _generation > 0) return;
    final generation = ++_generation;
    final repo = AppScope.of(context).repository;
    try {
      // 详情与季列表并发拉取：detail action 不带 seasons，必须单独调 seasons
      // 才能让推荐流的选集面板出现「选季」标签（与正常播放器一致）。
      final detailFuture = repo.detail(widget.drama);
      final seasonsFuture = repo
          .seasons(widget.drama)
          .catchError((Object _) => <DramaSeason>[]);
      final detail = await detailFuture;
      final seasons = await seasonsFuture;
      if (!mounted || generation != _generation) return;
      if (detail.episodes.isEmpty) throw StateError(tr('暂无可播放的分集'));
      if (!widget.active) return;
      // 注入季列表：让推荐流选集面板也能切季。
      final detailWithSeasons = seasons.isEmpty
          ? detail
          : DramaDetail(
              detail.drama,
              detail.episodes,
              warning: detail.warning,
              seasons: seasons,
            );
      // 推荐刷剧流同样 honoring「预开下一集」偏好：播放后段提前备好下一集，
      // 切集更跟手。长视频预缓冲由 core_bridge 在 resolve/preload 时按全局
      // prebufferSize 统一注入，刷剧流自动生效，无需在此单独处理。
      final preopen = widget.store.playbackPreferences.preopens(
        television: AppScope.of(context).television,
      );
      final handle = PlaybackHandle(
        repository: repo,
        store: widget.store,
        detail: detailWithSeasons,
        index: 0,
        autoplay: true,
        preopen: preopen,
        // 推荐刷剧流刷过的剧不写入观看历史。
        recordHistory: false,
      );
      _handle = handle;
      if (mounted) setState(() {});
    } catch (error) {
      if (!mounted || generation != _generation) return;
      setState(() => _error = error.toString());
    }
  }

  void _release() {
    _generation++;
    final handle = _handle;
    _handle = null;
    handle?.dispose();
  }

  @override
  void dispose() {
    _generation++;
    final handle = _handle;
    _handle = null;
    handle?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final handle = _handle;
    if (handle != null) {
      return PlaybackPage(store: widget.store, handle: handle, feedMode: true);
    }
    return _placeholder();
  }

  Widget _placeholder() {
    final drama = widget.drama;
    return Stack(
      fit: StackFit.expand,
      children: [
        if (drama.cover.isNotEmpty)
          Image.network(
            drama.cover,
            fit: BoxFit.cover,
            errorBuilder: (_, _, _) => const ColoredBox(color: Colors.black),
          ),
        const ColoredBox(color: Color(0x66000000)),
        Center(
          child: _error != null
              ? Icon(Icons.error_outline, color: Colors.white54, size: 40)
              : const CircularProgressIndicator(color: Colors.white),
        ),
        Positioned(
          left: 16,
          right: 16,
          bottom: 32,
          child: Text(
            drama.title,
            style: const TextStyle(
              color: Colors.white,
              fontSize: 16,
              fontWeight: FontWeight.w700,
            ),
            maxLines: 2,
          ),
        ),
      ],
    );
  }
}
