// 编译前运行：筛选局号，生成 assets/deals.json。
//
// 用法（项目根目录）：
//   dart run tool/generate_deals.dart [--per-level 300] [--minutes 30]
//        [--workers 4] [--force] [--rerate] [--out assets/deals.json]
//
//   --rerate：不重新求解，只对现有文件里（已验证有解）的局号重新评分、分档。
//
// GitHub Actions 里会先用 `dart compile exe` 编译成本机程序再运行，速度快 5 倍左右。
//
// 流程（每种花色分别进行）：
// 1. 依次取候选局号，用「限时搜索求解器」确认有解，解不开或超时的直接丢弃；
// 2. 对有解的局号模拟 200 次，记录胜率、平均步数和平均进度：
//    单色用「随机贪心 AI」；双色、四色用「短视搜索 AI」（随机贪心在这两种花色几乎从不获胜）；
// 3. 按胜率从高到低排序（胜率相同时按平均进度），按百分比分成四档：简单 / 普通 / 困难 / 大师；
// 4. 某档不足 [perLevel] 个时，用已有局号循环补足，保证编译不会卡住或失败。
//
// 已有的 deals.json 若版本相同且数量足够，就直接跳过（除非加 --force）。

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:spider_solitaire/solver/solver.dart';

/// 算法版本：修改了发牌、求解器或评分参数时要改这里，旧文件会被重新生成。
const String kGeneratorVersion = 'v2-mulberry32-staged3000x3-150k-greedy200-search100.300n60';

const List<String> kLevels = ['easy', 'normal', 'hard', 'master'];

/// 每种花色分到的时间比例（四色最难解，给得最多）。
const Map<int, double> kTimeShare = {1: 0.10, 2: 0.25, 4: 0.65};

/// 第 k 个候选局号（8 位数，看起来随机，但可复现）。
int candidateSeed(int suitCount, int k) =>
    ((k + 1) * 2654435761 + suitCount * 97531) % 90000000 + 10000000;

Future<void> main(List<String> args) async {
  int perLevel = 300;
  double minutes = 30;
  int workers = Platform.numberOfProcessors.clamp(1, 16);
  bool force = false;
  bool rerate = false;
  String out = 'assets/deals.json';
  for (int i = 0; i < args.length; i++) {
    switch (args[i]) {
      case '--per-level':
        perLevel = int.parse(args[++i]);
      case '--minutes':
        minutes = double.parse(args[++i]);
      case '--workers':
        workers = int.parse(args[++i]);
      case '--force':
        force = true;
      case '--rerate':
        rerate = true;
      case '--out':
        out = args[++i];
    }
  }

  try {
    if (!force && _existingIsGood(out, perLevel)) {
      stdout.writeln('[局号池] $out 已是最新版本且数量足够，跳过生成（加 --force 可强制重新生成）。');
      return;
    }
    Map<int, List<int>>? given;
    if (rerate) {
      given = _existingSeeds(out);
      stdout.writeln('[局号池] 只重新评分：${given.map((k, v) => MapEntry(k, v.length))}');
    }
    await _generate(perLevel, minutes, workers, out, given);
  } catch (e, st) {
    // 任何意外都不能让编译失败：写一个空池子，App 会退回到随机发牌。
    stderr.writeln('[局号池] 生成出错：$e\n$st');
    if (!File(out).existsSync()) {
      File(out).writeAsStringSync(jsonEncode({'version': 'empty', 'suits': {}}));
    }
  }
  exit(0);
}

bool _existingIsGood(String path, int perLevel) {
  final f = File(path);
  if (!f.existsSync()) return false;
  try {
    final j = jsonDecode(f.readAsStringSync()) as Map<String, dynamic>;
    if (j['version'] != kGeneratorVersion) return false;
    final suits = j['suits'] as Map<String, dynamic>;
    for (final s in ['1', '2', '4']) {
      final pools = suits[s] as Map<String, dynamic>?;
      if (pools == null) return false;
      for (final l in kLevels) {
        if (((pools[l] as List?)?.length ?? 0) < perLevel) return false;
      }
    }
    return true;
  } catch (_) {
    return false;
  }
}

/// 读取现有文件里每种花色的局号（去重）。
Map<int, List<int>> _existingSeeds(String path) {
  final j = jsonDecode(File(path).readAsStringSync()) as Map<String, dynamic>;
  final suits = j['suits'] as Map<String, dynamic>;
  return {
    for (final s in [1, 2, 4])
      s: {
        for (final l in kLevels) ...((suits['$s'] as Map<String, dynamic>)[l] as List).cast<int>(),
      }.toList()
        ..sort(),
  };
}

/// 一个工作线程处理的结果。
class _Rated {
  final int seed;
  final double winRate;
  final double avgSteps;
  final double progress;
  final int solveLength;
  _Rated(this.seed, this.winRate, this.avgSteps, this.progress, this.solveLength);
}

/// 工作线程：处理编号为 workerIndex, workerIndex+workers, … 的候选局号。
void _worker(List<Object> msg) {
  final SendPort port = msg[0] as SendPort;
  final int suitCount = msg[1] as int;
  final int workerIndex = msg[2] as int;
  final int workers = msg[3] as int;
  // 给定局号列表时（--rerate）：这些局号已验证有解，只评分。
  final List<int>? given = msg.length > 4 ? (msg[4] as List).cast<int>() : null;
  for (int k = workerIndex;; k += workers) {
    if (given != null && k >= given.length) return;
    final seed = given != null ? given[k] : candidateSeed(suitCount, k);
    int length = 0;
    if (given == null) {
      final solve = solveDeal(seed, suitCount);
      if (!solve.solved) {
        port.send([seed, -1.0, 0.0, 0.0, 0]);
        continue;
      }
      length = solve.solutionLength;
    }
    final r = rateDeal(seed, suitCount, runs: 200);
    port.send([seed, r.winRate, r.avgSteps, r.avgProgress, length]);
  }
}

Future<void> _generate(int perLevel, double minutes, int workers, String out, Map<int, List<int>>? given) async {
  final total = Stopwatch()..start();
  final result = <String, Map<String, List<int>>>{};
  final meta = <String, Object>{};
  stdout.writeln('[局号池] 开始生成：每档 $perLevel 个，总时限 $minutes 分钟，$workers 个线程。');

  for (final suitCount in [1, 2, 4]) {
    final budget = Duration(milliseconds: (minutes * 60000 * kTimeShare[suitCount]!).round());
    final list = given?[suitCount];
    final need = list != null ? list.length : perLevel * 4;
    final rated = <_Rated>[];
    final seen = <int>{};
    int tried = 0;
    final watch = Stopwatch()..start();

    final receive = ReceivePort();
    final isolates = <Isolate>[];
    for (int w = 0; w < workers; w++) {
      isolates.add(await Isolate.spawn(_worker, [receive.sendPort, suitCount, w, workers, ?list]));
    }
    final done = Completer<void>();
    final timer = Timer(budget, () {
      if (!done.isCompleted) done.complete();
    });
    final sub = receive.listen((dynamic m) {
      final l = m as List;
      tried++;
      final seed = l[0] as int;
      final win = l[1] as double;
      if (win >= 0 && seen.add(seed)) {
        rated.add(_Rated(seed, win, l[2] as double, l[3] as double, l[4] as int));
      }
      if (tried % 100 == 0) {
        stdout.writeln('  ${_suitName(suitCount)}：已试 $tried 局，有解 ${rated.length} 局，'
            '用时 ${watch.elapsed.inSeconds}s');
      }
      if ((rated.length >= need || (list != null && tried >= list.length)) && !done.isCompleted) {
        done.complete();
      }
    });
    await done.future;
    timer.cancel();
    for (final iso in isolates) {
      iso.kill(priority: Isolate.immediate);
    }
    await sub.cancel();
    receive.close();

    // 按胜率从高到低排序，胜率相同时按平均进度，再按局号保证稳定。
    rated.sort((a, b) {
      final c = b.winRate.compareTo(a.winRate);
      if (c != 0) return c;
      final d = b.progress.compareTo(a.progress);
      if (d != 0) return d;
      return a.seed.compareTo(b.seed);
    });
    final pools = <String, List<int>>{};
    final poolMeta = <String, Object>{};
    final n = rated.length;
    for (int i = 0; i < 4; i++) {
      // 按百分比分档：前 25% 简单，25%~50% 普通，50%~75% 困难，最后 25% 大师。
      final from = n * i ~/ 4;
      final to = n * (i + 1) ~/ 4;
      final part = rated.sublist(from, to);
      final seeds = part.map((r) => r.seed).toList();
      final unique = seeds.length;
      // 不够时循环补足。
      if (seeds.isNotEmpty) {
        for (int j = 0; seeds.length < perLevel; j++) {
          seeds.add(seeds[j % unique]);
        }
      }
      pools[kLevels[i]] = seeds;
      poolMeta[kLevels[i]] = {
        'unique': unique,
        if (part.isNotEmpty) 'winRateMax': part.first.winRate,
        if (part.isNotEmpty) 'winRateMin': part.last.winRate,
        if (part.isNotEmpty)
          'avgSteps': part.map((r) => r.avgSteps).reduce((a, b) => a + b) / part.length,
      };
    }
    result['$suitCount'] = pools;
    meta['$suitCount'] = {'tried': tried, 'solved': n, 'levels': poolMeta};
    stdout.writeln('[局号池] ${_suitName(suitCount)}完成：试了 $tried 局，有解 $n 局'
        '${n < need ? '（不足 $need，已循环补足）' : ''}，用时 ${watch.elapsed.inSeconds}s');
  }

  final json = {
    'version': kGeneratorVersion,
    'generatedAt': DateTime.now().toUtc().toIso8601String(),
    'perLevel': perLevel,
    'suits': result,
    'meta': meta,
  };
  File(out)
    ..createSync(recursive: true)
    ..writeAsStringSync(const JsonEncoder.withIndent(null).convert(json));
  stdout.writeln('[局号池] 已写入 $out，总用时 ${total.elapsed.inSeconds}s');
}

String _suitName(int s) => s == 1 ? '单色' : (s == 2 ? '双色' : '四色');
