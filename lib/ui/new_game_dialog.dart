/// 新游戏窗口：第一行选花色，第二行选等级，每个选项下面一句说明。
library;

import 'package:material_ui/material_ui.dart';

import '../engine/difficulty.dart';

class NewGameChoice {
  final int suits;
  final Level level;
  const NewGameChoice(this.suits, this.level);
}

class NewGameDialog extends StatefulWidget {
  final int initialSuits;
  final Level initialLevel;
  const NewGameDialog({super.key, required this.initialSuits, required this.initialLevel});

  @override
  State<NewGameDialog> createState() => _NewGameDialogState();
}

class _NewGameDialogState extends State<NewGameDialog> {
  late int _suits = widget.initialSuits;
  late Level _level = widget.initialLevel;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Dialog(
      insetPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 24),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 560),
        child: SingleChildScrollView(
          padding: const EdgeInsets.fromLTRB(20, 20, 20, 12),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text('新游戏', style: theme.textTheme.titleLarge),
              const SizedBox(height: 16),
              Text('花色', style: theme.textTheme.titleSmall),
              const SizedBox(height: 8),
              Row(
                children: [
                  for (final s in SuitMode.all)
                    Expanded(
                      child: _Option(
                        title: SuitMode.label(s),
                        subtitle: SuitMode.description(s),
                        selected: _suits == s,
                        onTap: () => setState(() => _suits = s),
                      ),
                    ),
                ],
              ),
              const SizedBox(height: 16),
              Text('等级', style: theme.textTheme.titleSmall),
              const SizedBox(height: 8),
              Wrap(
                spacing: 0,
                runSpacing: 0,
                children: [
                  for (final l in Level.values)
                    FractionallySizedBox(
                      widthFactor: 0.5,
                      child: _Option(
                        title: l.label,
                        subtitle: l.description.split('：').last,
                        selected: _level == l,
                        onTap: () => setState(() => _level = l),
                      ),
                    ),
                ],
              ),
              const SizedBox(height: 8),
              Text(_level.description, style: theme.textTheme.bodySmall),
              const SizedBox(height: 12),
              Row(
                mainAxisAlignment: MainAxisAlignment.end,
                children: [
                  TextButton(onPressed: () => Navigator.pop(context), child: const Text('取消')),
                  const SizedBox(width: 8),
                  FilledButton(
                    onPressed: () => Navigator.pop(context, NewGameChoice(_suits, _level)),
                    child: Text('开始 ${modeLabel(_suits, _level)}'),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _Option extends StatelessWidget {
  final String title;
  final String subtitle;
  final bool selected;
  final VoidCallback onTap;
  const _Option({required this.title, required this.subtitle, required this.selected, required this.onTap});

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.all(4),
      child: Semantics(
        selected: selected,
        button: true,
        child: Material(
          color: selected ? scheme.primaryContainer : scheme.surfaceContainerHighest,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(12),
            side: BorderSide(color: selected ? scheme.primary : Colors.transparent, width: 2),
          ),
          child: InkWell(
            borderRadius: BorderRadius.circular(12),
            onTap: onTap,
            child: ConstrainedBox(
              constraints: const BoxConstraints(minHeight: 64),
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    Text(title, style: const TextStyle(fontSize: 15, fontWeight: FontWeight.bold)),
                    const SizedBox(height: 2),
                    Text(subtitle, style: TextStyle(fontSize: 11.5, color: scheme.onSurfaceVariant)),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
