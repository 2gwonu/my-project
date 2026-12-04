/// 花色与等级定义，以及每个等级的辅助规则（纯 Dart）。
library;

/// 花色模式：1 = 单色，2 = 双色，4 = 四色。
class SuitMode {
  static const List<int> all = [1, 2, 4];

  static String label(int suitCount) {
    switch (suitCount) {
      case 1:
        return '单色';
      case 2:
        return '双色';
      default:
        return '四色';
    }
  }

  static String description(int suitCount) {
    switch (suitCount) {
      case 1:
        return '8 组黑桃，最容易上手';
      case 2:
        return '黑桃、红心各 4 组';
      default:
        return '四种花色各 2 组，最具挑战';
    }
  }

  /// 胜利时的花色系数。
  static double multiplier(int suitCount) {
    switch (suitCount) {
      case 1:
        return 1;
      case 2:
        return 2;
      default:
        return 4;
    }
  }
}

/// 等级。前四个等级从预先筛选过的局号池中抽局，经典随机完全随机发牌。
enum Level {
  easy('简单', 1.0),
  normal('普通', 1.5),
  hard('困难', 2.0),
  master('大师', 3.0),
  classic('经典随机', 1.5);

  final String label;

  /// 胜利时的等级系数。
  final double multiplier;

  const Level(this.label, this.multiplier);

  /// 选择界面里每个等级下面的一句说明。
  String get description {
    switch (this) {
      case Level.easy:
        return '简单：牌局最容易，可走的牌会发光，空列时也能发牌';
      case Level.normal:
        return '普通：标准规则，撤销与提示不限';
      case Level.hard:
        return '困难：牌局较难，提示限 3 次';
      case Level.master:
        return '大师：牌局最难，撤销限 3 次，不能提示';
      case Level.classic:
        return '经典随机：完全随机发牌，不保证有解';
    }
  }

  /// 局号池里使用的键名。
  String get key => name;

  static Level fromKey(String? key) =>
      Level.values.firstWhere((l) => l.name == key, orElse: () => Level.normal);

  /// 每局可撤销次数；null 表示不限。
  int? get undoLimit => this == Level.master ? 3 : null;

  /// 每局可提示次数；null 表示不限，0 表示不能提示。
  int? get hintLimit {
    switch (this) {
      case Level.hard:
        return 3;
      case Level.master:
        return 0;
      default:
        return null;
    }
  }

  /// 是否让可走的牌轻微发光。
  bool get glowGuide => this == Level.easy;

  /// 是否允许在有空列时发牌。
  bool get allowDealWithEmptyColumn => this == Level.easy;

  /// 下一个更高的等级（用于「可以试试更高一级」）。
  Level? get next {
    switch (this) {
      case Level.easy:
        return Level.normal;
      case Level.normal:
        return Level.hard;
      case Level.hard:
        return Level.master;
      default:
        return null;
    }
  }
}

/// 「双色·困难」这样的模式名称。
String modeLabel(int suitCount, Level level) =>
    '${SuitMode.label(suitCount)}·${level.label}';
