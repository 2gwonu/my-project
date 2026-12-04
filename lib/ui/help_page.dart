/// 玩法说明：图文简述规则、操作和各难度的区别。
library;

import 'package:material_ui/material_ui.dart';

import '../engine/card.dart';
import '../engine/difficulty.dart';
import 'card_painter.dart';

class HelpPage extends StatelessWidget {
  const HelpPage({super.key});

  @override
  Widget build(BuildContext context) {
    final t = Theme.of(context).textTheme;
    Widget h(String s) => Padding(
          padding: const EdgeInsets.only(top: 20, bottom: 6),
          child: Text(s, style: t.titleMedium),
        );
    Widget p(String s) => Padding(
          padding: const EdgeInsets.only(bottom: 6),
          child: Text(s, style: t.bodyMedium?.copyWith(height: 1.5)),
        );
    return Scaffold(
      appBar: AppBar(title: const Text('玩法说明')),
      body: ListView(
        padding: const EdgeInsets.fromLTRB(20, 8, 20, 32),
        children: [
          h('目标'),
          p('把同一花色从 K 到 A 的 13 张牌按顺序叠成一列，它们会自动收走。收满 8 组即获胜。'),
          const _Illustration(
            caption: '同花色 K→A 连成 13 张时自动收走',
            cards: [(Suit.spade, 13), (Suit.spade, 12), (Suit.spade, 11), (Suit.spade, 10), (Suit.spade, 9)],
          ),
          h('规则'),
          p('• 两副牌共 104 张，分 10 列。前 4 列各 6 张，后 6 列各 5 张，只有最上面一张翻开。\n'
              '• 任意一张牌可以放到比它大 1 的牌上，不论花色。\n'
              '• 只有同花色、连续递减的一串牌才能整串移动。\n'
              '• 任何牌或可移动的串都能放进空列。\n'
              '• 列顶露出背面牌时自动翻开。\n'
              '• 右下角是发牌堆，可以发 5 次，每次给每列发 1 张。有空列时不能发牌（简单等级除外）。'),
          const _Illustration(
            caption: '红心 8 可以放在黑桃 9 上，但「黑桃 9 + 红心 8」花色不同，不能整串移动',
            cards: [(Suit.spade, 10), (Suit.spade, 9), (Suit.heart, 8)],
          ),
          h('计分'),
          p('开局 500 分；每次移动、发牌、撤销各 −1 分；每收走一组 +100 分（撤销收牌会扣回）。\n'
              '胜利时乘以难度系数得到最终分：单色 ×1、双色 ×2、四色 ×4；'
              '简单 ×1、普通 ×1.5、困难 ×2、大师 ×3、经典随机 ×1.5。'),
          h('操作'),
          p('• 单击一张正面牌：这一串自动移到最合适的位置（同花色接龙 > 不同花色接龙 > 空列）。\n'
              '• 1.5 秒内连续单击同一张牌：依次换到下一个合法位置。\n'
              '• 按住拖动：牌跟着手指走，松手落到重叠最多的合法列；快速甩动会落到甩动方向上最近的合法列。\n'
              '• 长按压缩得很挤的一列：暂时展开看清被压住的牌。\n'
              '• 长按发牌堆：显示还可发几次。\n'
              '• 双指轻点牌桌：撤销（可在设置里关闭）。\n'
              '• 设置里关闭「单击自动移动」后：单击选中一串，再点目标列移动。'),
          h('难度'),
          p('花色：单色（8 组黑桃）、双色（黑桃、红心各 4 组）、四色（四种花色各 2 组）。'),
          for (final l in Level.values) p('• ${l.description}'),
          p('简单、普通、困难、大师的牌局都事先用电脑验证过有解，并按电脑模拟的胜率分档；'
              '经典随机完全随机发牌，不保证有解。'),
        ],
      ),
    );
  }
}

/// 用几张叠起来的牌做示意图。
class _Illustration extends StatelessWidget {
  final String caption;
  final List<(int, int)> cards;
  const _Illustration({required this.caption, required this.cards});

  @override
  Widget build(BuildContext context) {
    const w = 54.0;
    const h = w * 1.4;
    const step = 20.0;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 8),
      child: Row(
        children: [
          SizedBox(
            width: w,
            height: h + step * (cards.length - 1),
            child: Stack(
              children: [
                for (int i = 0; i < cards.length; i++)
                  Positioned(
                    top: i * step,
                    child: CustomPaint(
                      size: const Size(w, h),
                      painter: CardFacePainter(cards[i].$1, cards[i].$2, const CardStyle()),
                    ),
                  ),
              ],
            ),
          ),
          const SizedBox(width: 16),
          Expanded(child: Text(caption, style: Theme.of(context).textTheme.bodySmall)),
        ],
      ),
    );
  }
}
