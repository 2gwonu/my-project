/// 纸牌绘制：牌面、牌背、花色符号（全部原创矢量绘制）。
///
/// 花色符号用矢量路径画出（单色、文字一样的扁平样式），
/// 保证在 iOS 上绝不会被显示成彩色 emoji。
library;

import 'dart:math' as math;
import 'dart:typed_data';

import 'package:material_ui/material_ui.dart';

import '../app/settings.dart';
import '../engine/card.dart';

/// 牌面外观选项。
@immutable
class CardStyle {
  final bool fourColor;
  final bool largeText;
  final CardBackStyle back;
  const CardStyle({this.fourColor = false, this.largeText = false, this.back = CardBackStyle.blueLattice});

  @override
  bool operator ==(Object other) =>
      other is CardStyle && other.fourColor == fourColor && other.largeText == largeText && other.back == back;

  @override
  int get hashCode => Object.hash(fourColor, largeText, back);

  /// 角标点数的字高（大写字母高度，约为牌宽的 31%，大字模式再放大 15%）。
  double cornerCapHeight(double cardWidth) => cardWidth * 0.31 * (largeText ? 1.15 : 1.0);

  /// 正面牌最少要露出的高度：完整露出角上的点数，下面再留一点空。
  double minVisibleStrip(double cardWidth) => cardWidth * 0.07 + cornerCapHeight(cardWidth) + cardWidth * 0.08;
}

/// 花色颜色：黑桃/梅花深黑，红心/方块正红；四色牌面时梅花绿、方块蓝。
Color suitColor(int suit, bool fourColor) {
  switch (suit) {
    case Suit.heart:
      return const Color(0xFFD0101E);
    case Suit.diamond:
      return fourColor ? const Color(0xFF1453B8) : const Color(0xFFD0101E);
    case Suit.club:
      return fourColor ? const Color(0xFF0B7A34) : const Color(0xFF151515);
    default:
      return const Color(0xFF151515);
  }
}

/// 花色符号路径（在 0~1 的单位方框内）。
Path suitPath(int suit) {
  final p = Path();
  switch (suit) {
    case Suit.heart:
      p
        ..moveTo(0.5, 0.28)
        ..cubicTo(0.5, 0.06, 0.02, 0.0, 0.02, 0.34)
        ..cubicTo(0.02, 0.6, 0.34, 0.76, 0.5, 0.98)
        ..cubicTo(0.66, 0.76, 0.98, 0.6, 0.98, 0.34)
        ..cubicTo(0.98, 0.0, 0.5, 0.06, 0.5, 0.28)
        ..close();
    case Suit.diamond:
      p
        ..moveTo(0.5, 0.0)
        ..quadraticBezierTo(0.7, 0.28, 0.9, 0.5)
        ..quadraticBezierTo(0.7, 0.72, 0.5, 1.0)
        ..quadraticBezierTo(0.3, 0.72, 0.1, 0.5)
        ..quadraticBezierTo(0.3, 0.28, 0.5, 0.0)
        ..close();
    case Suit.spade:
      p
        ..moveTo(0.5, 0.0)
        ..cubicTo(0.36, 0.22, 0.02, 0.38, 0.02, 0.62)
        ..cubicTo(0.02, 0.84, 0.3, 0.9, 0.46, 0.72)
        ..lineTo(0.36, 1.0)
        ..lineTo(0.64, 1.0)
        ..lineTo(0.54, 0.72)
        ..cubicTo(0.7, 0.9, 0.98, 0.84, 0.98, 0.62)
        ..cubicTo(0.98, 0.38, 0.64, 0.22, 0.5, 0.0)
        ..close();
    default: // 梅花：三个圆 + 柄
      p
        ..addOval(Rect.fromCircle(center: const Offset(0.5, 0.27), radius: 0.22))
        ..addOval(Rect.fromCircle(center: const Offset(0.25, 0.57), radius: 0.22))
        ..addOval(Rect.fromCircle(center: const Offset(0.75, 0.57), radius: 0.22))
        ..addRect(const Rect.fromLTWH(0.42, 0.4, 0.16, 0.25))
        ..moveTo(0.5, 0.55)
        ..lineTo(0.35, 1.0)
        ..lineTo(0.65, 1.0)
        ..close();
  }
  return p;
}

final Map<int, Path> _suitPathCache = {};

/// 在 [rect] 里画一个花色符号。
///
/// 先把单位大小的路径换算成实际像素坐标再画，不用 canvas.scale 放大：
/// iOS 的 Impeller 渲染器按画布坐标细分曲线，把很小的路径放大几十倍后
/// 边缘会变成锯齿/马赛克。
void drawSuit(Canvas canvas, int suit, Rect rect, Color color) {
  final unit = _suitPathCache.putIfAbsent(suit, () => suitPath(suit));
  final m = Float64List(16)
    ..[0] = rect.width
    ..[5] = rect.height
    ..[10] = 1
    ..[12] = rect.left
    ..[13] = rect.top
    ..[15] = 1;
  canvas.drawPath(unit.transform(m), Paint()..color = color..isAntiAlias = true);
}

/// 系统粗体数字的大写字母高度约为字号的 0.71。
const double _capRatio = 0.71;

/// 点数字体；为空时用系统字体。只在测试截图时设置。
@visibleForTesting
String? debugRankFontFamily;

/// 排好版的点数文字（按 文字/字高/颜色 缓存，避免每次重绘都重新排版）。
final Map<(String, int, int), TextPainter> _rankCache = {};

TextPainter _rankPainter(String text, double capH, Color color) {
  final key = (text, (capH * 100).round(), color.toARGB32());
  return _rankCache.putIfAbsent(key, () {
    if (_rankCache.length > 400) _rankCache.clear();
    final fontSize = capH / _capRatio;
    return TextPainter(
      text: TextSpan(
        text: text,
        style: TextStyle(
          fontSize: fontSize,
          fontFamily: debugRankFontFamily,
          fontWeight: FontWeight.w700,
          color: color,
          height: 1.0,
          // 「10」两个数字靠紧一点，和单个字母宽度更接近。
          letterSpacing: text.length > 1 ? -fontSize * 0.06 : 0,
        ),
      ),
      textDirection: TextDirection.ltr,
      maxLines: 1,
    )..layout();
  });
}

/// 用系统字体画点数，[capTopLeft] 是大写字母顶端的左上角，[capH] 是字高。
/// 返回文字宽度。
double _drawRankText(Canvas canvas, String text, Offset capTopLeft, double capH, Color color) {
  final tp = _rankPainter(text, capH, color);
  final baseline = tp.computeDistanceToActualBaseline(TextBaseline.alphabetic);
  tp.paint(canvas, Offset(capTopLeft.dx, capTopLeft.dy + capH - baseline));
  return tp.width;
}

/// 牌的圆角半径：约为牌宽的 10%。
double cardRadius(double w) => w * 0.1;

/// 绘制一张正面牌。
class CardFacePainter extends CustomPainter {
  final int suit;
  final int rank;
  final CardStyle style;
  const CardFacePainter(this.suit, this.rank, this.style);

  @override
  void paint(Canvas canvas, Size size) {
    final w = size.width;
    final h = size.height;
    final rrect = RRect.fromRectAndRadius(Offset.zero & size, Radius.circular(cardRadius(w)));
    _paintBase(canvas, rrect, const Color(0xFFFBF8F1));
    canvas.drawRRect(
      rrect.deflate(0.25),
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 0.5
        ..color = const Color(0xFFB9B9B9),
    );

    final color = suitColor(suit, style.fourColor);
    // 左上角：点数 + 花色并排一行。点数用系统字体（iPhone 上是苹方/SF），
    // 小字号下也清晰锐利。
    final label = rankLabel(rank);
    double capH = style.cornerCapHeight(w);
    final x0 = w * 0.06;
    final y0 = w * 0.07;
    // 「10」较宽：放不下时按比例缩小一点，保证点数和花色在一行里。
    final gapX = w * 0.03;
    final need = _rankPainter(label, capH, color).width + gapX + capH * 0.9;
    final avail = w - x0 * 1.6;
    if (need > avail) capH *= avail / need;
    final labelW = _drawRankText(canvas, label, Offset(x0, y0), capH, color);
    drawSuit(canvas, suit, Rect.fromLTWH(x0 + labelW + gapX, y0, capH * 0.9, capH), color);

    // 中间：数字牌一个大花色，J/Q/K 大字母 + 花色。
    final cx = w / 2;
    final cy = h * 0.6;
    if (rank >= 11) {
      final bigH = w * 0.36;
      final bigW = _rankPainter(label, bigH, color).width;
      _drawRankText(canvas, label, Offset(cx - bigW / 2, cy - bigH * 0.75), bigH, color);
      final s = w * 0.2;
      drawSuit(canvas, suit, Rect.fromCenter(center: Offset(cx, cy + w * 0.3), width: s * 0.9, height: s), color);
    } else {
      final s = rank == 1 ? w * 0.56 : w * 0.46;
      drawSuit(canvas, suit, Rect.fromCenter(center: Offset(cx, cy + w * 0.02), width: s * 0.9, height: s), color);
    }
  }

  @override
  bool shouldRepaint(CardFacePainter old) => old.suit != suit || old.rank != rank || old.style != style;
}

void _paintBase(Canvas canvas, RRect rrect, Color color) {
  // 轻微投影：用两层半透明圆角矩形代替模糊滤镜，
  // 效果相近，但 GPU 开销小得多（动画时每帧要画上百张牌）。
  canvas.drawRRect(rrect.shift(const Offset(0, 1.2)), Paint()..color = const Color(0x1F000000));
  canvas.drawRRect(rrect.shift(const Offset(0, 0.6)), Paint()..color = const Color(0x26000000));
  canvas.drawRRect(rrect, Paint()..color = color);
}

/// 绘制牌背（三种原创样式）。
class CardBackPainter extends CustomPainter {
  final CardBackStyle back;
  const CardBackPainter(this.back);

  @override
  void paint(Canvas canvas, Size size) {
    final w = size.width;
    final rrect = RRect.fromRectAndRadius(Offset.zero & size, Radius.circular(cardRadius(w)));
    _paintBase(canvas, rrect, const Color(0xFFFBF8F1));
    canvas.drawRRect(
      rrect.deflate(0.25),
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 0.5
        ..color = const Color(0xFFB9B9B9),
    );
    final inner = rrect.deflate(w * 0.07);
    canvas.save();
    canvas.clipRRect(inner);
    final r = inner.outerRect;
    switch (back) {
      case CardBackStyle.blueLattice:
        canvas.drawRect(r, Paint()..color = const Color(0xFF1F4E9E));
        final line = Paint()
          ..color = const Color(0xFF4F7FCC)
          ..strokeWidth = math.max(0.6, w * 0.025);
        final step = w * 0.14;
        for (double d = -r.height; d < r.width + r.height; d += step) {
          canvas.drawLine(Offset(r.left + d, r.top), Offset(r.left + d - r.height, r.bottom), line);
          canvas.drawLine(Offset(r.left + d - r.height, r.top), Offset(r.left + d, r.bottom), line);
        }
      case CardBackStyle.redGeometric:
        canvas.drawRect(r, Paint()..color = const Color(0xFFA8222C));
        final p = Paint()
          ..color = const Color(0xFFDD5A63)
          ..style = PaintingStyle.stroke
          ..strokeWidth = math.max(0.6, w * 0.022);
        final c = r.center;
        for (double k = 0.12; k < 1.2; k += 0.16) {
          final dx = r.width * k;
          final dy = r.height * k;
          canvas.drawPath(
            Path()
              ..moveTo(c.dx, c.dy - dy)
              ..lineTo(c.dx + dx, c.dy)
              ..lineTo(c.dx, c.dy + dy)
              ..lineTo(c.dx - dx, c.dy)
              ..close(),
            p,
          );
        }
        final dot = Paint()..color = const Color(0xFFF0B9BD);
        canvas.drawCircle(c, w * 0.05, dot);
      case CardBackStyle.greenMinimal:
        canvas.drawRect(r, Paint()..color = const Color(0xFF1D5438));
        final p = Paint()
          ..color = const Color(0xFF5FA37E)
          ..style = PaintingStyle.stroke
          ..strokeWidth = math.max(0.6, w * 0.02);
        canvas.drawRRect(
          RRect.fromRectAndRadius(r.deflate(w * 0.06), Radius.circular(w * 0.05)),
          p,
        );
        final c = r.center;
        final s = w * 0.16;
        canvas.drawPath(
          Path()
            ..moveTo(c.dx, c.dy - s)
            ..lineTo(c.dx + s * 0.7, c.dy)
            ..lineTo(c.dx, c.dy + s)
            ..lineTo(c.dx - s * 0.7, c.dy)
            ..close(),
          p,
        );
    }
    canvas.restore();
  }

  @override
  bool shouldRepaint(CardBackPainter old) => old.back != back;
}
