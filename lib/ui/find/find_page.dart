import 'package:flutter/material.dart';

import '../../local_store.dart';
import '../follow/follow_page.dart';
import '../history/history_page.dart';

/// 找剧页的一个标签。
/// [adult] 为 true 表示「限制级」（仅 18+ 片源），标签文案会给「限制级」上主题色。
/// [history] 为 true 表示历史页，否则为追剧页。
class FindTab {
  const FindTab({
    required this.label,
    required this.adult,
    required this.history,
  });
  final String label;
  final bool adult;
  final bool history;
}

/// 找剧页标签顺序：历史、追剧、限制级历史、限制级追剧。
/// - 历史类标签（历史 / 限制级历史）跟随「在主页底栏显示历史」开关；
/// - 限制级标签（限制级历史 / 限制级追剧）在隐藏片源锁打开（adultLocked）时隐藏，解锁后显示。
/// 抽成纯函数便于测试锁定/解锁与开关组合下的标签集合。
List<FindTab> findTabs({required bool historyTab, required bool adultLocked}) {
  final tabs = <FindTab>[];
  if (historyTab) {
    tabs.add(const FindTab(label: '历史', adult: false, history: true));
  }
  tabs.add(const FindTab(label: '追剧', adult: false, history: false));
  if (!adultLocked) {
    if (historyTab) {
      tabs.add(const FindTab(label: '限制级历史', adult: true, history: true));
    }
    tabs.add(const FindTab(label: '限制级追剧', adult: true, history: false));
  }
  return tabs;
}

/// 手机端「找剧」标签页：合并「历史 / 追剧 / 限制级历史 / 限制级追剧」到一个入口。
class FindPage extends StatefulWidget {
  const FindPage({
    super.key,
    required this.store,
    required this.entryFocus,
    required this.onExitUp,
    this.onOpenSearch,
  });
  final LocalStore store;
  final FocusNode entryFocus;
  final VoidCallback onExitUp;

  /// 手机端追剧页右下角悬浮搜索按钮回调。
  final VoidCallback? onOpenSearch;

  @override
  State<FindPage> createState() => _FindPageState();
}

class _FindPageState extends State<FindPage> {
  int _index = 0;

  @override
  Widget build(BuildContext context) {
    // 监听 store：隐藏片源锁解锁 / 上锁、历史开关变化时即时刷新标签。
    return ListenableBuilder(
      listenable: widget.store,
      builder: (context, _) {
        final tabs = findTabs(
          historyTab: widget.store.historyTab,
          adultLocked: widget.store.adultLocked,
        );
        // 标签数量变化（上锁隐藏限制级、关闭历史）后收敛选中下标，避免越界。
        final index = _index.clamp(0, tabs.length - 1);
        return Column(
          children: [
            SafeArea(
              bottom: false,
              child: Padding(
                padding: const EdgeInsets.fromLTRB(16, 8, 16, 4),
                child: Row(
                  children: [
                    for (var i = 0; i < tabs.length; i++) ...[
                      if (i > 0) const SizedBox(width: 8),
                      _chip(tabs[i], i, index),
                    ],
                  ],
                ),
              ),
            ),
            Expanded(
              child: MediaQuery.removePadding(
                context: context,
                removeTop: true,
                child: IndexedStack(
                  index: index,
                  children: [for (final tab in tabs) _pageFor(tab)],
                ),
              ),
            ),
          ],
        );
      },
    );
  }

  Widget _pageFor(FindTab tab) {
    if (tab.history) {
      return HistoryPage(
        store: widget.store,
        root: true,
        adultOnly: tab.adult ? true : false,
      );
    }
    return FollowPage(
      store: widget.store,
      entryFocus: widget.entryFocus,
      onExitUp: widget.onExitUp,
      adultOnly: tab.adult ? true : false,
      onOpenSearch: widget.onOpenSearch,
    );
  }

  Widget _chip(FindTab tab, int chipIndex, int selectedIndex) {
    final colors = Theme.of(context).colorScheme;
    final selected = chipIndex == selectedIndex;
    return ChoiceChip(
      label: _label(tab, selected, colors),
      selected: selected,
      showCheckmark: false,
      selectedColor: colors.secondaryContainer,
      onSelected: (_) => setState(() => _index = chipIndex),
    );
  }

  Widget _label(FindTab tab, bool selected, ColorScheme colors) {
    final style = TextStyle(
      fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
      color: selected ? colors.onSecondaryContainer : colors.onSurfaceVariant,
    );
    if (!tab.adult) return Text(tab.label, style: style);
    // 「限制级」三个字跟随主题色，其余文字跟随选中态。
    return Text.rich(
      TextSpan(
        style: style,
        children: [
          TextSpan(
            text: '限制级',
            style: style.copyWith(color: colors.primary),
          ),
          TextSpan(text: tab.label.substring(3)),
        ],
      ),
    );
  }
}
