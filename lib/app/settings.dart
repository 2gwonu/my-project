/// 用户设置（存在 SharedPreferences 里）。
library;

import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';

/// 拖动灵敏度：开始拖动需要移动的距离。
enum DragSensitivity {
  low('低', 10),
  medium('中', 6),
  high('高', 3);

  final String label;
  final double slop;
  const DragSensitivity(this.label, this.slop);
}

/// 牌背样式。
enum CardBackStyle {
  blueLattice('蓝色斜格纹'),
  redGeometric('红色几何纹'),
  greenMinimal('深绿简约纹');

  final String label;
  const CardBackStyle(this.label);
}

/// 牌桌背景。
enum TableBackground {
  greenFelt('绿色毛毡'),
  deepBlue('深蓝'),
  night('深色夜间');

  final String label;
  const TableBackground(this.label);
}

class Settings {
  bool sound;
  bool haptics;
  DragSensitivity dragSensitivity;
  bool tapToMove;

  /// 简单等级里可走的牌自动发光（默认关闭：只有按「提示」才提示）。
  bool autoGlow;

  /// 被压住、暂时拿不起来的正面牌变暗。
  bool dimBlocked;
  bool dragScale;
  bool twoFingerUndo;
  bool leftHanded;
  bool fourColor;
  bool largeText;
  CardBackStyle cardBack;
  TableBackground background;

  Settings({
    this.sound = true,
    this.haptics = true,
    this.dragSensitivity = DragSensitivity.medium,
    this.tapToMove = true,
    this.autoGlow = false,
    this.dimBlocked = true,
    this.dragScale = true,
    this.twoFingerUndo = true,
    this.leftHanded = false,
    this.fourColor = false,
    this.largeText = false,
    this.cardBack = CardBackStyle.blueLattice,
    this.background = TableBackground.greenFelt,
  });

  Map<String, dynamic> toJson() => {
        'sound': sound,
        'haptics': haptics,
        'drag': dragSensitivity.name,
        'tapToMove': tapToMove,
        'autoGlow': autoGlow,
        'dimBlocked': dimBlocked,
        'dragScale': dragScale,
        'twoFingerUndo': twoFingerUndo,
        'leftHanded': leftHanded,
        'fourColor': fourColor,
        'largeText': largeText,
        'cardBack': cardBack.name,
        'background': background.name,
      };

  factory Settings.fromJson(Map<String, dynamic> j) {
    T pick<T extends Enum>(List<T> values, Object? name, T fallback) =>
        values.firstWhere((v) => v.name == name, orElse: () => fallback);
    return Settings(
      sound: j['sound'] as bool? ?? true,
      haptics: j['haptics'] as bool? ?? true,
      dragSensitivity: pick(DragSensitivity.values, j['drag'], DragSensitivity.medium),
      tapToMove: j['tapToMove'] as bool? ?? true,
      autoGlow: j['autoGlow'] as bool? ?? false,
      dimBlocked: j['dimBlocked'] as bool? ?? true,
      dragScale: j['dragScale'] as bool? ?? true,
      twoFingerUndo: j['twoFingerUndo'] as bool? ?? true,
      leftHanded: j['leftHanded'] as bool? ?? false,
      fourColor: j['fourColor'] as bool? ?? false,
      largeText: j['largeText'] as bool? ?? false,
      cardBack: pick(CardBackStyle.values, j['cardBack'], CardBackStyle.blueLattice),
      background: pick(TableBackground.values, j['background'], TableBackground.greenFelt),
    );
  }

  static const _key = 'settings';

  static Settings load(SharedPreferences prefs) {
    final raw = prefs.getString(_key);
    if (raw == null) return Settings();
    try {
      return Settings.fromJson(jsonDecode(raw) as Map<String, dynamic>);
    } catch (_) {
      return Settings();
    }
  }

  Future<void> save(SharedPreferences prefs) => prefs.setString(_key, jsonEncode(toJson()));
}
