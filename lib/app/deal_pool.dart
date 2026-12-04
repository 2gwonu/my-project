/// 局号池：从 assets/deals.json 读取预先筛选好的局号，并随机抽局。
library;

import 'dart:convert';
import 'dart:math';

import '../engine/difficulty.dart';

class DealPool {
  /// 键：'花色数_等级'，值：去重后的局号列表。
  final Map<String, List<int>> _pools;

  DealPool(this._pools);

  factory DealPool.empty() => DealPool({});

  /// 解析 deals.json。格式不对时返回空池（App 会退回随机发牌）。
  factory DealPool.parse(String json) {
    try {
      final j = jsonDecode(json) as Map<String, dynamic>;
      final suits = (j['suits'] as Map?)?.cast<String, dynamic>() ?? {};
      final pools = <String, List<int>>{};
      for (final s in suits.entries) {
        final levels = (s.value as Map).cast<String, dynamic>();
        for (final l in levels.entries) {
          // 文件里不够的档会循环补足，这里去重。
          final seeds = <int>{for (final x in (l.value as List)) x as int}.toList();
          pools['${s.key}_${l.key}'] = seeds;
        }
      }
      return DealPool(pools);
    } catch (_) {
      return DealPool.empty();
    }
  }

  List<int> seedsFor(int suits, Level level) => _pools['${suits}_${level.name}'] ?? const [];

  /// 某局号属于当前花色的哪一档（用于「输入局号开局」）。
  Level? levelOf(int suits, int seed) {
    for (final level in [Level.easy, Level.normal, Level.hard, Level.master]) {
      if (seedsFor(suits, level).contains(seed)) return level;
    }
    return null;
  }

  /// 抽一个局号，尽量避开 [recent] 里最近玩过的局。
  /// 池子为空（或经典随机）时返回完全随机的局号。
  int pick(int suits, Level level, List<int> recent, Random random) {
    final seeds = level == Level.classic ? const <int>[] : seedsFor(suits, level);
    if (seeds.isEmpty) return randomSeed(random);
    // 最近玩过的局数上限：池子大小的一半，最多 150 局。
    final window = min(150, seeds.length ~/ 2);
    final avoid = recent.length > window ? recent.sublist(recent.length - window) : recent;
    final avoidSet = avoid.toSet();
    final candidates = seeds.where((s) => !avoidSet.contains(s)).toList();
    final list = candidates.isEmpty ? seeds : candidates;
    return list[random.nextInt(list.length)];
  }

  /// 完全随机的 8 位局号。
  static int randomSeed(Random random) => 10000000 + random.nextInt(89999999);
}
