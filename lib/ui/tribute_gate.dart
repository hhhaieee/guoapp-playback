import 'package:flutter/material.dart';

import '../app_language.dart';
import '../local_store.dart';
import 'app_scope.dart';
import 'widgets/focus_ring.dart';

/// 首次启动门禁：需输入致敬码才可使用本应用，避免外人打开。
/// 口令为 caicai（大小写不敏感、忽略首尾空格），验证通过后永久解锁。
class TributeGate extends StatefulWidget {
  const TributeGate({super.key, required this.store});
  final LocalStore store;

  @override
  State<TributeGate> createState() => _TributeGateState();
}

class _TributeGateState extends State<TributeGate> {
  final _controller = TextEditingController();
  final _focus = FocusNode();
  var _busy = false;
  var _error = '';

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _focus.requestFocus();
    });
  }

  @override
  void dispose() {
    _controller.dispose();
    _focus.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    if (_busy) return;
    if (_controller.text.trim().toLowerCase() != 'caicai') {
      setState(() => _error = tr('致敬码不正确，请重试'));
      _controller.clear();
      return;
    }
    setState(() {
      _busy = true;
      _error = '';
    });
    try {
      await widget.store.setTributeUnlocked();
    } catch (failure) {
      if (!mounted) return;
      setState(() {
        _busy = false;
        _error = tr('保存失败：{0}', [failure]);
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final television = AppScope.of(context).television;
    return Scaffold(
      body: SafeArea(
        child: Center(
          child: SingleChildScrollView(
            padding: television
                ? const EdgeInsets.symmetric(horizontal: televisionInset, vertical: 27)
                : const EdgeInsets.symmetric(horizontal: 24, vertical: 48),
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 420),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                spacing: 20,
                children: [
                  Icon(
                    Icons.lock_outline_rounded,
                    size: 64,
                    color: theme.colorScheme.primary,
                  ),
                  Text(
                    tr('需要致敬码'),
                    textAlign: TextAlign.center,
                    style: theme.textTheme.titleLarge?.copyWith(
                      fontSize: 22,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                  Text(
                    tr('首次使用请输入致敬码以继续'),
                    textAlign: TextAlign.center,
                    style: theme.textTheme.bodyMedium?.copyWith(
                      color: theme.colorScheme.onSurfaceVariant,
                    ),
                  ),
                  TextField(
                    controller: _controller,
                    focusNode: _focus,
                    obscureText: true,
                    autocorrect: false,
                    enableSuggestions: false,
                    textInputAction: TextInputAction.go,
                    onSubmitted: (_) => _submit(),
                    decoration: InputDecoration(
                      labelText: tr('致敬码'),
                      prefixIcon: const Icon(Icons.key_outlined),
                      border: const OutlineInputBorder(),
                      errorText: _error.isEmpty ? null : _error,
                    ),
                  ),
                  FocusRing(
                    radius: 24,
                    child: FilledButton(
                      style: const ButtonStyle(
                        minimumSize: WidgetStatePropertyAll(Size.fromHeight(48)),
                      ),
                      onPressed: _busy ? null : _submit,
                      child: Text(_busy ? tr('验证中…') : tr('进入')),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}
