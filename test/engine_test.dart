// 规则层单元测试：开局张数、发牌限制、整串移动、自动收牌、撤销与扣分、
// 提示、存档读档，以及随机对局中 104 张牌不丢不重。
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:spider_solitaire/engine/card.dart';
import 'package:spider_solitaire/engine/game_state.dart';
import 'package:spider_solitaire/engine/hints.dart';
import 'package:spider_solitaire/engine/rng.dart';

const S = Suit.spade, H = Suit.heart, C = Suit.club, D = Suit.diamond;

/// 正面牌
(int, int, bool) up(int suit, int rank) => (suit, rank, true);

/// 背面牌
(int, int, bool) down(int suit, int rank) => (suit, rank, false);

/// 同花色从 [from] 递减到 [to] 的正面串
List<(int, int, bool)> run(int suit, int from, int to) => [for (int r = from; r >= to; r--) up(suit, r)];

/// 把 10 列都填上一张不相干的牌，避免空列影响发牌
List<List<(int, int, bool)>> filled(Map<int, List<(int, int, bool)>> cols) =>
    [for (int c = 0; c < 10; c++) cols[c] ?? [up(D, 2)]];

void main() {
  group('开局', () {
    for (final suits in [1, 2, 4]) {
      test('$suits 色：前 4 列 6 张、后 6 列 5 张、发牌堆 50 张，只有顶牌翻开', () {
        final g = GameState.newGame(12345, suits);
        for (int c = 0; c < 10; c++) {
          expect(g.columns[c].length, c < 4 ? 6 : 5);
          for (int i = 0; i < g.columns[c].length; i++) {
            expect(g.columns[c][i].faceUp, i == g.columns[c].length - 1);
          }
        }
        expect(g.stock.length, 50);
        expect(g.dealsLeft, 5);
        expect(g.score, 500);
        expect(g.allCardIds().toSet().length, 104);
        // 花色组成
        final bySuit = <int, int>{};
        for (final c in g.cards) {
          bySuit[c.suit] = (bySuit[c.suit] ?? 0) + 1;
        }
        expect(bySuit.length, suits);
        for (final n in bySuit.values) {
          expect(n, 104 ~/ suits);
        }
      });
    }

    test('同一局号每次发牌完全相同，不同局号不同', () {
      String layout(GameState g) => jsonEncode(g.toJson()['columns']) + jsonEncode(g.toJson()['stock']);
      for (final suits in [1, 2, 4]) {
        final a = GameState.newGame(987654, suits);
        final b = GameState.newGame(987654, suits);
        expect(layout(a), layout(b));
        expect(a.cards.map((c) => '${c.suit}${c.rank}').join(),
            b.cards.map((c) => '${c.suit}${c.rank}').join());
        final c = GameState.newGame(987655, suits);
        expect(layout(a) == layout(c), isFalse);
      }
    });

    test('随机数生成器结果固定（跨平台可复现）', () {
      final r = SeededRandom(42);
      final first = [for (int i = 0; i < 5; i++) r.nextUint32()];
      final r2 = SeededRandom(42);
      expect([for (int i = 0; i < 5; i++) r2.nextUint32()], first);
      for (final v in first) {
        expect(v, inInclusiveRange(0, 0xFFFFFFFF));
      }
    });
  });

  group('发牌', () {
    test('每列发 1 张翻开的牌，扣 1 分', () {
      final g = GameState.newGame(1, 1);
      final r = g.deal();
      expect(r, isNotNull);
      expect(g.stock.length, 40);
      expect(g.score, 499);
      expect(g.moves, 1);
      for (final col in g.columns) {
        expect(col.last.faceUp, isTrue);
      }
    });

    test('有空列时不能发牌（标准规则）', () {
      final g = GameState.custom(
        layout: [
          [up(S, 5)],
          [], // 空列
          for (int i = 0; i < 8; i++) [up(H, 3)],
        ],
        stockCards: [for (int i = 0; i < 10; i++) (S, 1)],
      );
      expect(g.checkDeal(), DealCheck.emptyColumn);
      expect(g.deal(), isNull);
      expect(g.stock.length, 10);
      expect(g.score, 500);
    });

    test('简单等级：有空列时也能发牌', () {
      final g = GameState.custom(
        layout: [
          [up(S, 5)],
          [],
          for (int i = 0; i < 8; i++) [up(H, 3)],
        ],
        stockCards: [for (int i = 0; i < 10; i++) (S, 1)],
        allowDealWithEmptyColumn: true,
      );
      expect(g.checkDeal(), DealCheck.ok);
      expect(g.deal(), isNotNull);
      expect(g.columns[1].length, 1);
    });

    test('发完 5 次后不能再发', () {
      final g = GameState.newGame(2, 1);
      for (int i = 0; i < 5; i++) {
        // 发牌可能因收牌造成空列，这里只测正常情况
        if (g.checkDeal() != DealCheck.ok) return;
        g.deal();
      }
      expect(g.checkDeal(), DealCheck.noStock);
      expect(g.deal(), isNull);
    });
  });

  group('移动', () {
    test('只有同花色连续递减的一串能整串移动', () {
      final g = GameState.custom(layout: filled({
        0: [down(C, 2), up(S, 9), up(S, 8), up(S, 7)],
        1: [up(S, 9), up(H, 8), up(H, 7)],
        2: [up(D, 10)],
      }));
      expect(g.canPickUp(0, 1), isTrue); // ♠9♠8♠7
      expect(g.canPickUp(0, 2), isTrue);
      expect(g.canPickUp(0, 0), isFalse); // 背面牌
      expect(g.canPickUp(1, 0), isFalse); // ♠9♥8 花色不同
      expect(g.canPickUp(1, 1), isTrue); // ♥8♥7
      expect(g.movableRunStart(0), 1);
      expect(g.movableRunStart(1), 1);
    });

    test('任意牌可以放到比它大 1 的牌上，不论花色；移走后自动翻开背面牌', () {
      final g = GameState.custom(layout: filled({
        0: [down(C, 2), up(S, 9), up(S, 8)],
        1: [up(D, 10)],
      }));
      expect(g.canMove(0, 1, 1), isTrue);
      final r = g.move(0, 1, 1)!;
      expect(r.flipped, isTrue);
      expect(g.columns[0].single.faceUp, isTrue);
      expect(g.columns[1].map((c) => c.rank), [10, 9, 8]);
      expect(g.score, 499);
      expect(g.moves, 1);
    });

    test('不合法的移动被拒绝，牌局不变', () {
      final g = GameState.custom(layout: filled({
        0: [up(S, 9)],
        1: [up(D, 7)],
      }));
      expect(g.move(0, 0, 1), isNull);
      expect(g.score, 500);
      expect(g.moves, 0);
    });

    test('任何可移动的串都能放进空列', () {
      final g = GameState.custom(layout: [
        [down(C, 2), up(S, 9), up(S, 8)],
        [],
        for (int i = 0; i < 8; i++) [up(H, 3)],
      ]);
      expect(g.move(0, 1, 1), isNotNull);
      expect(g.columns[1].length, 2);
    });
  });

  group('收牌与撤销', () {
    GameState almostDone() => GameState.custom(layout: filled({
          0: [down(C, 2), up(S, 13)],
          1: [down(H, 5), ...run(S, 12, 1)],
        }));

    test('同花色 K 到 A 连成 13 张时自动收走 +100 分', () {
      final g = almostDone();
      final r = g.move(1, 1, 0)!;
      expect(r.completion, isNotNull);
      expect(g.foundations.length, 1);
      expect(g.columns[0].single.faceUp, isTrue); // 收走后翻开
      expect(g.columns[1].single.faceUp, isTrue);
      expect(g.score, 500 - 1 + 100);
    });

    test('撤销收牌：扣回 100 分，撤销本身 -1，牌全部复原', () {
      final g = almostDone();
      final before = jsonEncode(g.toJson()['columns']);
      g.move(1, 1, 0);
      g.undo();
      expect(g.foundations, isEmpty);
      expect(jsonEncode(g.toJson()['columns']), before);
      expect(g.columns[0].first.faceUp, isFalse);
      expect(g.columns[1].first.faceUp, isFalse);
      expect(g.score, 500 - 1 + 100 - 100 - 1);
      expect(g.moves, 2);
    });

    test('撤销发牌：牌回到发牌堆，顺序不变', () {
      final g = GameState.newGame(77, 2);
      final stockBefore = g.stock.map((c) => c.id).toList();
      g.deal();
      g.undo();
      expect(g.stock.map((c) => c.id).toList(), stockBefore);
      expect(g.stock.every((c) => !c.faceUp), isTrue);
      expect(g.score, 498);
    });

    test('胜利：收满 8 组', () {
      final g = GameState.custom(
        layout: filled({
          0: [up(S, 13)],
          1: run(S, 12, 1),
        }),
        foundationSets: 7,
      );
      g.move(1, 0, 0);
      expect(g.isWon, isTrue);
    });
  });

  group('提示', () {
    test('优先推荐能翻开背面牌的走法', () {
      final g = GameState.custom(layout: filled({
        0: [down(C, 2), up(H, 8)], // 移走能翻牌
        1: [up(S, 9)],
        2: [up(S, 8)], // 移走不翻牌（下面没有牌）……但能腾出空列
        3: [up(H, 9)],
      }));
      final h = computeHint(g);
      expect(h.kind, HintKind.move);
      final best = h.moves.first;
      expect(best.from, 0);
      expect(best.to, 3); // 同花色 + 翻牌
    });

    test('没有可走的步时提示发牌，完全无路时提示无路可走', () {
      final g = GameState.custom(
        layout: filled({0: [up(S, 5)]}),
        stockCards: [for (int i = 0; i < 10; i++) (S, 1)],
      );
      expect(computeHint(g).kind, HintKind.deal);
      final g2 = GameState.custom(layout: filled({0: [up(S, 5)]}));
      expect(computeHint(g2).kind, HintKind.stuck);
    });

    test('单击目标排序：同花色接龙 > 不同花色接龙 > 空列', () {
      final g = GameState.custom(layout: [
        [down(C, 2), up(H, 8)],
        [up(S, 9)],
        [],
        [up(H, 9)],
        for (int i = 0; i < 6; i++) [up(D, 2)],
      ]);
      expect(tapDestinations(g, 0, 1), [3, 1, 2]);
    });

    test('单击目标排序：同花色时接到更长的同花色串上', () {
      final g = GameState.custom(layout: [
        [down(C, 2), up(S, 8)],
        [up(S, 9)], // 单张 ♠9
        [up(S, 11), up(S, 10), up(S, 9)], // ♠J♠10♠9 长串
        for (int i = 0; i < 7; i++) [up(D, 2)],
      ]);
      expect(tapDestinations(g, 0, 1), [2, 1]);
    });

    test('单击目标排序：不同花色时接到排好的长串上，原地兜圈子排最后', () {
      final g = GameState.custom(layout: [
        [up(H, 10), up(S, 9)], // ♠9 已经接在 ♥10 上
        [up(D, 10)], // 单张 ♦10
        [up(S, 12), up(C, 11), up(D, 10)], // 下面已排好的长串
        [down(C, 2), down(C, 3), up(C, 10)], // 压着背面牌
        for (int i = 0; i < 6; i++) [up(D, 2)],
      ]);
      // 都是「原地兜圈子」：仍按长串优先、少压背面牌排序。
      expect(tapDestinations(g, 0, 1), [2, 1, 3]);
      final g2 = GameState.custom(layout: [
        [down(H, 2), up(S, 9)],
        [up(D, 10)],
        [up(S, 12), up(C, 11), up(D, 10)],
        [down(C, 2), down(C, 3), up(C, 10)],
        for (int i = 0; i < 6; i++) [up(D, 2)],
      ]);
      expect(tapDestinations(g2, 0, 1), [2, 1, 3]);
    });
  });

  group('存档与随机对局', () {
    test('存档读档后牌局、撤销记录、分数完全一致', () {
      final g = GameState.newGame(2024, 4);
      _playRandom(g, SeededRandom(5), 120);
      final json = jsonEncode(g.toJson());
      final g2 = GameState.fromJson(jsonDecode(json) as Map<String, dynamic>);
      expect(jsonEncode(g2.toJson()), json);
      // 读档后能一路撤销回到开局
      while (g2.history.isNotEmpty) {
        g2.undo();
      }
      final fresh = GameState.newGame(2024, 4);
      expect(jsonEncode(g2.toJson()['columns']), jsonEncode(fresh.toJson()['columns']));
      expect(jsonEncode(g2.toJson()['stock']), jsonEncode(fresh.toJson()['stock']));
    });

    for (final suits in [1, 2, 4]) {
      test('$suits 色随机对局（含撤销）中 104 张牌不丢不重', () {
        for (int seed = 1; seed <= 30; seed++) {
          final g = GameState.newGame(seed, suits);
          final rng = SeededRandom(seed * 31);
          for (int step = 0; step < 300; step++) {
            _playRandom(g, rng, 1);
            if (rng.nextInt(5) == 0) g.undo();
            final ids = g.allCardIds();
            expect(ids.length, 104);
            expect(ids.toSet().length, 104);
            // 背面牌只能在每列底部
            for (final col in g.columns) {
              bool seenUp = false;
              for (final c in col) {
                if (c.faceUp) seenUp = true;
                expect(!c.faceUp && seenUp, isFalse);
              }
              if (col.isNotEmpty) expect(col.last.faceUp, isTrue);
            }
          }
        }
      });
    }
  });
}

/// 随机走 [steps] 步（随机合法移动或发牌）。
void _playRandom(GameState g, SeededRandom rng, int steps) {
  for (int s = 0; s < steps; s++) {
    final moves = <(int, int, int)>[];
    for (int from = 0; from < 10; from++) {
      final col = g.columns[from];
      for (int i = 0; i < col.length; i++) {
        if (!g.canPickUp(from, i)) continue;
        for (int to = 0; to < 10; to++) {
          if (g.canMove(from, i, to)) moves.add((from, i, to));
        }
      }
    }
    if (moves.isNotEmpty && (rng.nextInt(8) != 0 || g.checkDeal() != DealCheck.ok)) {
      final m = moves[rng.nextInt(moves.length)];
      g.move(m.$1, m.$2, m.$3);
    } else if (g.checkDeal() == DealCheck.ok) {
      g.deal();
    }
  }
}
