/// 求解器与评分程序（纯 Dart）。
///
/// * [greedyPlayout]：随机贪心 AI 玩一局，返回是否胜利、步数和进度。
/// * [searchPlayout]：「短视搜索 AI」玩一局：每段只想很少几步，还会随机失误。
/// * [rateDeal]：对一个局号模拟多次，得到胜率与平均步数。
/// * [solveDeal]：限时搜索求解器（带去重的最佳优先深度搜索），确认牌局有解。
library;

import 'dart:collection';

import '../engine/game_state.dart';
import '../engine/rng.dart';
import 'compact_state.dart';

/// 一次贪心模拟的结果。
class PlayoutResult {
  final bool won;
  final int steps;
  final double progress;
  const PlayoutResult(this.won, this.steps, this.progress);
}

/// 随机贪心 AI：每一步在「优先级最高」的走法里随机选一个；
/// 没有好走法就发牌；发不了牌就把任意一张牌放进空列再发；仍然不行就认输。
PlayoutResult greedyPlayout(CompactState initial, SeededRandom rng, {int maxSteps = 800}) {
  final s = initial.copy();
  final initialHidden = initial.hiddenTotal;
  final seen = HashSet<int>()..add(s.hash());
  int steps = 0;
  while (!s.isWon && steps < maxSteps) {
    final moves = s.usefulMoves();
    // 去掉会回到见过局面的走法，避免兜圈子。
    final fresh = <CMove>[];
    for (final m in moves) {
      final t = s.copy()..apply(m);
      if (!seen.contains(t.hash())) fresh.add(m);
    }
    CMove? pick;
    if (fresh.isNotEmpty) {
      // 只在最高的一档（同一个十位）里随机，偶尔（10%）选第二档，增加多样性。
      final best = fresh.first.priority ~/ 10;
      var pool = fresh.where((m) => m.priority ~/ 10 == best).toList();
      if (rng.nextInt(10) == 0) {
        final second = fresh.where((m) => m.priority ~/ 10 < best).toList();
        if (second.isNotEmpty) pool = second;
      }
      pick = pool[rng.nextInt(pool.length)];
    } else if (s.canDeal) {
      pick = CMove.deal;
    } else if (s.stockLeft > 0 && s.hasEmpty) {
      // 有空列时不能发牌：随便拿一张牌填进空列。
      final empties = [for (int c = 0; c < 10; c++) if (s.cols[c].isEmpty) c];
      final sources = [
        for (int c = 0; c < 10; c++)
          if (s.cols[c].length > 1) c
      ];
      if (sources.isEmpty) break;
      final from = sources[rng.nextInt(sources.length)];
      pick = CMove(from, s.cols[from].length - 1, empties.first, 0);
    } else {
      break;
    }
    s.apply(pick);
    seen.add(s.hash());
    steps++;
  }
  return PlayoutResult(s.isWon, steps, s.progress(initialHidden));
}

/// 一个局号的评分结果。
class DealRating {
  final int seed;
  final double winRate;
  final double avgSteps;
  final double avgProgress;
  const DealRating(this.seed, this.winRate, this.avgSteps, this.avgProgress);
}

/// 「短视搜索 AI」的思考量：两次发牌之间最多想多少个局面。
///
/// 只靠随机贪心的话，双色、四色几乎从不获胜，胜率全是 0，没法分档。
/// 所以双色、四色改用一个「会想几步、但想得很少、还会随机失误」的 AI：
/// 思考量越小越容易输，取值让它在不同牌局上的胜率拉得开。
/// 单色时随机贪心的胜率已经分布在 0%~98%，继续用随机贪心。
const Map<int, int> kRaterStageNodes = {2: 100, 4: 300};

/// 短视搜索 AI 的随机失误幅度（加在局面评估上的随机数范围）。
const int kRaterNoise = 60;

/// 短视搜索 AI 玩一局（基于 [solveState]，但思考量很小、只走一条路、评估带随机误差）。
/// 进度不在这里计算（由随机贪心另外统计，用于胜率相同时排序）。
PlayoutResult searchPlayout(CompactState initial, SeededRandom rng, {required int stageNodes, int noise = kRaterNoise}) {
  final r = solveState(
    initial,
    stageNodes: stageNodes,
    branch: 1,
    maxNodes: stageNodes * 30,
    timeLimit: const Duration(seconds: 30),
    rng: rng,
    noise: noise,
  );
  return PlayoutResult(r.solved, r.solutionLength, r.solved ? 1.0 : 0.0);
}

/// 对一个局号模拟 [runs] 次：
/// * 胜率：单色用随机贪心 AI；双色、四色用短视搜索 AI（见 [kRaterStageNodes]）；
/// * 平均进度：始终用随机贪心 AI 统计（收牌数和翻开的牌），胜率相同时用它排序。
DealRating rateDeal(int seed, int suitCount, {int runs = 200}) {
  final initial = CompactState.fromGame(GameState.newGame(seed, suitCount));
  final rng = SeededRandom(seed ^ 0x5A5A5A5A);
  final stage = kRaterStageNodes[suitCount];
  int wins = 0;
  int winSteps = 0;
  double progress = 0;
  for (int i = 0; i < runs; i++) {
    final g = greedyPlayout(initial, rng);
    progress += g.progress;
    final r = stage == null ? g : searchPlayout(initial, rng, stageNodes: stage);
    if (r.won) {
      wins++;
      winSteps += r.steps;
    }
  }
  return DealRating(
    seed,
    wins / runs,
    wins == 0 ? 0 : winSteps / wins,
    progress / runs,
  );
}

/// 求解结果。
class SolveResult {
  final bool solved;

  /// 是否因为超时或节点上限而放弃。
  final bool timedOut;
  final int nodes;
  final int solutionLength;
  const SolveResult(this.solved, this.timedOut, this.nodes, this.solutionLength);
}

class _Node {
  final CompactState state;
  final int depth;
  final int score;
  _Node(this.state, this.depth, this.score);
}

/// 简单的二叉大顶堆。
class _Heap {
  final List<_Node> _a = [];
  bool get isEmpty => _a.isEmpty;
  int get length => _a.length;

  void push(_Node n) {
    _a.add(n);
    int i = _a.length - 1;
    while (i > 0) {
      final p = (i - 1) >> 1;
      if (_a[p].score >= _a[i].score) break;
      final t = _a[p];
      _a[p] = _a[i];
      _a[i] = t;
      i = p;
    }
  }

  _Node pop() {
    final top = _a.first;
    final last = _a.removeLast();
    if (_a.isNotEmpty) {
      _a[0] = last;
      int i = 0;
      while (true) {
        final l = i * 2 + 1;
        final r = l + 1;
        int m = i;
        if (l < _a.length && _a[l].score > _a[m].score) m = l;
        if (r < _a.length && _a[r].score > _a[m].score) m = r;
        if (m == i) break;
        final t = _a[m];
        _a[m] = _a[i];
        _a[i] = t;
        i = m;
      }
    }
    return top;
  }
}

/// 限时搜索求解器：知道所有背面牌（只用于「确认有解」）。
///
/// 做法是「分段的深度搜索」：
/// 1. 两次发牌之间，用带去重的最佳优先搜索探索最多 [stageNodes] 个局面，
///    记下可以发牌的局面里评估最好的几个；
/// 2. 对这几个候选（最多 [branch] 个）依次发牌，递归搜索下一段；
/// 3. 某一段里出现胜局就成功；所有分支都失败就说明在预算内解不开。
/// 总节点数超过 [maxNodes] 或时间超过 [timeLimit] 就放弃（算作超时）。
///
/// 除非撞到时间上限，结果只取决于局面和参数，因此可以复现。
SolveResult solveState(
  CompactState initial, {
  int maxNodes = 150000,
  int stageNodes = 3000,
  int branch = 3,
  Duration timeLimit = const Duration(seconds: 6),
  SeededRandom? rng,
  int noise = 0,
}) {
  // [rng] 和 [noise]：给局面评估加上 0~noise 的随机数，模拟「会失误的玩家」（评分用）；
  // 求解时不加，结果可复现。
  final watch = Stopwatch()..start();
  int nodes = 0;
  bool aborted = false;
  int solutionDepth = 0;

  bool rec(CompactState start, int depth) {
    final seen = HashSet<int>()..add(start.hash());
    final heap = _Heap()..push(_Node(start, depth, start.evaluate()));
    final candidates = <_Node>[];
    int local = 0;
    final limit = start.stockLeft == 0 ? stageNodes * 3 : stageNodes;
    while (!heap.isEmpty && local < limit) {
      final node = heap.pop();
      final s = node.state;
      local++;
      nodes++;
      if (nodes > maxNodes || (nodes & 255 == 0 && watch.elapsed > timeLimit)) {
        aborted = true;
        return false;
      }
      if (s.canDeal) candidates.add(node);
      final children = s.usefulMoves(includeLateral: true);
      // 有空列且发牌堆还有牌：允许把一张顶牌放进空列（为发牌做准备）。
      if (s.stockLeft > 0 && s.hasEmpty) {
        final empty = s.cols.indexWhere((c) => c.isEmpty);
        for (int c = 0; c < 10; c++) {
          final col = s.cols[c];
          if (col.length > 1 && s.runStart(c) != col.length - 1) {
            children.add(CMove(c, col.length - 1, empty, 0));
          }
        }
      }
      for (final m in children) {
        final t = s.copy()..apply(m);
        if (!seen.add(t.hash())) continue;
        if (t.isWon) {
          solutionDepth = node.depth + 1;
          return true;
        }
        // 深度惩罚很小，只用于在评估相同时偏向更短的路线。
        final jitter = rng != null && noise > 0 ? rng.nextInt(noise) : 0;
        heap.push(_Node(t, node.depth + 1, t.evaluate() - (node.depth + 1 - depth) + jitter));
      }
    }
    if (start.stockLeft == 0) return false;
    candidates.sort((a, b) => b.state.evaluate() - a.state.evaluate());
    int tried = 0;
    int lastEval = -1 << 40;
    for (final c in candidates) {
      if (tried >= branch) break;
      final e = c.state.evaluate();
      if (e == lastEval) continue; // 评估相同的候选通常只是无关紧要的换位
      lastEval = e;
      tried++;
      final t = c.state.copy()..apply(CMove.deal);
      if (t.isWon) {
        solutionDepth = c.depth + 1;
        return true;
      }
      if (rec(t, c.depth + 1)) return true;
      if (aborted) return false;
    }
    return false;
  }

  final ok = rec(initial.copy(), 0);
  return SolveResult(ok, !ok && aborted, nodes, ok ? solutionDepth : 0);
}

/// 按局号求解。
SolveResult solveDeal(
  int seed,
  int suitCount, {
  int maxNodes = 150000,
  int stageNodes = 3000,
  int branch = 3,
  Duration timeLimit = const Duration(seconds: 6),
}) =>
    solveState(
      CompactState.fromGame(GameState.newGame(seed, suitCount)),
      maxNodes: maxNodes,
      stageNodes: stageNodes,
      branch: branch,
      timeLimit: timeLimit,
    );
