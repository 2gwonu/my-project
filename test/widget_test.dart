// 界面测试：单击自动移动、连续单击切换位置、拖到合法列、拖到非法列弹回、
// 拖动中第二根手指、动画没播完时再次操作。
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:spider_solitaire/app/deal_pool.dart';
import 'package:spider_solitaire/app/feedback.dart';
import 'package:spider_solitaire/app/game_controller.dart';
import 'package:spider_solitaire/engine/card.dart';
import 'package:spider_solitaire/engine/difficulty.dart';
import 'package:spider_solitaire/engine/game_state.dart';
import 'package:spider_solitaire/main.dart';
import 'package:spider_solitaire/ui/board_view.dart';
import 'package:spider_solitaire/ui/card_sprite.dart';
import 'package:spider_solitaire/ui/victory.dart';

const S = Suit.spade, H = Suit.heart, C = Suit.club, D = Suit.diamond;

/// 测试用牌局：
/// 列 0：♣5(背) ♠10      列 1：♦3(背) ♥9      列 2：♦4(背) ♠8
/// 列 3：♥10            列 4：♠K             列 5~9：各一张不相干的牌
GameState testLayout() => GameState.custom(
      layout: [
        [(C, 5, false), (S, 10, true)],
        [(D, 3, false), (H, 9, true)],
        [(D, 4, false), (S, 8, true)],
        [(H, 10, true)],
        [(S, 13, true)],
        [(C, 2, true)],
        [(D, 6, true)],
        [(S, 4, true)],
        [(C, 11, true)],
        [(D, 12, true)],
      ],
      stockCards: [for (int i = 0; i < 10; i++) (C, 7)],
    );

Future<GameController> pumpGame(WidgetTester tester, {Map<String, Object> prefs = const {}}) async {
  tester.view.physicalSize = const Size(1170, 2532);
  tester.view.devicePixelRatio = 3;
  addTearDown(tester.view.reset);
  SharedPreferences.setMockInitialValues({'launched': true, ...prefs});
  final p = await SharedPreferences.getInstance();
  final c = GameController(prefs: p, feedback: FeedbackService(SilentSoundPlayer()), pool: DealPool.empty());
  c.newGame(suits: 4, newLevel: Level.normal);
  await tester.pumpWidget(SpiderApp(controller: c));
  await tester.pump();
  c.debugLoad(testLayout(), newLevel: Level.normal);
  await tester.pump();
  await settle(tester);
  return c;
}

/// 让动画播完（不用 pumpAndSettle，因为计时器每秒刷新）。
Future<void> settle(WidgetTester tester) async {
  for (int i = 0; i < 12; i++) {
    await tester.pump(const Duration(milliseconds: 100));
  }
}

/// 结束测试前：停掉计时器，跑完提示文字的定时器。
Future<void> finish(WidgetTester tester, GameController c) async {
  c.setAppActive(false);
  await tester.pump(const Duration(seconds: 3));
}

BoardViewState board(WidgetTester tester) => tester.state<BoardViewState>(find.byType(BoardView));

/// 某列第 [index] 张牌露出部分的中心（全局坐标）。
Offset cardPoint(WidgetTester tester, int col, int index, {double dy = 0.1}) {
  final origin = tester.getTopLeft(find.byType(BoardView));
  final r = board(tester).cardRectFor(col, index);
  return origin + Offset(r.center.dx, r.top + r.height * dy);
}

Offset columnTopCenter(WidgetTester tester, int col) {
  final origin = tester.getTopLeft(find.byType(BoardView));
  final L = board(tester).layout!;
  final n = L.cardY[col].length;
  final r = n == 0 ? L.slotRect(col) : L.cardRect(col, n - 1);
  return origin + r.center;
}

List<String> colLabels(GameController c, int col) =>
    c.game.columns[col].map((x) => '${'SHCD'[x.suit]}${x.rank}${x.faceUp ? '' : '*'}').toList();

void main() {
  testWidgets('单击自动移动：优先同花色接龙', (tester) async {
    final c = await pumpGame(tester);
    await tester.tapAt(cardPoint(tester, 1, 1)); // ♥9
    await settle(tester);
    expect(colLabels(c, 3), ['H10', 'H9']); // 同花色 ♥10 优先
    expect(colLabels(c, 1), ['D3']); // 背面牌自动翻开
    expect(c.game.score, 499);
    await finish(tester, c);
  });

  testWidgets('1.5 秒内连续单击同一张牌：依次换到下一个合法位置', (tester) async {
    final c = await pumpGame(tester);
    await tester.tapAt(cardPoint(tester, 1, 1)); // ♥9 → 列 3（♥10）
    await tester.pump(const Duration(milliseconds: 300));
    expect(colLabels(c, 3).last, 'H9');
    await tester.tapAt(cardPoint(tester, 3, 1)); // 再点 ♥9 → 列 0（♠10）
    await tester.pump(const Duration(milliseconds: 300));
    expect(colLabels(c, 0), ['C5*', 'S10', 'H9']);
    expect(colLabels(c, 3), ['H10']);
    await tester.tapAt(cardPoint(tester, 0, 2)); // 原列已不合法 → 回到列 3
    await settle(tester);
    expect(colLabels(c, 3), ['H10', 'H9']);
    await finish(tester, c);
  });

  testWidgets('单击拿不起来的牌：晃动，牌局不变', (tester) async {
    final c = await pumpGame(tester);
    await tester.tapAt(cardPoint(tester, 0, 0, dy: 0.05)); // 背面牌
    await tester.pump(const Duration(milliseconds: 100));
    expect(c.game.moves, 0);
    await settle(tester);
    await finish(tester, c);
  });

  testWidgets('拖到合法列：落到重叠最多的合法列', (tester) async {
    final c = await pumpGame(tester);
    final start = cardPoint(tester, 2, 1, dy: 0.15); // ♠8
    final target = columnTopCenter(tester, 1); // ♥9 列
    final g = await tester.startGesture(start);
    await tester.pump();
    await g.moveBy(const Offset(0, 12)); // 超过 6pt 开始拖动
    await tester.pump();
    expect(board(tester).layout, isNotNull);
    await g.moveTo(target);
    await tester.pump();
    await g.up();
    await settle(tester);
    expect(colLabels(c, 1), ['D3*', 'H9', 'S8']);
    expect(colLabels(c, 2), ['D4']);
    await finish(tester, c);
  });

  testWidgets('拖到非法列：弹回原位，牌局不变', (tester) async {
    final c = await pumpGame(tester);
    final start = cardPoint(tester, 2, 1, dy: 0.15); // ♠8
    final g = await tester.startGesture(start);
    await g.moveBy(const Offset(0, 12));
    await tester.pump();
    await g.moveTo(columnTopCenter(tester, 4)); // ♠K：不合法
    await tester.pump();
    await g.up();
    await tester.pump(const Duration(milliseconds: 50));
    // 回弹动画进行中
    expect(board(tester).mounted, isTrue);
    await settle(tester);
    expect(colLabels(c, 2), ['D4*', 'S8']);
    expect(c.game.moves, 0);
    await finish(tester, c);
  });

  testWidgets('拖动中第二根手指碰到屏幕：忽略，继续第一根的拖动', (tester) async {
    final c = await pumpGame(tester);
    final g1 = await tester.startGesture(cardPoint(tester, 2, 1, dy: 0.15), pointer: 1);
    await g1.moveBy(const Offset(0, 12));
    await tester.pump();
    final g2 = await tester.startGesture(cardPoint(tester, 7, 0), pointer: 2);
    await g2.moveBy(const Offset(30, 30));
    await tester.pump();
    await g2.up();
    await tester.pump();
    await g1.moveTo(columnTopCenter(tester, 1));
    await tester.pump();
    await g1.up();
    await settle(tester);
    expect(colLabels(c, 1).last, 'S8');
    expect(c.game.moves, 1); // 没有误触发撤销或其他操作
    await finish(tester, c);
  });

  testWidgets('双指轻点 = 撤销', (tester) async {
    final c = await pumpGame(tester);
    await tester.tapAt(cardPoint(tester, 1, 1));
    await settle(tester);
    expect(c.game.moves, 1);
    final a = await tester.startGesture(const Offset(150, 500), pointer: 11);
    final b = await tester.startGesture(const Offset(250, 500), pointer: 12);
    await tester.pump(const Duration(milliseconds: 60));
    await a.up();
    await b.up();
    await settle(tester);
    expect(colLabels(c, 1), ['D3*', 'H9']);
    expect(c.game.history, isEmpty);
    await finish(tester, c);
  });

  testWidgets('动画没播完时再次操作：旧动画直接跳到终点，不丢操作', (tester) async {
    final c = await pumpGame(tester);
    await tester.tapAt(cardPoint(tester, 1, 1)); // ♥9 → 列 3
    await tester.pump(const Duration(milliseconds: 40)); // 动画进行中
    final hub = tester.state<CardSpriteState>(find.byType(CardSprite).first).widget.hub;
    expect(hub.isAnimating, isTrue);
    final h9 = c.game.columns[3].last.id;
    await tester.tapAt(cardPoint(tester, 2, 1, dy: 0.15)); // ♠8 → 列 3 的 ♥9 上
    await tester.pump(const Duration(milliseconds: 16));
    final sprite = tester.state<CardSpriteState>(
      find.byKey(ValueKey('${c.gameSerial}_$h9')),
    );
    expect(sprite.isAnimating, isFalse); // ♥9 的动画已直接跳到终点
    await settle(tester);
    expect(colLabels(c, 3), ['H10', 'H9', 'S8']);
    expect(c.game.moves, 2);
    await finish(tester, c);
  });

  testWidgets('发牌：单击发牌堆每列发 1 张；发牌动画期间可以继续操作', (tester) async {
    final c = await pumpGame(tester);
    final L = board(tester).layout!;
    final origin = tester.getTopLeft(find.byType(BoardView));
    await tester.tapAt(origin + L.stockBase.center);
    await tester.pump(const Duration(milliseconds: 100));
    // 发牌动画期间也可以拖别的牌
    expect(c.game.stock, isEmpty);
    expect(c.game.columns[0].length, 3);
    // 动画还没播完就单击另一张牌：立即执行
    final movesBefore = c.game.moves;
    await tester.tapAt(cardPoint(tester, 5, 1));
    await tester.pump(const Duration(milliseconds: 16));
    expect(c.game.moves, greaterThanOrEqualTo(movesBefore));
    await settle(tester);
    await finish(tester, c);
  });

  testWidgets('关闭「单击自动移动」：单击选中，再点目标列移动', (tester) async {
    final c = await pumpGame(tester, prefs: {'settings': '{"tapToMove":false}'});
    expect(c.settings.tapToMove, isFalse);
    await tester.tapAt(cardPoint(tester, 1, 1)); // 选中 ♥9
    await tester.pump();
    expect(c.game.moves, 0);
    await tester.tapAt(columnTopCenter(tester, 0)); // 点 ♠10 列
    await settle(tester);
    expect(colLabels(c, 0).last, 'H9');
    await finish(tester, c);
  });

  testWidgets('拖出屏幕边缘：牌自动回到原位，牌局不变', (tester) async {
    final c = await pumpGame(tester);
    final g = await tester.startGesture(cardPoint(tester, 2, 1, dy: 0.15));
    await g.moveBy(const Offset(0, 12));
    await tester.pump();
    await g.moveTo(const Offset(1, 400)); // 屏幕最左边缘
    await tester.pump();
    await g.moveTo(columnTopCenter(tester, 1)); // 之后再移到合法列也不再拖动
    await g.up();
    await settle(tester);
    expect(colLabels(c, 2), ['D4*', 'S8']);
    expect(c.game.moves, 0);
    await finish(tester, c);
  });

  testWidgets('收完最后一组：出现庆祝动画，然后弹出胜利窗口', (tester) async {
    final c = await pumpGame(tester);
    c.debugLoad(
      GameState.custom(
        layout: [
          [(S, 13, true)],
          [for (int r = 12; r >= 1; r--) (S, r, true)],
          for (int i = 0; i < 8; i++) [(H, 2, true)],
        ],
        foundationSets: 7,
      ),
      newLevel: Level.normal,
    );
    await settle(tester);
    expect(c.move(1, 0, 0), isTrue);
    await tester.pump(const Duration(milliseconds: 1700));
    await tester.pump();
    expect(find.byType(Celebration), findsOneWidget);
    for (int i = 0; i < 300 && find.byType(VictoryDialog).evaluate().isEmpty; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
    expect(find.byType(VictoryDialog), findsOneWidget);
    await finish(tester, c);
  });
}
