/// 设置页。
library;

import 'package:material_ui/material_ui.dart';

import '../app/game_controller.dart';
import '../app/settings.dart';
import 'card_painter.dart';

class SettingsPage extends StatelessWidget {
  final GameController controller;
  const SettingsPage({super.key, required this.controller});

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: controller,
      builder: (context, _) {
        final s = controller.settings;
        void set(void Function(Settings s) f) => controller.updateSettings(f);
        return Scaffold(
          appBar: AppBar(title: const Text('设置')),
          body: ListView(
            children: [
              const _Header('声音与震动'),
              SwitchListTile(
                title: const Text('音效'),
                subtitle: const Text('发牌、放牌、收牌、胜利（跟随静音开关）'),
                value: s.sound,
                onChanged: (v) => set((s) => s.sound = v),
              ),
              SwitchListTile(
                title: const Text('震动'),
                value: s.haptics,
                onChanged: (v) => set((s) => s.haptics = v),
              ),
              const _Header('操作'),
              ListTile(
                title: const Text('拖动灵敏度'),
                subtitle: Text('移动 ${s.dragSensitivity.slop.toInt()}pt 开始拖动'),
                trailing: SegmentedButton<DragSensitivity>(
                  showSelectedIcon: false,
                  segments: [
                    for (final d in DragSensitivity.values) ButtonSegment(value: d, label: Text(d.label)),
                  ],
                  selected: {s.dragSensitivity},
                  onSelectionChanged: (v) => set((s) => s.dragSensitivity = v.first),
                ),
              ),
              SwitchListTile(
                title: const Text('单击自动移动'),
                subtitle: const Text('关闭后：单击选中，再点目标列才移动'),
                value: s.tapToMove,
                onChanged: (v) => set((s) => s.tapToMove = v),
              ),
              SwitchListTile(
                title: const Text('自动发光提示（仅简单等级）'),
                subtitle: const Text('关闭时只有按「提示」按钮才会提示'),
                value: s.autoGlow,
                onChanged: (v) => set((s) => s.autoGlow = v),
              ),
              SwitchListTile(
                title: const Text('拿不起来的牌变暗'),
                subtitle: const Text('被不同花色或不连续的牌压住的正面牌显示得暗一些'),
                value: s.dimBlocked,
                onChanged: (v) => set((s) => s.dimBlocked = v),
              ),
              SwitchListTile(
                title: const Text('拖动时放大牌'),
                value: s.dragScale,
                onChanged: (v) => set((s) => s.dragScale = v),
              ),
              SwitchListTile(
                title: const Text('双指轻点撤销'),
                value: s.twoFingerUndo,
                onChanged: (v) => set((s) => s.twoFingerUndo = v),
              ),
              SwitchListTile(
                title: const Text('左手模式'),
                subtitle: const Text('完成区和发牌堆对调'),
                value: s.leftHanded,
                onChanged: (v) => set((s) => s.leftHanded = v),
              ),
              const _Header('外观'),
              SwitchListTile(
                title: const Text('四色牌面'),
                subtitle: const Text('黑桃黑、红心红、梅花绿、方块蓝'),
                value: s.fourColor,
                onChanged: (v) => set((s) => s.fourColor = v),
              ),
              SwitchListTile(
                title: const Text('大字模式'),
                subtitle: const Text('角标点数放大 20%'),
                value: s.largeText,
                onChanged: (v) => set((s) => s.largeText = v),
              ),
              ListTile(title: const Text('牌背样式')),
              SizedBox(
                height: 96,
                child: ListView(
                  scrollDirection: Axis.horizontal,
                  padding: const EdgeInsets.symmetric(horizontal: 12),
                  children: [
                    for (final b in CardBackStyle.values)
                      _Choice(
                        label: b.label,
                        selected: s.cardBack == b,
                        onTap: () => set((s) => s.cardBack = b),
                        child: SizedBox(
                          width: 44,
                          height: 62,
                          child: CustomPaint(painter: CardBackPainter(b)),
                        ),
                      ),
                  ],
                ),
              ),
              ListTile(title: const Text('背景')),
              SizedBox(
                height: 96,
                child: ListView(
                  scrollDirection: Axis.horizontal,
                  padding: const EdgeInsets.symmetric(horizontal: 12),
                  children: [
                    for (final bg in TableBackground.values)
                      _Choice(
                        label: bg.label,
                        selected: s.background == bg,
                        onTap: () => set((s) => s.background = bg),
                        child: Container(
                          width: 80,
                          height: 62,
                          decoration: _bgPreview(bg),
                        ),
                      ),
                  ],
                ),
              ),
              const SizedBox(height: 24),
            ],
          ),
        );
      },
    );
  }

  BoxDecoration _bgPreview(TableBackground bg) {
    final colors = switch (bg) {
      TableBackground.greenFelt => const [Color(0xFF2E8A55), Color(0xFF0E4126)],
      TableBackground.deepBlue => const [Color(0xFF24508F), Color(0xFF0A1A35)],
      TableBackground.night => const [Color(0xFF2B2D31), Color(0xFF101112)],
    };
    return BoxDecoration(
      borderRadius: BorderRadius.circular(8),
      gradient: RadialGradient(colors: colors),
    );
  }
}

class _Header extends StatelessWidget {
  final String text;
  const _Header(this.text);
  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.fromLTRB(16, 16, 16, 4),
        child: Text(text, style: TextStyle(color: Theme.of(context).colorScheme.primary, fontWeight: FontWeight.bold)),
      );
}

class _Choice extends StatelessWidget {
  final String label;
  final bool selected;
  final VoidCallback onTap;
  final Widget child;
  const _Choice({required this.label, required this.selected, required this.onTap, required this.child});

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Semantics(
      label: label,
      selected: selected,
      button: true,
      child: GestureDetector(
        onTap: onTap,
        child: Container(
          margin: const EdgeInsets.symmetric(horizontal: 4),
          padding: const EdgeInsets.all(6),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(10),
            border: Border.all(color: selected ? scheme.primary : Colors.transparent, width: 2),
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [child, const SizedBox(height: 4), Text(label, style: const TextStyle(fontSize: 11))],
          ),
        ),
      ),
    );
  }
}
