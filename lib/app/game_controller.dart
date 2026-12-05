/// 游戏控制器：连接规则层（GameState）与界面。
///
/// 负责：开局/重玩/输入局号、移动/发牌/撤销/提示、辅助次数限制、
/// 计时、计分系数、统计、自动存档。界面只监听它并播放动画。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../engine/difficulty.dart';
import '../engine/game_state.dart';
import '../engine/hints.dart';
import 'deal_pool.dart';
import 'feedback.dart';
import 'settings.dart';
import 'stats.dart';

/// 界面播放动画用的事件类型。
enum GameEventType { newGame, restore, move, deal, undo }

/// 一次牌局变化。界面根据它决定每张牌的动画。
class GameEvent {
  final GameEventType type;

  /// 自增序号，界面用它判断是否是新事件。
  final int serial;

  /// 这一步移动的牌（按列中从下到上的顺序）。
  final List<int> movedIds;

  /// 这一步被收走的组，每组按 A→K 的顺序（A 最先飞走）。
  final List<List<int>> collected;

  /// 撤销时被放回牌桌的组（按 K→A 的顺序）。
  final List<List<int>> uncollected;

  /// 移动是否来自拖动（拖动松手用 0.18 秒滑到位）。
  final bool fromDrag;

  const GameEvent(
    this.type,
    this.serial, {
    this.movedIds = const [],
    this.collected = const [],
    this.uncollected = const [],
    this.fromDrag = false,
  });
}

/// 单击一张牌的结果。
enum TapOutcome { moved, cannotPick, noTarget }

/// 发牌的结果。
enum DealOutcome { dealt, emptyColumn, noStock }

/// 当前显示的提示。
class HintDisplay {
  final HintKind kind;
  final HintMove? move;

  /// 第几个提示（从 1 开始）/ 共几个。
  final int index;
  final int total;
  final int serial;
  const HintDisplay(this.kind, this.move, this.index, this.total, this.serial);
}

/// 胜利信息，用于成绩窗口。
class VictoryInfo {
  final int suitCount;
  final Level level;
  final int baseScore;
  final double multiplier;
  final int finalScore;
  final int moves;
  final int elapsedMs;
  final bool newBestScore;
  final bool newFastest;
  final bool suggestUpgrade;
  const VictoryInfo({
    required this.suitCount,
    required this.level,
    required this.baseScore,
    required this.multiplier,
    required this.finalScore,
    required this.moves,
    required this.elapsedMs,
    required this.newBestScore,
    required this.newFastest,
    required this.suggestUpgrade,
  });
}

class GameController extends ChangeNotifier {
  final SharedPreferences prefs;
  final FeedbackService feedback;
  DealPool pool;
  final Random _random;

  Settings settings;
  Stats stats;

  late GameState game;
  int suitCount = 1;
  Level level = Level.easy;

  /// 本局已用的提示、撤销次数。
  int hintsUsed = 0;
  int undosUsed = 0;

  /// 本局是否已经计入「已玩」。
  bool _playedCounted = false;

  /// 胜利信息（赢了之后非空）。
  VictoryInfo? victory;

  /// 胜利动画/窗口是否已经展示过（重启后不再重复播放）。
  bool victoryShown = false;

  /// 每次开新局加 1，界面用它重建所有牌的组件。
  int gameSerial = 0;

  GameEvent event = const GameEvent(GameEventType.restore, 0);
  int _eventSerial = 0;

  HintDisplay? hint;
  List<HintMove> _hintMoves = const [];
  int _hintCursor = 0;
  int _hintSerial = 0;

  /// 给界面的一次性提示文字（如「有空列时不能发牌」）。
  final ValueNotifier<String?> toast = ValueNotifier(null);
  int _toastSerial = 0;
  int get toastSerial => _toastSerial;

  // ── 计时：从第一步开始，App 退到后台时暂停 ──
  final ValueNotifier<int> elapsedMs = ValueNotifier(0);
  int _accumulatedMs = 0;
  DateTime? _runningSince;
  Timer? _ticker;
  bool _appActive = true;

  // ── 单击循环换位置 ──
  int? _cycleCardId;
  DateTime? _cycleTime;
  List<int> _cycleTargets = const [];
  int _cycleIndex = 0;

  GameController({
    required this.prefs,
    required this.feedback,
    required this.pool,
    Random? random,
  })  : _random = random ?? Random(),
        settings = Settings.load(prefs),
        stats = Stats.load(prefs) {
    _applyFeedbackSettings();
    suitCount = prefs.getInt('lastSuits') ?? 1;
    if (!const [1, 2, 4].contains(suitCount)) suitCount = 1;
    level = Level.fromKey(prefs.getString('lastLevel') ?? 'easy');
    if (!_restore()) {
      _startGame(pool.pick(suitCount, level, _recent(suitCount, level), _random), suitCount, level,
          animate: false);
    }
  }

  /// 是否第一次打开（需要弹出选择界面）。
  bool get isFirstLaunch => !(prefs.getBool('launched') ?? false);

  void markLaunched() => prefs.setBool('launched', true);

  // ───────────────────────── 辅助规则 ─────────────────────────

  int? get undosLeft => level.undoLimit == null ? null : max(0, level.undoLimit! - undosUsed);

  int? get hintsLeft => level.hintLimit == null ? null : max(0, level.hintLimit! - hintsUsed);

  bool get hintAvailable => level.hintLimit != 0;

  bool get canUndo => game.history.isNotEmpty && (undosLeft == null || undosLeft! > 0) && !game.isWon;

  bool get canHint => hintAvailable && (hintsLeft == null || hintsLeft! > 0) && !game.isWon;

  String get modeText => modeLabel(suitCount, level);

  /// 简单等级里需要发光引导的牌（设置里打开「自动发光提示」才有）。
  Set<int> get glowIds => level.glowGuide && settings.autoGlow && !game.isWon ? glowCardIds(game) : const {};

  // ───────────────────────── 开局 ─────────────────────────

  List<int> _recent(int suits, Level level) {
    final raw = prefs.getStringList('recent_${suits}_${level.name}') ?? const [];
    return raw.map(int.parse).toList();
  }

  void _rememberRecent(int suits, Level level, int seed) {
    final list = _recent(suits, level)..add(seed);
    while (list.length > 150) {
      list.removeAt(0);
    }
    prefs.setStringList('recent_${suits}_${level.name}', list.map((e) => '$e').toList());
  }

  /// 当前局是否已开始且未结束（开新局前需要确认）。
  bool get gameInProgress => game.started && !game.isWon;

  /// 开一局新游戏（按花色和等级从局号池抽局）。
  void newGame({int? suits, Level? newLevel}) {
    final s = suits ?? suitCount;
    final l = newLevel ?? level;
    _abandonCurrent();
    prefs.setInt('lastSuits', s);
    prefs.setString('lastLevel', l.name);
    _startGame(pool.pick(s, l, _recent(s, l), _random), s, l);
  }

  /// 重玩本局（同一局号重新发牌）。
  void replay() {
    _abandonCurrent();
    _startGame(game.seed, suitCount, level);
  }

  /// 输入局号开局：局号在当前花色的某个等级池里就用那个等级，否则按经典随机。
  Level startWithSeed(int seed) {
    _abandonCurrent();
    final l = pool.levelOf(suitCount, seed) ?? Level.classic;
    _startGame(seed, suitCount, l);
    return l;
  }

  void _abandonCurrent() {
    if (game.started && !game.isWon) {
      stats.recordLoss(suitCount, level);
      stats.save(prefs);
    }
  }

  void _startGame(int seed, int suits, Level l, {bool animate = true}) {
    suitCount = suits;
    level = l;
    game = GameState.newGame(seed, suits, allowDealWithEmptyColumn: l.allowDealWithEmptyColumn);
    hintsUsed = 0;
    undosUsed = 0;
    _playedCounted = false;
    victory = null;
    victoryShown = false;
    hint = null;
    _hintMoves = const [];
    _cycleCardId = null;
    _stopClock();
    _accumulatedMs = 0;
    elapsedMs.value = 0;
    gameSerial++;
    _rememberRecent(suits, l, seed);
    _emit(GameEvent(animate ? GameEventType.newGame : GameEventType.restore, ++_eventSerial));
  }

  // ───────────────────────── 操作 ─────────────────────────

  /// 每一步之前：清掉提示，开始计时，计入「已玩」。
  void _beforeAction() {
    hint = null;
    if (!_playedCounted) {
      _playedCounted = true;
      stats.recordStart(suitCount, level);
      stats.save(prefs);
    }
    _startClock();
  }

  /// 第 [from] 列从 [index] 起移到第 [to] 列。合法返回 true。
  bool move(int from, int index, int to, {bool fromDrag = false}) {
    if (game.isWon || !game.canMove(from, index, to)) return false;
    _beforeAction();
    final ids = game.columns[from].sublist(index).map((c) => c.id).toList();
    final record = game.move(from, index, to)!;
    _emit(GameEvent(
      GameEventType.move,
      ++_eventSerial,
      movedIds: ids,
      collected: _collectedOf(record),
      fromDrag: fromDrag,
    ));
    if (record.completion != null) feedback.collect();
    _afterAction();
    return true;
  }

  List<List<int>> _collectedOf(UndoRecord r) =>
      [for (final c in r.completions) c.cardIds.reversed.toList()];

  /// 单击一张牌：自动移到最合适的位置；1.5 秒内再点同一张，依次换到下一个合法位置。
  TapOutcome tapCard(int col, int index) {
    if (game.isWon) return TapOutcome.noTarget;
    if (!game.canPickUp(col, index)) return TapOutcome.cannotPick;
    final cardId = game.columns[col][index].id;
    final now = DateTime.now();
    final cycling = _cycleCardId == cardId &&
        _cycleTime != null &&
        now.difference(_cycleTime!) < const Duration(milliseconds: 1500) &&
        _cycleTargets.isNotEmpty;
    int? target;
    if (cycling) {
      // 依次尝试列表里的下一个位置（跳过当前所在列和已不合法的列），循环。
      for (int k = 1; k <= _cycleTargets.length; k++) {
        final i = (_cycleIndex + k) % _cycleTargets.length;
        final t = _cycleTargets[i];
        if (t != col && game.canMove(col, index, t)) {
          target = t;
          _cycleIndex = i;
          break;
        }
      }
    } else {
      final dests = tapDestinations(game, col, index);
      if (dests.isNotEmpty) {
        // 列表包含原来的列，便于循环一圈后回到原位。
        _cycleTargets = [...dests, col];
        _cycleIndex = 0;
        target = dests.first;
      }
    }
    if (target == null) return TapOutcome.noTarget;
    _cycleCardId = cardId;
    _cycleTime = now;
    move(col, index, target);
    // 整组被收走后就不再循环。
    if (game.locate(cardId) == null) _cycleCardId = null;
    feedback.moved();
    return TapOutcome.moved;
  }

  /// 发牌。
  DealOutcome deal() {
    if (game.isWon) return DealOutcome.noStock;
    switch (game.checkDeal()) {
      case DealCheck.noStock:
        showToast('发牌堆已经发完了');
        return DealOutcome.noStock;
      case DealCheck.emptyColumn:
        showToast('有空列时不能发牌：请先在每个空列放上至少一张牌');
        feedback.error();
        return DealOutcome.emptyColumn;
      case DealCheck.ok:
        break;
    }
    _beforeAction();
    final ids = [for (int i = 0; i < kColumnCount; i++) game.stock[game.stock.length - 1 - i].id];
    final record = game.deal()!;
    _emit(GameEvent(GameEventType.deal, ++_eventSerial,
        movedIds: ids, collected: _collectedOf(record)));
    feedback.deal();
    if (record.completions.isNotEmpty) feedback.collect();
    _afterAction();
    return DealOutcome.dealt;
  }

  /// 撤销。大师等级每局限 3 次。
  bool undo() {
    if (game.history.isEmpty || game.isWon) return false;
    if (undosLeft != null && undosLeft! <= 0) {
      showToast('本局撤销次数已用完');
      feedback.error();
      return false;
    }
    _beforeAction();
    final record = game.undo()!;
    undosUsed++;
    final List<int> ids;
    switch (record) {
      case MoveRecord():
        final col = game.columns[record.from];
        ids = col.sublist(col.length - record.count).map((c) => c.id).toList();
      case DealRecord():
        ids = game.stock.sublist(game.stock.length - kColumnCount).map((c) => c.id).toList();
    }
    _emit(GameEvent(GameEventType.undo, ++_eventSerial,
        movedIds: ids,
        uncollected: [for (final c in record.completions) c.cardIds]));
    _cycleCardId = null;
    _save();
    return true;
  }

  /// 提示：多按几次依次显示下一个提示。困难等级每局 3 次，大师等级不能提示。
  HintDisplay? showHint() {
    if (!hintAvailable || game.isWon) return null;
    final continuing = hint != null && hint!.kind == HintKind.move && _hintMoves.isNotEmpty;
    if (!continuing) {
      // 新一轮提示才消耗次数。
      if (hintsLeft != null && hintsLeft! <= 0) {
        showToast('本局提示次数已用完');
        feedback.error();
        return null;
      }
      final r = computeHint(game);
      if (hintsLeft != null) hintsUsed++;
      _hintMoves = r.moves;
      _hintCursor = 0;
      if (r.kind != HintKind.move) {
        hint = HintDisplay(r.kind, null, 0, 0, ++_hintSerial);
        showToast(r.kind == HintKind.deal ? '没有可走的牌了，试试发牌' : '已经无路可走：请撤销或开始新游戏');
        notifyListeners();
        _save();
        return hint;
      }
    } else {
      _hintCursor = (_hintCursor + 1) % _hintMoves.length;
    }
    hint = HintDisplay(HintKind.move, _hintMoves[_hintCursor], _hintCursor + 1, _hintMoves.length,
        ++_hintSerial);
    notifyListeners();
    _save();
    return hint;
  }

  void clearHint() {
    if (hint == null) return;
    hint = null;
    notifyListeners();
  }

  void showToast(String text) {
    _toastSerial++;
    toast.value = null;
    toast.value = text;
  }

  void _afterAction() {
    if (game.isWon) _onWin();
    _save();
  }

  void _onWin() {
    _stopClock();
    final base = game.score;
    final mul = SuitMode.multiplier(suitCount) * level.multiplier;
    final finalScore = (base * mul).round();
    final ms = elapsedMs.value;
    final rec = stats.recordWin(suitCount, level, finalScore, ms);
    stats.save(prefs);
    victory = VictoryInfo(
      suitCount: suitCount,
      level: level,
      baseScore: base,
      multiplier: mul,
      finalScore: finalScore,
      moves: game.moves,
      elapsedMs: ms,
      newBestScore: rec.newBestScore,
      newFastest: rec.newFastest,
      suggestUpgrade: rec.suggestUpgrade,
    );
    feedback.win();
    // 胜利是在通知界面「牌动了」之后才判断出来的，这里要再通知一次，
    // 否则界面不知道已经赢了，胜利画面不会出现。
    notifyListeners();
  }

  void markVictoryShown() {
    victoryShown = true;
    _save();
  }

  void _emit(GameEvent e) {
    event = e;
    notifyListeners();
  }

  // ───────────────────────── 计时 ─────────────────────────

  void _startClock() {
    if (_runningSince != null || game.isWon || !_appActive) return;
    _runningSince = DateTime.now();
    _ticker ??= Timer.periodic(const Duration(seconds: 1), (_) => _tick());
  }

  void _stopClock() {
    if (_runningSince != null) {
      _accumulatedMs += DateTime.now().difference(_runningSince!).inMilliseconds;
      _runningSince = null;
    }
    _ticker?.cancel();
    _ticker = null;
    elapsedMs.value = _accumulatedMs;
  }

  void _tick() {
    if (_runningSince == null) return;
    final ms = _accumulatedMs + DateTime.now().difference(_runningSince!).inMilliseconds;
    // 每秒只唤醒一次，只刷新顶栏的时间文字。
    elapsedMs.value = ms;
  }

  /// App 前后台切换：退到后台时暂停计时并存档。
  void setAppActive(bool active) {
    _appActive = active;
    if (!active) {
      _stopClock();
      _save();
    } else if (game.started && !game.isWon) {
      _startClock();
    }
  }

  // ───────────────────────── 设置与统计 ─────────────────────────

  void updateSettings(void Function(Settings s) change) {
    change(settings);
    _applyFeedbackSettings();
    settings.save(prefs);
    notifyListeners();
  }

  void _applyFeedbackSettings() {
    feedback.soundOn = settings.sound;
    feedback.hapticsOn = settings.haptics;
  }

  void clearStats() {
    stats.clear();
    stats.save(prefs);
    notifyListeners();
  }

  // ───────────────────────── 存档 ─────────────────────────

  static const _saveKey = 'save';

  Map<String, dynamic> saveData() => {
        'game': game.toJson(),
        'suits': suitCount,
        'level': level.name,
        'hintsUsed': hintsUsed,
        'undosUsed': undosUsed,
        'elapsed': _currentElapsed(),
        'played': _playedCounted,
        'victoryShown': victoryShown,
      };

  int _currentElapsed() => _runningSince == null
      ? _accumulatedMs
      : _accumulatedMs + DateTime.now().difference(_runningSince!).inMilliseconds;

  void _save() {
    prefs.setString(_saveKey, jsonEncode(saveData()));
  }

  /// 读档。成功返回 true。
  bool _restore() {
    final raw = prefs.getString(_saveKey);
    if (raw == null) return false;
    try {
      loadSaveData(jsonDecode(raw) as Map<String, dynamic>);
      return true;
    } catch (_) {
      return false;
    }
  }

  /// 从存档数据恢复（也供测试使用）。
  void loadSaveData(Map<String, dynamic> j) {
    game = GameState.fromJson((j['game'] as Map).cast<String, dynamic>());
    suitCount = j['suits'] as int;
    level = Level.fromKey(j['level'] as String?);
    hintsUsed = j['hintsUsed'] as int? ?? 0;
    undosUsed = j['undosUsed'] as int? ?? 0;
    _accumulatedMs = j['elapsed'] as int? ?? 0;
    elapsedMs.value = _accumulatedMs;
    _runningSince = null;
    _playedCounted = j['played'] as bool? ?? false;
    victoryShown = j['victoryShown'] as bool? ?? false;
    hint = null;
    victory = null;
    gameSerial++;
    if (game.isWon && !victoryShown) {
      // 赢了但还没看到成绩窗口就被关掉：补上成绩（不重复计入统计）。
      final mul = SuitMode.multiplier(suitCount) * level.multiplier;
      victory = VictoryInfo(
        suitCount: suitCount,
        level: level,
        baseScore: game.score,
        multiplier: mul,
        finalScore: (game.score * mul).round(),
        moves: game.moves,
        elapsedMs: _accumulatedMs,
        newBestScore: false,
        newFastest: false,
        suggestUpgrade: false,
      );
    }
    _emit(GameEvent(GameEventType.restore, ++_eventSerial));
  }

  /// 直接载入一个局面（测试用）。
  @visibleForTesting
  void debugLoad(GameState state, {Level? newLevel}) {
    game = state;
    if (newLevel != null) level = newLevel;
    hintsUsed = 0;
    undosUsed = 0;
    victory = null;
    hint = null;
    gameSerial++;
    _emit(GameEvent(GameEventType.restore, ++_eventSerial));
  }

  @override
  void dispose() {
    _ticker?.cancel();
    toast.dispose();
    elapsedMs.dispose();
    super.dispose();
  }
}
