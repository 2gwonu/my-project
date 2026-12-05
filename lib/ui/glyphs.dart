/// 纸牌点数（A、2~10、J、Q、K）的矢量字形。
///
/// 点数不用系统字体，而是用粗线条路径画出来：
/// 在任何设备、任何字体设置下都一样清楚，不会缺字或变形，
/// 叠在一起只露一条时也能看清。
library;

import 'dart:typed_data';

import 'package:flutter/painting.dart';

/// 字形宽度（以字高为 1）。
const Map<String, double> _glyphWidth = {
  '1': 0.36,
  'A': 0.7,
  'J': 0.52,
  'Q': 0.66,
  'K': 0.62,
};

double glyphWidth(String ch) => _glyphWidth[ch] ?? 0.6;

/// 字间距（以字高为 1）。
const double _spacing = 0.1;

/// 一个字形的中心线路径，坐标范围：x ∈ [0, 宽度]，y ∈ [0, 1]（y 向下）。
Path _glyph(String ch) {
  final p = Path();
  switch (ch) {
    case 'A':
      p
        ..moveTo(0.0, 1.0)
        ..lineTo(0.35, 0.0)
        ..lineTo(0.7, 1.0)
        ..moveTo(0.13, 0.66)
        ..lineTo(0.57, 0.66);
    case '1':
      p
        ..moveTo(0.0, 0.2)
        ..lineTo(0.26, 0.0)
        ..lineTo(0.26, 1.0);
    case '2':
      p
        ..moveTo(0.02, 0.24)
        ..cubicTo(0.06, -0.04, 0.58, -0.06, 0.57, 0.27)
        ..cubicTo(0.56, 0.48, 0.24, 0.64, 0.0, 1.0)
        ..lineTo(0.6, 1.0);
    case '3':
      p
        ..moveTo(0.03, 0.12)
        ..cubicTo(0.2, -0.05, 0.57, -0.02, 0.55, 0.24)
        ..cubicTo(0.53, 0.43, 0.36, 0.47, 0.2, 0.47)
        ..cubicTo(0.45, 0.47, 0.6, 0.57, 0.59, 0.74)
        ..cubicTo(0.57, 1.04, 0.12, 1.05, 0.0, 0.86);
    case '4':
      p
        ..moveTo(0.46, 1.0)
        ..lineTo(0.46, 0.0)
        ..lineTo(0.0, 0.7)
        ..lineTo(0.62, 0.7);
    case '5':
      p
        ..moveTo(0.56, 0.0)
        ..lineTo(0.1, 0.0)
        ..lineTo(0.06, 0.45)
        ..cubicTo(0.32, 0.32, 0.61, 0.42, 0.59, 0.69)
        ..cubicTo(0.57, 1.04, 0.12, 1.05, 0.0, 0.86);
    case '6':
      p
        ..moveTo(0.52, 0.03)
        ..cubicTo(0.18, 0.02, 0.02, 0.3, 0.02, 0.66)
        ..addOval(Rect.fromLTRB(0.02, 0.38, 0.6, 1.0));
    case '7':
      p
        ..moveTo(0.0, 0.0)
        ..lineTo(0.6, 0.0)
        ..lineTo(0.2, 1.0);
    case '8':
      p
        ..addOval(Rect.fromLTRB(0.07, 0.0, 0.53, 0.47))
        ..addOval(Rect.fromLTRB(0.02, 0.47, 0.58, 1.0));
    case '9':
      p
        ..addOval(Rect.fromLTRB(0.0, 0.0, 0.58, 0.62))
        ..moveTo(0.58, 0.32)
        ..cubicTo(0.58, 0.72, 0.42, 0.98, 0.08, 0.97);
    case '0':
      p.addOval(Rect.fromLTRB(0.02, 0.0, 0.58, 1.0));
    case 'J':
      p
        ..moveTo(0.16, 0.0)
        ..lineTo(0.5, 0.0)
        ..lineTo(0.5, 0.7)
        ..cubicTo(0.5, 1.05, 0.04, 1.06, 0.0, 0.74);
    case 'Q':
      p
        ..addOval(Rect.fromLTRB(0.0, 0.0, 0.66, 0.94))
        ..moveTo(0.38, 0.7)
        ..lineTo(0.66, 1.04);
    case 'K':
      p
        ..moveTo(0.04, 0.0)
        ..lineTo(0.04, 1.0)
        ..moveTo(0.6, 0.0)
        ..lineTo(0.04, 0.62)
        ..moveTo(0.24, 0.42)
        ..lineTo(0.62, 1.0);
  }
  return p;
}

final Map<String, Path> _cache = {};

/// 画出点数文字（例如 "10"、"Q"），左上角为 [topLeft]，字高 [height]。
/// 返回画出的总宽度（含线条粗细）。
double drawRank(Canvas canvas, String text, Offset topLeft, double height, Color color) {
  final stroke = height * 0.2;
  final paint = Paint()
    ..color = color
    ..style = PaintingStyle.stroke
    ..strokeWidth = stroke
    ..strokeCap = StrokeCap.round
    ..strokeJoin = StrokeJoin.round
    ..isAntiAlias = true;
  // 线条有粗细，向内收一点，保证整体落在 height 之内。
  final inner = height - stroke;
  double x = topLeft.dx + stroke / 2;
  final y = topLeft.dy + stroke / 2;
  for (int i = 0; i < text.length; i++) {
    final ch = text[i];
    final unit = _cache.putIfAbsent(ch, () => _glyph(ch));
    // 换算成实际像素坐标再画（不用 canvas.scale 放大），
    // 否则 iOS 的 Impeller 会按单位坐标细分曲线和圆头，放大后变成锯齿/马赛克。
    final m = Float64List(16)
      ..[0] = inner
      ..[5] = inner
      ..[10] = 1
      ..[12] = x
      ..[13] = y
      ..[15] = 1;
    canvas.drawPath(unit.transform(m), paint);
    x += glyphWidth(ch) * inner;
    if (i < text.length - 1) x += _spacing * inner;
  }
  return x + stroke / 2 - topLeft.dx;
}

/// 点数文字的宽度（不画）。
double measureRank(String text, double height) {
  final stroke = height * 0.2;
  final inner = height - stroke;
  double w = stroke;
  for (int i = 0; i < text.length; i++) {
    w += glyphWidth(text[i]) * inner;
    if (i < text.length - 1) w += _spacing * inner;
  }
  return w;
}
