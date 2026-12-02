import 'package:flutter/material.dart';

import '../../app_language.dart';
import '../../core_bridge.dart';
import '../../theme_color.dart';
import '../app_scope.dart';
import 'bar_button.dart';
import 'focus_ring.dart';
import 'page_header.dart';
import 'search_field.dart';

class SourceBar extends StatelessWidget {
  const SourceBar({
    super.key,
    required this.source,
    required this.onSwitchSource,
    required this.onOpenSearch,
    required this.onSearchSubmitted,
    this.searchController,
    this.recentSearches = const [],
    this.onForgetSearch,
    this.televisionLeading,
    this.leading = const [],
    this.actions = const [],
  });
  final List<Widget> leading;
  final String source;
  final void Function(BuildContext anchor) onSwitchSource;
  final VoidCallback onOpenSearch;
  final ValueChanged<String> onSearchSubmitted;
  final TextEditingController? searchController;
  final List<String> recentSearches;
  final ValueChanged<String>? onForgetSearch;
  final Widget? televisionLeading;
  final List<Widget> actions;

  @override
  Widget build(BuildContext context) {
    final form = AppScope.formFactorOf(context);
    final hint = tr('在 {0} 中搜索', [source]);
    final switcher = Builder(
      builder: (anchor) => _BallButton(
        tooltip: tr('切换站源'),
        onPressed: () => onSwitchSource(anchor),
      ),
    );
    final search = BarButton(
      icon: Icons.search_rounded,
      tooltip: hint,
      onPressed: onOpenSearch,
    );
    return switch (form) {
      FormFactor.phone || FormFactor.pad => PageHeader(
        title: source,
        actions: [...leading, switcher, search, ...actions],
      ),
      FormFactor.window => PageHeader(
        title: source,
        actions: [
          ...leading,
          switcher,
          const SizedBox(width: 4),
          _RecentSearchField(
            width: MediaQuery.sizeOf(context).width >= 900 ? 320 : 240,
            hint: hint,
            controller: searchController,
            recent: recentSearches,
            onSubmitted: onSearchSubmitted,
            onForget: onForgetSearch,
          ),
          const SizedBox(width: 4),
          ...actions,
        ],
      ),
      FormFactor.television => SizedBox(
        height: 48,
        child: Row(
          spacing: 10,
          children: [
            ?televisionLeading,
            const Spacer(),
            Text(
              source,
              style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w700),
            ),
            switcher,
            search,
            ...actions,
          ],
        ),
      ),
    };
  }
}

class _RecentSearchField extends StatefulWidget {
  const _RecentSearchField({
    required this.width,
    required this.hint,
    required this.controller,
    required this.recent,
    required this.onSubmitted,
    required this.onForget,
  });
  final double width;
  final String hint;
  final TextEditingController? controller;
  final List<String> recent;
  final ValueChanged<String> onSubmitted;
  final ValueChanged<String>? onForget;

  @override
  State<_RecentSearchField> createState() => _RecentSearchFieldState();
}

class _RecentSearchFieldState extends State<_RecentSearchField> {
  final _ownController = TextEditingController();
  final _focus = FocusNode();
  final _overlay = OverlayPortalController()..show();
  final _link = LayerLink();
  var _active = false;

  TextEditingController get _controller => widget.controller ?? _ownController;

  @override
  void dispose() {
    _ownController.dispose();
    _focus.dispose();
    super.dispose();
  }

  void _pick(String query) {
    _focus.unfocus();
    widget.onSubmitted(query);
  }

  Widget _options(BuildContext context) => ListenableBuilder(
    listenable: _controller,
    builder: (context, _) {
      if (!_active || _controller.text.isNotEmpty || widget.recent.isEmpty) {
        return const SizedBox.shrink();
      }
      return CompositedTransformFollower(
        link: _link,
        showWhenUnlinked: false,
        targetAnchor: Alignment.bottomLeft,
        offset: const Offset(0, 4),
        child: Align(
          alignment: Alignment.topLeft,
          child: TextFieldTapRegion(
            child: SizedBox(
              width: widget.width,
              child: Material(
                elevation: 3,
                borderRadius: BorderRadius.circular(12),
                clipBehavior: Clip.antiAlias,
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxHeight: 360),
                  child: ListView(
                    shrinkWrap: true,
                    padding: const EdgeInsets.symmetric(vertical: 6),
                    children: [
                      for (final query in widget.recent)
                        GestureDetector(
                          onSecondaryTap: () => widget.onForget?.call(query),
                          child: ListTile(
                            dense: true,
                            leading: const Icon(
                              Icons.history_rounded,
                              size: 18,
                            ),
                            title: Text(
                              query,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                            ),
                            onTap: () => _pick(query),
                            onLongPress: () => widget.onForget?.call(query),
                          ),
                        ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
      );
    },
  );

  @override
  Widget build(BuildContext context) => Focus(
    canRequestFocus: false,
    skipTraversal: true,
    onFocusChange: (value) => setState(() => _active = value),
    child: CompositedTransformTarget(
      link: _link,
      child: OverlayPortal(
        controller: _overlay,
        overlayChildBuilder: _options,
        child: SizedBox(
          width: widget.width,
          child: SearchField(
            hint: widget.hint,
            controller: _controller,
            focusNode: _focus,
            onSubmitted: widget.onSubmitted,
          ),
        ),
      ),
    ),
  );
}

/// 站源切换按钮：显示随主题变化的星球图标（主题图标可视化）。
class _BallButton extends StatelessWidget {
  const _BallButton({required this.tooltip, required this.onPressed});
  final String tooltip;
  final VoidCallback onPressed;

  @override
  Widget build(BuildContext context) {
    final television = AppScope.of(context).television;
    return Tooltip(
      message: tooltip,
      child: FocusRing(
        radius: 999,
        child: IconButton(
          tooltip: tooltip,
          onPressed: onPressed,
          icon: ClipOval(
            child: Image.asset(
              _ballAsset(context),
              width: television ? 22 : 24,
              height: television ? 22 : 24,
              fit: BoxFit.cover,
              filterQuality: FilterQuality.high,
            ),
          ),
          style: IconButton.styleFrom(
            fixedSize: television ? const Size.square(40) : null,
            minimumSize: television ? const Size.square(40) : null,
          ),
        ),
      ),
    );
  }
}

String _ballAsset(BuildContext context) {
  final repo = AppScope.of(context).repository;
  final store = repo is NativeRepository ? repo.access : null;
  ThemeColor? color;
  if (store != null && !store.followSystemColor) {
    color = store.themeColor;
  } else {
    // 跟随系统色：用主题主色与系统主色的色相距离选最接近的球。
    final primary = HSLColor.fromColor(Theme.of(context).colorScheme.primary);
    if (primary.saturation < 0.15) {
      color = ThemeColor.white;
    } else {
      var best = double.infinity;
      for (final candidate in ThemeColor.values) {
        if (candidate == ThemeColor.white) continue;
        final seed = HSLColor.fromColor(Color(candidate.seed));
        var diff = (seed.hue - primary.hue).abs();
        if (diff > 180) diff = 360 - diff;
        if (diff < best) {
          best = diff;
          color = candidate;
        }
      }
    }
  }
  final selected = color ?? ThemeColor.star;
  if (selected == ThemeColor.star) return 'assets/images/star_ball.png';
  return 'assets/images/star_ball_${selected.name}.png';
}
