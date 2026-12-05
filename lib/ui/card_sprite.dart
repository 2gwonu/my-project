/// 单张牌的显示组件：负责移动、翻牌、晃动、拖动跟手等动画。
///
/// 牌局数据在操作时已经立即更新，这里只是把牌从「当前看到的位置」
/// 平滑地移到「数据里的位置」。新操作到来时，旧动画直接跳到终点。
library;

import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';

import 'card_painter.dart';

/// 一张牌的一次移动动画。
@immutable
class CardMotion {
  /// 起点；为空时从当前看到的位置开始。
  final Rect? from;
  final Duration delay;
  final Duration duration;
  final Curve curve;

  /// 开始时显示背面，飞行途中翻开（开局发牌用）。
  final bool startFaceDown;

  const CardMotion({
    this.from,
    this.delay = Duration.zero,
    this.duration = const Duration(milliseconds: 200),
    this.curve = Curves.easeOut,
    this.startFaceDown = false,
  });
}

/// 统一管理所有牌的动画，用于「新操作到来时旧动画直接跳到终点」。
class AnimationHub {
  final Map<Object, CardSpriteState> _sprites = {};

  /// 打断当前拖动的回调（来电、下拉通知等系统打断时调用）。
  VoidCallback? cancelInteraction;

  void _register(Object key, CardSpriteState s) => _sprites[key] = s;
  void _unregister(Object key, CardSpriteState s) {
    if (identical(_sprites[key], s)) _sprites.remove(key);
  }

  /// 所有动画立即跳到终点。
  void finishAll() {
    for (final s in _sprites.values) {
      s.finish();
    }
  }

  /// 只让指定的牌跳到终点（拖动正在飞行的牌时使用）。
  void finishCards(Iterable<int> ids) {
    final set = ids.toSet();
    for (final s in _sprites.values) {
      if (set.contains(s.widget.cardId)) s.finish();
    }
  }

  /// 是否有动画正在播放（测试用）。
  bool get isAnimating => _sprites.values.any((s) => s.isAnimating);
}

class CardSprite extends StatefulWidget {
  final int cardId;
  final int suit;
  final int rank;
  final bool faceUp;

  /// 数据里的位置。
  final Rect target;

  /// 本次的移动动画（对象变化时才会重新播放）。
  final CardMotion? motion;
  final CardStyle style;

  /// 拖动中：手指相对按下点的位移；非拖动时为空。
  final ValueNotifier<Offset>? dragOffset;
  final bool dragScale;

  /// 晃动序号：变成新的非零值时晃一下。
  final int shakeSerial;
  final bool reduceMotion;

  /// 被压住、暂时拿不起来：牌面变暗。
  final bool dimmed;
  final AnimationHub hub;

  /// VoiceOver 朗读文字和单击动作。
  final String? semanticLabel;
  final VoidCallback? onSemanticTap;

  const CardSprite({
    super.key,
    required this.cardId,
    required this.suit,
    required this.rank,
    required this.faceUp,
    required this.target,
    required this.motion,
    required this.style,
    required this.hub,
    this.dragOffset,
    this.dragScale = true,
    this.shakeSerial = 0,
    this.reduceMotion = false,
    this.dimmed = false,
    this.semanticLabel,
    this.onSemanticTap,
  });

  @override
  State<CardSprite> createState() => CardSpriteState();
}

class CardSpriteState extends State<CardSprite> with TickerProviderStateMixin {
  late final AnimationController _move;
  late final AnimationController _flip;
  late final AnimationController _shake;

  /// 当前动画的起点（绝对坐标）。
  Rect _from = Rect.zero;
  Curve _curve = Curves.easeOut;

  bool _flipFrom = true;
  bool _flipTo = true;
  final Object _hubKey = Object();

  bool get isAnimating => _move.isAnimating || _flip.isAnimating || _shake.isAnimating;

  @override
  void initState() {
    super.initState();
    _move = AnimationController(vsync: this, value: 1);
    _flip = AnimationController(vsync: this, value: 1);
    _shake = AnimationController(vsync: this, duration: const Duration(milliseconds: 300), value: 1);
    _from = widget.target;
    _flipFrom = _flipTo = widget.faceUp;
    widget.hub._register(_hubKey, this);
    final m = widget.motion;
    if (m != null && m.from != null) {
      _startMove(m, m.from!);
      if (m.startFaceDown && widget.faceUp) {
        _startFlip(false, true, m.delay + m.duration * 0.4);
      }
    }
  }

  @override
  void didUpdateWidget(CardSprite oldWidget) {
    super.didUpdateWidget(oldWidget);
    final m = widget.motion;
    final motionChanged = !identical(m, oldWidget.motion) && m != null;
    if (motionChanged) {
      // 从指定起点或当前看到的位置开始，移到新位置。
      final start = m.from ?? _visualRect(oldWidget.target);
      _startMove(m, start);
    } else if (widget.target != oldWidget.target) {
      final start = _visualRect(oldWidget.target);
      _startMove(const CardMotion(), start);
    }
    if (widget.faceUp != oldWidget.faceUp) {
      final delay = motionChanged ? m.delay + m.duration * 0.3 : Duration.zero;
      _startFlip(oldWidget.faceUp, widget.faceUp, delay);
    }
    if (widget.shakeSerial != oldWidget.shakeSerial && widget.shakeSerial != 0) {
      _shake.forward(from: 0);
    }
  }

  /// 当前看到的位置（考虑正在播放的动画）。
  Rect _visualRect(Rect oldTarget) {
    if (!_move.isAnimating) return oldTarget;
    final t = _curve.transform(_move.value);
    return Rect.lerp(_from, oldTarget, t)!;
  }

  void _startMove(CardMotion m, Rect start) {
    if (start == widget.target && m.delay == Duration.zero) {
      _move.value = 1;
      return;
    }
    final scale = widget.reduceMotion ? 0.4 : 1.0;
    final delay = m.delay * scale;
    final dur = m.duration * scale;
    final total = delay + dur;
    if (total.inMicroseconds <= 0) {
      _move.value = 1;
      return;
    }
    _from = start;
    final begin = delay.inMicroseconds / total.inMicroseconds;
    _curve = Interval(begin, 1, curve: m.curve);
    _move.duration = total;
    _move.forward(from: 0);
  }

  void _startFlip(bool from, bool to, Duration delay) {
    _flipFrom = from;
    _flipTo = to;
    if (widget.reduceMotion) {
      _flip.value = 1;
      return;
    }
    const dur = Duration(milliseconds: 250);
    final total = delay + dur;
    _flipDelayFrac = delay.inMicroseconds / total.inMicroseconds;
    _flip.duration = total;
    _flip.forward(from: 0);
  }

  double _flipDelayFrac = 0;

  /// 立即跳到终点。
  void finish() {
    if (_move.isAnimating) _move.value = 1;
    if (_flip.isAnimating) _flip.value = 1;
    if (_shake.isAnimating) _shake.value = 1;
    _move.stop();
    _flip.stop();
    _shake.stop();
  }

  @override
  void dispose() {
    widget.hub._unregister(_hubKey, this);
    _move.dispose();
    _flip.dispose();
    _shake.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final w = widget.target.width;
    final h = widget.target.height;
    final face = RepaintBoundary(
      child: CustomPaint(size: Size(w, h), painter: CardFacePainter(widget.suit, widget.rank, widget.style)),
    );
    final back = RepaintBoundary(
      child: CustomPaint(size: Size(w, h), painter: CardBackPainter(widget.style.back)),
    );
    final drag = widget.dragOffset;
    final listenable = Listenable.merge([_move, _flip, _shake, ?drag]);

    Widget sprite = AnimatedBuilder(
      animation: listenable,
      builder: (context, _) {
        // 位移：从起点滑到目标
        Offset offset = Offset.zero;
        if (_move.isAnimating || _move.value < 1) {
          final t = _curve.transform(_move.value);
          final r = Rect.lerp(_from, widget.target, t)!;
          offset = r.topLeft - widget.target.topLeft;
        }
        if (drag != null) offset += drag.value;
        // 晃动：左右 3 次，幅度 6pt，共 0.3 秒；减弱动态效果时改为闪一下。
        double flash = 0;
        if (_shake.isAnimating) {
          final v = _shake.value;
          if (widget.reduceMotion) {
            flash = math.sin(v * math.pi);
          } else {
            offset += Offset(math.sin(v * math.pi * 6) * 6 * (1 - v * 0.3), 0);
          }
        }
        // 翻牌：绕竖轴 3D 翻转
        final fv = _flip.value;
        double angle = 0;
        bool showFace = _flipTo;
        if (_flip.isAnimating) {
          final p = fv <= _flipDelayFrac ? 0.0 : (fv - _flipDelayFrac) / (1 - _flipDelayFrac);
          showFace = p < 0.5 ? _flipFrom : _flipTo;
          angle = p < 0.5 ? p * math.pi : (p - 1) * math.pi;
        }
        final dragging = drag != null;
        final scale = dragging && widget.dragScale && !widget.reduceMotion ? 1.05 : 1.0;
        // 只有翻牌途中才用 3D 透视；平时只做平移/缩放，
        // 避免带透视的变换让牌面被当作贴图缩放，看起来发虚。
        final m = Matrix4.identity()..translateByDouble(offset.dx + w / 2, offset.dy + h / 2, 0, 1);
        if (angle != 0) {
          m
            ..setEntry(3, 2, 0.0015)
            ..rotateY(angle);
        }
        m
          ..scaleByDouble(scale, scale, 1, 1)
          ..translateByDouble(-w / 2, -h / 2, 0, 1);
        Widget child = showFace ? face : back;
        if (showFace) {
          // 变暗：盖一层半透明的深色（淡入淡出，不重画牌面）。
          child = Stack(children: [
            child,
            Positioned.fill(
              child: IgnorePointer(
                child: AnimatedOpacity(
                  opacity: widget.dimmed ? 1 : 0,
                  duration: Duration(milliseconds: widget.reduceMotion ? 0 : 200),
                  child: DecoratedBox(
                    decoration: BoxDecoration(
                      color: const Color(0x4D1A2A22),
                      borderRadius: BorderRadius.circular(cardRadius(w)),
                    ),
                  ),
                ),
              ),
            ),
          ]);
        }
        if (dragging) {
          // 拿起时阴影加深
          child = DecoratedBox(
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(cardRadius(w)),
              boxShadow: const [BoxShadow(color: Color(0x66000000), blurRadius: 10, offset: Offset(0, 5))],
            ),
            child: child,
          );
        }
        if (flash > 0) {
          child = Stack(children: [
            child,
            Positioned.fill(
              child: DecoratedBox(
                decoration: BoxDecoration(
                  color: Colors.white.withValues(alpha: 0.6 * flash),
                  borderRadius: BorderRadius.circular(cardRadius(w)),
                ),
              ),
            ),
          ]);
        }
        return Transform(transform: m, child: child);
      },
    );

    // 触控由牌桌统一处理，这里不接收指针；
    // 无障碍语义放在 IgnorePointer 外面，VoiceOver 才能执行单击动作。
    sprite = IgnorePointer(child: sprite);
    if (widget.semanticLabel != null) {
      sprite = Semantics(
        label: widget.semanticLabel,
        button: widget.onSemanticTap != null,
        onTap: widget.onSemanticTap,
        child: sprite,
      );
    } else {
      sprite = ExcludeSemantics(child: sprite);
    }

    return Positioned.fromRect(rect: widget.target, child: sprite);
  }
}
