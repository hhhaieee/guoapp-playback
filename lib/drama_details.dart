import 'dart:async';

import 'package:flutter/foundation.dart';

import 'core_bridge.dart';
import 'diary_service.dart';
import 'follow_state.dart';
import 'hongguo_series.dart';
import 'local_store.dart';
import 'models.dart';

const episodeGroupSize = 30;

class DramaDetails extends ChangeNotifier {
  DramaDetails(this.repository, this.store, Drama drama)
    : _drama = repository.catalogUpdates.current(drama),
      _epoch = store.profileEpoch {
    store.addListener(_notify);
    load();
  }
  final AppRepository repository;
  final LocalStore store;
  final int _epoch;
  Drama _drama;
  List<Episode> _episodes = const [];
  List<DramaSeason> _seasons = const [];
  String _warning = '';
  String? _error;
  bool _loading = false;
  int _group = 0;
  int _generation = 0;
  bool _disposed = false;

  Drama get drama => _drama;
  List<Episode> get episodes => _episodes;
  List<DramaSeason> get seasons => _seasons;
  String get warning => _warning;
  String? get error => _error;
  bool get loading => _loading;
  bool get allowed =>
      store.profileEpoch == _epoch && store.allowsSource(_drama.source);
  WatchEntry? get watch => allowed ? store.watched(_drama.id) : null;
  int get resumeIndex => resumeEpisodeIndex(_episodes, watch);
  int? get currentIndex {
    final number = watch?.episode;
    final index = _episodes.indexWhere((episode) => episode.number == number);
    return index < 0 ? null : index;
  }

  int get groupCount => (_episodes.length / episodeGroupSize).ceil();
  int get group => _group;
  List<Episode> get groupEpisodes => episodesIn(_group);

  List<Episode> episodesIn(int group) =>
      _episodes.skip(group * episodeGroupSize).take(episodeGroupSize).toList();

  String groupLabel(int group) {
    final start = group * episodeGroupSize;
    final end = (start + episodeGroupSize).clamp(0, _episodes.length) - 1;
    return '${_episodes[start].number}-${_episodes[end].number}';
  }

  void selectGroup(int group) {
    if (group == _group || group < 0 || group >= groupCount) return;
    _group = group;
    _notify();
  }

  Future<void> load() async {
    if (!allowed) return;
    final generation = ++_generation;
    _loading = true;
    _error = null;
    _notify();
    if (!_seasons.any((season) => season.drama.id == _drama.id)) {
      unawaited(_loadSeasons(generation));
    }
    try {
      final detail = await repository.detail(_drama);
      if (!_current(generation)) return;
      _drama = repository.catalogUpdates.current(_drama).merge(detail.drama);
      _episodes = detail.episodes;
      _warning = detail.warning;
      _group = groupCount == 0 ? 0 : resumeIndex ~/ episodeGroupSize;
      _loading = false;
      _notify();
      repository.catalogUpdates.publish(_drama, retryCover: true);
      unawaited(store.refreshDrama(_drama).catchError((Object _) {}));
      unawaited(_supplement(generation));
    } catch (error) {
      if (!_current(generation)) return;
      _error = error.toString();
      _loading = false;
      _notify();
      repository.catalogUpdates.publish(_drama, retryCover: true);
    }
  }

  Future<void> _loadSeasons(int generation) async {
    List<DramaSeason> seasons = const [];
    DiaryService.add('[季/D] _loadSeasons 剧名=${_drama.title} source=${_drama.source}');
    try {
      seasons = await repository.seasons(_drama);
    } catch (e) {
      DiaryService.add('[季/D] seasons() 异常：$e');
    }
    DiaryService.add('[季/D] 模块seasons()返回 ${seasons.length} 季');
    // 站源模块的 seasons 接口失效（如红果 album_series_ids 停止返回多季）时，
    // 退回 App 层按剧名搜索同名各季，避免选集面板的「季」标签消失。
    // 用当前剧集的 source（含百宝袋安装的红果），不局限于内置 hongguo。
    if (seasons.length < 2) {
      DiaryService.add('[季/D] 模块季不足，触发按剧名搜索兜底');
      final found = await _searchSeriesSeasons(generation);
      DiaryService.add('[季/D] 搜索兜底返回 ${found.length} 季');
      if (found.length > seasons.length) seasons = found;
    }
    if (!_current(generation)) return;
    _seasons = seasons;
    _notify();
  }

  Future<List<DramaSeason>> _searchSeriesSeasons(int generation) async {
    final source = _drama.source;
    // 剧名带「第X季」后缀时直接解析；不带时给默认 unit 让解析器构造
    // season=1 的信息，再由 hongguoSeriesEntries 从搜索结果反推各季。
    final info =
        hongguoSeriesInfo(_drama, sourceId: source) ??
        hongguoSeriesInfo(_drama, unit: '季', sourceId: source);
    final infoText = info == null
        ? 'null'
        : 'base=${info.baseTitle} s=${info.season} unit=${info.unit}';
    DiaryService.add('[季/D] 搜索兜底 source=$source 标题=${_drama.title} info=$infoText');
    if (info == null || _drama.title.trim().isEmpty) return const [];
    try {
      final page = await repository.catalog(
        source,
        query: info.baseTitle,
        page: 1,
      );
      DiaryService.add('[季/D] catalog(source=$source, query=${info.baseTitle}) 返回 ${page.items.length} 条');
      if (!_current(generation)) return const [];
      final entries = hongguoSeriesEntries(_drama, page.items, sourceId: source);
      DiaryService.add('[季/D] hongguoSeriesEntries 匹配出 ${entries.length} 季');
      return [
        for (final entry in entries)
          DramaSeason(number: entry.season, drama: entry.drama),
      ];
    } catch (_) {
      return const [];
    }
  }

  Future<void> selectSeason(DramaSeason season) async {
    DiaryService.add('[季/D] 点击选季 season=${season.number} id=${season.drama.id} allowed=$allowed 当前id=${_drama.id}');
    if (!allowed || season.drama.id == _drama.id) return;
    _drama = repository.catalogUpdates.current(season.drama);
    _episodes = const [];
    _warning = '';
    _group = 0;
    _notify();
    await load();
  }

  Future<void> _supplement(int generation) async {
    try {
      final fresh = await repository.supplementMetadata(_drama);
      if (fresh == null || !_current(generation)) return;
      _drama = _drama.merge(fresh);
      _notify();
      repository.catalogUpdates.publish(_drama);
      await store.refreshDrama(_drama);
    } catch (_) {}
  }

  bool _current(int generation) =>
      !_disposed && generation == _generation && allowed;

  void _notify() {
    if (!_disposed) notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    store.removeListener(_notify);
    super.dispose();
  }
}
