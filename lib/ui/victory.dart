/// 胜利：牌从完成区弹跳落下的庆祝动画 + 成绩窗口。
library;

import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';
import 'package:flutter/scheduler.dart';

import '../app/game_controller.dart';
import '../engine/card.dart';
import '../engine/difficulty.dart';
import 'card_painter.dart';
import 'game_screen.dart' show formatTime;

/// 弹跳中的一张牌。
class _Bouncer {
  final int suit;
  final int rank;
  double x;
  double y;
  double vx;
  double vy;
  _Bouncer(this.suit, this.rank, this.x, this.y, this.vx, this.vy);
}

/// 庆祝动画：牌依次从左下角完成区弹出，落地后弹跳着飞出屏幕。点一下可以跳过。
class Celebration extends StatefulWidget {
  final List<List<PlayingCard>> foundationSets;
  final bool fourColor;
  final VoidCallback onDone;
  const Celebration({super.key, required this.foundationSets, required this.fourColor, required this.onDone});

  @override
  State<Celebration> createState() => _CelebrationState();
}

class _CelebrationState extends State<Celebration> with SingleTickerProviderStateMixin {
  late final Ticker _ticker;
  final List<_Bouncer> _active = [];
  final List<(int, int)> _queue = [];
  final math.Random _rnd = math.Random();
  Duration _last = Duration.zero;
  double _spawnClock = 0;
  bool _done = false;
  Size _size = Size.zero;

  @override
  void initState() {
    super.initState();
    // 每组从 K 开始依次弹出。
    for (final set in widget.foundationSets) {
      for (final c in set) {
        _queue.add((c.suit, c.rank));
      }
    }
    _ticker = createTicker(_tick)..start();
  }

  void _tick(Duration now) {
    final dt = math.min(0.033, (now - _last).inMicroseconds / 1e6);
    _last = now;
    if (_size == Size.zero) return;
    final cardW = math.min(64.0, _size.width / 9);
    final cardH = cardW * 1.4;
    _spawnClock += dt;
    while (_spawnClock > 0.07 && _queue.isNotEmpty) {
      _spawnClock -= 0.07;
      final (suit, rank) = _queue.removeAt(0);
      final dir = _rnd.nextBool() ? 1 : -1;
      _active.add(_Bouncer(
        suit,
        rank,
        20 + _rnd.nextDouble() * (_size.width * 0.3),
        _size.height - cardH - 10,
        dir * (120 + _rnd.nextDouble() * 220),
        -(500 + _rnd.nextDouble() * 400),
      ));
    }
    const g = 1600.0;
    for (final b in _active) {
      b.vy += g * dt;
      b.x += b.vx * dt;
      b.y += b.vy * dt;
      final floor = _size.height - cardH;
      if (b.y > floor) {
        b.y = floor;
        b.vy = -b.vy * 0.72;
      }
    }
    _active.removeWhere((b) => b.x < -cardW * 1.2 || b.x > _size.width + cardW * 0.2);
    setState(() {});
    if (_queue.isEmpty && _active.isEmpty) _finish();
  }

  void _finish() {
    if (_done) return;
    _done = true;
    _ticker.stop();
    widget.onDone();
  }

  @override
  void dispose() {
    _ticker.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Semantics(
      label: '胜利！点一下跳过动画',
      button: true,
      onTap: _finish,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: _finish,
        child: LayoutBuilder(builder: (context, box) {
          _size = Size(box.maxWidth, box.maxHeight);
          return CustomPaint(
            size: _size,
            painter: _BouncePainter(_active, widget.fourColor, math.min(64.0, _size.width / 9)),
          );
        }),
      ),
    );
  }
}

class _BouncePainter extends CustomPainter {
  final List<_Bouncer> cards;
  final bool fourColor;
  final double cardW;
  _BouncePainter(this.cards, this.fourColor, this.cardW);

  @override
  void paint(Canvas canvas, Size size) {
    final style = CardStyle(fourColor: fourColor);
    final cs = Size(cardW, cardW * 1.4);
    for (final b in cards) {
      canvas.save();
      canvas.translate(b.x, b.y);
      CardFacePainter(b.suit, b.rank, style).paint(canvas, cs);
      canvas.restore();
    }
  }

  @override
  bool shouldRepaint(_BouncePainter old) => true;
}

/// 成绩窗口：模式、基础分、系数、最终分、步数、用时、是否打破纪录。
class VictoryDialog extends StatelessWidget {
  final VictoryInfo info;
  const VictoryDialog({super.key, required this.info});

  @override
  Widget build(BuildContext context) {
    final t = Theme.of(context).textTheme;
    String mul(double v) => v == v.roundToDouble() ? v.toInt().toString() : v.toString();
    Widget row(String k, String v, {bool strong = false}) => Padding(
          padding: const EdgeInsets.symmetric(vertical: 3),
          child: Row(
            children: [
              Text(k, style: t.bodyMedium),
              const Spacer(),
              Text(v, style: strong ? t.titleMedium?.copyWith(fontWeight: FontWeight.bold) : t.bodyMedium),
            ],
          ),
        );
    final records = [
      if (info.newBestScore) '最高分',
      if (info.newFastest) '最快用时',
    ];
    return AlertDialog(
      title: const Text('胜利！', textAlign: TextAlign.center),
      content: SizedBox(
        width: 280,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            row('模式', modeLabel(info.suitCount, info.level)),
            row('基础分', '${info.baseScore}'),
            row('系数',
                '×${mul(SuitMode.multiplier(info.suitCount))} × ${mul(info.level.multiplier)} = ×${mul(info.multiplier)}'),
            row('最终分', '${info.finalScore}', strong: true),
            row('步数', '${info.moves}'),
            row('用时', formatTime(info.elapsedMs)),
            const SizedBox(height: 8),
            Text(
              records.isEmpty ? '没有打破纪录' : '打破纪录：${records.join('、')}！',
              style: t.bodyMedium?.copyWith(color: records.isEmpty ? null : const Color(0xFFFFC94D)),
            ),
            if (info.suggestUpgrade) ...[
              const SizedBox(height: 8),
              Text('已经连胜 3 局，可以试试更高一级！', style: t.bodyMedium?.copyWith(color: const Color(0xFF7CFFB2))),
            ],
          ],
        ),
      ),
      actions: [
        TextButton(onPressed: () => Navigator.pop(context, false), child: const Text('关闭')),
        FilledButton(onPressed: () => Navigator.pop(context, true), child: const Text('再来一局')),
      ],
    );
  }
}
