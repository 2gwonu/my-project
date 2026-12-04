/// 牌桌布局：根据屏幕大小算出牌的尺寸、每张牌的位置，以及点击判断。
library;

import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';

import '../engine/game_state.dart';
import 'card_painter.dart';

/// 最小点击尺寸（苹果人机界面指南建议 44pt）。
const double kMinTouch = 44;

/// 点击判断的结果。
sealed class BoardHit {
  const BoardHit();
}

/// 点在第 [column] 列的第 [index] 张牌上。
class CardHit extends BoardHit {
  final int column;
  final int index;
  const CardHit(this.column, this.index);
}

/// 点在空列上。
class EmptyColumnHit extends BoardHit {
  final int column;
  const EmptyColumnHit(this.column);
}

/// 点在发牌堆上。
class StockHit extends BoardHit {
  const StockHit();
}

/// 点在空白处。
class NothingHit extends BoardHit {
  const NothingHit();
}

class BoardLayout {
  final Size size;
  final double cardW;
  final double cardH;
  final double gap;

  /// 每列左边的 x 坐标。
  final List<double> colX;
  final double tableauTop;
  final double tableauBottom;

  /// 每列每张牌的 y 坐标。
  final List<List<double>> cardY;

  /// 每列是否被压缩过（用于长按展开）。
  final List<bool> compressed;

  /// 底部区域：完成区第一组的位置、发牌堆最上面一叠的位置。
  final Rect foundationBase;
  final double foundationStep;
  final Rect stockBase;
  final double stockStep;
  final bool leftHanded;

  BoardLayout._({
    required this.size,
    required this.cardW,
    required this.cardH,
    required this.gap,
    required this.colX,
    required this.tableauTop,
    required this.tableauBottom,
    required this.cardY,
    required this.compressed,
    required this.foundationBase,
    required this.foundationStep,
    required this.stockBase,
    required this.stockStep,
    required this.leftHanded,
  });

  /// 计算布局。
  ///
  /// * 牌宽 = (可用宽度 − 11 个间隙) ÷ 10，牌高 = 牌宽 × 1.4；
  /// * 横屏时还要受高度限制（牌高不超过可用高度的 22%）；
  /// * 背面牌露出约 12% 牌高，正面牌露出约 28% 牌高，放不下时按比例压缩，
  ///   但正面牌至少露出角上的点数。
  factory BoardLayout.compute({
    required Size size,
    required GameState game,
    required CardStyle style,
    required bool leftHanded,
    double edgeLeft = 16,
    double edgeRight = 6,
  }) {
    // 屏幕最左边缘留出边距，避免拖牌时触发系统的边缘手势。
    final availW = math.max(100.0, size.width - edgeLeft - edgeRight);
    double gap = (availW * 0.012).clamp(2.0, 10.0);
    double cardW = (availW - 11 * gap) / 10;
    double cardH = cardW * 1.4;
    final maxH = size.height * 0.22;
    if (cardH > maxH) {
      cardH = maxH;
      cardW = cardH / 1.4;
    }
    final totalW = cardW * 10 + gap * 11;
    final x0 = edgeLeft + (availW - totalW) / 2 + gap;
    final colX = [for (int c = 0; c < kColumnCount; c++) x0 + c * (cardW + gap)];

    final bottomH = cardH + gap * 2;
    final tableauTop = gap;
    final tableauBottom = size.height - bottomH;
    final availH = tableauBottom - tableauTop;

    final downGap0 = cardH * 0.12;
    final upGap0 = math.max(cardH * 0.28, style.minVisibleStrip(cardW));
    final downMin = cardH * 0.05;
    final upMin = style.minVisibleStrip(cardW);

    final cardY = <List<double>>[];
    final compressed = <bool>[];
    for (final col in game.columns) {
      int nd = 0;
      int nu = 0;
      for (int i = 0; i < col.length - 1; i++) {
        if (col[i].faceUp) {
          nu++;
        } else {
          nd++;
        }
      }
      double d = downGap0;
      double u = upGap0;
      final need = cardH + nd * d + nu * u;
      if (need > availH && (nd + nu) > 0) {
        final room = math.max(0.0, availH - cardH);
        final f = room / (nd * d + nu * u);
        d = downGap0 * f;
        u = upGap0 * f;
        if (u < upMin) {
          u = upMin;
          d = nd == 0 ? d : math.max(downMin, (room - nu * u) / nd);
        }
        if (d < downMin) {
          d = downMin;
          u = nu == 0 ? u : math.max(upMin, (room - nd * d) / nu);
        }
      }
      final ys = <double>[];
      double y = tableauTop;
      for (int i = 0; i < col.length; i++) {
        ys.add(y);
        y += col[i].faceUp ? u : d;
      }
      cardY.add(ys);
      compressed.add(u < upGap0 - 0.5 || d < downGap0 - 0.5);
    }

    // 底部：左下角完成区，右下角发牌堆（左手模式对调）。
    final by = size.height - gap - cardH;
    final foundationStep = cardW * 0.28;
    final stockStep = cardW * 0.2;
    final leftX = colX.first;
    final rightX = colX.last;
    Rect foundationBase;
    Rect stockBase;
    if (!leftHanded) {
      foundationBase = Rect.fromLTWH(leftX, by, cardW, cardH);
      stockBase = Rect.fromLTWH(rightX, by, cardW, cardH);
    } else {
      foundationBase = Rect.fromLTWH(rightX, by, cardW, cardH);
      stockBase = Rect.fromLTWH(leftX, by, cardW, cardH);
    }

    return BoardLayout._(
      size: size,
      cardW: cardW,
      cardH: cardH,
      gap: gap,
      colX: colX,
      tableauTop: tableauTop,
      tableauBottom: tableauBottom,
      cardY: cardY,
      compressed: compressed,
      foundationBase: foundationBase,
      foundationStep: foundationStep,
      stockBase: stockBase,
      stockStep: stockStep,
      leftHanded: leftHanded,
    );
  }

  Rect cardRect(int col, int index) => Rect.fromLTWH(colX[col], cardY[col][index], cardW, cardH);

  /// 空列虚线框的位置。
  Rect slotRect(int col) => Rect.fromLTWH(colX[col], tableauTop, cardW, cardH);

  /// 某列顶牌（或空列框）的位置。
  Rect topRect(int col) => cardY[col].isEmpty ? slotRect(col) : cardRect(col, cardY[col].length - 1);

  /// 整列的区域（用于拖放判断），左右各扩展半个间隙。
  Rect columnArea(int col) =>
      Rect.fromLTRB(colX[col] - gap / 2, tableauTop, colX[col] + cardW + gap / 2, tableauBottom);

  /// 已完成的第 [k] 组的位置：只露出 K，向内依次错开。
  Rect foundationRect(int k) =>
      foundationBase.shift(Offset((leftHanded ? -1 : 1) * k * foundationStep, 0));

  /// 发牌堆第 [pile] 叠（0 = 最先发出的那叠）的位置；每 10 张一叠。
  Rect stockPileRect(int pile, int piles) {
    // 最先发出的那叠在最外侧最上面。
    final k = piles - 1 - pile;
    return stockBase.shift(Offset((leftHanded ? 1 : -1) * k * stockStep, 0));
  }

  /// 发牌堆整体的点击区域（不足 44×44 时向外扩大）。
  Rect stockHitRect(int piles) {
    Rect r = stockBase;
    if (piles > 1) r = r.expandToInclude(stockPileRect(0, piles).inflate(0));
    for (int p = 0; p < piles; p++) {
      r = r.expandToInclude(stockPileRect(p, piles));
    }
    return _ensureMinSize(r.inflate(gap / 2));
  }

  static Rect _ensureMinSize(Rect r) {
    final w = math.max(r.width, kMinTouch);
    final h = math.max(r.height, kMinTouch);
    return Rect.fromCenter(center: r.center, width: w, height: h);
  }

  /// 根据横坐标找最近的列。
  int columnAtX(double x) {
    int best = 0;
    double bestD = double.infinity;
    for (int c = 0; c < kColumnCount; c++) {
      final d = (x - (colX[c] + cardW / 2)).abs();
      if (d < bestD) {
        bestD = d;
        best = c;
      }
    }
    return best;
  }

  /// 点击判断。
  ///
  /// * 每张牌能点的是它露出来的那一条；列底最上面那张整张都能点；
  /// * 露出的条小于 44pt 时，按「整列判断」：找离手指纵坐标最近的牌，
  ///   并且优先选能拿起的正面牌；
  /// * 点在某列最后一张牌下面的空白处，算作点了最后一张。
  BoardHit hitTest(Offset p, GameState game) {
    final piles = game.dealsLeft;
    if (piles > 0 && stockHitRect(piles).contains(p)) return const StockHit();
    if (p.dy < tableauTop - gap || p.dy > tableauBottom + gap) return const NothingHit();
    final col = columnAtX(p.dx);
    final area = columnArea(col);
    if (p.dx < area.left - gap || p.dx > area.right + gap) return const NothingHit();
    final ys = cardY[col];
    if (ys.isEmpty) return EmptyColumnHit(col);
    final n = ys.length;
    final last = n - 1;
    if (p.dy >= ys[last]) return CardHit(col, last);
    // 先找包含这一点的那一条。
    int hit = 0;
    for (int i = 0; i < n; i++) {
      final top = ys[i];
      final bottom = i == last ? ys[i] + cardH : ys[i + 1];
      if (p.dy >= top && p.dy < bottom) {
        hit = i;
        break;
      }
    }
    final strip = (hit == last ? cardH : ys[hit + 1] - ys[hit]);
    if (strip >= kMinTouch) return CardHit(col, hit);
    // 条太窄：整列判断——在手指附近 22pt 范围内，优先选能拿起的牌。
    final cards = game.columns[col];
    int best = hit;
    double bestD = double.infinity;
    for (int i = 0; i < n; i++) {
      final top = ys[i];
      final bottom = i == last ? ys[i] + cardH : ys[i + 1];
      final center = (top + math.min(bottom, top + cardH)) / 2;
      final d = (p.dy - center).abs();
      final inReach = p.dy >= top - kMinTouch / 2 && p.dy < bottom + kMinTouch / 2;
      if (!inReach) continue;
      // 可拿起的牌距离打折，避免点到旁边的背面牌。
      final weight = game.canPickUp(col, i) ? 0.6 : 1.0;
      if (!cards[i].faceUp && cards[hit].faceUp) continue;
      if (d * weight < bestD) {
        bestD = d * weight;
        best = i;
      }
    }
    return CardHit(col, best);
  }
}
