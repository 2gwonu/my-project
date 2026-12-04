/// 求解器使用的紧凑牌局表示（纯 Dart）。
///
/// 和界面用的 GameState 不同，这里只保存整数，复制和比较都很快，
/// 适合在编译前对成千上万个局号做模拟和搜索。
///
/// 牌的编码：花色 * 16 + 点数（点数 1~13）。
/// 每列下面若干张是背面牌（数量记录在 [hidden]），背面牌永远在列的底部。
library;

import '../engine/game_state.dart';

int cardSuit(int code) => code >> 4;
int cardRank(int code) => code & 15;

/// 一步走法：from 列第 start 张起移到 to 列；from == -1 表示发牌。
class CMove {
  final int from;
  final int start;
  final int to;

  /// 走法优先级（越大越好），供贪心 AI 和搜索排序使用。
  final int priority;
  const CMove(this.from, this.start, this.to, this.priority);
  static const CMove deal = CMove(-1, 0, 0, 0);
  bool get isDeal => from < 0;
}

class CompactState {
  final List<List<int>> cols;
  final List<int> hidden;

  /// 发牌堆（所有状态共享同一个列表，只记录还剩多少张）。
  final List<int> stockCards;
  int stockLeft;
  int completed;

  CompactState(this.cols, this.hidden, this.stockCards, this.stockLeft, this.completed);

  /// 从规则层的 GameState 转换过来。
  factory CompactState.fromGame(GameState g) {
    final cols = <List<int>>[];
    final hidden = <int>[];
    for (final col in g.columns) {
      cols.add([for (final c in col) c.suit * 16 + c.rank]);
      hidden.add(col.where((c) => !c.faceUp).length);
    }
    return CompactState(
      cols,
      hidden,
      [for (final c in g.stock) c.suit * 16 + c.rank],
      g.stock.length,
      g.foundations.length,
    );
  }

  CompactState copy() => CompactState(
        [for (final c in cols) List<int>.of(c)],
        List<int>.of(hidden),
        stockCards,
        stockLeft,
        completed,
      );

  bool get isWon => completed >= 8;

  int get hiddenTotal {
    int h = 0;
    for (final x in hidden) {
      h += x;
    }
    return h;
  }

  bool get hasEmpty {
    for (final c in cols) {
      if (c.isEmpty) return true;
    }
    return false;
  }

  /// 标准规则下能否发牌（求解器一律按标准规则，确保「简单」等级更容易）。
  bool get canDeal => stockLeft > 0 && !hasEmpty;

  /// 某列最上面那串同花色递减串的起点。
  int runStart(int c) {
    final col = cols[c];
    int i = col.length - 1;
    final h = hidden[c];
    while (i > h) {
      final a = col[i - 1];
      final b = col[i];
      if (cardSuit(a) == cardSuit(b) && cardRank(a) == cardRank(b) + 1) {
        i--;
      } else {
        break;
      }
    }
    return i;
  }

  /// 列出有意义的走法（规则同提示），按优先级从高到低。
  List<CMove> usefulMoves({bool includeLateral = false}) {
    final out = <CMove>[];
    for (int from = 0; from < 10; from++) {
      final col = cols[from];
      if (col.isEmpty) continue;
      final start = runStart(from);
      final head = col[start];
      final headRank = cardRank(head);
      final headSuit = cardSuit(head);
      final belowExists = start > 0;
      final revealsHidden = belowExists && start - 1 < hidden[from];
      final belowFits = belowExists && !revealsHidden && cardRank(col[start - 1]) == headRank + 1;
      final runLen = col.length - start;
      bool triedEmpty = false;
      for (int to = 0; to < 10; to++) {
        if (to == from) continue;
        final target = cols[to];
        int p;
        if (target.isEmpty) {
          if (!belowExists || (belowFits && !includeLateral) || triedEmpty) continue;
          triedEmpty = true; // 多个空列等价，只试一个
          p = revealsHidden ? 40 : 20;
        } else {
          final top = target.last;
          if (cardRank(top) != headRank + 1) continue;
          final sameSuit = cardSuit(top) == headSuit;
          if (belowFits && !sameSuit && !includeLateral) continue;
          if (revealsHidden) {
            p = sameSuit ? 100 : 90;
          } else if (sameSuit) {
            p = 80;
          } else if (!belowExists) {
            p = 70;
          } else {
            p = 50;
          }
          if (sameSuit && !belowExists) p += 5;
        }
        out.add(CMove(from, start, to, p + (runLen > 9 ? 9 : runLen)));
      }
    }
    out.sort((a, b) => b.priority - a.priority);
    return out;
  }

  /// 执行一步（原地修改）。
  void apply(CMove m) {
    if (m.isDeal) {
      for (int c = 0; c < 10; c++) {
        stockLeft--;
        cols[c].add(stockCards[stockLeft]);
      }
      for (int c = 0; c < 10; c++) {
        _checkComplete(c);
      }
      return;
    }
    final src = cols[m.from];
    final dst = cols[m.to];
    dst.addAll(src.getRange(m.start, src.length));
    src.removeRange(m.start, src.length);
    if (hidden[m.from] > 0 && hidden[m.from] >= src.length) {
      hidden[m.from] = src.length - 1; // 翻开顶上的背面牌
    }
    _checkComplete(m.to);
  }

  void _checkComplete(int c) {
    final col = cols[c];
    final n = col.length;
    if (n - hidden[c] < 13) return;
    final s = n - 13;
    final k = col[s];
    if (cardRank(k) != 13) return;
    final suit = cardSuit(k);
    for (int i = 1; i < 13; i++) {
      final x = col[s + i];
      if (cardSuit(x) != suit || cardRank(x) != 13 - i) return;
    }
    col.removeRange(s, n);
    completed++;
    if (hidden[c] > 0 && hidden[c] >= col.length) hidden[c] = col.length - 1;
  }

  /// 64 位状态哈希（用于去重）。
  int hash() {
    int h = 0xcbf29ce484222325 ^ stockLeft;
    for (int c = 0; c < 10; c++) {
      final col = cols[c];
      h = (h ^ (hidden[c] + 200)) * 0x100000001b3;
      for (int i = hidden[c]; i < col.length; i++) {
        h = (h ^ col[i]) * 0x100000001b3;
      }
      h = (h ^ 255) * 0x100000001b3;
    }
    return h;
  }

  /// 局面评估：越大越接近胜利。供最佳优先搜索使用。
  // 评估权重（在 1/2/4 色各 20 局上调参得到）。
  static const int wHidden = 20; // 每张背面牌扣分
  static const int wEmpty = 200; // 每个空列加分
  static const int wSame = 30; // 同花色相邻接龙加分
  static const int wAny = 0; // 不同花色相邻接龙加分
  static const int wBreak = 20; // 正面牌之间断开扣分

  int evaluate() {
    int e = completed * 400;
    e -= hiddenTotal * wHidden;
    for (int c = 0; c < 10; c++) {
      final col = cols[c];
      if (col.isEmpty) {
        e += wEmpty;
        continue;
      }
      for (int i = hidden[c] + 1; i < col.length; i++) {
        final a = col[i - 1];
        final b = col[i];
        if (cardRank(a) == cardRank(b) + 1) {
          e += cardSuit(a) == cardSuit(b) ? wSame : wAny;
        } else {
          e -= wBreak; // 断开的地方
        }
      }
    }
    return e;
  }

  /// 进度（0~1），用于胜率相同的局之间排序。
  double progress(int initialHidden) {
    final revealed = initialHidden - hiddenTotal;
    return (completed * 13 + revealed) / (8 * 13 + initialHidden);
  }
}
