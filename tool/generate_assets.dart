// 生成 App 图标和音效（全部原创，用代码画/合成，不依赖任何外部素材）。
//
// 用法（项目根目录）：dart run tool/generate_assets.dart
//
// 输出：
//   assets/icon/icon.png      1024×1024、无透明的 App 图标
//   assets/sounds/deal.wav    发牌
//   assets/sounds/place.wav   放牌
//   assets/sounds/collect.wav 收牌
//   assets/sounds/win.wav     胜利
//
// 图标：绿色背景 + 扇形两张牌 + 蜘蛛图案。用「有向距离场」逐像素计算并抗锯齿，
// 再用 dart:io 自带的 zlib 编码成 PNG。

import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

void main() {
  Directory('assets/icon').createSync(recursive: true);
  Directory('assets/sounds').createSync(recursive: true);
  File('assets/icon/icon.png').writeAsBytesSync(_encodePng(1024, 1024, _drawIcon(1024)));
  stdout.writeln('已生成 assets/icon/icon.png');
  _writeSounds();
  stdout.writeln('已生成 assets/sounds/*.wav');
}

// ───────────────────────── 图标 ─────────────────────────

class _V {
  final double x, y;
  const _V(this.x, this.y);
}

/// 把点 (px,py) 变换到以 (cx,cy) 为中心、旋转 angle 的局部坐标。
_V _local(double px, double py, double cx, double cy, double angle) {
  final dx = px - cx;
  final dy = py - cy;
  final c = math.cos(-angle);
  final s = math.sin(-angle);
  return _V(dx * c - dy * s, dx * s + dy * c);
}

/// 圆角矩形的有向距离（内部为负）。
double _sdRoundRect(_V p, double hw, double hh, double r) {
  final qx = p.x.abs() - hw + r;
  final qy = p.y.abs() - hh + r;
  final ox = math.max(qx, 0.0);
  final oy = math.max(qy, 0.0);
  return math.sqrt(ox * ox + oy * oy) + math.min(math.max(qx, qy), 0.0) - r;
}

double _sdCircle(double px, double py, double cx, double cy, double r) =>
    math.sqrt((px - cx) * (px - cx) + (py - cy) * (py - cy)) - r;

double _sdEllipse(double px, double py, double cx, double cy, double rx, double ry) {
  final dx = (px - cx) / rx;
  final dy = (py - cy) / ry;
  return (math.sqrt(dx * dx + dy * dy) - 1) * math.min(rx, ry);
}

/// 线段（带半径）的距离。
double _sdSegment(double px, double py, double ax, double ay, double bx, double by, double r) {
  final pax = px - ax, pay = py - ay, bax = bx - ax, bay = by - ay;
  final h = ((pax * bax + pay * bay) / (bax * bax + bay * bay)).clamp(0.0, 1.0);
  final dx = pax - bax * h, dy = pay - bay * h;
  return math.sqrt(dx * dx + dy * dy) - r;
}

/// 由距离算覆盖率（1 像素宽的抗锯齿边）。
double _cov(double d) => (0.5 - d).clamp(0.0, 1.0);

Uint8List _drawIcon(int size) {
  final rgb = Uint8List(size * size * 3);
  final s = size / 1024.0;

  // 两张牌：后面一张向左倾斜（牌背），前面一张向右倾斜（牌面 + 蜘蛛）。
  const cardHW = 230.0, cardHH = 322.0, cardR = 40.0;
  final backC = _V(430 * s, 520 * s);
  final frontC = _V(600 * s, 540 * s);
  const backA = -0.26, frontA = 0.16;

  // 蜘蛛（前面那张牌的局部坐标，单位与 1024 画布一致）
  final legs = <List<double>>[];
  for (final side in [-1.0, 1.0]) {
    for (int i = 0; i < 4; i++) {
      final a = -0.9 + i * 0.55; // 腿的方向
      final kx = side * (70 + 25 * math.cos(a * 0.6));
      final ky = -40 + i * 38.0;
      final ex = side * (135 + 10 * i);
      final ey = ky + (i < 2 ? -60 + i * 25.0 : 20 + (i - 2) * 45.0);
      legs.add([side * 30, -10 + i * 14.0, kx, ky - 30, ex, ey]);
    }
  }

  for (int y = 0; y < size; y++) {
    for (int x = 0; x < size; x++) {
      final px = x + 0.5, py = y + 0.5;
      // 背景：绿色，中间亮四周暗
      final dx = (px / size - 0.5), dy = (py / size - 0.45);
      final dist = math.sqrt(dx * dx + dy * dy) / 0.72;
      final t = dist.clamp(0.0, 1.0);
      double r = _lerp(46, 12, t), g = _lerp(150, 70, t), b = _lerp(88, 38, t);

      void blend(double a, double cr, double cg, double cb) {
        r = r + (cr - r) * a;
        g = g + (cg - g) * a;
        b = b + (cb - b) * a;
      }

      // 后面那张牌
      final pb = _local(px, py, backC.x, backC.y, backA);
      final pbs = _local(px, py, backC.x + 10 * s, backC.y + 18 * s, backA);
      final dShadowB = _sdRoundRect(_V(pbs.x / s, pbs.y / s), cardHW, cardHH, cardR);
      blend(0.35 * (1 - (dShadowB / 28).clamp(0.0, 1.0)) * (dShadowB < 0 ? 1 : 1), 0, 20, 5);
      final dB = _sdRoundRect(_V(pb.x / s, pb.y / s), cardHW, cardHH, cardR) * s;
      if (dB < 1) {
        blend(_cov(dB), 250, 247, 240);
        final dInner = _sdRoundRect(_V(pb.x / s, pb.y / s), cardHW - 26, cardHH - 26, cardR - 16) * s;
        if (dInner < 1) {
          // 蓝色斜格纹牌背
          final u = (pb.x / s + pb.y / s) / 46;
          final v = (pb.x / s - pb.y / s) / 46;
          final fu = (u - u.floorToDouble() - 0.5).abs();
          final fv = (v - v.floorToDouble() - 0.5).abs();
          final line = (fu > 0.42 || fv > 0.42) ? 1.0 : 0.0;
          blend(_cov(dInner), 31, 78, 158);
          blend(_cov(dInner) * line * 0.9, 90, 130, 205);
        }
      }

      // 前面那张牌的阴影
      final pfs = _local(px, py, frontC.x + 14 * s, frontC.y + 24 * s, frontA);
      final dShadowF = _sdRoundRect(_V(pfs.x / s, pfs.y / s), cardHW, cardHH, cardR);
      blend(0.4 * (1 - (dShadowF / 34).clamp(0.0, 1.0)), 0, 25, 8);
      // 前面那张牌
      final pf = _local(px, py, frontC.x, frontC.y, frontA);
      final lx = pf.x / s, ly = pf.y / s;
      final dF = _sdRoundRect(_V(lx, ly), cardHW, cardHH, cardR) * s;
      if (dF < 1) {
        blend(_cov(dF), 251, 248, 241);
        final dBorder = (dF.abs() - 1.5 * s);
        blend(_cov(dBorder) * 0.5, 170, 170, 170);

        // 蛛丝：从牌顶垂下
        final dSilk = _sdSegment(lx, ly, 0, -300, 0, -95, 3.2) * s;
        // 蜘蛛身体：腹部 + 头部
        double dSpider = math.min(
          _sdEllipse(lx, ly, 0, 30, 62, 78),
          _sdCircle(lx, ly, 0, -62, 38),
        );
        for (final l in legs) {
          dSpider = math.min(dSpider, _sdSegment(lx, ly, l[0], l[1], l[2], l[3], 9));
          dSpider = math.min(dSpider, _sdSegment(lx, ly, l[2], l[3], l[4], l[5], 7.5));
        }
        dSpider *= s;
        final ink = math.max(_cov(dSpider), _cov(dSilk));
        blend(ink * _cov(dF), 24, 24, 26);
        // 背上的红色菱形花纹（原创点缀）
        final dd = ((lx).abs() / 22 + (ly - 30).abs() / 30 - 1) * 20 * s;
        blend(_cov(dd) * _cov(dF), 208, 16, 30);
        // 眼睛
        final dEye = math.min(_sdCircle(lx, ly, -13, -70, 7), _sdCircle(lx, ly, 13, -70, 7)) * s;
        blend(_cov(dEye), 240, 240, 240);
      }

      final i = (y * size + x) * 3;
      rgb[i] = r.round().clamp(0, 255);
      rgb[i + 1] = g.round().clamp(0, 255);
      rgb[i + 2] = b.round().clamp(0, 255);
    }
  }
  return rgb;
}

double _lerp(double a, double b, double t) => a + (b - a) * t;

// ───────────────────────── PNG 编码 ─────────────────────────

final List<int> _crcTable = List.generate(256, (n) {
  int c = n;
  for (int k = 0; k < 8; k++) {
    c = (c & 1) != 0 ? 0xEDB88320 ^ (c >> 1) : c >> 1;
  }
  return c;
});

int _crc32(List<int> bytes) {
  int c = 0xFFFFFFFF;
  for (final b in bytes) {
    c = _crcTable[(c ^ b) & 0xFF] ^ (c >> 8);
  }
  return c ^ 0xFFFFFFFF;
}

List<int> _chunk(String type, List<int> data) {
  final typeBytes = type.codeUnits;
  final len = ByteData(4)..setUint32(0, data.length);
  final crc = ByteData(4)..setUint32(0, _crc32([...typeBytes, ...data]));
  return [...len.buffer.asUint8List(), ...typeBytes, ...data, ...crc.buffer.asUint8List()];
}

/// RGB（无透明通道）PNG。
Uint8List _encodePng(int w, int h, Uint8List rgb) {
  final raw = BytesBuilder();
  for (int y = 0; y < h; y++) {
    raw.addByte(0); // 无滤波
    raw.add(Uint8List.sublistView(rgb, y * w * 3, (y + 1) * w * 3));
  }
  final ihdr = ByteData(13)
    ..setUint32(0, w)
    ..setUint32(4, h)
    ..setUint8(8, 8) // 位深
    ..setUint8(9, 2) // 颜色类型：RGB
    ..setUint8(10, 0)
    ..setUint8(11, 0)
    ..setUint8(12, 0);
  final out = BytesBuilder()
    ..add([137, 80, 78, 71, 13, 10, 26, 10])
    ..add(_chunk('IHDR', ihdr.buffer.asUint8List()))
    ..add(_chunk('IDAT', ZLibCodec(level: 9).encode(raw.toBytes())))
    ..add(_chunk('IEND', const []));
  return out.toBytes();
}

// ───────────────────────── 音效 ─────────────────────────

const int _rate = 22050;

void _writeSounds() {
  final rnd = math.Random(7);

  // 发牌：很短的「唰」声（滤波后的噪声）
  File('assets/sounds/deal.wav').writeAsBytesSync(_wav(_synth(0.07, (t, i) {
    final env = math.exp(-t * 60) * math.min(1.0, t * 400);
    return (rnd.nextDouble() * 2 - 1) * env * 0.35;
  }, lowpass: 0.25)));

  // 放牌：轻轻的「嗒」
  File('assets/sounds/place.wav').writeAsBytesSync(_wav(_synth(0.09, (t, i) {
    final env = math.exp(-t * 55);
    final tone = math.sin(2 * math.pi * 360 * t) * 0.6 + math.sin(2 * math.pi * 820 * t) * 0.25;
    final click = (rnd.nextDouble() * 2 - 1) * math.exp(-t * 400) * 0.4;
    return (tone * env + click) * 0.4;
  }, lowpass: 0.5)));

  // 收牌：三个上行的短音
  File('assets/sounds/collect.wav').writeAsBytesSync(_wav(_notes([1318.5, 1568.0, 2093.0], 0.075, 0.18, 0.22)));

  // 胜利：上行琶音 + 和弦
  final win = <double>[
    ..._notes([523.25, 659.25, 783.99, 1046.5], 0.11, 0.12, 0.22),
    ..._synth(0.5, (t, i) {
      final env = math.exp(-t * 5) * math.min(1.0, t * 80);
      return (math.sin(2 * math.pi * 523.25 * t) + math.sin(2 * math.pi * 659.25 * t) + math.sin(2 * math.pi * 783.99 * t)) /
          3 *
          env *
          0.24;
    }),
  ];
  File('assets/sounds/win.wav').writeAsBytesSync(_wav(win));
}

List<double> _synth(double seconds, double Function(double t, int i) f, {double lowpass = 1.0}) {
  final n = (seconds * _rate).round();
  final out = List<double>.filled(n, 0);
  double prev = 0;
  for (int i = 0; i < n; i++) {
    final v = f(i / _rate, i);
    prev = prev + (v - prev) * lowpass; // 一阶低通，让声音更柔和
    out[i] = prev;
  }
  // 结尾 5ms 淡出，避免爆音
  final fade = (_rate * 0.005).round();
  for (int i = 0; i < fade && i < n; i++) {
    out[n - 1 - i] *= i / fade;
  }
  return out;
}

List<double> _notes(List<double> freqs, double step, double tail, double volume) {
  final total = step * (freqs.length - 1) + tail;
  return _synth(total, (t, i) {
    double v = 0;
    for (int k = 0; k < freqs.length; k++) {
      final t0 = t - k * step;
      if (t0 < 0) continue;
      final env = math.exp(-t0 * 18) * math.min(1.0, t0 * 300);
      v += (math.sin(2 * math.pi * freqs[k] * t0) + 0.3 * math.sin(4 * math.pi * freqs[k] * t0)) * env;
    }
    return v * volume;
  });
}

/// 16 位单声道 WAV。
Uint8List _wav(List<double> samples) {
  final data = ByteData(samples.length * 2);
  for (int i = 0; i < samples.length; i++) {
    data.setInt16(i * 2, (samples[i].clamp(-1.0, 1.0) * 32767).round(), Endian.little);
  }
  final header = ByteData(44);
  void str(int off, String s) {
    for (int i = 0; i < s.length; i++) {
      header.setUint8(off + i, s.codeUnitAt(i));
    }
  }

  str(0, 'RIFF');
  header.setUint32(4, 36 + samples.length * 2, Endian.little);
  str(8, 'WAVE');
  str(12, 'fmt ');
  header.setUint32(16, 16, Endian.little);
  header.setUint16(20, 1, Endian.little); // PCM
  header.setUint16(22, 1, Endian.little); // 单声道
  header.setUint32(24, _rate, Endian.little);
  header.setUint32(28, _rate * 2, Endian.little);
  header.setUint16(32, 2, Endian.little);
  header.setUint16(34, 16, Endian.little);
  str(36, 'data');
  header.setUint32(40, samples.length * 2, Endian.little);
  return (BytesBuilder()
        ..add(header.buffer.asUint8List())
        ..add(data.buffer.asUint8List()))
      .toBytes();
}
