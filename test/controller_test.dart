// 控制器测试：各等级的提示次数、撤销次数、计分系数、统计、自动存档。
import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:spider_solitaire/app/deal_pool.dart';
import 'package:spider_solitaire/app/feedback.dart';
import 'package:spider_solitaire/app/game_controller.dart';
import 'package:spider_solitaire/engine/card.dart';
import 'package:spider_solitaire/engine/difficulty.dart';
import 'package:spider_solitaire/engine/game_state.dart';

Future<GameController> makeController({Map<String, Object> prefs = const {}}) async {
  SharedPreferences.setMockInitialValues({'launched': true, ...prefs});
  final p = await SharedPreferences.getInstance();
  return GameController(prefs: p, feedback: FeedbackService(SilentSoundPlayer()), pool: DealPool.empty());
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('困难：提示每局 3 次，连续按同一轮提示不重复扣次数', () async {
    final c = await makeController();
    c.newGame(suits: 1, newLevel: Level.hard);
    expect(c.hintsLeft, 3);
    for (int i = 0; i < 3; i++) {
      expect(c.showHint(), isNotNull);
      if (c.hint?.move != null) {
        // 再按一次：显示下一个提示，不扣次数
        final left = c.hintsLeft;
        c.showHint();
        expect(c.hintsLeft, left);
      }
      c.clearHint();
    }
    expect(c.hintsLeft, 0);
    expect(c.canHint, isFalse);
    expect(c.showHint(), isNull);
    c.dispose();
  });

  test('大师：撤销每局 3 次，不能提示', () async {
    final c = await makeController();
    c.newGame(suits: 1, newLevel: Level.master);
    expect(c.hintAvailable, isFalse);
    expect(c.showHint(), isNull);
    for (int i = 0; i < 4; i++) {
      expect(c.deal(), DealOutcome.dealt);
    }
    expect(c.undosLeft, 3);
    expect(c.undo(), isTrue);
    expect(c.undo(), isTrue);
    expect(c.undo(), isTrue);
    expect(c.undosLeft, 0);
    expect(c.canUndo, isFalse);
    expect(c.undo(), isFalse);
    expect(c.game.stock.length, 50 - 10);
    c.dispose();
  });

  for (final level in [Level.easy, Level.normal, Level.classic]) {
    test('${level.label}：撤销、提示都不限', () async {
      final c = await makeController();
      c.newGame(suits: 2, newLevel: level);
      expect(c.undosLeft, isNull);
      expect(c.hintsLeft, isNull);
      for (int i = 0; i < 10; i++) {
        expect(c.showHint(), isNotNull);
        c.clearHint();
      }
      for (int i = 0; i < 5; i++) {
        c.deal();
      }
      for (int i = 0; i < 5; i++) {
        expect(c.undo(), isTrue);
      }
      c.dispose();
    });
  }

  test('简单：有空列时也能发牌；普通：不能', () async {
    final c = await makeController();
    c.newGame(suits: 1, newLevel: Level.easy);
    expect(c.game.allowDealWithEmptyColumn, isTrue);
    c.newGame(suits: 1, newLevel: Level.normal);
    expect(c.game.allowDealWithEmptyColumn, isFalse);
    c.debugLoad(GameState.custom(
      layout: [
        [(Suit.spade, 5, true)],
        [],
        for (int i = 0; i < 8; i++) [(Suit.spade, 3, true)],
      ],
      stockCards: [for (int i = 0; i < 10; i++) (Suit.spade, 1)],
    ));
    expect(c.deal(), DealOutcome.emptyColumn);
    c.dispose();
  });

  test('胜利：最终分 = 分数 × 花色系数 × 等级系数，并计入统计', () async {
    final c = await makeController();
    c.newGame(suits: 4, newLevel: Level.master);
    c.debugLoad(GameState.custom(
      layout: [
        [(Suit.spade, 13, true)],
        [for (int r = 12; r >= 1; r--) (Suit.spade, r, true)],
        for (int i = 0; i < 8; i++) [(Suit.heart, 2, true)],
      ],
      foundationSets: 7,
      suitCount: 4,
    ), newLevel: Level.master);
    // 界面靠通知得知胜利：胜利判断出来之后必须再通知一次。
    bool notifiedWithVictory = false;
    c.addListener(() {
      if (c.victory != null) notifiedWithVictory = true;
    });
    expect(c.move(1, 0, 0), isTrue);
    expect(notifiedWithVictory, isTrue);
    final v = c.victory!;
    expect(v.baseScore, 500 - 1 + 100);
    expect(v.multiplier, 4 * 3);
    expect(v.finalScore, 599 * 12);
    final s = c.stats.of(4, Level.master);
    expect(s.won, 1);
    expect(s.bestScore, 599 * 12);
    expect(s.currentStreak, 1);
    c.dispose();
  });

  test('统计：放弃算失败、连胜 3 局提示一次', () async {
    final c = await makeController();
    final st = c.stats;
    for (int i = 0; i < 3; i++) {
      st.recordStart(1, Level.easy);
      final r = st.recordWin(1, Level.easy, 600, 60000 - i);
      expect(r.suggestUpgrade, i == 2);
    }
    st.recordStart(1, Level.easy);
    expect(st.recordWin(1, Level.easy, 600, 1000).suggestUpgrade, isFalse); // 只提示一次
    expect(st.of(1, Level.easy).longestStreak, 4);
    st.recordLoss(1, Level.easy);
    expect(st.of(1, Level.easy).currentStreak, 0);
    expect(st.of(1, Level.easy).longestStreak, 4);
    c.dispose();
  });

  test('自动存档：重启后继续这一局，撤销记录和剩余次数都在', () async {
    SharedPreferences.setMockInitialValues({'launched': true});
    final p = await SharedPreferences.getInstance();
    final c = GameController(prefs: p, feedback: FeedbackService(SilentSoundPlayer()), pool: DealPool.empty());
    c.newGame(suits: 2, newLevel: Level.master);
    c.deal();
    c.deal();
    c.undo();
    final seed = c.game.seed;
    final score = c.game.score;
    final history = c.game.history.length;
    c.setAppActive(false); // 退到后台时存档
    c.dispose();

    final c2 = GameController(prefs: p, feedback: FeedbackService(SilentSoundPlayer()), pool: DealPool.empty());
    expect(c2.game.seed, seed);
    expect(c2.game.score, score);
    expect(c2.game.history.length, history);
    expect(c2.level, Level.master);
    expect(c2.undosLeft, 2);
    expect(c2.undo(), isTrue);
    expect(c2.undosLeft, 1);
    c2.dispose();
  });

  test('局号池：避开最近玩过的局；输入局号能找到所属等级', () async {
    final pool = DealPool.parse('{"suits":{"1":{"easy":[1,2,3,4],"normal":[5,6],"hard":[7],"master":[8]}}}');
    expect(pool.levelOf(1, 6), Level.normal);
    expect(pool.levelOf(1, 99), isNull);
    expect(pool.levelOf(2, 1), isNull);
    // 最近玩过 1、2，窗口为池子一半（2 个）
    final seen = <int>{};
    for (int i = 0; i < 50; i++) {
      seen.add(pool.pick(1, Level.easy, [1, 2], _FixedRandom(i)));
    }
    expect(seen, {3, 4});
    // 循环补足的重复局号被去重
    final p2 = DealPool.parse('{"suits":{"4":{"easy":[9,9,9]}}}');
    expect(p2.seedsFor(4, Level.easy), [9]);
  });
}

class _FixedRandom implements Random {
  final int v;
  _FixedRandom(this.v);
  @override
  int nextInt(int max) => v % max;
  @override
  bool nextBool() => v.isEven;
  @override
  double nextDouble() => 0.5;
}
