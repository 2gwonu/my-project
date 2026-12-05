/// 牌桌：显示 10 列牌、完成区、发牌堆，并处理所有触控操作。
///
/// 触控用最底层的指针事件（Listener）自己判断，不用手势竞技场，
/// 所以单击没有延迟；一次只认一根手指；双指轻点 = 撤销。
library;

import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/gestures.dart';
import 'package:material_ui/material_ui.dart';

import '../app/game_controller.dart';
import '../engine/card.dart';
import '../engine/game_state.dart';
import '../engine/hints.dart';
import 'board_layout.dart';
import 'card_painter.dart';
import 'card_sprite.dart';

/// 动画时长（普通移动约 0.2 秒，缓出曲线）。
const Duration kMoveDuration = Duration(milliseconds: 200);
const Duration kDropDuration = Duration(milliseconds: 180);
const Duration kReturnDuration = Duration(milliseconds: 250);
const Duration kLongPress = Duration(milliseconds: 400);
const Duration kTapCycleWindow = Duration(milliseconds: 1500);

/// 拖动中的状态。
class _DragSession {
  final int column;
  final int index;
  final List<int> ids;

  /// 合法的落点列。
  final Set<int> legal;
  _DragSession(this.column, this.index, this.ids, this.legal);
}

/// 叠加层要画的高亮。
class _OverlayData {
  final Set<int> legalTargets;
  final int? candidate;
  final (int, int)? selected;
  final HintDisplay? hint;
  final (int, int)? hover;
  final Set<int> glow;
  const _OverlayData({
    this.legalTargets = const {},
    this.candidate,
    this.selected,
    this.hint,
    this.hover,
    this.glow = const {},
  });
}

class BoardView extends StatefulWidget {
  final GameController controller;
  final AnimationHub hub;

  const BoardView({super.key, required this.controller, required this.hub});

  @override
  State<BoardView> createState() => BoardViewState();
}

class BoardViewState extends State<BoardView> with SingleTickerProviderStateMixin {
  GameController get c => widget.controller;
  BoardLayout? _layout;

  // ── 拖动 ──
  final ValueNotifier<Offset> _dragOffset = ValueNotifier(Offset.zero);
  _DragSession? _drag;
  final List<(Duration, Offset)> _samples = [];
  final Map<int, Rect> _dropFrom = {};
  Map<int, CardMotion> _returnMotions = {};

  // ── 指针跟踪（一次只认一根手指）──
  int? _primary;
  Offset _downPos = Offset.zero;
  BoardHit _downHit = const NothingHit();
  bool _dragBlocked = false;
  bool _cancelTap = false;
  Timer? _longPressTimer;
  int? _peekColumn;

  // ── 双指轻点 ──
  final Map<int, (Offset, double)> _gesturePointers = {};
  int _gestureMaxPointers = 0;
  DateTime _gestureStart = DateTime.now();
  bool _gestureDragged = false;

  // ── 选中模式（关闭「单击自动移动」时）──
  (int, int)? _selected;

  // ── 晃动 ──
  Set<int> _shakeIds = {};
  int _shakeSerial = 0;

  // ── 悬停（鼠标、触控板）──
  (int, int)? _hover;

  // ── 动画事件 ──
  int _lastEventSerial = -1;
  Map<int, CardMotion> _eventMotions = {};
  List<int> _topIds = [];

  // ── 收牌 / 撤销收牌：按起飞时间调整叠放顺序 ──
  // 还没起飞的牌保持原来的叠放顺序；起飞的牌依次移到最上层。
  // 这样收牌时 A 先飞、K 最后落在最上面，牌堆里的 K 不会提前盖住其他牌（不会闪一下）。
  List<int> _seqWaiting = [];
  List<int> _seqLaunched = [];
  final List<Timer> _seqTimers = [];

  // ── 提示高亮淡出 ──
  late final AnimationController _hintFade;
  int _lastHintSerial = -1;

  final ValueNotifier<_OverlayData> _overlay = ValueNotifier(const _OverlayData());

  @override
  void initState() {
    super.initState();
    _hintFade = AnimationController(vsync: this, duration: const Duration(milliseconds: 2400));
    widget.hub.cancelInteraction = cancelInteraction;
  }

  @override
  void dispose() {
    _longPressTimer?.cancel();
    _cancelSeq();
    _hintFade.dispose();
    _dragOffset.dispose();
    _overlay.dispose();
    if (widget.hub.cancelInteraction == cancelInteraction) widget.hub.cancelInteraction = null;
    super.dispose();
  }

  bool get _reduceMotion => MediaQuery.maybeDisableAnimationsOf(context) ?? false;

  /// 测试用：某张牌在屏幕上的中心（局部坐标）。
  Rect cardRectFor(int col, int index) => _layout!.cardRect(col, index);
  Rect slotRectFor(int col) => _layout!.slotRect(col);
  BoardLayout? get layout => _layout;

  // ───────────────────────── 动画事件 ─────────────────────────

  void _syncEvent(BoardLayout L) {
    final e = c.event;
    if (e.serial == _lastEventSerial) return;
    _lastEventSerial = e.serial;
    _returnMotions = {};
    final m = <int, CardMotion>{};
    final g = c.game;
    switch (e.type) {
      case GameEventType.restore:
        break;
      case GameEventType.newGame:
        // 开局：牌从发牌堆依次飞到各列，总长约 1.2 秒。
        final from = L.stockBase;
        const total = 1200;
        const dur = 260;
        for (int col = 0; col < kColumnCount; col++) {
          final cards = g.columns[col];
          for (int i = 0; i < cards.length; i++) {
            final order = i * kColumnCount + col;
            m[cards[i].id] = CardMotion(
              from: from,
              delay: Duration(milliseconds: order * (total - dur) ~/ 54),
              duration: const Duration(milliseconds: dur),
              startFaceDown: true,
            );
          }
        }
      case GameEventType.move:
        for (final id in e.movedIds) {
          if (e.fromDrag && _dropFrom.containsKey(id)) {
            m[id] = CardMotion(from: _dropFrom[id], duration: kDropDuration);
          } else {
            m[id] = const CardMotion(duration: kMoveDuration);
          }
        }
        _addCollect(m, e.collected, kMoveDuration);
      case GameEventType.deal:
        // 发牌：10 张依次飞出。
        for (int i = 0; i < e.movedIds.length; i++) {
          m[e.movedIds[i]] = CardMotion(
            delay: Duration(milliseconds: i * 45),
            duration: const Duration(milliseconds: 220),
          );
        }
        _addCollect(m, e.collected, const Duration(milliseconds: 45 * 10 + 220));
      case GameEventType.undo:
        for (final id in e.movedIds) {
          m[id] = const CardMotion(duration: kMoveDuration);
        }
        for (final set in e.uncollected) {
          for (int j = 0; j < set.length; j++) {
            m[set[j]] = CardMotion(
              delay: Duration(milliseconds: j * 15),
              duration: const Duration(milliseconds: 220),
            );
          }
        }
    }
    _dropFrom.clear();
    _eventMotions = m;
    // 本次移动的牌画在最上层（收牌时 A 先飞，K 最后在最上面）。
    // 收牌：牌堆里从下到上是 K … A（collected 里是 A … K，A 先飞）；
    // 撤销收牌：完成区里从下到上是 A … K（uncollected 里是 K … A，K 先飞）。
    _cancelSeq();
    final waiting = <int>[
      for (final s in e.collected) ...s.reversed,
      for (final s in e.uncollected) ...s.reversed,
    ];
    final launchOrder = <int>[
      for (final s in e.collected) ...s,
      for (final s in e.uncollected) ...s,
    ];
    final seqSet = waiting.toSet();
    _seqWaiting = waiting;
    _seqLaunched = [];
    final delayScale = _reduceMotion ? 0.4 : 1.0;
    for (final id in launchOrder) {
      final delay = (m[id]?.delay ?? Duration.zero) * delayScale;
      if (delay <= Duration.zero) {
        _launch(id);
      } else {
        _seqTimers.add(Timer(delay, () {
          if (!mounted) return;
          setState(() => _launch(id));
        }));
      }
    }
    _topIds = [
      // 开局：按发牌顺序叠放，后发的牌在上面
      if (e.type == GameEventType.newGame)
        ...(m.entries.toList()..sort((a, b) => a.value.delay.compareTo(b.value.delay))).map((x) => x.key),
      ...e.movedIds.where((id) => !seqSet.contains(id)),
    ];
    if (e.type != GameEventType.move || !e.fromDrag) _selected = null;
  }

  void _launch(int id) {
    if (_seqWaiting.remove(id)) _seqLaunched.add(id);
  }

  void _cancelSeq() {
    for (final t in _seqTimers) {
      t.cancel();
    }
    _seqTimers.clear();
  }

  /// 收牌：13 张从 A 开始依次飞向完成区。
  void _addCollect(Map<int, CardMotion> m, List<List<int>> sets, Duration after) {
    int base = after.inMilliseconds;
    for (final set in sets) {
      for (int j = 0; j < set.length; j++) {
        m[set[j]] = CardMotion(
          delay: Duration(milliseconds: base + j * 40),
          duration: const Duration(milliseconds: 300),
          curve: Curves.easeInOut,
        );
      }
      base += 13 * 40;
    }
  }

  // ───────────────────────── 指针事件 ─────────────────────────

  void _onPointerDown(PointerDownEvent e) {
    final L = _layout;
    if (L == null) return;
    // 鼠标只认左键。
    if (e.kind == PointerDeviceKind.mouse && (e.buttons & kPrimaryButton) == 0) return;

    if (_gesturePointers.isEmpty) {
      _gestureStart = DateTime.now();
      _gestureMaxPointers = 0;
      _gestureDragged = false;
    }
    _gesturePointers[e.pointer] = (e.localPosition, 0);
    _gestureMaxPointers = math.max(_gestureMaxPointers, _gesturePointers.length);

    if (_primary == null) {
      _primary = e.pointer;
      _downPos = e.localPosition;
      _downHit = L.hitTest(e.localPosition, c.game);
      _dragBlocked = false;
      _cancelTap = false;
      _longPressTimer?.cancel();
      _longPressTimer = Timer(kLongPress, _onLongPress);
    } else if (_drag == null) {
      // 还没开始拖动时第二根手指落下：可能是双指轻点，取消单击和长按。
      _cancelTap = true;
      _dragBlocked = true;
      _longPressTimer?.cancel();
    }
    // 已经在拖动时，第二根手指被忽略。
  }

  void _onPointerMove(PointerMoveEvent e) {
    final gp = _gesturePointers[e.pointer];
    if (gp != null) {
      final d = (e.localPosition - gp.$1).distance;
      _gesturePointers[e.pointer] = (gp.$1, math.max(gp.$2, d));
    }
    if (e.pointer != _primary) return;
    if (_peekColumn != null) return;

    if (_drag == null) {
      final slop = c.settings.dragSensitivity.slop;
      if ((e.localPosition - _downPos).distance <= slop || _dragBlocked) return;
      _longPressTimer?.cancel();
      _cancelTap = true;
      _gestureDragged = true;
      _tryStartDrag();
      if (_drag == null) return;
    }
    // 拖出屏幕边缘：自动回到原位。
    final screen = Offset.zero & MediaQuery.sizeOf(context);
    if (!screen.deflate(2).contains(e.position)) {
      _dragBlocked = true; // 这根手指之后的移动不再触发拖动
      _cancelTap = true;
      _returnHome();
      return;
    }
    _dragOffset.value = e.localPosition - _downPos;
    _samples.add((e.timeStamp, e.localPosition));
    if (_samples.length > 6) _samples.removeAt(0);
    _updateCandidate();
  }

  void _onPointerUp(PointerUpEvent e) {
    final gp = _gesturePointers.remove(e.pointer);
    if (e.pointer == _primary) {
      _primary = null;
      _longPressTimer?.cancel();
      if (_peekColumn != null) {
        setState(() => _peekColumn = null);
      } else if (_drag != null) {
        _endDrag(e.localPosition, _velocity());
      } else if (!_cancelTap) {
        _handleTap(_downHit);
      }
    }
    if (gp != null && _gesturePointers.isEmpty) _checkTwoFingerTap();
  }

  void _onPointerCancel(PointerCancelEvent e) {
    _gesturePointers.remove(e.pointer);
    if (e.pointer == _primary) {
      _primary = null;
      _longPressTimer?.cancel();
      if (_peekColumn != null) setState(() => _peekColumn = null);
      if (_drag != null) _returnHome();
    }
  }

  void _onPointerHover(PointerHoverEvent e) {
    final L = _layout;
    if (L == null || _drag != null) return;
    final hit = L.hitTest(e.localPosition, c.game);
    (int, int)? h;
    if (hit is CardHit && c.game.canPickUp(hit.column, hit.index)) h = (hit.column, hit.index);
    if (h != _hover) {
      _hover = h;
      _refreshOverlay();
    }
  }

  /// 双指轻点 = 撤销。
  void _checkTwoFingerTap() {
    final quick = DateTime.now().difference(_gestureStart) < const Duration(milliseconds: 500);
    if (_gestureMaxPointers == 2 && quick && !_gestureDragged && c.settings.twoFingerUndo) {
      widget.hub.finishAll();
      c.undo();
    }
    _gestureMaxPointers = 0;
  }

  /// 系统打断（来电、下拉通知等）：牌自动回到原位，牌局不变。
  void cancelInteraction() {
    _longPressTimer?.cancel();
    _primary = null;
    _gesturePointers.clear();
    if (_peekColumn != null) setState(() => _peekColumn = null);
    if (_drag != null) _returnHome();
  }

  // ───────────────────────── 长按 ─────────────────────────

  void _onLongPress() {
    if (_primary == null || _drag != null || _cancelTap) return;
    final hit = _downHit;
    if (hit is StockHit) {
      _cancelTap = true;
      c.showToast('还可发 ${c.game.dealsLeft} 次');
      return;
    }
    if (hit is CardHit && _layout!.compressed[hit.column]) {
      // 压缩得很挤的列：暂时展开，松手恢复。
      _cancelTap = true;
      setState(() => _peekColumn = hit.column);
    }
  }

  // ───────────────────────── 单击 ─────────────────────────

  void _handleTap(BoardHit hit) {
    c.clearHint();
    switch (hit) {
      case StockHit():
        _selected = null;
        widget.hub.finishAll();
        c.deal();
      case CardHit(:final column, :final index):
        if (!c.settings.tapToMove) {
          _tapSelectMode(column, index);
          return;
        }
        widget.hub.finishAll();
        final r = c.tapCard(column, index);
        if (r != TapOutcome.moved) _shakeRun(column, index);
      case EmptyColumnHit(:final column):
        if (_selected != null) _moveSelectedTo(column);
      case NothingHit():
        if (_selected != null) setState(() => _selected = null);
    }
    _refreshOverlay();
  }

  /// 关闭「单击自动移动」时：单击选中，再点目标列才移动。
  void _tapSelectMode(int column, int index) {
    final sel = _selected;
    if (sel == null) {
      if (c.game.canPickUp(column, index)) {
        setState(() => _selected = (column, index));
        c.feedback.pickUp();
      } else {
        _shakeRun(column, index);
      }
    } else if (sel.$1 == column) {
      // 点同一列：换选另一张，或取消选中。
      if (sel.$2 != index && c.game.canPickUp(column, index)) {
        setState(() => _selected = (column, index));
      } else {
        setState(() => _selected = null);
      }
    } else {
      _moveSelectedTo(column);
    }
    _refreshOverlay();
  }

  void _moveSelectedTo(int to) {
    final sel = _selected!;
    widget.hub.finishAll();
    if (c.move(sel.$1, sel.$2, to)) {
      c.feedback.moved();
      _selected = null;
    } else {
      _shakeRun(sel.$1, sel.$2);
      setState(() => _selected = null);
    }
    _refreshOverlay();
  }

  /// 拿不起来的牌：晃动 + 错误震动。
  void _shakeRun(int column, int index) {
    final col = c.game.columns[column];
    if (index >= col.length) return;
    setState(() {
      _shakeIds = col.sublist(index).map((e) => e.id).toSet();
      _shakeSerial++;
    });
    c.feedback.error();
  }

  // ───────────────────────── 拖动 ─────────────────────────

  void _tryStartDrag() {
    final hit = _downHit; // 拿起的是「按下那一瞬间」手指下面的那张牌
    if (hit is! CardHit) {
      _dragBlocked = true;
      return;
    }
    final g = c.game;
    if (!g.canPickUp(hit.column, hit.index)) {
      _dragBlocked = true;
      _shakeRun(hit.column, hit.index);
      return;
    }
    final ids = g.columns[hit.column].sublist(hit.index).map((e) => e.id).toList();
    final legal = <int>{
      for (int t = 0; t < kColumnCount; t++)
        if (g.canMove(hit.column, hit.index, t)) t,
    };
    widget.hub.finishCards(ids);
    c.clearHint();
    _samples.clear();
    _dragOffset.value = Offset.zero;
    setState(() {
      _drag = _DragSession(hit.column, hit.index, ids, legal);
      _selected = null;
      _hover = null;
    });
    c.feedback.pickUp();
    _refreshOverlay();
  }

  /// 拖动牌的矩形（整串）。
  Rect _dragRect() {
    final d = _drag!;
    final L = _layout!;
    final first = L.cardRect(d.column, d.index);
    final last = L.cardRect(d.column, d.index + d.ids.length - 1);
    return first.expandToInclude(last).shift(_dragOffset.value);
  }

  /// 落点判断：在合法的列里选与「整列区域」重叠面积最大的；
  /// 重叠太少时，再看手指所在的列。
  int? _pickTarget(Offset finger, {Offset? velocity}) {
    final d = _drag!;
    final L = _layout!;
    if (d.legal.isEmpty) return null;
    final rect = _dragRect();
    // 快速甩动：落到甩动方向上最近的合法列。
    if (velocity != null && velocity.dx.abs() > 900 && velocity.dx.abs() > velocity.dy.abs()) {
      final dir = velocity.dx.sign;
      int? best;
      double bestDx = double.infinity;
      for (final t in d.legal) {
        final dx = (L.colX[t] + L.cardW / 2) - rect.center.dx;
        if (dx * dir > -L.cardW * 0.3 && dx.abs() < bestDx) {
          bestDx = dx.abs();
          best = t;
        }
      }
      if (best != null) return best;
    }
    int? best;
    double bestArea = 0;
    for (final t in d.legal) {
      final inter = rect.intersect(L.columnArea(t));
      if (inter.width <= 0 || inter.height <= 0) continue;
      final a = inter.width * inter.height;
      if (a > bestArea) {
        bestArea = a;
        best = t;
      }
    }
    final minArea = L.cardW * L.cardH * 0.12;
    if (best != null && bestArea >= minArea) return best;
    final fc = L.columnAtX(finger.dx);
    if (d.legal.contains(fc) && L.columnArea(fc).inflate(L.gap).contains(finger)) return fc;
    return null;
  }

  void _updateCandidate() {
    final d = _drag;
    if (d == null) return;
    final fingerPos = _downPos + _dragOffset.value;
    final cand = _pickTarget(fingerPos);
    if (cand != _overlay.value.candidate) _refreshOverlay(candidate: cand);
  }

  Offset _velocity() {
    if (_samples.length < 2) return Offset.zero;
    final a = _samples.first;
    final b = _samples.last;
    final dt = (b.$1 - a.$1).inMicroseconds / 1e6;
    if (dt <= 0) return Offset.zero;
    return (b.$2 - a.$2) / dt;
  }

  void _endDrag(Offset finger, Offset velocity) {
    final d = _drag!;
    final L = _layout!;
    final target = _pickTarget(finger, velocity: velocity);
    if (target != null) {
      // 松手成功：0.18 秒滑到目标位置。
      for (int k = 0; k < d.ids.length; k++) {
        _dropFrom[d.ids[k]] = L.cardRect(d.column, d.index + k).shift(_dragOffset.value);
      }
      widget.hub.finishAll();
      _drag = null;
      final ok = c.move(d.column, d.index, target, fromDrag: true);
      if (ok) {
        c.feedback.drop();
        _refreshOverlay();
        return;
      }
      _dropFrom.clear();
      _drag = d;
    }
    _returnHome(error: true);
  }

  /// 松手失败或被打断：0.25 秒带一点回弹地回到原位。
  void _returnHome({bool error = false}) {
    final d = _drag;
    if (d == null) return;
    final L = _layout!;
    final offset = _dragOffset.value;
    final motions = <int, CardMotion>{};
    for (int k = 0; k < d.ids.length; k++) {
      if (d.index + k >= c.game.columns[d.column].length) break;
      motions[d.ids[k]] = CardMotion(
        from: L.cardRect(d.column, d.index + k).shift(offset),
        duration: kReturnDuration,
        curve: Curves.easeOutBack,
      );
    }
    setState(() {
      _drag = null;
      _returnMotions = motions;
    });
    if (error) c.feedback.error();
    _refreshOverlay();
  }

  // ───────────────────────── 高亮 ─────────────────────────

  void _refreshOverlay({int? candidate}) {
    final d = _drag;
    _overlay.value = _OverlayData(
      legalTargets: d?.legal ?? const {},
      candidate: d == null ? null : candidate,
      selected: _selected,
      hint: c.hint,
      hover: _hover,
      glow: d == null ? c.glowIds : const {},
    );
  }

  // ───────────────────────── 构建 ─────────────────────────

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: c,
      builder: (context, _) => LayoutBuilder(builder: (context, box) {
        final size = Size(box.maxWidth, box.maxHeight);
        final style = CardStyle(
          fourColor: c.settings.fourColor,
          largeText: c.settings.largeText,
          back: c.settings.cardBack,
        );
        final L = BoardLayout.compute(
          size: size,
          game: c.game,
          style: style,
          leftHanded: c.settings.leftHanded,
        );
        _layout = L;
        _syncEvent(L);
        if (c.hint != null && c.hint!.serial != _lastHintSerial) {
          _lastHintSerial = c.hint!.serial;
          _hintFade.forward(from: 0);
        }
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted) _refreshOverlay(candidate: _overlay.value.candidate);
        });
        return Listener(
          behavior: HitTestBehavior.opaque,
          onPointerDown: _onPointerDown,
          onPointerMove: _onPointerMove,
          onPointerUp: _onPointerUp,
          onPointerCancel: _onPointerCancel,
          onPointerHover: _onPointerHover,
          child: Stack(
            clipBehavior: Clip.none,
            children: _buildChildren(L, style),
          ),
        );
      }),
    );
  }

  List<Widget> _buildChildren(BoardLayout L, CardStyle style) {
    final g = c.game;
    final reduce = _reduceMotion;
    final drag = _drag;
    final dragIds = drag?.ids.toSet() ?? const <int>{};

    final entries = <int, Widget>{};
    final order = <int>[];

    Widget sprite(PlayingCard card, Rect rect, {String? label, VoidCallback? onTap, bool dimmed = false}) {
      final dragged = dragIds.contains(card.id);
      return CardSprite(
        key: ValueKey('${c.gameSerial}_${card.id}'),
        cardId: card.id,
        suit: card.suit,
        rank: card.rank,
        faceUp: card.faceUp,
        target: rect,
        motion: _returnMotions[card.id] ?? _eventMotions[card.id],
        style: style,
        hub: widget.hub,
        dragOffset: dragged ? _dragOffset : null,
        dragScale: c.settings.dragScale,
        shakeSerial: _shakeIds.contains(card.id) ? _shakeSerial : 0,
        reduceMotion: reduce,
        dimmed: dimmed && !dragged,
        semanticLabel: label,
        onSemanticTap: onTap,
      );
    }

    // 牌桌上的牌
    final dim = c.settings.dimBlocked;
    for (int col = 0; col < kColumnCount; col++) {
      final cards = g.columns[col];
      // 这一列能整串拿起的牌从 runStart 开始，上面的正面牌被压住了，显示变暗。
      final runStart = dim ? g.movableRunStart(col) : 0;
      for (int i = 0; i < cards.length; i++) {
        final card = cards[i];
        final label = card.faceUp ? '${card.spokenName}，第 ${col + 1} 列' : '背面牌';
        final colCopy = col;
        final iCopy = i;
        entries[card.id] = sprite(card, L.cardRect(col, i),
            label: label,
            onTap: card.faceUp ? () => _handleTap(CardHit(colCopy, iCopy)) : null,
            dimmed: card.faceUp && i < runStart);
        order.add(card.id);
      }
    }
    // 发牌堆：每 10 张一叠，剩几次就显示几叠。
    final piles = g.dealsLeft;
    for (int i = 0; i < g.stock.length; i++) {
      final pile = (g.stock.length - 1 - i) ~/ kColumnCount; // 0 = 最先发出的一叠
      entries[g.stock[i].id] = sprite(g.stock[i], L.stockPileRect(pile, math.max(piles, 1)));
      order.add(g.stock[i].id);
    }
    // 完成区：只露出 K
    for (int k = 0; k < g.foundations.length; k++) {
      final set = g.foundations[k];
      for (final card in set.reversed) {
        entries[card.id] = sprite(card, L.foundationRect(k));
        order.add(card.id);
      }
    }

    // 刚移动的牌画在上层，正在拖动的牌画在最上层。
    final top = [..._topIds, ..._seqWaiting, ..._seqLaunched].where(entries.containsKey).toList();
    final topSet = top.toSet();
    final base = order.where((id) => !topSet.contains(id) && !dragIds.contains(id));
    final dragOrder = order.where(dragIds.contains);

    return [
      Positioned.fill(
        child: IgnorePointer(
          child: CustomPaint(painter: _TablePainter(L, g, c.settings.leftHanded)),
        ),
      ),
      ...base.map((id) => entries[id]!),
      ...top.where((id) => !dragIds.contains(id)).map((id) => entries[id]!),
      Positioned.fill(
        child: IgnorePointer(
          child: ValueListenableBuilder<_OverlayData>(
            valueListenable: _overlay,
            builder: (context, data, _) => AnimatedBuilder(
              animation: _hintFade,
              builder: (context, _) => CustomPaint(
                painter: _OverlayPainter(L, g, data, 1 - _hintFade.value),
              ),
            ),
          ),
        ),
      ),
      ...dragOrder.map((id) => entries[id]!),
      // 无障碍：发牌堆与完成区
      Positioned.fromRect(
        rect: L.stockHitRect(math.max(piles, 1)),
        child: Semantics(
          label: piles > 0 ? '发牌堆，还可发 $piles 次' : '发牌堆已空',
          button: true,
          onTap: () => _handleTap(const StockHit()),
          child: const SizedBox.expand(),
        ),
      ),
      Positioned.fromRect(
        rect: L.foundationBase,
        child: Semantics(label: '已完成 ${g.foundations.length} 组', child: const SizedBox.expand()),
      ),
      if (_peekColumn != null) _buildPeek(L, style, _peekColumn!),
    ];
  }

  /// 长按展开：这一列所有牌放大排开，方便看清被压住的牌。
  Widget _buildPeek(BoardLayout L, CardStyle style, int col) {
    final cards = c.game.columns[col];
    final scale = 1.25;
    final w = L.cardW * scale;
    final h = L.cardH * scale;
    final availH = L.size.height - 16;
    final n = cards.length;
    final step = n <= 1 ? 0.0 : math.min(h * 0.34, (availH - h) / (n - 1));
    final left = (L.colX[col] + L.cardW / 2 - w / 2).clamp(8.0, L.size.width - w - 8);
    return Positioned.fill(
      child: IgnorePointer(
        child: ColoredBox(
          color: const Color(0x88000000),
          child: Stack(children: [
            for (int i = 0; i < n; i++)
              Positioned(
                left: left,
                top: 8 + i * step,
                width: w,
                height: h,
                child: CustomPaint(
                  painter: cards[i].faceUp
                      ? CardFacePainter(cards[i].suit, cards[i].rank, style)
                      : CardBackPainter(style.back),
                ),
              ),
          ]),
        ),
      ),
    );
  }
}

/// 背景层：空列的半透明圆角虚线框、完成区与发牌堆的占位框。
class _TablePainter extends CustomPainter {
  final BoardLayout L;
  final GameState g;
  final bool leftHanded;
  _TablePainter(this.L, this.g, this.leftHanded);

  @override
  void paint(Canvas canvas, Size size) {
    final dash = Paint()
      ..color = const Color(0x66FFFFFF)
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.2;
    for (int col = 0; col < kColumnCount; col++) {
      if (g.columns[col].isEmpty) _dashedRRect(canvas, L.slotRect(col), dash, L.cardW);
    }
    final faint = Paint()
      ..color = const Color(0x33FFFFFF)
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1;
    if (g.foundations.isEmpty) _dashedRRect(canvas, L.foundationBase, faint, L.cardW);
    if (g.stock.isEmpty) _dashedRRect(canvas, L.stockBase, faint, L.cardW);
  }

  void _dashedRRect(Canvas canvas, Rect r, Paint p, double w) {
    final path = Path()..addRRect(RRect.fromRectAndRadius(r.deflate(1), Radius.circular(cardRadius(w))));
    for (final metric in path.computeMetrics()) {
      double d = 0;
      while (d < metric.length) {
        canvas.drawPath(metric.extractPath(d, math.min(d + 5, metric.length)), p);
        d += 9;
      }
    }
    canvas.drawRRect(
      RRect.fromRectAndRadius(r.deflate(1), Radius.circular(cardRadius(w))),
      Paint()..color = const Color(0x14FFFFFF),
    );
  }

  @override
  bool shouldRepaint(_TablePainter old) => true;
}

/// 叠加层：拖动目标高亮、选中、提示、悬停、简单等级的发光引导。
class _OverlayPainter extends CustomPainter {
  final BoardLayout L;
  final GameState g;
  final _OverlayData d;
  final double hintAlpha;
  _OverlayPainter(this.L, this.g, this.d, this.hintAlpha);

  Rect _runRect(int col, int index) {
    final n = g.columns[col].length;
    if (index >= n) return L.topRect(col);
    return L.cardRect(col, index).expandToInclude(L.cardRect(col, n - 1));
  }

  void _glow(Canvas canvas, Rect r, Color color, double strength) {
    final rr = RRect.fromRectAndRadius(r.inflate(1.5), Radius.circular(cardRadius(L.cardW) + 1.5));
    canvas.drawRRect(
      rr,
      Paint()
        ..color = color.withValues(alpha: 0.55 * strength)
        ..style = PaintingStyle.stroke
        ..strokeWidth = 5
        ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 3),
    );
    canvas.drawRRect(
      rr,
      Paint()
        ..color = color.withValues(alpha: 0.95 * strength)
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1.6,
    );
  }

  @override
  void paint(Canvas canvas, Size size) {
    // 简单等级：可走的牌轻微发光
    for (final id in d.glow) {
      final loc = g.locate(id);
      if (loc == null) continue;
      _glow(canvas, _runRect(loc.$1, loc.$2), const Color(0xFFFFE27A), 0.45);
    }
    // 拖动：合法的落点列顶端那张牌（或空列框）发出高亮
    for (final t in d.legalTargets) {
      final strong = t == d.candidate;
      _glow(canvas, L.topRect(t), strong ? const Color(0xFF7CFFB2) : const Color(0xFFB8FFD6), strong ? 1 : 0.45);
    }
    if (d.selected != null) {
      _glow(canvas, _runRect(d.selected!.$1, d.selected!.$2), const Color(0xFF6EC8FF), 1);
    }
    if (d.hover != null) {
      final r = _runRect(d.hover!.$1, d.hover!.$2);
      canvas.drawRRect(
        RRect.fromRectAndRadius(r, Radius.circular(cardRadius(L.cardW))),
        Paint()..color = const Color(0x22FFFFFF),
      );
    }
    final h = d.hint;
    if (h != null && h.move != null && hintAlpha > 0) {
      final m = h.move!;
      if (m.from < kColumnCount && m.index < g.columns[m.from].length) {
        _glow(canvas, _runRect(m.from, m.index), const Color(0xFFFFC94D), hintAlpha);
        _glow(canvas, L.topRect(m.to), const Color(0xFFFFC94D), hintAlpha);
      }
    } else if (h != null && h.kind == HintKind.deal && hintAlpha > 0) {
      _glow(canvas, L.stockBase, const Color(0xFFFFC94D), hintAlpha);
    }
  }

  @override
  bool shouldRepaint(_OverlayPainter old) => true;
}
