import 'actress.dart';
import 'catalog_sort.dart';
import 'models.dart';

List<SourceSite> followedSources(List<Drama> dramas) => [
  for (final site in SourceSite.values)
    if (dramas.any((drama) => drama.source == site.id)) site,
];

bool matchesFollowTitle(Drama drama, String query) =>
    matchesTitle(drama.title, query);

/// 演员收藏搜索：名字与别名任一归一化后包含查询词即命中。
bool matchesActress(Actress actress, String query) {
  final needle = normalizeActorName(query);
  if (needle.isEmpty) return true;
  if (normalizeActorName(actress.name).contains(needle)) return true;
  for (final alias in actress.aliases) {
    if (normalizeActorName(alias).contains(needle)) return true;
  }
  return false;
}
