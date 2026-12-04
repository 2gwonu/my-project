/// 统计页：先按花色分组，组内按等级列出。
library;

import 'package:material_ui/material_ui.dart';

import '../app/game_controller.dart';
import '../engine/difficulty.dart';
import 'game_screen.dart' show formatTime;

class StatsPage extends StatelessWidget {
  final GameController controller;
  const StatsPage({super.key, required this.controller});

  Future<void> _confirmClear(BuildContext context) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('清空统计？'),
        content: const Text('所有花色和等级的统计都会被清空，无法恢复。'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('取消')),
          FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('清空')),
        ],
      ),
    );
    if (ok == true) controller.clearStats();
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: controller,
      builder: (context, _) => Scaffold(
        appBar: AppBar(
          title: const Text('统计'),
          actions: [
            TextButton(onPressed: () => _confirmClear(context), child: const Text('清空')),
          ],
        ),
        body: ListView(
          padding: const EdgeInsets.all(12),
          children: [
            for (final suits in SuitMode.all) ...[
              Padding(
                padding: const EdgeInsets.fromLTRB(4, 12, 4, 6),
                child: Text(SuitMode.label(suits), style: Theme.of(context).textTheme.titleMedium),
              ),
              Card(
                child: SingleChildScrollView(
                  scrollDirection: Axis.horizontal,
                  child: DataTable(
                    columnSpacing: 16,
                    horizontalMargin: 12,
                    headingRowHeight: 36,
                    dataRowMinHeight: 36,
                    dataRowMaxHeight: 40,
                    columns: const [
                      DataColumn(label: Text('等级')),
                      DataColumn(label: Text('已玩'), numeric: true),
                      DataColumn(label: Text('胜利'), numeric: true),
                      DataColumn(label: Text('胜率'), numeric: true),
                      DataColumn(label: Text('最高分'), numeric: true),
                      DataColumn(label: Text('最快'), numeric: true),
                      DataColumn(label: Text('当前连胜'), numeric: true),
                      DataColumn(label: Text('最长连胜'), numeric: true),
                    ],
                    rows: [
                      for (final level in Level.values)
                        () {
                          final s = controller.stats.of(suits, level);
                          return DataRow(cells: [
                            DataCell(Text(level.label)),
                            DataCell(Text('${s.played}')),
                            DataCell(Text('${s.won}')),
                            DataCell(Text(s.played == 0 ? '-' : '${(s.winRate * 100).round()}%')),
                            DataCell(Text(s.bestScore?.toString() ?? '-')),
                            DataCell(Text(s.fastestMs == null ? '-' : formatTime(s.fastestMs!))),
                            DataCell(Text('${s.currentStreak}')),
                            DataCell(Text('${s.longestStreak}')),
                          ]);
                        }(),
                    ],
                  ),
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }
}
