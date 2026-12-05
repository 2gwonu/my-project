/// 提示与「单击自动移动」的目标选择（纯 Dart）。
library;

import 'card.dart';
import 'game_state.dart';

/// 一个可走的步。
class HintMove {
  final int from;

  /// 从源列第几张开始移动。
  final int index;
  final int to;

  /// 推荐优先级，越大越好。
  final int priority;

  const HintMove(this.from, this.index, this.to, this.priority);

  @override
  String toString() => 'Hint($from[$index] → $to, p=$priority)';
}

/// 提示结果的类型。
enum HintKind {
  /// 有可走的步（见 [HintResult.moves]）。
  move,

  /// 没有可走的步，建议发牌。
  deal,

  /// 完全无路：建议撤销或开始新游戏。
  stuck,
}

class HintResult {
  final HintKind kind;
  final List<HintMove> moves;
  const HintResult(this.kind, this.moves);
}

/// 列出所有「有意义」的走法并按优先级排序。
///
/// 只考虑整串移动（从可移动串的起点开始），排除原地兜圈子的无意义走法：
/// 例如这串牌本来就接在比它大 1 的牌上，又挪到另一张不同花色的同点数牌上。
/// 优先级：能翻开背面牌 > 同花色接龙 > 能腾出空列 > 其他接龙 > 放进空列。
List<HintMove> findUsefulMoves(GameState s) {
  final result = <HintMove>[];
  for (int from = 0; from < kColumnCount; from++) {
    final col = s.columns[from];
    if (col.isEmpty) continue;
    final start = s.movableRunStart(from);
    final head = col[start];
    final belowExists = start > 0;
    final below = belowExists ? col[start - 1] : null;
    final revealsHidden = below != null && !below.faceUp;
    final belowFits = below != null && below.faceUp && below.rank == head.rank + 1;

    for (int to = 0; to < kColumnCount; to++) {
      if (to == from) continue;
      if (!s.canPlaceOn(head, to)) continue;
      final target = s.columns[to];
      int p;
      if (target.isEmpty) {
        // 整列本来就在空列底部，挪到另一个空列毫无意义。
        if (!belowExists) continue;
        // 接在合适牌上的串挪进空列，通常是浪费空列。
        if (belowFits) continue;
        p = revealsHidden ? 40 : 20;
      } else {
        final sameSuit = target.last.suit == head.suit;
        if (belowFits && !sameSuit) continue; // 原地兜圈子
        if (revealsHidden) {
          p = sameSuit ? 100 : 90;
        } else if (sameSuit) {
          p = 80;
        } else if (!belowExists) {
          p = 70; // 腾出空列
        } else {
          p = 50; // 露出下面一张正面牌
        }
        // 同花色接龙时，串越长越好；腾空列时也加一点。
        if (sameSuit && !belowExists) p += 5;
      }
      result.add(HintMove(from, start, to, p + (col.length - start).clamp(0, 9)));
    }
  }
  result.sort((a, b) {
    final c = b.priority.compareTo(a.priority);
    if (c != 0) return c;
    final d = a.from.compareTo(b.from);
    return d != 0 ? d : a.to.compareTo(b.to);
  });
  return result;
}

/// 计算提示：有可走的步就返回排好序的步，否则建议发牌或提示无路可走。
HintResult computeHint(GameState s) {
  final moves = findUsefulMoves(s);
  if (moves.isNotEmpty) return HintResult(HintKind.move, moves);
  if (s.checkDeal() == DealCheck.ok) return const HintResult(HintKind.deal, []);
  return const HintResult(HintKind.stuck, []);
}

/// 单击一张牌时，这串牌可去的所有合法列，按「最合适」排序。
///
/// 每个目标列打分，分高的优先：
/// 1. 同花色接龙最优先；接上后同花色连续串越长越好（更接近收一整组）；
/// 2. 其次是不同花色接龙：优先接在「已经排好的长串」上，
///    并尽量不压住背面牌多的列（那些列以后还要翻牌）；
/// 3. 空列放在最后（空列很宝贵）；
/// 4. 「原地兜圈子」的走法排在最后：这串牌本来就接在大 1 点的牌上，
///    挪到另一张不同花色的同点数牌上没有任何收益。
/// 分数相同时，离源列近的优先。
List<int> tapDestinations(GameState s, int from, int index) {
  if (!s.canPickUp(from, index)) return const [];
  final src = s.columns[from];
  final head = src[index];
  final below = index > 0 ? src[index - 1] : null;
  // 现在就接在大 1 点的正面牌上（不论花色）。
  final belowFits = below != null && below.faceUp && below.rank == head.rank + 1;
  final belowSameSuit = belowFits && below.suit == head.suit;
  final runLen = src.length - index;

  // 某列顶上同花色连续串的长度。
  int topSuitRun(List<PlayingCard> col) {
    int n = 1;
    for (int i = col.length - 1; i > 0; i--) {
      final a = col[i - 1];
      final b = col[i];
      if (a.faceUp && a.suit == b.suit && a.rank == b.rank + 1) {
        n++;
      } else {
        break;
      }
    }
    return n;
  }

  // 某列顶上「点数连续递减」的正面牌串长度（不论花色）。
  int topRankRun(List<PlayingCard> col) {
    int n = 1;
    for (int i = col.length - 1; i > 0; i--) {
      final a = col[i - 1];
      final b = col[i];
      if (a.faceUp && a.rank == b.rank + 1) {
        n++;
      } else {
        break;
      }
    }
    return n;
  }

  int hiddenCount(List<PlayingCard> col) => col.where((c) => !c.faceUp).length;

  final scored = <(int, int)>[]; // (目标列, 分数)
  for (int to = 0; to < kColumnCount; to++) {
    if (to == from || !s.canPlaceOn(head, to)) continue;
    final target = s.columns[to];
    int score;
    if (target.isEmpty) {
      // 整列都在拿起的串里时，挪到空列没意义。
      if (index == 0) continue;
      score = 1000;
      // 已经接在合适的牌上，挪进空列是浪费空列。
      if (belowFits) score -= 500;
    } else {
      final sameSuit = target.last.suit == head.suit;
      if (sameSuit) {
        score = 3000 + 30 * (topSuitRun(target) + runLen).clamp(0, 13);
        // 本来就接在同花色的牌上：挪过去不增加任何东西。
        if (belowSameSuit) score -= 2000;
      } else {
        score = 2000 + 10 * topRankRun(target).clamp(0, 12) - 8 * hiddenCount(target).clamp(0, 6);
        if (belowFits) score -= 1600; // 原地兜圈子
      }
    }
    scored.add((to, score));
  }
  scored.sort((a, b) {
    final c = b.$2.compareTo(a.$2);
    if (c != 0) return c;
    return (a.$1 - from).abs().compareTo((b.$1 - from).abs());
  });
  return [for (final e in scored) e.$1];
}

/// 简单等级用来发光引导的牌：所有有意义走法的源牌 id。
Set<int> glowCardIds(GameState s) {
  final ids = <int>{};
  for (final m in findUsefulMoves(s)) {
    if (m.priority >= 50) ids.add(s.columns[m.from][m.index].id);
  }
  return ids;
}
