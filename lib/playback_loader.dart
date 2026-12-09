import 'app_language.dart';
import 'core_bridge.dart';
import 'models.dart';

class PlaybackLoader {
  PlaybackLoader(this.repository);

  final AppRepository repository;
  int _generation = 0;
  bool _closed = false;

  Future<PlaybackPlan?> load(
    Drama drama,
    Episode episode, {
    int quality = 0,
    bool localOnly = false,
    bool online = false,
  }) => _load(() async {
    if (online) {
      return repository.resolveOnline(drama, episode, quality: quality);
    }
    if (localOnly) {
      final plan = await repository.localPlayback(drama, episode);
      if (plan == null || !plan.local) {
        throw AppFailure(tr('本地视频不可用，请重新下载或选择在线播放。'), code: 'local_media');
      }
      return plan;
    }
    return repository.resolve(drama, episode, quality: quality);
  });

  /// 外部播放器分发专用：只解析地址，不参与内置播放的 sequence 竞争。
  /// 绝不调用 cancelPlayback，避免取消详情页预热 handle 的解析（反之亦然）。
  Future<PlaybackPlan?> loadExternal(
    Drama drama,
    Episode episode, {
    int quality = 0,
  }) => _load(() async {
    return repository.resolveExternal(drama, episode, quality: quality);
  }, cancelPrevious: false);

  Future<PlaybackPlan?> fallback(PlaybackPlan current) =>
      _load(() => repository.fallback(current));

  Future<PlaybackPlan?> use(PlaybackPlan prepared) =>
      _load(() async => prepared);

  Future<PlaybackPlan?> _load(
    Future<PlaybackPlan> Function() resolve, {
    bool cancelPrevious = true,
  }) async {
    if (_closed) {
      return null;
    }
    final generation = ++_generation;
    try {
      if (cancelPrevious) await repository.cancelPlayback();
      if (_closed || generation != _generation) {
        return null;
      }
      final plan = await resolve();
      if (_closed || generation != _generation) {
        await repository.release(plan.session);
        return null;
      }
      return plan;
    } catch (_) {
      if (_closed || generation != _generation) {
        return null;
      }
      rethrow;
    }
  }

  Future<void> close() async {
    _closed = true;
    _generation++;
    await repository.cancelPlayback();
  }
}
