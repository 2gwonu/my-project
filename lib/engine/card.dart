/// 纸牌与花色的基础定义（纯 Dart）。
library;

/// 花色编号：0 黑桃、1 红心、2 梅花、3 方块。
class Suit {
  static const int spade = 0;
  static const int heart = 1;
  static const int club = 2;
  static const int diamond = 3;

  static const List<String> names = ['黑桃', '红心', '梅花', '方块'];

  /// 是否为红色花色（红心、方块）。
  static bool isRed(int suit) => suit == heart || suit == diamond;
}

/// 点数显示文字：1 → A，11 → J，12 → Q，13 → K。
String rankLabel(int rank) {
  switch (rank) {
    case 1:
      return 'A';
    case 11:
      return 'J';
    case 12:
      return 'Q';
    case 13:
      return 'K';
    default:
      return '$rank';
  }
}

/// 一张牌。[id] 在一局内唯一（0~103），界面用它来追踪每张牌的动画。
class PlayingCard {
  final int id;
  final int suit;
  final int rank;
  bool faceUp;

  PlayingCard(this.id, this.suit, this.rank, {this.faceUp = false});

  /// VoiceOver 朗读用的名称，例如「红心 7」。
  String get spokenName => '${Suit.names[suit]} ${rankLabel(rank)}';

  @override
  String toString() =>
      '${rankLabel(rank)}${'SHCD'[suit]}${faceUp ? '' : '(背)'}';
}

/// 根据花色数（1/2/4）和牌的 id，算出这张牌的花色。
/// 两副牌共 8 组，每组 13 张：id ~/ 13 是组号。
int suitForCard(int id, int suitCount) {
  final int set = id ~/ 13;
  switch (suitCount) {
    case 1:
      return Suit.spade;
    case 2:
      return set < 4 ? Suit.spade : Suit.heart;
    default:
      return set % 4;
  }
}

/// 根据牌的 id 算出点数（1~13）。
int rankForCard(int id) => id % 13 + 1;
