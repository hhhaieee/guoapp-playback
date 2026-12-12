import 'package:flutter/material.dart';

import '../../app_language.dart';
import '../../local_store.dart';
import '../app_scope.dart';
import '../widgets/focus_ring.dart';
import '../widgets/form_text_field.dart';
import '../widgets/group_card.dart';

/// 演员配置页：外部资料源凭据 + 头像外部回退开关（可选装饰项，默认关闭）。
class ActorPage extends StatelessWidget {
  const ActorPage({super.key, required this.store});
  final LocalStore store;

  Future<void> _clearCache(BuildContext context) async {
    try {
      await AppScope.of(context).repository.clearActorAvatarCache();
      if (!context.mounted) return;
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text(tr('已清除所有外部头像缓存'))));
    } catch (_) {
      if (!context.mounted) return;
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text(tr('清除失败，请重试'))));
    }
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(title: Text(tr('演员'))),
    body: ListenableBuilder(
      listenable: store,
      builder: (context, _) => ListView(
        padding: const EdgeInsets.fromLTRB(16, 12, 16, 24),
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(4, 0, 4, 12),
            child: Text(
              tr(
                '站源未提供演员头像时，应用会按演员名向外部资料源查询头像'
                '（gfriends → Wikipedia → ThePornDB → TMDB），结果缓存在本机。'
                '只会发送演员名；以下密钥仅保存在本机，不参与账号同步。',
              ),
              style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                color: Theme.of(context).colorScheme.onSurfaceVariant,
                height: 1.5,
              ),
            ),
          ),
          GroupCard(
            children: [
              SettingsTile(
                title: tr('TMDB API Key'),
                subtitle: tr('可选。在 themoviedb.org 免费注册后于「设置 → API」获取'),
                value: store.tmdbApiKey.isEmpty ? tr('未设置') : tr('已设置'),
                onTap: () => _edit(
                  context,
                  title: tr('TMDB API Key'),
                  initial: store.tmdbApiKey,
                  hint: 'e.g. 0123456789abcdef0123456789abcdef',
                  onSave: store.setTmdbApiKey,
                ),
              ),
              SettingsTile(
                title: tr('ThePornDB Token'),
                subtitle: tr('可选。西方演员头像来源，在 theporndb.net 注册后获取'),
                value: store.thePornDbToken.isEmpty ? tr('未设置') : tr('已设置'),
                onTap: () => _edit(
                  context,
                  title: tr('ThePornDB Token'),
                  initial: store.thePornDbToken,
                  hint: 'e.g. your-api-token',
                  onSave: store.setThePornDbToken,
                ),
              ),
            ],
          ),
          const SizedBox(height: 12),
          GroupCard(
            children: [
              SwitchListTile(
                title: Text(tr('演员头像缺失时，尝试从第三方网站获取')),
                subtitle: Text(
                  tr(
                    '仅发送演员名字，不会发送播放记录；匹配可能失败，失败时显示名字首字'
                    '\n会把演员名发送给第三方头像服务'
                    '\ngfriends / Wikipedia / ThePornDB / TMDB',
                  ),
                ),
                value: store.actorAvatarFallback,
                onChanged: (value) => store.setActorAvatarFallback(value),
              ),
              SettingsTile(
                title: tr('演员别名纠正'),
                subtitle: tr('手动纠正一条「原名 → 规范名」映射，优先于内置表'),
                value: store.actorAliasOverrides.isEmpty
                    ? null
                    : tr('{0} 条', [store.actorAliasOverrides.length]),
                onTap: () => _editAliases(context),
              ),
              SettingsTile(
                title: tr('清除所有外部头像缓存'),
                icon: Icons.delete_sweep_outlined,
                onTap: () => _clearCache(context),
              ),
            ],
          ),
        ],
      ),
    ),
  );

  Future<void> _edit(
    BuildContext context, {
    required String title,
    required String initial,
    required String hint,
    required Future<void> Function(String) onSave,
  }) async {
    final value = await showDialog<String>(
      context: context,
      builder: (_) => _KeyDialog(title: title, initial: initial, hint: hint),
    );
    if (value == null || !context.mounted) return;
    await onSave(value);
  }

  Future<void> _editAliases(BuildContext context) async {
    await showDialog<void>(
      context: context,
      builder: (_) => _AliasDialog(store: store),
    );
  }
}

class _KeyDialog extends StatefulWidget {
  const _KeyDialog({
    required this.title,
    required this.initial,
    required this.hint,
  });
  final String title;
  final String initial;
  final String hint;

  @override
  State<_KeyDialog> createState() => _KeyDialogState();
}

class _KeyDialogState extends State<_KeyDialog> {
  late final _text = TextEditingController(text: widget.initial);

  @override
  void dispose() {
    _text.dispose();
    super.dispose();
  }

  void _submit() => Navigator.pop(context, _text.text.trim());

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: Text(widget.title),
    content: SizedBox(
      width: 420,
      child: FormTextField(
        controller: _text,
        autofocus: true,
        obscure: true,
        onSubmitted: (_) => _submit(),
        decoration: InputDecoration(hintText: widget.hint),
      ),
    ),
    actions: [
      FocusRing(
        radius: 20,
        child: TextButton(
          onPressed: () => Navigator.pop(context),
          child: Text(tr('取消')),
        ),
      ),
      FocusRing(
        radius: 20,
        child: FilledButton(onPressed: _submit, child: Text(tr('保存'))),
      ),
    ],
  );
}

class _AliasDialog extends StatefulWidget {
  const _AliasDialog({required this.store});
  final LocalStore store;

  @override
  State<_AliasDialog> createState() => _AliasDialogState();
}

class _AliasDialogState extends State<_AliasDialog> {
  final _original = TextEditingController();
  final _canonical = TextEditingController();

  @override
  void dispose() {
    _original.dispose();
    _canonical.dispose();
    super.dispose();
  }

  Future<void> _save() async {
    final original = _original.text.trim();
    final canonical = _canonical.text.trim();
    if (original.isEmpty) return;
    await widget.store.setActorAliasOverride(original, canonical);
    if (!mounted) return;
    _original.clear();
    _canonical.clear();
    setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    final overrides = widget.store.actorAliasOverrides;
    return AlertDialog(
      title: Text(tr('演员别名纠正')),
      content: SizedBox(
        width: 460,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            FormTextField(
              controller: _original,
              decoration: InputDecoration(hintText: tr('原名')),
            ),
            const SizedBox(height: 8),
            FormTextField(
              controller: _canonical,
              decoration: InputDecoration(hintText: tr('规范名（留空＝删除该条）')),
            ),
            const SizedBox(height: 8),
            Align(
              alignment: Alignment.centerLeft,
              child: FilledButton(onPressed: _save, child: Text(tr('保存映射'))),
            ),
            if (overrides.isNotEmpty) ...[
              const SizedBox(height: 12),
              SizedBox(
                height: 160,
                child: ListView(
                  children: [
                    for (final entry in overrides.entries)
                      ListTile(
                        dense: true,
                        title: Text('${entry.key} → ${entry.value}'),
                        trailing: IconButton(
                          icon: const Icon(Icons.delete_outline),
                          onPressed: () =>
                              widget.store.setActorAliasOverride(entry.key, ''),
                        ),
                      ),
                  ],
                ),
              ),
            ],
          ],
        ),
      ),
      actions: [
        FocusRing(
          radius: 20,
          child: TextButton(
            onPressed: () => Navigator.pop(context),
            child: Text(tr('关闭')),
          ),
        ),
      ],
    );
  }
}
