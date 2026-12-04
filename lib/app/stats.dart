/// 每种「花色×等级」的统计。
library;

import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';

import '../engine/difficulty.dart';

class ComboStats {
  int played;
  int won;
  int? bestScore;
  int? fastestMs;
  int currentStreak;
  int longestStreak;

  /// 是否已经提示过「可以试试更高一级」。
  bool upgradeHinted;

  ComboStats({
    this.played = 0,
    this.won = 0,
    this.bestScore,
    this.fastestMs,
    this.currentStreak = 0,
    this.longestStreak = 0,
    this.upgradeHinted = false,
  });

  double get winRate => played == 0 ? 0 : won / played;

  Map<String, dynamic> toJson() => {
        'p': played,
        'w': won,
        'b': bestScore,
        'f': fastestMs,
        'c': currentStreak,
        'l': longestStreak,
        'u': upgradeHinted,
      };

  factory ComboStats.fromJson(Map<String, dynamic> j) => ComboStats(
        played: j['p'] as int? ?? 0,
        won: j['w'] as int? ?? 0,
        bestScore: j['b'] as int?,
        fastestMs: j['f'] as int?,
        currentStreak: j['c'] as int? ?? 0,
        longestStreak: j['l'] as int? ?? 0,
        upgradeHinted: j['u'] as bool? ?? false,
      );
}

/// 一局胜利后统计更新的结果。
class WinRecord {
  final bool newBestScore;
  final bool newFastest;

  /// 是否需要提示「可以试试更高一级」。
  final bool suggestUpgrade;
  const WinRecord(this.newBestScore, this.newFastest, this.suggestUpgrade);
}

class Stats {
  final Map<String, ComboStats> _map;
  Stats(this._map);

  static String keyOf(int suits, Level level) => '${suits}_${level.name}';

  ComboStats of(int suits, Level level) =>
      _map.putIfAbsent(keyOf(suits, level), () => ComboStats());

  /// 一局开始（第一步）时调用。
  void recordStart(int suits, Level level) => of(suits, level).played++;

  /// 放弃（未赢就开新局）时调用：连胜清零。
  void recordLoss(int suits, Level level) => of(suits, level).currentStreak = 0;

  WinRecord recordWin(int suits, Level level, int finalScore, int ms) {
    final s = of(suits, level);
    s.won++;
    s.currentStreak++;
    if (s.currentStreak > s.longestStreak) s.longestStreak = s.currentStreak;
    final newBest = s.bestScore == null || finalScore > s.bestScore!;
    final newFast = s.fastestMs == null || ms < s.fastestMs!;
    if (newBest) s.bestScore = finalScore;
    if (newFast) s.fastestMs = ms;
    // 同一组合内连胜 3 局，提示一次「可以试试更高一级」。
    final hasHigher = level.next != null || (level == Level.master && suits < 4);
    final suggest = s.currentStreak >= 3 && !s.upgradeHinted && hasHigher;
    if (suggest) s.upgradeHinted = true;
    return WinRecord(newBest, newFast, suggest);
  }

  void clear() => _map.clear();

  static const _key = 'stats';

  static Stats load(SharedPreferences prefs) {
    final raw = prefs.getString(_key);
    if (raw == null) return Stats({});
    try {
      final j = jsonDecode(raw) as Map<String, dynamic>;
      return Stats({
        for (final e in j.entries)
          e.key: ComboStats.fromJson((e.value as Map).cast<String, dynamic>()),
      });
    } catch (_) {
      return Stats({});
    }
  }

  Future<void> save(SharedPreferences prefs) => prefs.setString(
        _key,
        jsonEncode({for (final e in _map.entries) e.key: e.value.toJson()}),
      );
}
