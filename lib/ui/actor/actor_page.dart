import 'package:flutter/material.dart';

import '../../app_language.dart';
import '../../local_store.dart';
import '../widgets/focus_ring.dart';
import '../widgets/form_text_field.dart';
import '../widgets/group_card.dart';

/// 演员资料源凭据配置页。
///
/// 站源未提供演员头像时，应用会按演员名向外部资料源查询头像
/// （gfriends → TMDB → ThePornDB → Wikipedia），结果缓存在本机。
/// 只会发送演员名；密钥仅保存在本机，不参与账号同步。
class ActorPage extends StatelessWidget {
  const ActorPage({super.key, required this.store});
  final LocalStore store;

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(title: Text(tr('演员'))),
    body: ListView(
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 24),
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(4, 0, 4, 12),
          child: Text(
            tr(
              '站源未提供演员头像时，应用会按演员名向外部资料源查询头像'
              '（gfriends → TMDB → ThePornDB → Wikipedia），结果缓存在本机。'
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
      ],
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
