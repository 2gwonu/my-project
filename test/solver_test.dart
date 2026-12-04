// 求解器与局号池测试：
// * assets/deals.json 里每种「花色×等级」都至少有 300 个局号；
// * 抽查的局号都能被求解器解开（设置 FULL_DEAL_CHECK=1 时检查全部局号）；
// * 同一局号每次发牌完全相同。
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:spider_solitaire/engine/game_state.dart';
import 'package:spider_solitaire/engine/rng.dart';
import 'package:spider_solitaire/solver/compact_state.dart';
import 'package:spider_solitaire/solver/solver.dart';

void main() {
  final file = File('assets/deals.json');
  final json = jsonDecode(file.readAsStringSync()) as Map<String, dynamic>;
  final suits = (json['suits'] as Map).cast<String, dynamic>();
  const levels = ['easy', 'normal', 'hard', 'master'];
  final full = Platform.environment['FULL_DEAL_CHECK'] == '1';

  test('每种「花色×等级」至少存 300 个局号', () {
    for (final s in ['1', '2', '4']) {
      final pools = (suits[s] as Map).cast<String, dynamic>();
      for (final l in levels) {
        expect((pools[l] as List).length, greaterThanOrEqualTo(300), reason: '$s 色 $l');
      }
    }
  });

  for (final s in [1, 2, 4]) {
    for (final l in levels) {
      test('$s 色 $l：局号都能被求解器解开', () {
        final seeds = <int>{for (final x in (suits['$s'] as Map)[l] as List) x as int}.toList();
        // 默认抽查前 2 个和最后 1 个，节省时间。
        final sample = full ? seeds : [seeds.first, seeds[seeds.length ~/ 2], seeds.last];
        for (final seed in sample) {
          final r = solveDeal(seed, s, timeLimit: const Duration(minutes: 2));
          expect(r.solved, isTrue, reason: '局号 $seed（$s 色）应当有解');
        }
      }, timeout: const Timeout(Duration(minutes: 10)));
    }
  }

  test('同一局号每次发牌完全相同（转换成求解器状态后也一致）', () {
    for (final s in [1, 2, 4]) {
      final pools = (suits['$s'] as Map).cast<String, dynamic>();
      final seed = (pools['easy'] as List).first as int;
      final a = CompactState.fromGame(GameState.newGame(seed, s));
      final b = CompactState.fromGame(GameState.newGame(seed, s));
      expect(a.hash(), b.hash());
      expect(a.stockCards, b.stockCards);
    }
  });

  test('贪心 AI 与评分结果可复现', () {
    final a = rateDeal(123, 1, runs: 20);
    final b = rateDeal(123, 1, runs: 20);
    expect(a.winRate, b.winRate);
    expect(a.avgProgress, b.avgProgress);
    final p = greedyPlayout(CompactState.fromGame(GameState.newGame(5, 1)), SeededRandom(1));
    expect(p.steps, greaterThan(0));
  });

  test('双色评分用短视搜索 AI：可复现，且在简单局上能赢', () {
    final a = rateDeal(123, 2, runs: 10);
    final b = rateDeal(123, 2, runs: 10);
    expect(a.winRate, b.winRate);
    expect(a.avgSteps, b.avgSteps);
    // 简单档的第一个局号：短视搜索 AI 至少能赢一部分。
    final easy = ((suits['2'] as Map)['easy'] as List).first as int;
    expect(rateDeal(easy, 2, runs: 20).winRate, greaterThan(0));
  });

  test('求解器能解开一个简单的残局', () {
    final g = GameState.custom(
      layout: [
        [(0, 13, true), (0, 12, true), (0, 11, true)],
        [for (int r = 10; r >= 1; r--) (0, r, true)],
        for (int i = 0; i < 8; i++) [],
      ],
      foundationSets: 7,
    );
    final r = solveState(CompactState.fromGame(g));
    expect(r.solved, isTrue);
    expect(r.solutionLength, 1);
  });
}
