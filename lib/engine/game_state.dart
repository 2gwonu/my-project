/// 蜘蛛纸牌的规则与计分（纯 Dart，不依赖 Flutter）。
///
/// 所有操作都会立即修改牌局数据，并把「撤销记录」压入 [GameState.history]，
/// 界面只负责根据数据变化播放动画。
library;

import 'card.dart';
import 'rng.dart';

/// 开局分数。
const int kStartScore = 500;

/// 收走一组的加分。
const int kCompletionBonus = 100;

/// 列数。
const int kColumnCount = 10;

/// 收满多少组算胜利。
const int kSetsToWin = 8;

/// 一组完成（K 到 A）后被收走的记录，用于撤销。
class CompletionRecord {
  /// 发生收牌的列。
  final int column;

  /// 被收走的 13 张牌的 id，顺序为列中从下到上（K … A）。
  final List<int> cardIds;

  /// 收走后该列顶上的背面牌是否被自动翻开。
  final bool flipped;

  const CompletionRecord(this.column, this.cardIds, this.flipped);

  Map<String, dynamic> toJson() =>
      {'c': column, 'ids': cardIds, 'f': flipped};

  factory CompletionRecord.fromJson(Map<String, dynamic> j) => CompletionRecord(
        j['c'] as int,
        (j['ids'] as List).cast<int>(),
        j['f'] as bool,
      );
}

/// 撤销记录的基类。
sealed class UndoRecord {
  const UndoRecord();

  Map<String, dynamic> toJson();

  static UndoRecord fromJson(Map<String, dynamic> j) {
    if (j['t'] == 'm') return MoveRecord.fromJson(j);
    return DealRecord.fromJson(j);
  }

  /// 这一步里收走的所有组。
  List<CompletionRecord> get completions;
}

/// 移动一串牌的记录。
class MoveRecord extends UndoRecord {
  final int from;
  final int to;

  /// 移动的张数。
  final int count;

  /// 移走后源列顶上的背面牌是否被翻开。
  final bool flipped;

  /// 这次移动是否导致目标列收走一组。
  final CompletionRecord? completion;

  const MoveRecord(this.from, this.to, this.count, this.flipped, this.completion);

  @override
  List<CompletionRecord> get completions =>
      completion == null ? const [] : [completion!];

  @override
  Map<String, dynamic> toJson() => {
        't': 'm',
        'from': from,
        'to': to,
        'n': count,
        'f': flipped,
        if (completion != null) 'cp': completion!.toJson(),
      };

  factory MoveRecord.fromJson(Map<String, dynamic> j) => MoveRecord(
        j['from'] as int,
        j['to'] as int,
        j['n'] as int,
        j['f'] as bool,
        j['cp'] == null
            ? null
            : CompletionRecord.fromJson((j['cp'] as Map).cast<String, dynamic>()),
      );
}

/// 发牌的记录。
class DealRecord extends UndoRecord {
  @override
  final List<CompletionRecord> completions;

  const DealRecord(this.completions);

  @override
  Map<String, dynamic> toJson() => {
        't': 'd',
        'cps': completions.map((c) => c.toJson()).toList(),
      };

  factory DealRecord.fromJson(Map<String, dynamic> j) => DealRecord(
        (j['cps'] as List)
            .map((e) => CompletionRecord.fromJson((e as Map).cast<String, dynamic>()))
            .toList(),
      );
}

/// 发牌检查结果。
enum DealCheck {
  ok,

  /// 发牌堆已经空了。
  noStock,

  /// 有空列，标准规则下不能发牌。
  emptyColumn,
}

/// 一局蜘蛛纸牌的完整状态。
class GameState {
  /// 局号（随机种子）。
  final int seed;

  /// 花色数：1、2 或 4。
  final int suitCount;

  /// 是否允许有空列时发牌（简单等级）。
  final bool allowDealWithEmptyColumn;

  /// 104 张牌，下标即 id。
  final List<PlayingCard> cards;

  /// 10 列牌，每列下标 0 在最下面，最后一个元素是最上面（露出）的牌。
  final List<List<PlayingCard>> columns;

  /// 发牌堆，最后一个元素最先发出。
  final List<PlayingCard> stock;

  /// 已收走的组，每组 13 张（K … A）。
  final List<List<PlayingCard>> foundations;

  /// 撤销记录。
  final List<UndoRecord> history;

  int score;

  /// 步数：移动、发牌、撤销各算一步。
  int moves;

  GameState._({
    required this.seed,
    required this.suitCount,
    required this.allowDealWithEmptyColumn,
    required this.cards,
    required this.columns,
    required this.stock,
    required this.foundations,
    required this.history,
    required this.score,
    required this.moves,
  });

  /// 生成全部 104 张牌（全部背面朝上）。
  static List<PlayingCard> _makeCards(int suitCount) => List.generate(
        104,
        (id) => PlayingCard(id, suitForCard(id, suitCount), rankForCard(id)),
      );

  /// 按局号发一局新牌。同一局号、同一花色数，发牌结果每次完全相同。
  factory GameState.newGame(
    int seed,
    int suitCount, {
    bool allowDealWithEmptyColumn = false,
  }) {
    final cards = _makeCards(suitCount);
    final order = List<int>.generate(104, (i) => i);
    SeededRandom(seed * 7 + suitCount).shuffle(order);

    final columns = List.generate(kColumnCount, (_) => <PlayingCard>[]);
    // 前 54 张轮流发到 10 列：前 4 列各 6 张，后 6 列各 5 张。
    for (int i = 0; i < 54; i++) {
      columns[i % kColumnCount].add(cards[order[i]]);
    }
    for (final col in columns) {
      col.last.faceUp = true;
    }
    // 剩下 50 张进入发牌堆。
    final stock = <PlayingCard>[for (int i = 54; i < 104; i++) cards[order[i]]];

    return GameState._(
      seed: seed,
      suitCount: suitCount,
      allowDealWithEmptyColumn: allowDealWithEmptyColumn,
      cards: cards,
      columns: columns,
      stock: stock,
      foundations: [],
      history: [],
      score: kStartScore,
      moves: 0,
    );
  }

  /// 用指定的牌面直接构造一局（主要给测试用）。
  ///
  /// [layout] 每列从下到上的 (花色, 点数, 是否正面)；[stockCards] 发牌堆从底到顶。
  /// 不足 104 张时其余的牌放进已完成区之外的「虚拟」位置，不参与游戏。
  factory GameState.custom({
    required List<List<(int, int, bool)>> layout,
    List<(int, int)> stockCards = const [],
    int foundationSets = 0,
    int suitCount = 4,
    bool allowDealWithEmptyColumn = false,
    int seed = 0,
  }) {
    final cards = <PlayingCard>[];
    final columns = <List<PlayingCard>>[];
    for (final colSpec in layout) {
      final col = <PlayingCard>[];
      for (final (suit, rank, up) in colSpec) {
        final c = PlayingCard(cards.length, suit, rank, faceUp: up);
        cards.add(c);
        col.add(c);
      }
      columns.add(col);
    }
    while (columns.length < kColumnCount) {
      columns.add([]);
    }
    final stock = <PlayingCard>[];
    for (final (suit, rank) in stockCards) {
      final c = PlayingCard(cards.length, suit, rank);
      cards.add(c);
      stock.add(c);
    }
    final foundations = <List<PlayingCard>>[];
    for (int s = 0; s < foundationSets; s++) {
      final set = <PlayingCard>[];
      for (int r = 13; r >= 1; r--) {
        final c = PlayingCard(cards.length, Suit.spade, r, faceUp: true);
        cards.add(c);
        set.add(c);
      }
      foundations.add(set);
    }
    return GameState._(
      seed: seed,
      suitCount: suitCount,
      allowDealWithEmptyColumn: allowDealWithEmptyColumn,
      cards: cards,
      columns: columns,
      stock: stock,
      foundations: foundations,
      history: [],
      score: kStartScore,
      moves: 0,
    );
  }

  // ───────────────────────── 查询 ─────────────────────────

  bool get isWon => foundations.length >= kSetsToWin;

  /// 还可以发几次牌。
  int get dealsLeft => stock.length ~/ kColumnCount;

  bool get hasEmptyColumn => columns.any((c) => c.isEmpty);

  /// 是否已经开始（走过任何一步）。
  bool get started => moves > 0;

  /// 从第 [index] 张到列底的一串牌能否整串拿起：
  /// 全部正面朝上，且同花色、点数连续递减。
  bool canPickUp(int col, int index) {
    final column = columns[col];
    if (index < 0 || index >= column.length) return false;
    if (!column[index].faceUp) return false;
    for (int i = index + 1; i < column.length; i++) {
      final a = column[i - 1];
      final b = column[i];
      if (!b.faceUp || b.suit != a.suit || b.rank != a.rank - 1) return false;
    }
    return true;
  }

  /// 第 [col] 列最上面那串「可以整串移动」的牌从第几张开始。
  /// 空列返回 -1。
  int movableRunStart(int col) {
    final column = columns[col];
    if (column.isEmpty) return -1;
    int i = column.length - 1;
    while (i > 0) {
      final a = column[i - 1];
      final b = column[i];
      if (a.faceUp && a.suit == b.suit && a.rank == b.rank + 1) {
        i--;
      } else {
        break;
      }
    }
    return i;
  }

  /// 以 [card] 开头的一串牌能否放到第 [to] 列：
  /// 空列可以放任何牌；否则顶牌点数必须比它大 1（不论花色）。
  bool canPlaceOn(PlayingCard card, int to) {
    final target = columns[to];
    if (target.isEmpty) return true;
    final top = target.last;
    return top.faceUp && top.rank == card.rank + 1;
  }

  /// 把第 [from] 列从 [index] 开始的一串牌移到第 [to] 列是否合法。
  bool canMove(int from, int index, int to) {
    if (from == to) return false;
    if (!canPickUp(from, index)) return false;
    return canPlaceOn(columns[from][index], to);
  }

  /// 能否发牌。
  DealCheck checkDeal() {
    if (stock.isEmpty) return DealCheck.noStock;
    if (!allowDealWithEmptyColumn && hasEmptyColumn) return DealCheck.emptyColumn;
    return DealCheck.ok;
  }

  /// 根据 id 找到某张牌当前在哪一列、第几张。不在牌桌上返回 null。
  (int, int)? locate(int cardId) {
    for (int c = 0; c < kColumnCount; c++) {
      final col = columns[c];
      for (int i = 0; i < col.length; i++) {
        if (col[i].id == cardId) return (c, i);
      }
    }
    return null;
  }

  // ───────────────────────── 操作 ─────────────────────────

  /// 移动一串牌。不合法时返回 null，牌局不变。
  MoveRecord? move(int from, int index, int to) {
    if (!canMove(from, index, to)) return null;
    final source = columns[from];
    final moving = source.sublist(index);
    source.removeRange(index, source.length);
    columns[to].addAll(moving);
    final flipped = _flipTop(from);
    final completion = _checkCompletion(to);
    score -= 1;
    moves += 1;
    final record = MoveRecord(from, to, moving.length, flipped, completion);
    history.add(record);
    return record;
  }

  /// 发牌：每列发 1 张翻开的牌。不能发时返回 null。
  DealRecord? deal() {
    if (checkDeal() != DealCheck.ok) return null;
    for (int c = 0; c < kColumnCount; c++) {
      final card = stock.removeLast();
      card.faceUp = true;
      columns[c].add(card);
    }
    final completions = <CompletionRecord>[];
    for (int c = 0; c < kColumnCount; c++) {
      final cp = _checkCompletion(c);
      if (cp != null) completions.add(cp);
    }
    score -= 1;
    moves += 1;
    final record = DealRecord(completions);
    history.add(record);
    return record;
  }

  /// 撤销上一步。没有可撤销的步时返回 null。
  ///
  /// 撤销本身扣 1 分；如果撤销的那一步收走过组，每组再扣回 100 分。
  UndoRecord? undo() {
    if (history.isEmpty) return null;
    final record = history.removeLast();
    switch (record) {
      case MoveRecord():
        if (record.completion != null) _undoCompletion(record.completion!);
        final target = columns[record.to];
        final moving = target.sublist(target.length - record.count);
        target.removeRange(target.length - record.count, target.length);
        if (record.flipped) columns[record.from].last.faceUp = false;
        columns[record.from].addAll(moving);
      case DealRecord():
        for (final cp in record.completions.reversed) {
          _undoCompletion(cp);
        }
        for (int c = kColumnCount - 1; c >= 0; c--) {
          final card = columns[c].removeLast();
          card.faceUp = false;
          stock.add(card);
        }
    }
    score -= 1;
    moves += 1;
    return record;
  }

  /// 若某列顶上是背面牌就翻开，返回是否翻开了。
  bool _flipTop(int col) {
    final column = columns[col];
    if (column.isNotEmpty && !column.last.faceUp) {
      column.last.faceUp = true;
      return true;
    }
    return false;
  }

  /// 检查某列顶部是否是同花色 K→A 的 13 张，是则收走。
  CompletionRecord? _checkCompletion(int col) {
    final column = columns[col];
    if (column.length < 13) return null;
    final start = column.length - 13;
    final k = column[start];
    if (!k.faceUp || k.rank != 13) return null;
    for (int i = 1; i < 13; i++) {
      final c = column[start + i];
      if (!c.faceUp || c.suit != k.suit || c.rank != 13 - i) return null;
    }
    final set = column.sublist(start);
    column.removeRange(start, column.length);
    foundations.add(set);
    final flipped = _flipTop(col);
    score += kCompletionBonus;
    return CompletionRecord(col, set.map((c) => c.id).toList(), flipped);
  }

  void _undoCompletion(CompletionRecord cp) {
    final column = columns[cp.column];
    if (cp.flipped) column.last.faceUp = false;
    final set = foundations.removeLast();
    for (final c in set) {
      c.faceUp = true;
    }
    column.addAll(set);
    score -= kCompletionBonus;
  }

  // ───────────────────────── 存档 ─────────────────────────

  Map<String, dynamic> toJson() => {
        'v': 1,
        'seed': seed,
        'suits': suitCount,
        'easyDeal': allowDealWithEmptyColumn,
        // 每张牌：[id, 花色, 点数, 是否正面]
        'cards': cards.map((c) => [c.id, c.suit, c.rank, c.faceUp ? 1 : 0]).toList(),
        'columns': columns.map((col) => col.map((c) => c.id).toList()).toList(),
        'stock': stock.map((c) => c.id).toList(),
        'found': foundations.map((s) => s.map((c) => c.id).toList()).toList(),
        'history': history.map((r) => r.toJson()).toList(),
        'score': score,
        'moves': moves,
      };

  factory GameState.fromJson(Map<String, dynamic> j) {
    final cards = <PlayingCard>[
      for (final e in (j['cards'] as List))
        PlayingCard(
          (e as List)[0] as int,
          e[1] as int,
          e[2] as int,
          faceUp: e[3] == 1,
        ),
    ];
    final byId = {for (final c in cards) c.id: c};
    List<PlayingCard> ids(List l) => [for (final id in l) byId[id as int]!];
    return GameState._(
      seed: j['seed'] as int,
      suitCount: j['suits'] as int,
      allowDealWithEmptyColumn: j['easyDeal'] as bool? ?? false,
      cards: cards,
      columns: [for (final col in (j['columns'] as List)) ids(col as List)],
      stock: ids(j['stock'] as List),
      foundations: [for (final s in (j['found'] as List)) ids(s as List)],
      history: [
        for (final r in (j['history'] as List))
          UndoRecord.fromJson((r as Map).cast<String, dynamic>()),
      ],
      score: j['score'] as int,
      moves: j['moves'] as int,
    );
  }

  /// 牌桌、发牌堆、完成区里所有牌的 id（用于检查不丢不重）。
  List<int> allCardIds() => [
        for (final col in columns) ...col.map((c) => c.id),
        ...stock.map((c) => c.id),
        for (final s in foundations) ...s.map((c) => c.id),
      ];
}
