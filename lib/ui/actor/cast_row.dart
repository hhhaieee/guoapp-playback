import 'package:flutter/material.dart';

import '../../actress.dart';
import '../../app_language.dart';
import '../../local_store.dart';
import '../shell/app_shell.dart';
import '../widgets/focus_ring.dart';
import 'actor_avatar.dart';
import 'actor_works_page.dart';

/// 详情页「主演阵容」横向头像行。无演员数据时不渲染（返回 SizedBox.shrink）。
class CastRow extends StatelessWidget {
  const CastRow({
    super.key,
    required this.actresses,
    required this.sourceName,
    required this.store,
    this.source = '',
  });
  final List<Actress> actresses;
  final String sourceName;
  final LocalStore store;

  /// 真实站源 id（如 missav），用于演员作品页定位站源。
  final String source;

  @override
  Widget build(BuildContext context) {
    if (actresses.isEmpty) return const SizedBox.shrink();
    final colors = Theme.of(context).colorScheme;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16),
          child: Row(
            children: [
              Text(
                tr('主演阵容'),
                style: Theme.of(
                  context,
                ).textTheme.titleSmall?.copyWith(fontWeight: FontWeight.w700),
              ),
              const SizedBox(width: 8),
              Text(
                tr('{0} 位', [actresses.length]),
                style: Theme.of(
                  context,
                ).textTheme.bodySmall?.copyWith(color: colors.onSurfaceVariant),
              ),
            ],
          ),
        ),
        const SizedBox(height: 10),
        SizedBox(
          height: 82,
          child: ListView.separated(
            scrollDirection: Axis.horizontal,
            padding: const EdgeInsets.symmetric(horizontal: 16),
            itemCount: actresses.length,
            separatorBuilder: (_, _) => const SizedBox(width: 16),
            itemBuilder: (context, index) {
              final actress = actresses[index];
              return FocusRing(
                radius: 12,
                child: SizedBox(
                  width: 64,
                  child: InkWell(
                    borderRadius: BorderRadius.circular(12),
                    onTap: () => openPage<void>(
                      context,
                      (_) => ActorWorksPage(
                        actress: actress,
                        sourceName: sourceName,
                        store: store,
                        source: source,
                      ),
                    ),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        ActorAvatar(actress: actress, size: 48, store: store),
                        const SizedBox(height: 6),
                        SizedBox(
                          width: 64,
                          child: Text(
                            actress.name,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            textAlign: TextAlign.center,
                            style: Theme.of(
                              context,
                            ).textTheme.bodySmall?.copyWith(fontSize: 12),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              );
            },
          ),
        ),
      ],
    );
  }
}
